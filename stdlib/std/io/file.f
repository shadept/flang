// std.io.file - files on disk, and the process's standard streams.
//
// A `File` names a file by its path and answers questions about it: whether it exists, its size and
// kind, its absolute path. It holds no OS handle, so it is copied freely and needs no release, and
// each question asks the OS afresh. `stream` opens it, and `open(path, ...)` is the shorthand:
//
//     const src = open("main.f", FileMode.Read, Encoding.Utf8)?
//     defer src.close()
//     const code = src.read_all(1 << 20, a).await()?
//
// The number of arguments picks the stream: `open(path, mode)` returns a binary `FileStream`, and
// `open(path, mode, encoding)` returns `Text(FileStream)`. Reads and writes are the operations of
// `std.io.stream`. A regular file is always ready, so they never wait for readiness; they block for
// as long as the disk takes.
//
// `stdin`, `stdout` and `stderr` are `StdStream`s: descriptors 0, 1 and 2, which FLang never
// closes.
//
// Paths are ordinary String views. Nothing here requires NUL termination: internal copies a path
// before it reaches the OS.

import std.allocator
import std.io.internal.fs
import std.io.internal.stream
import std.io.reader
import std.io.stream
import std.io.types
import std.io.writer
import std.path
import std.result
import std.string
import std.test

pub type FileMode = enum {
    Read
    // Creates the file, or truncates it when it exists.
    Write
    // Creates the file when it does not exist, and writes at its end.
    Append
}

// =============================================================================
// File
// =============================================================================

// A file on disk, named by `path`, which it borrows. Holds no OS handle: nothing to release, and
// every query is a fresh syscall, so no answer goes stale.
pub type File = struct {
    path: String
}

// The file at `path`. Touches nothing on disk.
pub fn file(path: String) File {
    return .{ path = path }
}

// Whether something exists at the path. Follows symlinks.
pub fn exists(self: File) bool {
    return raw_stat(self.path).is_ok()
}

// The file's size in bytes. Follows symlinks.
pub fn size(self: File) Result(u64, IoError) {
    const info = raw_stat(self.path).map_err(io_error_from_fs)?
    return Ok(info.size)
}

// What is at the path: a file, a directory, or something else. Follows symlinks, so a link reports
// its target's kind.
pub fn kind(self: File) Result(FileKind, IoError) {
    const info = raw_stat(self.path).map_err(io_error_from_fs)?
    return Ok(info.kind)
}

// The path with symlinks and `..` resolved, as a string from `allocator`. Fails when nothing exists
// at the path.
pub fn absolute_path(self: File, allocator: &Allocator) Result(OwnedString, IoError) {
    return raw_realpath(self.path, allocator).map_err(io_error_from_fs)
}

// Moves the file to `to`, replacing what is there. Both paths must be on one filesystem.
pub fn rename(self: File, to: PathLike) Result((), IoError) {
    return raw_rename(self.path, to.path_str()).map_err(io_error_from_fs)
}

// Deletes the file, or a symlink itself, never its target. Fails on a directory.
pub fn remove(self: File) Result((), IoError) {
    return raw_unlink(self.path).map_err(io_error_from_fs)
}

// Opens the file as a binary stream.
pub fn stream(self: File, mode: FileMode) Result(FileStream, IoError) {
    const fd = raw_open(self.path, open_mode(mode)).map_err(io_error_from_fs)?
    return Ok(FileStream { __fd = fd })
}

// Opens the file as text in `encoding`. The text stream's read buffer comes from `allocator`.
pub fn stream(
    self: File,
    mode: FileMode,
    encoding: Encoding,
    allocator: &Allocator = context.allocator,
) Result(Text(FileStream), IoError) {
    return Ok(text(self.stream(mode)?, encoding, allocator))
}

// Opens the file at `path` as a binary stream: `file(path).stream(mode)`.
pub fn open(path: PathLike, mode: FileMode) Result(FileStream, IoError) {
    return file(path.path_str()).stream(mode)
}

// Opens the file at `path` as text: `file(path).stream(mode, encoding, allocator)`.
pub fn open(
    path: PathLike,
    mode: FileMode,
    encoding: Encoding,
    allocator: &Allocator = context.allocator,
) Result(Text(FileStream), IoError) {
    return file(path.path_str()).stream(mode, encoding, allocator)
}

fn open_mode(mode: FileMode) i32 {
    return mode match {
        Read => FS_OPEN_READ
        Write => FS_OPEN_WRITE
        Append => FS_OPEN_APPEND
    }
}

// =============================================================================
// FileStream
// =============================================================================

// An open file. Owns its descriptor, which `close` releases. A `ReadStream` and a `WriteStream`:
// read and write it with the operations of `std.io.stream`.
pub type FileStream = struct {
    owned __fd: i32
}

pub fn try_read(self: &FileStream, buf: u8[]) Result(usize?, IoError) {
    return os_try_read(self.__fd, buf)
}

pub fn try_write(self: &FileStream, data: u8[]) Result(usize?, IoError) {
    return os_try_write(self.__fd, data)
}

pub fn fd(self: &FileStream) i32 {
    return self.__fd
}

// The stream as a `Reader`, the interface parsers and codecs read through. A failed read reads as
// the end.
pub fn reader(self: &FileStream) Reader {
    return .{ _ctx = self as &u8, _vtable = &FILE_READER }
}

// Closes the file. An error here can mean written data did not reach the disk.
pub fn close(self: move FileStream) Result((), IoError) {
    const fd = self.__fd
    leak(self)
    return raw_close(fd).map_err(io_error_from_fs)
}

// =============================================================================
// Standard streams
// =============================================================================

// One of the process's standard streams, by descriptor number. Copyable, and never closed from
// FLang: it is whatever the descriptor refers to at each call, including after a redirection swaps
// it. A `ReadStream` and a `WriteStream`, and also a `Reader` and a `Writer`, the interfaces
// formatting and codecs work over.
//
// The descriptors are inherited, usually in blocking mode, and making them non-blocking would
// change them for every process sharing them. So `try_read` and `try_write` ask the OS whether the
// descriptor is ready first, and report `Ok(null)` when it is not. A write larger than the room a
// pipe has may still block until the reader drains it.
pub type StdStream = struct {
    __fd: i32
}

pub const stdin = StdStream { __fd = 0 }
pub const stdout = StdStream { __fd = 1 }
pub const stderr = StdStream { __fd = 2 }

pub fn try_read(self: &StdStream, buf: u8[]) Result(usize?, IoError) {
    if !os_readable_now(self.__fd) {
        return Ok(null)
    }
    return os_try_read(self.__fd, buf)
}

pub fn try_write(self: &StdStream, data: u8[]) Result(usize?, IoError) {
    if !os_writable_now(self.__fd) {
        return Ok(null)
    }
    return os_try_write(self.__fd, data)
}

pub fn fd(self: &StdStream) i32 {
    return self.__fd
}

// The stream as a `Reader`. A failed read reads as the end.
pub fn reader(self: &StdStream) Reader {
    return .{ _ctx = self as &u8, _vtable = &STD_READER }
}

// The stream as a `Writer`. A failed write reports nothing written.
pub fn writer(self: &StdStream) Writer {
    return .{ _ctx = self as &u8, _vtable = &STD_WRITER }
}

// Puts the descriptor into binary mode. On Windows the standard streams start in text mode: reads
// collapse CRLF and stop at ^Z, and writes expand \n to \r\n. A byte-exact protocol over them must
// switch first. Does nothing on POSIX. Returns false when the OS refuses.
pub fn set_binary_mode(self: &StdStream) bool {
    return raw_set_binary(self.__fd)
}

const FILE_READER = ReaderVtable { read = file_read }
const STD_READER = ReaderVtable { read = std_read }
const STD_WRITER = WriterVtable { write = std_write }

fn file_read(ctx: &u8, buf: u8[]) usize {
    const s = ctx as &FileStream
    return s.read(buf).await().unwrap_or(0)
}

fn std_read(ctx: &u8, buf: u8[]) usize {
    const s = ctx as &StdStream
    return s.read(buf).await().unwrap_or(0)
}

// Blocks the thread until the OS takes some of `data`, whatever the task or its scope, so printing
// never parks and is never cancelled. A parent may hand over the descriptor non-blocking.
fn std_write(ctx: &u8, data: u8[]) usize {
    const fd = (ctx as &StdStream).__fd
    loop {
        os_try_write(fd, data) match {
            Ok(Some(n)) => return n
            Ok(None) => os_wait_writable(fd)
            Err(_) => return 0
        }
    }
}

// =============================================================================
// Tests
// =============================================================================

test "open on a missing path reports NotFound" {
    const r = open("definitely_not_here.txt", FileMode.Read)
    assert_true(r.unwrap_err() match { NotFound => true, _ => false }, "errno reaches the caller")
}

test "write, read back, query and remove a file" {
    const p = "build/file_test.tmp"
    let w = open(p, FileMode.Write).unwrap()
    w.write_all("hello flang".as_raw_bytes()).await().unwrap()
    w.close().unwrap()

    const f = file(p)
    assert_true(f.exists(), "it exists")
    assert_eq(f.size().unwrap(), 11u64, "eleven bytes")
    assert_true(f.kind().unwrap() match { File => true, _ => false }, "a regular file")

    let r = open(p, FileMode.Read, Encoding.Utf8).unwrap()
    const text = r.read_all(64, context.allocator).await().unwrap()
    assert_eq(text.view(), "hello flang", "round-trip")
    text.deinit()
    r.close()

    f.remove().unwrap()
    assert_true(!f.exists(), "gone")
    assert_true(f.remove().is_err(), "a second remove fails")
}

test "write truncates and append adds to the end" {
    const p = "build/file_test_modes.tmp"
    let a = open(p, FileMode.Write).unwrap()
    a.write_all("long original contents".as_raw_bytes()).await().unwrap()
    a.close().unwrap()

    let b = open(p, FileMode.Write).unwrap()
    b.write_all("one".as_raw_bytes()).await().unwrap()
    b.close().unwrap()

    let c = open(p, FileMode.Append).unwrap()
    c.write_all("-two".as_raw_bytes()).await().unwrap()
    c.close().unwrap()

    let r = open(p, FileMode.Read, Encoding.Utf8).unwrap()
    const text = r.read_all(64, context.allocator).await().unwrap()
    assert_eq(text.view(), "one-two", "the old tail is gone, the append is at the end")
    text.deinit()
    r.close()
    file(p).remove().unwrap()
}

test "rename moves a file and absolute_path resolves it" {
    const from = "build/file_test_from.tmp"
    const to = "build/file_test_to.tmp"
    let w = open(from, FileMode.Write).unwrap()
    w.close().unwrap()

    file(from).rename(to).unwrap()
    assert_true(!file(from).exists(), "the old name is gone")
    const abs = file(to).absolute_path(context.allocator).unwrap()
    assert_true(abs.view().ends_with("file_test_to.tmp"), "the full path ends with the name")
    abs.deinit()
    file(to).remove().unwrap()
}
