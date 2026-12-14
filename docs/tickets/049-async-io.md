---
type: stdlib
created: 2026-11-25
linear: P-SH-11
requires: [RFC-005]
relates: [RFC-045, RFC-048, RFC-050]
---

# RFC-049: Async IO on the coroutine runtime

## Summary

IO works the way channels do. A call that may wait returns an operation that has not run yet,
`.await()` performs it, and a `try_` form never waits. Inside a concurrent scope, `.await()` parks
the task until the OS reports progress. Outside every scope it blocks the thread, as IO does
today. Operations are `select` arms, so one `select` can wait on a socket, a channel and a timer.
Cancellation reaches a parked operation as an error value, and a timeout is a cancelled scope.

IO goes through byte streams: two contracts, `ReadStream` and `WriteStream`, that files, sockets
and pipes implement. Whether a stream carries bytes or text is in its type. A binary stream reads
into `Memory`, and a text stream (`Text(S)`, any stream plus an encoding) reads `OwnedString`, with
the same method names on both.

| Piece | What it is |
| --- | --- |
| Operations | Lazy values: `.await()` performs one, `select` races several, `try_` forms never wait. |
| Streams | `ReadStream` / `WriteStream` contracts, one `IoError`, `Memory` for bytes, `Text(S)` for text. |
| `File`, `FileStream` | `File` names a file and answers questions about it; `open` returns a `FileStream`. |
| Reactor | Parks a task until a file descriptor is ready, a deadline passes, a process exits or a signal arrives. kqueue on macOS, epoll on Linux. |
| `sleep`, `with_timeout` | `sleep(d)` is an operation on a reactor deadline; `with_timeout` is a scope whose job a sleeping task cancels. |
| Pipes and processes | `Child` pipes are streams, and `child.wait()` is an operation on the exit. |
| `std.net` | TCP listener and stream, socket addresses, no DNS. |
| Signals | `wait_signal(Signal.Interrupt)` is an operation that completes when the signal arrives. |
| `max_concurrency` | A scope option. Starting a task while the scope is full parks the starter. |
| `launch(value)` | Moves an owned value into a task, as its lambda's parameter. |
| `blocking { }` | Later phase: runs a closure on a pool thread while the task parks. |

Two example programs drive the phases and stand as their tests: `fan`, a parallel command runner,
and `echo`, a TCP echo server.

## Motivation

RFC-005 delivered scopes, tasks, channels and `select` on one worker, but nothing in the stdlib
suspends on the OS. A task that reads a pipe or a socket blocks the only worker, so every program
using `std.task` today is either pure computation or not concurrent. RFC-005 §5.2 deferred IO to
follow-up work. This is that work, scoped to what the two example programs need.

## 1. Operations

An IO call that may wait returns an operation: a value holding the call's parameters, not yet
performed. It is the shape `ch.recv()` and `ch.send(v)` already have.

```flang
const n = conn.read(buf).await()?             // ch.recv().await()
conn.write_all(reply).await()?                // ch.send(v).await()
const ready = conn.try_read(buf)?             // ch.try_recv(): never waits
```

`.await()` on an operation:

1. Inside a scope, returns `Err(Cancelled)` if the job is cancelled.
2. Tries the syscall on a non-blocking descriptor.
3. If it would block, waits for readiness, then retries.

Waiting is the only place where it matters whether the caller is in a scope:

- **Inside a concurrent scope**, the wait registers the task with the reactor and parks it. The
  worker runs other tasks meanwhile.
- **Outside every scope** (`main`, the compiler, a `test {}` block), the wait is a blocking
  `poll(2)` on that one descriptor.

Channels differ here: a channel `.await()` outside every scope panics, because no other task
exists to finish it. The kernel finishes IO, so blocking is correct.

No function type changes (RFC-005's no-colouring constraint): `.await()` is an ordinary call, and
a function that awaits needs no marker. The compiler spawning `clang` awaits its child outside
every scope and blocks, as it does now.

**Composites follow the primitives.** `read_all`, `read_exact`, `write_all`, `copy` and the text
reads return operations too. Each holds its parameters, and its `.await()` passes them down to the
primitive operations it performs.

**`try_` forms.** Every stream has `try_read` and `try_write`, which perform the syscall once and
return `Ok(null)` instead of waiting. They may be called anywhere.

**Select arms.** The primitive operations are `select` arms, as channel operations are:
`read`, `write`, `accept`, `connect_tcp`, `sleep`, `child.wait()`, `wait_signal`, and the
reactor's `readable` and `writable`. An IO arm wins when its descriptor is ready and its syscall
completes; a syscall that would still block registers again and the select keeps waiting. A
composite is not an arm: a `read_all` that lost would discard what it had read. A timeout on a
composite is `with_timeout`. A winning arm's result (the `TcpStream` an `accept` returns) goes into
the select's outcome slot, a `T?` it fills with `replace`, as channel arms do (RFC-050).

## 2. Reactor

`std.runtime.reactor`, beneath `std.task`, one per worker (one today).

```flang
pub fn readable(fd: i32) ReadyOp          // .await(): Result((), Cancelled)
pub fn writable(fd: i32) ReadyOp
```

These are what an adapter uses to make any OS-level non-blocking API a task: a C library that
exposes its descriptor (a database client, a TLS engine) awaits `readable(fd)`. The other
operations wait on the same reactor for a descriptor, a deadline, a process exit or a signal.

**Waiting.** Inside a scope, a wait follows the shape channel operations already use:

1. Return `Err(Cancelled)` if the job is cancelled.
2. Register a waiter (the coroutine and the interest), then `park()`.
3. On wake: if the event fired, return `Ok`. If the job is cancelled, deregister and return
   `Err(Cancelled)`. Otherwise park again.

`wake_cancelled` already wakes every task whose job is cancelled, so cancellation reaches a parked
operation with no new machinery.

**Scheduler hook.** Today `run_coroutines` returns when the run queue is empty. With the reactor,
an empty queue first asks the reactor:

- If anything is registered, block in `kevent` / `epoll_wait` until the next deadline, wake the
  ready waiters, and loop.
- If nothing is registered, return as now. `concurrent`'s "waits on something nothing will ever
  finish" panic keeps its meaning.

**Registrations are one-shot** (`EV_ONESHOT`, `EPOLLONESHOT`): one wait is one registration. That
costs a syscall per wait, but leaves no state to keep in sync with descriptors that close.
Persistent registrations are an optimisation for later.

**Timers** are a binary min-heap of deadlines in FLang, not RFC-005 §5.1's timing wheel. A heap is
simpler and enough for one worker. The earliest deadline is the timeout passed to `kevent` /
`epoll_wait`.

**Process exit:** `EVFILT_PROC` with `NOTE_EXIT` on macOS, `pidfd_open` (Linux 5.3) on Linux.
**Signals:** `EVFILT_SIGNAL` on macOS, `signalfd` on Linux. Either way the signal is blocked from
default delivery from the first wait on it, so one that arrives between two waits is kept for the
next.

**C surface.** The companion `reactor.c` wraps only the syscalls: create, arm one-shot interest,
and wait with a timeout into an event array. Nothing is deleted: a cancelled wait empties its slot
in the waiter table, and a report the OS still delivers for it finds the slot empty and is dropped.
The waiter table, the timer heap and the scheduler hook are FLang.

## 3. Time

```flang
pub fn sleep(d: Duration) SleepOp         // .await(): Result((), Cancelled)
pub fn with_timeout(d: Duration, body: move $F) T? where F: owned fn() T
```

- `sleep(d)` waits `d` on the monotonic clock, counted from when it is awaited or registered as a
  select arm. Outside every scope it is `nanosleep`.
- `with_timeout` is library code over existing primitives. It opens a scope and spawns a timer task
  that sleeps, then cancels the scope. It runs `body` in the scope, and cancels the timer when
  `body` returns. It returns `null` if the timer fired before `body` returned, and `Some` with
  `body`'s value otherwise. The body cooperates through its operations, which return `Cancelled`.

A deadline inside a `select` is the arm `on(sleep(d)) { ... }`.

## 4. Streams

### 4.1 Contracts

```flang
pub type ReadStream = contract {
    fn try_read(self: &Self, buf: u8[]) Result(usize?, IoError)
    fn fd(self: &Self) i32
}
pub type WriteStream = contract {
    fn try_write(self: &Self, data: u8[]) Result(usize?, IoError)
    fn fd(self: &Self) i32
}
```

A stream implements the step that never waits and names the descriptor to wait on. `try_read`
copies what has already arrived, up to `buf.len`, and returns how many bytes it copied: `Ok(0)` is
the end, and `Ok(null)` means nothing has arrived. The waiting, the cancellation and the select
arm are written once, over the contracts. A stream over something other than a descriptor, such as
one carried by a channel, needs a wider requirement than `fd` and is not part of this RFC.

Contracts dispatch statically: every function written over them is compiled for each stream type,
with no vtable on the read path.

Implementers: `FileStream`, `TcpStream` (both), `ChildStdout` and `ChildStderr` (read),
`ChildStdin` (write).

Written once over the contracts. Each returns an operation, and the comment gives what its
`.await()` returns:

```flang
pub fn read(self: &$S, buf: u8[]) ReadOp(S) where S: ReadStream
    // Result(usize, IoError): 0 at end of stream
pub fn write(self: &$S, data: u8[]) WriteOp(S) where S: WriteStream
    // Result(usize, IoError)
pub fn read_all(self: &$S, limit: usize, allocator: &Allocator) ReadAllOp(S) where S: ReadStream
    // Result(Memory, IoError)
pub fn read_exact(self: &$S, n: usize, allocator: &Allocator) ReadExactOp(S) where S: ReadStream
    // Result(Memory, IoError)
pub fn write_all(self: &$S, data: u8[]) WriteAllOp(S) where S: WriteStream
    // Result((), IoError)
pub fn copy(from: &$R, to: &$W, buf: u8[]) CopyOp(R, W) where R: ReadStream, W: WriteStream
    // Result(usize, IoError)
```

- `read` may return fewer bytes than asked for, and only `0` means the end.
- `limit` is required on `read_all`: a peer can send without end, so the caller caps it. Past it,
  `read_all` fails with `TooLarge`.
- `read_exact` fails with `UnexpectedEnd` when the stream ends first.

### 4.2 Bytes are `Memory`

A binary read that allocates returns `Memory`: `core`'s owned block, `Buffer(u8)`, the value
allocators hand out and take back (RFC-043, RFC-050). It is non-copyable and carries no allocator,
so the caller gives it back to the allocator it passed in. That follows the stdlib rule that unmanaged forms take their allocator
explicitly.

```flang
const body = conn.read_all(1 << 20, a).await()?
defer a.dealloc(body)
const bytes: u8[] = body.as_slice()

const req = conn.read_all(64 << 10, context.temp_allocator).await()?   // freed with the task
```

A returned `Memory` is exactly as long as the data: the read shrinks it to fit (`resize`) before
returning, as `OwnedString` already does. A chunk sent through a channel moves without a copy.

### 4.3 Text is `Text(S)`

```flang
pub type Encoding = enum { Utf8, Ascii }
pub fn text(s: move $S, encoding: Encoding, allocator: &Allocator = context.allocator) Text(S)
where S: ReadStream

// Operations; the comment gives what `.await()` returns.
pub fn read(self: &Text($S), buf: u8[]) TextReadOp(S)                   // Result(String, IoError)
pub fn read_all(self: &Text($S), limit: usize, allocator: &Allocator) TextReadAllOp(S)
    // Result(OwnedString, IoError)
pub fn read_line(self: &Text($S), limit: usize, allocator: &Allocator) ReadLineOp(S)
    // Result(OwnedString?, IoError): null at end of stream
pub fn write(self: &Text($S), s: String) TextWriteOp(S) where S: WriteStream
    // Result((), IoError)

pub fn into_inner(self: move Text($S)) S
pub fn close(self: move Text($S))
```

- `Text(S)` holds the stream, the encoding, a read buffer and the allocator the buffer came from.
  The buffer keeps what `read_line` read past the newline, and the start of a character a raw read
  split. A `Memory` has no `deinit`, so `close` and `into_inner` give the buffer back to that
  allocator.
- `read(buf)` returns a view into `buf` holding whole characters only.
- Every read checks the encoding. Invalid UTF-8, or a byte of 0x80 or above under `Ascii`, is
  `InvalidText`.
- `Text(S)` is not itself a `ReadStream`, so its `read` is the only one that applies to it.
  Byte-level work goes through the stream underneath.
- Streams without an open function (sockets from `accept`, child pipes) are wrapped:
  `text(conn, Encoding.Utf8)`.

A binary payload known to be text becomes a string through `std.string`'s
`from_memory(mem: move Memory, len: usize, allocator: &Allocator) Result(OwnedString, Utf8Error)`.
The text is the first `len` bytes of the block. It validates them, writes the terminator at `len`
(growing the block by one when it has no room, shrinking it when it has more) and adopts the block.
On failure the `Memory` comes back inside the error, so it can still be released.
`from_memory_unsafe` does the same without the check, for callers that already know the bytes are
valid: `StringBuilder.to_string`, and the text reads after checking the encoding.

### 4.4 `IoError`

One error type for every stream, which a contract needs anyway:

- `Cancelled`
- `NotFound`, `PermissionDenied`, `AlreadyExists`, `NameTooLong`
- `AddrInUse`, `AddrNotAvailable`, `InvalidAddress`
- `ConnectionRefused`, `ConnectionReset`, `BrokenPipe`
- `InvalidArgument`, `InvalidText`, `TooLarge`, `UnexpectedEnd`
- `Other(i32)` for every other OS error, carrying its errno

A known failure is a tag with no payload. Composing `IoError` with other error types is not
settled and is not part of this RFC.

It replaces `FileError` for files and the per-module error types this RFC would otherwise add for
sockets and pipes. `FsError` stays the internal error of `std.io.internal.fs`.

### 4.5 `File` and `FileStream`

`File` names a file on disk and holds no OS handle: it is copyable, borrows its path, and needs no
`deinit`. Each query is a fresh syscall, so nothing goes stale. Opening it gives a `FileStream`.
This is C#'s `FileInfo` and `FileStream`, or Python's `Path` and what `open` returns.

```flang
pub fn file(path: String) File

pub fn exists(self: File) bool
pub fn size(self: File) Result(u64, IoError)
pub fn kind(self: File) Result(FileKind, IoError)
pub fn absolute_path(self: File, allocator: &Allocator) Result(OwnedString, IoError)
pub fn rename(self: File, to: String) Result((), IoError)
pub fn remove(self: File) Result((), IoError)

pub fn stream(self: File, mode: FileMode) Result(FileStream, IoError)
pub fn stream(self: File, mode: FileMode, encoding: Encoding, allocator: &Allocator = context.allocator)
    Result(Text(FileStream), IoError)

pub fn open(path: String, mode: FileMode) Result(FileStream, IoError)
pub fn open(path: String, mode: FileMode, encoding: Encoding, allocator: &Allocator = context.allocator)
    Result(Text(FileStream), IoError)
```

- The number of arguments picks binary or text. `encoding` has no default value, or the
  two-argument call would match both overloads. `allocator` holds the text stream's read buffer.
- `open(path, ...)` is `file(path).stream(...)`.
- The queries wrap what `std.io.internal.fs` already has: `stat`, `realpath`, `rename` and `unlink`.

```flang
const png = open("logo.png", FileMode.Read)?
defer png.close()
const image = png.read_all(16 << 20, a).await()?                 // Memory

const src = open("main.f", FileMode.Read, Encoding.Utf8)?
defer src.close()
const code = src.read_all(1 << 20, a).await()?                   // OwnedString
```

Regular files are always "ready", so they never park: a file read blocks the worker. That holds
until the blocking pool (§8). Local disk reads are short, so `fan` and `echo` do not need it.

Today's `File` is the open handle, and its `read_all` returns `OwnedString` without checking UTF-8.
It becomes `FileStream`, `open_file` becomes `open`, and the name `File` takes the meaning above.
Reads become operations, so a caller writes `.await()`; outside every scope that blocks, as the
call does now. That touches the existing callers in the compiler, `lib/*` and the stdlib, so it
lands as its own change before the async phases (§10, phase 0).

## 5. Pipes and processes

`std.process` keeps its API. What changes underneath:

- Pipes are created `O_NONBLOCK | O_CLOEXEC` on the parent's side.
- `ChildStdout` and `ChildStderr` implement `ReadStream`, and `ChildStdin` implements `WriteStream`.
- `child.wait()` returns an operation. Its `.await()` waits for the exit on the reactor, then reaps
  it with `waitpid(WNOHANG)`; outside every scope it is a blocking `waitpid`. The existing callers
  in the compiler and `lib/flang_codegen` add `.await()`.
- `ProcessError` gains `Cancelled`, for `wait`. It is appended, so existing tags keep their values.

## 6. `std.net`

TCP over IPv4 and IPv6, and Unix domain sockets for connections within one machine. No DNS: `getaddrinfo` blocks and has no descriptor to wait on, so it waits
for the blocking pool.

```flang
pub type SocketAddr = enum { V4(Ipv4Addr, u16), V6(Ipv6Addr, u16) }
pub fn parse_socket_addr(s: String) Result(SocketAddr, IoError)     // "127.0.0.1:80", "[::1]:80"

pub fn listen_tcp(addr: SocketAddr, backlog: i32 = 128) Result(TcpListener, IoError)
pub fn accept(self: &TcpListener) AcceptOp        // .await(): Result(TcpStream, IoError)
pub fn local_addr(self: &TcpListener) SocketAddr
pub fn close(self: move TcpListener)

pub fn connect_tcp(addr: SocketAddr) ConnectOp    // .await(): Result(TcpStream, IoError)
pub fn shutdown_write(self: &TcpStream) Result((), IoError)
pub fn close(self: move TcpStream)

pub fn listen_unix(path: PathLike, backlog: i32 = 128) Result(UnixListener, IoError)
pub fn accept(self: &UnixListener) UnixAcceptOp   // .await(): Result(UnixStream, IoError)
pub fn close(self: move UnixListener)             // the socket file stays

pub fn connect_unix(path: PathLike) UnixConnectOp // .await(): Result(UnixStream, IoError)
pub fn shutdown_write(self: &UnixStream) Result((), IoError)
pub fn close(self: move UnixStream)
```

- `TcpStream` implements `ReadStream` and `WriteStream`.
- `listen_tcp` never waits, so it is a plain call.
- `connect_tcp` follows the standard non-blocking pattern: start the connect (`EINPROGRESS`), wait
  until writable, then read `SO_ERROR`.
- `SIGPIPE` is suppressed (`SO_NOSIGPIPE` on macOS, `MSG_NOSIGNAL` on Linux), so a closed peer is
  `BrokenPipe` rather than the end of the process.
- `TcpListener` and `TcpStream` hold their descriptor as an `owned __fd: i32` field, so they are
  non-copyable, as `ChildStdout` is. So do `UnixListener` and `UnixStream`.
- Unix domain sockets are AF_UNIX on every platform, Windows included: Windows 10 1803 and later
  has them natively, so there is no named-pipe variant (decided 2026-12-14). `UnixStream` is a
  stream exactly as `TcpStream` is, and both families share the accept and connect arms.
- `listen_unix` fails with `AddrInUse` while a file is at the path, even a socket whose listener
  has gone; `connect_unix` to such a socket fails with `ConnectionRefused`, and to a missing path
  with `NotFound`. A caller that owns the path decides when a leftover file may be removed.

## 7. Task additions

### 7.1 `max_concurrency`

```flang
concurrent(max_concurrency = 64) { ... }
```

Once the scope has `max_concurrency` running tasks, `spawn` and `launch` park the caller until one
finishes. A task started without parking, a lazy one or that of a caller cancelled while parked,
waits in line instead, so the limit always holds. That is the backpressure an accept loop needs: it
stops accepting while the scope is full, and the kernel's listen backlog absorbs the rest. `fan -j N` is the same option.
The default is unlimited, so current scopes are unchanged. Kotlin and Go use a semaphore for this.
A scope option is less surface, because the limit lives where the tasks do.

### 7.2 Moving an owned value into a task

RFC-048 copies the loop-local captures of a `#scoped` lambda and refuses non-copyable ones. An
accept loop's `TcpStream` is exactly that: it is born in the iteration and must outlive it in the
task. The fix is an overload that passes the value through the lambda's parameter:

```flang
pub fn launch(self: &Scope, value: move $A, body: move $F) where F: #scoped fn(move A)
pub fn spawn(self: &Scope, value: move $A, body: move $F) Task($T) where F: #scoped fn(move A) T
```

`scope.launch(conn) { c => serve(c) }` moves `conn` into the task slot, and the body receives it
by value. The slot is an `A?`, filled when the task starts and taken with `replace` when the body
runs, since a value never moves out through a reference (RFC-050). This is library-only: no capture
mode, no language change.

## 8. Blocking calls (later phase)

RFC-005 D8. `blocking { ... }` runs its closure on a pool thread and parks the task until it
returns. The pool posts completion to the reactor through a wake descriptor (`EVFILT_USER` on
macOS, `eventfd` on Linux). It needs a minimal `std.thread`.

Inside the closure the thread is outside every scope, so `.await()` blocks that pool thread, which
is correct.
Starting a scope there panics, because the scheduler is per worker and the pool thread is not a
worker. The closure may use the task's `temp_allocator`, since the task is parked and nothing else
touches its arena.

This covers file reads, DNS and blocking C libraries. It is designed here so that §2 leaves room
for the wake descriptor, and built after `echo`.

## 9. Examples

Illustrative: they call APIs this RFC proposes.

### 9.1 `fan`: run commands, at most J at a time

```flang
fn run_one(line: String, timeout: Duration) i32 {
    let cmd = command("/bin/sh")
    defer cmd.deinit()
    cmd.arg("-c").arg(line).inherit_env().stdout_mode(Stdio.Pipe)
    let child = cmd.spawn() match {
        Ok(c) => c
        Err(_) => return 127
    }
    defer child.deinit()
    const code = with_timeout(timeout) {
        const out = text(child.stdout().unwrap(), Encoding.Utf8)
        pump_lines(line, &out)                        // read_line(...).await() parks on the pipe
        child.wait().await()                          // parks on the exit
    }
    return code match {
        Some(Ok(c)) => c
        _ => {
            child.kill()
            124                                       // timed out or cancelled
        }
    }
}

pub fn main() i32 {
    const opts = parse_options()
    let failed = 0
    concurrent(max_concurrency = opts.jobs) {
        for &line in opts.commands {
            scope.launch {
                if run_one(line, opts.timeout) != 0 {
                    failed = failed + 1
                    if opts.fail_fast {
                        scope.cancel()                // siblings' reads return Cancelled
                    }
                }
            }
        }
    }
    return if failed == 0 { 0 } else { 1 }
}
```

It exercises the following:

- `launch` in a loop, freed as each task ends (SH-130).
- `#scoped` captures: `line` is copied per iteration, while `failed` and `opts` are borrowed.
- `max_concurrency` as the J limit.
- `with_timeout` cancelling IO.
- Process exit as a reactor event.
- Fail-fast through `scope.cancel()`.

### 9.2 `echo`: a TCP echo server with graceful shutdown

```flang
fn serve(conn: move TcpStream) {
    defer conn.close()
    let buf = [0u8; 4096]
    loop {
        const n = conn.read(buf).await() match {
            Ok(0) => break
            Ok(n) => n
            Err(_) => break                           // reset, or cancelled at shutdown
        }
        if conn.write_all(buf[0..n]).await().is_err() {
            break
        }
    }
}

pub fn main() i32 {
    let listener = listen_tcp(parse_socket_addr("127.0.0.1:3000").unwrap()).unwrap()
    defer listener.close()
    concurrent(max_concurrency = 1024) {
        loop {
            const accepted: Result(TcpStream, IoError)? = select {
                on(listener.accept()) { r => Some(move r) }
                on(wait_signal(Signal.Interrupt)) { _ => null }
            }
            const result = accepted ?? break          // Ctrl-C
            result match {
                Ok(c) => scope.launch(c) { c => serve(c) }
                Err(_) => {                           // out of descriptors: wait for a client to leave
                    let _slept = sleep(milliseconds(100)).await()
                }
            }
        }
        scope.cancel()                                // every connection's read returns Cancelled
    }
    return 0
}
```

It exercises the following:

- At most 1024 connections at once.
- Each connection's stream moved into its task.
- A `select` over an IO operation and a signal.
- A failed accept, such as one out of descriptors, waits briefly and accepts again; the listener
  stays ready meanwhile, so retrying at once would spin.
- Ctrl-C ends the accept loop, and cancelling the scope makes every connection's `read` return
  `Cancelled`, so their defers close the sockets.
- The scope joins every connection before `main` returns.

## 10. Phases

Each phase lands on macOS (kqueue) and Linux (epoll), with colocated tests and its example
program.

0. **Streams and operations, no reactor.** The contracts, the operations and their `.await()`,
   `IoError`, `Memory` reads, `Text(S)`, a validating `from_memory`, `File` and `FileStream`, and the
   migration of today's `File` callers. Every `.await()` blocks, inside a scope or not.
1. **Reactor and time.** The reactor, the scheduler hook, parking inside a scope, select arms,
   `sleep`, `with_timeout`. Tests: ordering of sleeps, cancellation of a sleep, a `sleep` arm, the
   "nothing will finish" panic still firing.
2. **Processes and `fan`.** Non-blocking pipes as streams, `child.wait()` as an operation, `max_concurrency`, `launch(value)` and
   `spawn(value)`. Ships `examples/fan`.
3. **`std.net`, signals and `echo`.** Supersedes SH-71. Ships `examples/echo`. Its test is a client
   task in the same scope.
4. **Blocking pool.** `std.thread`, `blocking { }`, DNS through it. An example to pick then
   (parallel grep).

HTTP (RFC-005 Phase 6) builds on 3. Multiple workers (SH-86) change the reactor from one instance
to one per worker and leave every API above unchanged.

## 11. Decisions

### Decided (2026-11-25 and 2026-11-26, by the owner)

| # | Decision |
| --- | --- |
| A | IO is byte streams: the `ReadStream` and `WriteStream` contracts. Streams of values (Kotlin's `Flow`) are not part of this; `Channel` covers values. |
| B | Binary or text is in the stream's type, and both use the same method names. Binary allocating reads return `Memory`; text reads return `OwnedString`. The encoding is a value of `Text(S)`, not a type. |
| C | `open(path, mode)` returns a binary `FileStream`; `open(path, mode, encoding)` returns `Text(FileStream)`. Streams with no open function are wrapped with `text(s, encoding)`. |
| D | `File` names a file and answers questions about it (size, kind, absolute path); `file.stream(...)` opens it. `open` stays as the shorthand. |
| E | `string_from_utf8` stays public, for binary payloads known to be text. |
| F | One `IoError` for every stream: a tag per known failure, `Other(errno)` for the rest. No error composition strategy in this RFC. |
| G | IO works like channels: a call that may wait returns an operation, `.await()` performs it, `try_` forms never wait. Composites return operations too and pass their parameters down. |
| H | `.await()` on an IO operation outside every concurrent scope blocks the thread. |

### Decided (2026-12-07, by the owner: each recommendation accepted)

| # | Decision |
| --- | --- |
| 1 | Only primitive operations are `select` arms (§1). |
| 2 | Backpressure is the `max_concurrency` scope option. |
| 3 | Owned values reach a task through the `launch(value)` / `spawn(value)` overloads. |
| 4 | kqueue and epoll from phase 1. On Windows every `.await()` blocks, as outside a scope. |
| 5 | Timers are a binary heap. |
| 6 | Examples live in `examples/`, each also driven by a test. |
| 7 | `File` becomes `FileStream` in phase 0, before the reactor. |
| 8 | Replaces E: `string_from_utf8` folds into `std.string`'s `from_memory`, which takes the text's length and validates it; `from_memory_unsafe` skips the check (§4.3). |

## 12. Out of scope

- DNS, TLS and UDP.
- Async regular-file IO (io_uring), beyond the blocking pool.
- Windows IOCP.
- Persistent registrations and other reactor optimisations.
