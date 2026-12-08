// std.io.stream - byte streams, the operations over them, and text read from a byte stream.
//
// A stream is anything that implements one of two contracts: `ReadStream` (bytes come out) or
// `WriteStream` (bytes go in). Each contract asks for the step that never waits, `try_read` or
// `try_write`, and the descriptor to wait on, `fd`. Everything else is written once over the
// contracts and compiled for each stream type.
//
// A call that may wait returns an operation: a value holding the call's arguments, not yet
// performed. `.await()` performs it, as a channel's `send` and `recv` are performed:
//
//     const n = pipe.read(buf).await()?
//     out.write_all(reply).await()?
//
// The `try_` forms on the stream itself never wait. Inside a concurrent scope, `.await()` parks the
// task on the reactor while the stream is not ready, and returns `Err(Cancelled)` once the scope is
// cancelled; outside every scope it blocks the thread. `read` and `write` are `select` arms:
//
//     select {
//         on(conn.read(buf)) { it }
//         on(sleep(seconds(5))) { Err(IoError.Cancelled) }
//     }
//
// The composites (`read_all`, `write_all`, ...) are not: one that lost would discard what it moved.
//
// Bytes a read allocates come back as `Memory`, exactly as long as the data, for the caller to give
// back to the allocator it passed in. Text is `Text(S)`: a read stream plus an `Encoding`, whose
// reads check the encoding and return `String` views or `OwnedString`s.

import std.allocator
import std.collections.list
import std.encoding.utf8
import std.io.internal.stream
import std.io.types
import std.option
import std.result
import std.runtime.reactor
import std.string
import std.task
import std.test
import std.time.duration

// =============================================================================
// Contracts
// =============================================================================

// A source of bytes. `try_read` copies what has already arrived, up to `buf.len`, and returns how
// many bytes it copied: `Ok(0)` at the end of the stream, `Ok(null)` when nothing has arrived yet.
// `fd` names the descriptor that becomes readable when more arrives.
pub type ReadStream = contract {
    fn try_read(self: &Self, buf: u8[]) Result(usize?, IoError)
    fn fd(self: &Self) i32
}

// A sink for bytes. `try_write` takes what fits without waiting, from the front of `data`, and
// returns how many bytes it took: `Ok(null)` when there is no room yet. `fd` names the descriptor
// that becomes writable when there is.
pub type WriteStream = contract {
    fn try_write(self: &Self, data: u8[]) Result(usize?, IoError)
    fn fd(self: &Self) i32
}

// =============================================================================
// Byte operations
// =============================================================================

// A `read` not yet performed; `.await()` performs it.
pub type ReadOp(S: ReadStream) = struct {
    __stream: &S
    __buf: u8[]
}

// A `write` not yet performed; `.await()` performs it.
pub type WriteOp(S: WriteStream) = struct {
    __stream: &S
    __data: u8[]
}

// A `read_all` not yet performed; `.await()` performs it.
pub type ReadAllOp(S: ReadStream) = struct {
    __stream: &S
    __limit: usize
    __allocator: &Allocator
}

// A `read_exact` not yet performed; `.await()` performs it.
pub type ReadExactOp(S: ReadStream) = struct {
    __stream: &S
    __n: usize
    __allocator: &Allocator
}

// A `write_all` not yet performed; `.await()` performs it.
pub type WriteAllOp(S: WriteStream) = struct {
    __stream: &S
    __data: u8[]
}

// A `copy` not yet performed; `.await()` performs it.
pub type CopyOp(R: ReadStream, W: WriteStream) = struct {
    __from: &R
    __to: &W
    __buf: u8[]
}

// Returns an operation that reads into `buf`. Its `.await()` waits until at least one byte has
// arrived or the stream has ended, and returns how many bytes it read: fewer than `buf.len` is
// normal, and only 0 means the end.
pub fn read(self: &$S, buf: u8[]) ReadOp(S) where S: ReadStream {
    return .{ __stream = self, __buf = buf }
}

// Performs the read. See `read`.
pub fn await(self: move ReadOp($S)) Result(usize, IoError) {
    return read_once(self.__stream, self.__buf)
}

// Returns an operation that writes from the front of `data`. Its `.await()` waits until the stream
// takes at least one byte, and returns how many it took, which may be fewer than `data.len`.
pub fn write(self: &$S, data: u8[]) WriteOp(S) where S: WriteStream {
    return .{ __stream = self, __data = data }
}

// Performs the write. See `write`.
pub fn await(self: move WriteOp($S)) Result(usize, IoError) {
    return write_once(self.__stream, self.__data)
}

// Returns an operation that reads the stream to its end. Its `.await()` returns every byte read, as
// a block from `allocator` exactly as long as the data, which the caller gives back to `allocator`.
//
// Fails with `TooLarge` once more than `limit` bytes arrive, and with the stream's error if a read
// fails; either way the bytes read so far are released.
pub fn read_all(self: &$S, limit: usize, allocator: &Allocator) ReadAllOp(S) where S: ReadStream {
    return .{ __stream = self, __limit = limit, __allocator = allocator }
}

// Performs the read. See `read_all`.
pub fn await(self: move ReadAllOp($S)) Result(Memory, IoError) {
    const a = self.__allocator
    let out = unallocated()
    read_to_end(self.__stream, &out, 0, self.__limit, a) match {
        Ok(len) => {
            fit(&out, len, a)
            return Ok(move out)
        }
        Err(e) => {
            a.dealloc(out)
            return Err(e)
        }
    }
}

// Returns an operation that reads exactly `n` bytes. Its `.await()` returns them as a block from
// `allocator`, which the caller gives back to `allocator`.
//
// Fails with `UnexpectedEnd` when the stream ends first, and with the stream's error if a read
// fails; either way the bytes read so far are released.
pub fn read_exact(self: &$S, n: usize, allocator: &Allocator) ReadExactOp(S) where S: ReadStream {
    return .{ __stream = self, __n = n, __allocator = allocator }
}

// Performs the read. See `read_exact`.
pub fn await(self: move ReadExactOp($S)) Result(Memory, IoError) {
    const a = self.__allocator
    let out = unallocated()
    if self.__n > 0 {
        resize_block(&out, self.__n, a)
    }
    fill_exact(self.__stream, out.as_slice()) match {
        Ok(_) => return Ok(move out)
        Err(e) => {
            a.dealloc(out)
            return Err(e)
        }
    }
}

// Returns an operation that writes all of `data`. Its `.await()` waits until the stream has taken
// every byte.
//
// Fails with the stream's error if a write fails, and with `UnexpectedEnd` if the stream takes no
// bytes while some remain; the bytes already taken stay written.
pub fn write_all(self: &$S, data: u8[]) WriteAllOp(S) where S: WriteStream {
    return .{ __stream = self, __data = data }
}

// Performs the write. See `write_all`.
pub fn await(self: move WriteAllOp($S)) Result((), IoError) {
    return write_all_now(self.__stream, self.__data)
}

// Returns an operation that moves every byte from `from` to `to`, through `buf`, until `from` ends.
// Its `.await()` returns how many bytes it moved.
//
// Fails with the first error either stream reports; the bytes moved before it stay written.
pub fn copy(from: &$R, to: &$W, buf: u8[]) CopyOp(R, W) where R: ReadStream, W: WriteStream {
    return .{ __from = from, __to = to, __buf = buf }
}

// Performs the copy. See `copy`.
pub fn await(self: move CopyOp($R, $W)) Result(usize, IoError) {
    let total = 0usize
    loop {
        const n = read_once(self.__from, self.__buf)?
        if n == 0 {
            return Ok(total)
        }
        write_all_now(self.__to, self.__buf[..n])?
        total = total + n
    }
}

// Registers a select arm that reads into the operation's buffer. Its handler takes what `.await()`
// on the operation would return. The arm wins once a read completes; a stream that reports ready
// but still has nothing is waited on again.
pub fn op_call(self: &Selector($R), op: move ReadOp($S), handler: move $F)
where S: ReadStream, F: #scoped fn(move Result(usize, IoError)) R {
    if self.__won() {
        release(handler)
        return
    }
    const ready: Result(usize, IoError)? = if context.job.is_cancelled() {
        Some(Err(IoError.Cancelled))
    } else {
        op.__stream.try_read(op.__buf) match {
            Ok(got) => got match {
                Some(n) => Some(Ok(n))
                None => null
            }
            Err(e) => Some(Err(e))
        }
    }
    ready match {
        Some(r) => {
            self.__decide(handler(r))
            return
        }
        None => {}
    }
    const ops = ArmOps {
        done = { p: &u8 => (p as &ReadArm(S, F, R)).attempt() },
        cancels = true,
        withdraw = { p: &u8 => (p as &ReadArm(S, F, R)).wait.__disarm() },
        finish = { p: &u8, cancelled: bool => (p as &ReadArm(S, F, R)).finish(cancelled) },
    }
    const arm = self.__wait(size_of(ReadArm(S, F, R)), align_of(ReadArm(S, F, R)), ops)
    const a = arm.__record as &ReadArm(S, F, R)
    arm.__fill(ReadArm(S, F, R) {
        stream = op.__stream,
        buf = op.__buf,
        wait = fd_wait(op.__stream.fd(), Interest.Read),
        result = null,
        handler = move handler,
        out = self.__result,
    })
    a.wait.__arm()
}

// Registers a select arm that writes from the front of the operation's data. Its handler takes what
// `.await()` on the operation would return. The arm wins once a write completes.
pub fn op_call(self: &Selector($R), op: move WriteOp($S), handler: move $F)
where S: WriteStream, F: #scoped fn(move Result(usize, IoError)) R {
    if self.__won() {
        release(handler)
        return
    }
    const ready: Result(usize, IoError)? = if context.job.is_cancelled() {
        Some(Err(IoError.Cancelled))
    } else {
        op.__stream.try_write(op.__data) match {
            Ok(got) => got match {
                Some(n) => Some(Ok(n))
                None => null
            }
            Err(e) => Some(Err(e))
        }
    }
    ready match {
        Some(r) => {
            self.__decide(handler(r))
            return
        }
        None => {}
    }
    const ops = ArmOps {
        done = { p: &u8 => (p as &WriteArm(S, F, R)).attempt() },
        cancels = true,
        withdraw = { p: &u8 => (p as &WriteArm(S, F, R)).wait.__disarm() },
        finish = { p: &u8, cancelled: bool => (p as &WriteArm(S, F, R)).finish(cancelled) },
    }
    const arm = self.__wait(size_of(WriteArm(S, F, R)), align_of(WriteArm(S, F, R)), ops)
    const a = arm.__record as &WriteArm(S, F, R)
    arm.__fill(WriteArm(S, F, R) {
        stream = op.__stream,
        data = op.__data,
        wait = fd_wait(op.__stream.fd(), Interest.Write),
        result = null,
        handler = move handler,
        out = self.__result,
    })
    a.wait.__arm()
}

// ReadArm is a select's arm waiting to read.
type ReadArm(S, F, R) = struct {
    stream: &S
    buf: u8[]
    wait: FdWait
    // What the completed read returned.
    result: Result(usize, IoError)?
    handler: F
    out: &Option(R)
}

// WriteArm is a select's arm waiting to write.
type WriteArm(S, F, R) = struct {
    stream: &S
    data: u8[]
    wait: FdWait
    // What the completed write returned.
    result: Result(usize, IoError)?
    handler: F
    out: &Option(R)
}

// Once the descriptor has reported ready, reads, and returns whether the read completed. One that
// would still wait arms the wait again.
fn attempt(self: &ReadArm($S, $F, $R)) bool where S: ReadStream {
    if !self.wait.__fired() {
        return false
    }
    self.stream.try_read(self.buf) match {
        Ok(got) => got match {
            Some(n) => self.result = Some(Ok(n))
            None => {
                self.wait.__arm()
                return false
            }
        }
        Err(e) => self.result = Some(Err(e))
    }
    return true
}

fn attempt(self: &WriteArm($S, $F, $R)) bool where S: WriteStream {
    if !self.wait.__fired() {
        return false
    }
    self.stream.try_write(self.data) match {
        Ok(got) => got match {
            Some(n) => self.result = Some(Ok(n))
            None => {
                self.wait.__arm()
                return false
            }
        }
        Err(e) => self.result = Some(Err(e))
    }
    return true
}

fn finish(self: &ReadArm($S, $F, $R), cancelled: bool) where F: fn(move Result(usize, IoError)) R {
    self.wait.__disarm()
    const outcome = if cancelled { Err(IoError.Cancelled) } else { self.result.unwrap() }
    leak(replace(self.out, Some(self.handler(outcome))))
}

fn finish(self: &WriteArm($S, $F, $R), cancelled: bool) where F: fn(move Result(usize, IoError)) R {
    self.wait.__disarm()
    const outcome = if cancelled { Err(IoError.Cancelled) } else { self.result.unwrap() }
    leak(replace(self.out, Some(self.handler(outcome))))
}

fn read_once(s: &$S, buf: u8[]) Result(usize, IoError) where S: ReadStream {
    context.job.check_cancelled().map_err(cancelled_io)?
    loop {
        s.try_read(buf)? match {
            Some(n) => return Ok(n)
            None => readable(s.fd()).await().map_err(cancelled_io)?
        }
    }
}

fn write_once(s: &$S, data: u8[]) Result(usize, IoError) where S: WriteStream {
    context.job.check_cancelled().map_err(cancelled_io)?
    loop {
        s.try_write(data)? match {
            Some(n) => return Ok(n)
            None => writable(s.fd()).await().map_err(cancelled_io)?
        }
    }
}

fn cancelled_io(c: Cancelled) IoError {
    return IoError.Cancelled
}

fn write_all_now(s: &$S, data: u8[]) Result((), IoError) where S: WriteStream {
    let done = 0usize
    while done < data.len {
        const n = write_once(s, data[done..])?
        if n == 0 {
            return Err(IoError.UnexpectedEnd)
        }
        done = done + n
    }
    return Ok(())
}

fn fill_exact(s: &$S, buf: u8[]) Result((), IoError) where S: ReadStream {
    let done = 0usize
    while done < buf.len {
        const n = read_once(s, buf[done..])?
        if n == 0 {
            return Err(IoError.UnexpectedEnd)
        }
        done = done + n
    }
    return Ok(())
}

// Reads `s` to its end into `out`, whose first `filled` bytes already hold data, growing it as
// needed, and returns how many bytes it holds.
fn read_to_end(
    s: &$S,
    out: &Memory,
    filled: usize,
    limit: usize,
    allocator: &Allocator,
) Result(usize, IoError)
where S: ReadStream {
    let len = filled
    loop {
        if len > limit {
            return Err(IoError.TooLarge)
        }
        if len == out.len {
            resize_block(out, next_capacity(len, limit), allocator)
        }
        const bytes: u8[] = out.as_slice()
        const n = read_once(s, bytes[len..])?
        if n == 0 {
            return Ok(len)
        }
        len = len + n
    }
}

// Room for one byte past `limit` is how a read tells "exactly `limit`, then the end" from "too
// large".
fn next_capacity(len: usize, limit: usize) usize {
    const doubled = if len < 2048 { 4096usize } else { len * 2 }
    return if doubled > limit { limit + 1 } else { doubled }
}

// Resizes `m` to `size` bytes, keeping the bytes both sizes cover. Panics if the allocator cannot
// serve the new size.
fn resize_block(m: &Memory, size: usize, allocator: &Allocator) {
    if allocator.realloc(m, size) {
        return
    }
    const fresh = allocator.alloc(size, align_of(u8)).expect("io: allocation failed")
    const kept = if m.len < size { m.len } else { size }
    const from: u8[] = m.as_slice()
    const to: u8[] = fresh.as_slice()
    copy_to(from[..kept], to)
    allocator.dealloc(replace(m, fresh))
}

fn fit(m: &Memory, len: usize, allocator: &Allocator) {
    if len == m.len {
        return
    }
    if len == 0 {
        allocator.dealloc(replace(m, unallocated()))
        return
    }
    resize_block(m, len, allocator)
}

// =============================================================================
// Text
// =============================================================================

// The encoding a text stream's bytes must be valid in.
pub type Encoding = enum {
    Utf8
    // Bytes below 0x80 only.
    Ascii
}

// A read stream whose bytes are text in one encoding. It owns the stream, and a read buffer from
// the allocator given to `text`: the buffer keeps what a read took from the stream and has not yet
// returned, such as the rest of the data after a line, or the start of a character a raw read
// split. Release it with `close`, or take the stream back with `into_inner`.
//
// Every read checks the encoding, and fails with `InvalidText` on bytes that are not valid in it.
pub type Text(S: ReadStream) = struct {
    __stream: S
    __encoding: Encoding
    // Bytes read ahead of the caller: `__start` up to `__end` of `__buf`.
    __buf: Memory
    __start: usize
    __end: usize
    __allocator: &Allocator
}

// A `Text` `read` not yet performed; `.await()` performs it.
pub type TextReadOp(S: ReadStream) = struct {
    __text: &Text(S)
    __buf: u8[]
}

// A `Text` `read_all` not yet performed; `.await()` performs it.
pub type TextReadAllOp(S: ReadStream) = struct {
    __text: &Text(S)
    __limit: usize
    __allocator: &Allocator
}

// A `read_line` not yet performed; `.await()` performs it.
pub type ReadLineOp(S: ReadStream) = struct {
    __text: &Text(S)
    __limit: usize
    __allocator: &Allocator
}

// A `Text` `write` not yet performed; `.await()` performs it.
pub type TextWriteOp(S: ReadStream + WriteStream) = struct {
    __text: &Text(S)
    __text_to_write: String
}

const TEXT_BUFFER_SIZE: usize = 4096

// Wraps `s` as text in `encoding`. Takes ownership of `s`; the read buffer comes from `allocator`,
// which `close` and `into_inner` give it back to.
//
// Panics if the buffer cannot be allocated.
pub fn text(s: move $S, encoding: Encoding, allocator: &Allocator = context.allocator) Text(S)
where S: ReadStream {
    const buf = allocator.alloc(TEXT_BUFFER_SIZE, align_of(u8)).expect("text: allocation failed")
    return .{
        __stream = move s,
        __encoding = encoding,
        __buf = move buf,
        __start = 0,
        __end = 0,
        __allocator = allocator,
    }
}

// Returns an operation that reads text into `buf`. Its `.await()` waits until at least one whole
// character is available or the stream has ended, and returns a view into `buf` holding whole
// characters only: empty means the end. A character split by the stream stays buffered for the next
// read.
//
// Fails with `InvalidArgument` when `buf` is too short for the next character, and with
// `InvalidText` when the stream ends inside a character.
pub fn read(self: &Text($S), buf: u8[]) TextReadOp(S) {
    return .{ __text = self, __buf = buf }
}

// Performs the read. See `read` on `Text`.
pub fn await(self: move TextReadOp($S)) Result(String, IoError) {
    const t = self.__text
    const buf = self.__buf
    loop {
        const pending = t.pending()
        const n = whole_chars(t.__encoding, pending, buf.len)?
        if n > 0 {
            copy_to(pending[..n], buf)
            t.__start = t.__start + n
            return Ok(String { ptr = buf.ptr, len = n })
        }
        if t.refill()? == 0 {
            if t.__start < t.__end {
                return Err(IoError.InvalidText)
            }
            return Ok("")
        }
    }
}

// Returns an operation that reads the rest of the text, buffered and still in the stream. Its
// `.await()` returns it as a string from `allocator`.
//
// Fails with `TooLarge` once more than `limit` bytes arrive, with `InvalidText` when the bytes are
// not valid text, and with the stream's error if a read fails. The buffered text is consumed either
// way.
pub fn read_all(self: &Text($S), limit: usize, allocator: &Allocator) TextReadAllOp(S) {
    return .{ __text = self, __limit = limit, __allocator = allocator }
}

// Performs the read. See `read_all` on `Text`.
pub fn await(self: move TextReadAllOp($S)) Result(OwnedString, IoError) {
    const t = self.__text
    const a = self.__allocator
    const pending = t.pending()
    if pending.len > self.__limit {
        return Err(IoError.TooLarge)
    }
    let start = unallocated()
    if pending.len > 0 {
        resize_block(&start, pending.len, a)
        const to: u8[] = start.as_slice()
        copy_to(pending, to)
    }
    t.__start = t.__end
    const len = read_to_end(&t.__stream, &start, pending.len, self.__limit, a) match {
        Ok(n) => n
        Err(e) => {
            a.dealloc(start)
            return Err(e)
        }
    }
    const bytes: u8[] = start.as_slice()
    check_text(t.__encoding, bytes[..len]) match {
        Ok(_) => return Ok(from_memory_unsafe(start, len, a))
        Err(e) => {
            a.dealloc(start)
            return Err(e)
        }
    }
}

// Returns an operation that reads one line. Its `.await()` returns the line without its ending,
// "\n" or "\r\n", as a string from `allocator`, or null at the end of the stream. The last line
// needs no ending.
//
// Fails with `TooLarge` when the line is longer than `limit` bytes, with `InvalidText` when it is
// not valid text, and with the stream's error if a read fails. A failed read consumes nothing: the
// line stays buffered, so reading it again fails the same way.
pub fn read_line(self: &Text($S), limit: usize, allocator: &Allocator) ReadLineOp(S) {
    return .{ __text = self, __limit = limit, __allocator = allocator }
}

// Performs the read. See `read_line`.
pub fn await(self: move ReadLineOp($S)) Result(OwnedString?, IoError) {
    const t = self.__text
    let searched = 0usize
    loop {
        const pending = t.pending()
        pending[searched..].index_of('\n' as u8) match {
            Some(i) => {
                const end = searched + i
                const line = owned_line(
                    t.__encoding,
                    pending[..end],
                    self.__limit,
                    self.__allocator,
                )?
                t.__start = t.__start + end + 1
                return Ok(Some(move line))
            }
            None => {}
        }
        searched = pending.len
        if searched > self.__limit and searched - self.__limit > 1 {
            return Err(IoError.TooLarge)
        }
        if t.refill()? == 0 {
            if t.__start == t.__end {
                return Ok(null)
            }
            const line = owned_line(t.__encoding, t.pending(), self.__limit, self.__allocator)?
            t.__start = t.__end
            return Ok(Some(move line))
        }
    }
}

// Returns an operation that writes `s` to the stream underneath. Its `.await()` waits until the
// stream has taken all of it.
//
// Fails with `InvalidText` when `s` is not valid in the encoding, before writing anything, and with
// the stream's error if a write fails.
pub fn write(self: &Text($S), s: String) TextWriteOp(S) where S: WriteStream {
    return .{ __text = self, __text_to_write = s }
}

// Performs the write. See `write` on `Text`.
pub fn await(self: move TextWriteOp($S)) Result((), IoError) {
    const t = self.__text
    const bytes = self.__text_to_write.as_raw_bytes()
    check_text(t.__encoding, bytes)?
    return write_all_now(&t.__stream, bytes)
}

// Gives the read buffer back and returns the stream. Text read ahead and not yet returned is
// dropped.
pub fn into_inner(self: move Text($S)) S {
    self.__allocator.dealloc(self.__buf)
    return move self.__stream
}

// Gives the read buffer back and closes the stream.
pub fn close(self: move Text($S)) {
    let s = self.into_inner()
    s.close()
}

fn pending(self: &Text($S)) u8[] {
    const bytes: u8[] = self.__buf.as_slice()
    return bytes[self.__start..self.__end]
}

// Reads more of the stream into the buffer, compacting or growing it first when it is full.
fn refill(self: &Text($S)) Result(usize, IoError) {
    if self.__end == self.__buf.len {
        self.make_room()
    }
    const bytes: u8[] = self.__buf.as_slice()
    const n = read_once(&self.__stream, bytes[self.__end..])?
    self.__end = self.__end + n
    return Ok(n)
}

fn make_room(self: &Text($S)) {
    if self.__start == 0 {
        resize_block(&self.__buf, self.__buf.len * 2, self.__allocator)
        return
    }
    const bytes: u8[] = self.__buf.as_slice()
    relocate(bytes[self.__start..self.__end], bytes)
    self.__end = self.__end - self.__start
    self.__start = 0
}

fn owned_line(
    enc: Encoding,
    line: u8[],
    limit: usize,
    allocator: &Allocator,
) Result(OwnedString, IoError) {
    const ends_cr = line.len > 0 and line[line.len - 1] == '\r' as u8
    const body = if ends_cr { line[..line.len - 1] } else { line }
    if body.len > limit {
        return Err(IoError.TooLarge)
    }
    check_text(enc, body)?
    const out = allocator.alloc(body.len + 1, align_of(u8)).expect("read_line: allocation failed")
    const to: u8[] = out.as_slice()
    copy_to(body, to)
    return Ok(from_memory_unsafe(out, body.len, allocator))
}

fn check_text(enc: Encoding, bytes: u8[]) Result((), IoError) {
    if whole_chars(enc, bytes, bytes.len)? != bytes.len {
        return Err(IoError.InvalidText)
    }
    return Ok(())
}

// The length of the whole characters at the front of `bytes` that fit in `max` bytes. Stops early
// at a character `bytes` ends inside.
fn whole_chars(enc: Encoding, bytes: u8[], max: usize) Result(usize, IoError) {
    let n = 0usize
    while n < bytes.len {
        const width = char_width(enc, bytes[n..])? ?? return Ok(n)
        if n + width > max {
            if n == 0 {
                return Err(IoError.InvalidArgument)
            }
            return Ok(n)
        }
        n = n + width
    }
    return Ok(n)
}

// The width of the character `bytes` starts with, or null when `bytes` ends inside it.
fn char_width(enc: Encoding, bytes: u8[]) Result(usize?, IoError) {
    return enc match {
        Utf8 => char_start(bytes) match {
            Whole(w) => Ok(Some(w))
            Partial => Ok(null)
            Invalid => Err(IoError.InvalidText)
        }
        Ascii => if bytes[0] < 0x80 { Ok(Some(1)) } else { Err(IoError.InvalidText) }
    }
}

// =============================================================================
// Tests
// =============================================================================

// One end of a non-blocking pipe, the stream the tests read and write.
type PipeEnd = struct {
    owned __fd: i32
}

fn try_read(self: &PipeEnd, buf: u8[]) Result(usize?, IoError) {
    return os_try_read(self.__fd, buf)
}

fn try_write(self: &PipeEnd, data: u8[]) Result(usize?, IoError) {
    return os_try_write(self.__fd, data)
}

fn fd(self: &PipeEnd) i32 {
    return self.__fd
}

fn close(self: move PipeEnd) {
    os_close(self.__fd)
    leak(self)
}

type Pipe = struct {
    r: PipeEnd
    w: PipeEnd
}

fn pipe_pair() Pipe {
    const fds = os_pipe().unwrap()
    return .{ r = PipeEnd { __fd = fds.0 }, w = PipeEnd { __fd = fds.1 } }
}

fn bytes_of(s: String) u8[] {
    return s.as_raw_bytes()
}

test "try_read reports nothing yet, and read returns what was written" {
    let p = pipe_pair()
    let r = move p.r
    let w = move p.w
    defer r.close()
    defer w.close()
    let buf = [0u8; 16]
    const early = r.try_read(buf).unwrap()
    assert_true(early.is_none(), "an empty pipe has nothing yet")

    w.write_all(bytes_of("hello")).await().unwrap()
    const n = r.read(buf).await().unwrap()
    assert_eq(n, 5usize, "every byte written arrives")
    assert_true(buf[..n] == bytes_of("hello"), "byte for byte")
}

test "read_all collects to the end and fits the block to the data" {
    let p = pipe_pair()
    let r = move p.r
    let w = move p.w
    defer r.close()
    let payload = [7u8; 9000]
    w.write_all(payload).await().unwrap()
    w.close()

    let a = context.allocator
    const got = r.read_all(1 << 20, a).await().unwrap()
    assert_eq(got.len, 9000usize, "exactly as long as the data")
    const bytes: u8[] = got.as_slice()
    assert_true(bytes == payload as u8[], "byte for byte")
    a.dealloc(got)
}

test "read_all accepts exactly the limit and refuses one byte more" {
    let a = context.allocator
    let p1 = pipe_pair()
    let r1 = move p1.r
    let w1 = move p1.w
    defer r1.close()
    w1.write_all(bytes_of("abcd")).await().unwrap()
    w1.close()
    const exact = r1.read_all(4, a).await().unwrap()
    assert_eq(exact.len, 4usize, "the limit itself fits")
    a.dealloc(exact)

    let p2 = pipe_pair()
    let r2 = move p2.r
    let w2 = move p2.w
    defer r2.close()
    w2.write_all(bytes_of("abcde")).await().unwrap()
    w2.close()
    const over = r2.read_all(4, a).await()
    assert_true(over.unwrap_err() match { TooLarge => true, _ => false }, "past the limit")
}

test "read_exact returns n bytes and fails when the stream ends first" {
    let a = context.allocator
    let p = pipe_pair()
    let r = move p.r
    let w = move p.w
    defer r.close()
    w.write_all(bytes_of("abcdef")).await().unwrap()
    w.close()

    const head = r.read_exact(4, a).await().unwrap()
    const bytes: u8[] = head.as_slice()
    assert_true(bytes == bytes_of("abcd"), "the first four bytes")
    a.dealloc(head)

    const short = r.read_exact(4, a).await()
    assert_true(short.unwrap_err() match { UnexpectedEnd => true, _ => false }, "two bytes left")
}

test "copy moves every byte from one stream to another" {
    let p1 = pipe_pair()
    let r1 = move p1.r
    let w1 = move p1.w
    let p2 = pipe_pair()
    let r2 = move p2.r
    let w2 = move p2.w
    defer r1.close()
    defer r2.close()
    w1.write_all(bytes_of("copied through")).await().unwrap()
    w1.close()

    let buf = [0u8; 4]
    const moved = copy(&r1, &w2, buf).await().unwrap()
    w2.close()
    assert_eq(moved, 14usize, "every byte")

    let a = context.allocator
    const got = r2.read_all(64, a).await().unwrap()
    const bytes: u8[] = got.as_slice()
    assert_true(bytes == bytes_of("copied through"), "in order")
    a.dealloc(got)
}

test "read_line splits lines, drops their endings and returns null at the end" {
    let p = pipe_pair()
    let r = move p.r
    let w = move p.w
    w.write_all(bytes_of("one\r\ntwo\n\nlast")).await().unwrap()
    w.close()
    let t = text(r, Encoding.Utf8)
    defer t.close()

    const expected = ["one", "two", "", "last"]
    for line in expected {
        const got = t.read_line(64, context.allocator).await().unwrap().unwrap()
        assert_eq(got.view(), line, "one line, without its ending")
        got.deinit()
    }
    const end = t.read_line(64, context.allocator).await().unwrap()
    assert_true(end.is_none(), "the end")
    release(end)
}

test "read_line refuses a line longer than the limit" {
    let p = pipe_pair()
    let r = move p.r
    let w = move p.w
    w.write_all(bytes_of("abc\r\nabcd\n")).await().unwrap()
    w.close()
    let t = text(r, Encoding.Utf8)
    defer t.close()

    const fits = t.read_line(3, context.allocator).await().unwrap().unwrap()
    assert_eq(fits.view(), "abc", "the ending does not count")
    fits.deinit()
    const over = t.read_line(3, context.allocator).await()
    assert_true(over.unwrap_err() match { TooLarge => true, _ => false }, "four bytes")
    const again = t.read_line(64, context.allocator).await().unwrap().unwrap()
    assert_eq(again.view(), "abcd", "the refused line is still there")
    again.deinit()
}

test "a text read keeps a split character for the next read" {
    let p = pipe_pair()
    let r = move p.r
    let w = move p.w
    defer w.close()
    let t = text(r, Encoding.Utf8)
    defer t.close()
    let buf = [0u8; 8]

    const euro = bytes_of("a€")
    w.write_all(euro[..2]).await().unwrap()
    const first = t.read(buf).await().unwrap()
    assert_eq(first, "a", "the whole character only")

    w.write_all(euro[2..]).await().unwrap()
    const second = t.read(buf).await().unwrap()
    assert_eq(second, "€", "joined with the rest")
}

test "text reads refuse bytes outside the encoding" {
    let p1 = pipe_pair()
    let r1 = move p1.r
    let w1 = move p1.w
    const bad: [u8; 3] = [0x61, 0xFF, 0x62]
    w1.write_all(bad).await().unwrap()
    w1.close()
    let utf8 = text(r1, Encoding.Utf8)
    defer utf8.close()
    const e1 = utf8.read_all(64, context.allocator).await()
    assert_true(e1.unwrap_err() match { InvalidText => true, _ => false }, "0xFF is never UTF-8")

    let p2 = pipe_pair()
    let r2 = move p2.r
    let w2 = move p2.w
    w2.write_all(bytes_of("é")).await().unwrap()
    w2.close()
    let ascii = text(r2, Encoding.Ascii)
    defer ascii.close()
    let buf = [0u8; 8]
    const e2 = ascii.read(buf).await()
    assert_true(e2.unwrap_err() match { InvalidText => true, _ => false }, "é is not ASCII")
}

test "text read_all returns what read_line left buffered" {
    let p = pipe_pair()
    let r = move p.r
    let w = move p.w
    w.write_all(bytes_of("head\nrest of it")).await().unwrap()
    w.close()
    let t = text(r, Encoding.Utf8)
    defer t.close()

    const head = t.read_line(64, context.allocator).await().unwrap().unwrap()
    head.deinit()
    const rest = t.read_all(64, context.allocator).await().unwrap()
    assert_eq(rest.view(), "rest of it", "buffered and unread alike")
    rest.deinit()
}

test "text write checks the encoding, and into_inner returns the stream" {
    let p = pipe_pair()
    let r = move p.r
    let w = move p.w
    defer r.close()
    let t = text(w, Encoding.Ascii)
    t.write("plain").await().unwrap()
    const refused = t.write("é").await()
    assert_true(refused.unwrap_err() match { InvalidText => true, _ => false }, "é is not ASCII")
    t.into_inner().close()

    let a = context.allocator
    const got = r.read_all(64, a).await().unwrap()
    const bytes: u8[] = got.as_slice()
    assert_true(bytes == bytes_of("plain"), "only the valid write went out")
    a.dealloc(got)
}

fn __stream_test_read_marked(r: &PipeEnd, trace: &List(i32)) {
    let buf = [0u8; 8]
    trace.push(1)
    const n = r.read(buf).await().unwrap()
    trace.push(if n == 1 { 3 } else { -1 })
}

fn __stream_test_write_marked(w: &PipeEnd, trace: &List(i32)) {
    trace.push(2)
    w.write_all(bytes_of("x")).await().unwrap()
}

test "a read inside a scope parks while another task runs" {
    let p = pipe_pair()
    let r = move p.r
    let w = move p.w
    defer r.close()
    defer w.close()
    let trace: List(i32) = list(3)
    defer trace.deinit()
    concurrent {
        scope.launch { __stream_test_read_marked(&r, &trace) }
        scope.launch { __stream_test_write_marked(&w, &trace) }
    }
    assert_eq(trace.len, 3usize, "both tasks ran to the end")
    assert_eq(trace[0], 1, "the reader started first")
    assert_eq(trace[1], 2, "the writer ran while the reader waited")
    assert_eq(trace[2], 3, "the reader woke with the byte")
}

test "cancelling a parked read returns Cancelled" {
    let p = pipe_pair()
    let r = move p.r
    let w = move p.w
    defer r.close()
    defer w.close()
    let stopped = false
    concurrent {
        scope.launch { stopped = __stream_test_read_cancelled(&r) }
        let _y = yield_now()
        scope.cancel()
    }
    assert_true(stopped, "the read stopped with Cancelled")
}

fn __stream_test_read_cancelled(r: &PipeEnd) bool {
    let buf = [0u8; 8]
    return r.read(buf).await().unwrap_err() match {
        Cancelled => true
        _ => false
    }
}

test "a read arm loses to a sleep while the pipe is empty, then wins once it is not" {
    let p = pipe_pair()
    let r = move p.r
    let w = move p.w
    defer r.close()
    defer w.close()
    let buf = [0u8; 8]
    const got: usize = concurrent {
        const empty: usize = select {
            on(r.read(buf)) { it.unwrap() }
            on(sleep(milliseconds(5))) { 100 }
        }
        scope.launch {
            let _s = sleep(milliseconds(5)).await()
            w.write_all(bytes_of("abc")).await().unwrap()
        }
        const full: usize = select {
            on(r.read(buf)) { it.unwrap() }
            on(sleep(seconds(10))) { 100 }
        }
        empty * 10 + full
    }
    assert_eq(got, 1003usize, "the sleep, then the three bytes")
}
