// std.process - spawn and manage child processes.
//
// Usage:
//   let cmd = command("clang")
//   defer cmd.deinit()
//   cmd.arg("-O2").arg("-c").arg("foo.c")
//   cmd.inherit_env()                // toolchain needs PATH etc.
//   let child = cmd.spawn().unwrap()
//   defer child.deinit()
//   const exit = child.await().unwrap()
//
// `child.await()` waits for the child to exit: inside a concurrent scope it parks the task, and
// once the scope is cancelled it kills the child's unit and returns `Err(ProcessError.Cancelled)`;
// outside every scope it blocks the thread. `on(&child)` waits for the exit as a `select` arm.
//
// A child is a unit: the child and every process it starts, transitively. `terminate` asks the unit
// to stop, and `kill` ends it; releasing a child that still runs kills the unit. A graceful stop is
// `terminate`, then `with_timeout(grace) { child.await() }`, then `kill`. On POSIX, a process that
// daemonizes leaves the unit, and so does one that outlives the child.
//
// Stdio:
//   By default stdin/stdout/stderr are Inherited from the parent. Switch
//   to Pipe to capture or feed bytes. Captured streams come from
//   child.stdout() / child.stderr() / child.stdin(): the first two are
//   `ReadStream`s and the last a `WriteStream` (std.io.stream), each also
//   offered as a Reader / Writer.
//
// Environment:
//   Default env is empty. `env(k, v)` adds one pair. `envs(pairs)` adds many.
//   `inherit_env()` snapshots the parent process environment - call this
//   before any explicit `env()` overrides if you want both.

import core.foreign

import std.allocator
import std.collections.list
import std.io.internal.stream
import std.io.reader
import std.io.stream
import std.io.types
import std.io.writer
import std.mem
import std.option
import std.path
import std.result
import std.runtime.coro
import std.runtime.reactor
import std.string
import std.string_builder
import std.task
import std.test
import std.time.clock
import std.time.duration

// =============================================================================
// Public types
// =============================================================================

pub type ProcessError = enum {
    NotFound
    PermissionDenied
    IOError
    InvalidArgument
    // The waiting task's scope was cancelled.
    Cancelled
}

pub type Stdio = enum {
    Inherit = 0
    Null = 1
    Pipe = 2
}

pub type Command = struct {
    // argv[0] is the program path/name. The C side passes it as both `prog` and `argv[0]` so
    // PATH-based lookup works without losing argv[0].
    __args: List(OwnedString)
    __env_pairs: List(OwnedString) // each entry pre-joined "KEY=VALUE"
    __cwd: OwnedString?
    __has_cwd: bool
    __stdin: i32
    __stdout: i32
    __stderr: i32
    __allocator: &Allocator
}

pub type Child = struct {
    owned __handle: usize // OS-specific (PID on POSIX, HANDLE bits on Windows)
    __stdin_fd: i32 // -1 when not piped or already taken
    __stdout_fd: i32
    __stderr_fd: i32
    __finished: bool
    __exit_code: i32
}

pub type ChildStdout = struct { owned __fd: i32 }
pub type ChildStderr = struct { owned __fd: i32 }
pub type ChildStdin = struct { owned __fd: i32 }

// =============================================================================
// Foreign ABI
// =============================================================================

#foreign fn __flang_proc_spawn(
    argv: &FString,
    argc: usize,
    envp: &FString,
    envc: usize,
    cwd: FString,
    has_cwd: i32,
    stdin_mode: i32,
    stdout_mode: i32,
    stderr_mode: i32,
    out_handle: &usize,
    out_stdin_fd: &i32,
    out_stdout_fd: &i32,
    out_stderr_fd: &i32,
    out_err: &i32,
) i32

#foreign fn __flang_proc_wait(handle: usize, out_exit: &i32, out_err: &i32) i32
#foreign fn __flang_proc_try_wait(handle: usize, out_exit: &i32, out_err: &i32) i32
#foreign fn __flang_proc_exit_fd(handle: usize) i32
#if platform.os == "windows" {
    #foreign fn __flang_proc_kill(handle: usize, out_err: &i32) i32
}
#if platform.os != "windows" {
    #foreign fn __flang_proc_signal(pid: i32, signo: i32) i32
    #foreign fn __flang_proc_table(out: &ProcessEntry, cap: i32) i32
}
#foreign fn __flang_proc_release(handle: usize)

#foreign fn __flang_proc_close_fd(fd: i32)

#foreign fn __flang_proc_env_count() usize
#foreign fn __flang_proc_env_at(index: usize) &u8?

// =============================================================================
// Command builder
// =============================================================================

// Create a new Command for `prog`. By default no env vars are passed to the child - call
// `inherit_env()` if your child needs PATH and friends.
pub fn command(prog: String, allocator: &Allocator = context.allocator) Command {
    let argv: List(OwnedString) = list(4, allocator)
    argv.push(from_view(prog, allocator))
    let envs: List(OwnedString) = list(0, allocator)
    return .{
        __args = move argv,
        __env_pairs = move envs,
        __cwd = null,
        __has_cwd = false,
        __stdin = Stdio.Inherit as i32,
        __stdout = Stdio.Inherit as i32,
        __stderr = Stdio.Inherit as i32,
        __allocator = allocator,
    }
}

pub fn deinit(self: move Command) {
    self.__args.deinit()
    self.__env_pairs.deinit()
    self.__cwd.deinit()
}

pub fn arg(self: &Command, a: String) &Command {
    self.__args.push(from_view(a, self.__allocator))
    return self
}

pub fn args(self: &Command, items: String[]) &Command {
    for i in 0..items.len {
        self.__args.push(from_view(items[i], self.__allocator))
    }
    return self
}

pub fn cwd(self: &Command, dir: PathLike) &Command {
    // Frees a previously-set cwd, so a second call doesn't leak.
    install(&self.__cwd, Some(from_view(dir.path_str(), self.__allocator)))
    self.__has_cwd = true
    return self
}

// Add a single KEY=VALUE pair to the child environment.
pub fn env(self: &Command, key: String, val: String) &Command {
    let sb = string_builder(key.len + val.len + 2, self.__allocator)
    defer sb.deinit()
    sb.append(key)
    sb.append_byte('=')
    sb.append(val)
    self.__env_pairs.push(sb.to_string())
    return self
}

// Snapshot the current process environment into the command. Call this before adding explicit env()
// overrides to start from the parent env rather than the empty default.
pub fn inherit_env(self: &Command) &Command {
    const n = __flang_proc_env_count()
    for i in 0..n {
        const p_opt = __flang_proc_env_at(i)
        p_opt match {
            Some(p) => {
                self.__env_pairs.push(from_view(from_c_string(p), self.__allocator))
            }
            None => {}
        }
    }
    return self
}

pub fn stdin_mode(self: &Command, m: Stdio) &Command {
    self.__stdin = m as i32
    return self
}

pub fn stdout_mode(self: &Command, m: Stdio) &Command {
    self.__stdout = m as i32
    return self
}

pub fn stderr_mode(self: &Command, m: Stdio) &Command {
    self.__stderr = m as i32
    return self
}

// =============================================================================
// Spawning
// =============================================================================

pub fn spawn(self: &Command) Result(Child, ProcessError) {
    if self.__args.len == 0 {
        return Err(ProcessError.InvalidArgument)
    }

    let argv = list(self.__args.len, self.__allocator)
    defer argv.deinit()
    for &a in self.__args {
        argv.push(a.view().to_fstr())
    }

    let envp = list(self.__env_pairs.len, self.__allocator)
    defer envp.deinit()
    for &e in self.__env_pairs {
        envp.push(e.view().to_fstr())
    }

    let cwd = "".to_fstr()
    let has_cwd: i32 = 0
    if self.__has_cwd {
        self.__cwd match {
            Some(c) => {
                cwd = c.view().to_fstr()
                has_cwd = 1
            }
            None => {}
        }
    }

    let handle: usize = 0
    let in_fd: i32 = -1
    let out_fd: i32 = -1
    let err_fd: i32 = -1
    let err_code: i32 = 0

    const status = __flang_proc_spawn(
        argv.as_slice().ptr,
        argv.len,
        envp.as_slice().ptr,
        envp.len,
        cwd,
        has_cwd,
        self.__stdin,
        self.__stdout,
        self.__stderr,
        &handle,
        &in_fd,
        &out_fd,
        &err_fd,
        &err_code,
    )
    if status != 0 {
        return Err(err_code as ProcessError)
    }

    return Ok(.{
        __handle = handle,
        __stdin_fd = in_fd,
        __stdout_fd = out_fd,
        __stderr_fd = err_fd,
        __finished = false,
        __exit_code = 0,
    })
}

// =============================================================================
// Child handle
// =============================================================================

// Waits for the child to exit, and returns its exit code, or 128 plus the signal number for a child
// a signal ended. Once it has exited, returns the same code again. It first closes the child's
// stdin pipe, if still held, so a child reading it sees the end. When the scope is cancelled, kills
// the child's unit, reaps the child and fails with `Cancelled`.
pub fn await(self: &Child) Result(i32, ProcessError) {
    if self.__finished {
        return Ok(self.__exit_code)
    }
    if self.__stdin_fd >= 0 {
        __flang_proc_close_fd(self.__stdin_fd)
        self.__stdin_fd = -1
    }
    const r = self.wait_for_exit()
    r match {
        Err(ProcessError.Cancelled) => self.stop()
        _ => {}
    }
    return r
}

fn wait_for_exit(self: &Child) Result(i32, ProcessError) {
    if context.job.is_cancelled() {
        return Err(ProcessError.Cancelled)
    }
    #if platform.os == "windows" {
        return self.reap()
    }
    if current_coroutine().is_none() {
        return self.reap()
    }
    self.try_reap()? match {
        Some(code) => return Ok(code)
        None => {}
    }
    const exit_fd = __flang_proc_exit_fd(self.__handle)
    if exit_fd < 0 {
        return self.poll_until_exit()
    }
    const r = self.park_until_exit(exit_fd)
    os_close(exit_fd)
    return r
}

// Registers a select arm that wins once the child exits. Its handler takes what `child.await()`
// would return; unlike `await`, the arm leaves the stdin pipe open.
pub fn op_call(self: &Selector($R), child: &Child, handler: move $F)
where F: #scoped fn(move Result(i32, ProcessError)) R {
    if self.__won() {
        release(handler)
        return
    }
    if context.job.is_cancelled() {
        child.stop()
        self.__decide(handler(Err(ProcessError.Cancelled)))
        return
    }
    #if platform.os == "windows" {
        self.__decide(handler(child.await()))
        return
    }
    child.exited_now() match {
        Some(r) => {
            self.__decide(handler(r))
            return
        }
        None => {}
    }
    const fd = __flang_proc_exit_fd(child.__handle)
    if fd < 0 {
        const r = child.exited_now() ?? panic("select: no descriptor to wait for a child's exit")
        self.__decide(handler(r))
        return
    }
    const ops = ArmOps {
        done = { p: &u8 => (p as &ChildArm(R, F)).wait.__fired() },
        cancels = true,
        withdraw = { p: &u8 => (p as &ChildArm(R, F)).withdraw() },
        finish = { p: &u8, cancelled: bool => (p as &ChildArm(R, F)).finish(cancelled) },
    }
    const arm = self.__wait(size_of(ChildArm(R, F)), align_of(ChildArm(R, F)), ops)
    const a = arm.__record as &ChildArm(R, F)
    arm.__fill(ChildArm(R, F) {
        child = child,
        wait = fd_wait(fd, Interest.Read),
        handler = move handler,
        out = self.__result,
    })
    a.wait.__arm()
}

// ChildArm is a select's arm waiting for a child to exit. It owns the exit descriptor of its wait.
type ChildArm(R, F: fn(move Result(i32, ProcessError)) R) = struct {
    child: &Child
    wait: FdWait
    handler: F
    out: &Option(R)
}

fn withdraw(self: &ChildArm($R, $F)) {
    self.wait.__disarm()
    os_close(self.wait.__fd)
}

fn finish(self: &ChildArm($R, $F), cancelled: bool) {
    self.withdraw()
    if cancelled {
        self.child.stop()
    }
    const outcome = if cancelled { Err(ProcessError.Cancelled) } else { self.child.reap() }
    leak(replace(self.out, Some(self.handler(outcome))))
}

// The child's exit, if it is known without waiting.
fn exited_now(self: &Child) Result(i32, ProcessError)? {
    if self.__finished {
        return Some(Ok(self.__exit_code))
    }
    return self.try_reap() match {
        Ok(Some(code)) => Some(Ok(code))
        Ok(None) => null
        Err(e) => Some(Err(e))
    }
}

// Asks every process of the child's unit to stop, and returns without waiting. A FLang child sees
// the request as `Signal.Terminate`. Does nothing once the child has exited.
pub fn terminate(self: &Child) Result((), ProcessError) {
    if self.__finished {
        return Ok(())
    }
    #if platform.os == "windows" {
        panic("terminate: not yet supported on Windows")
    }
    #if platform.os != "windows" {
        const unit = unit_of(self.__handle as i32)
        defer unit.deinit()
        return signal_all(&unit, SIGTERM)
    }
}

// Ends every process of the child's unit. Does not wait: `await` or `deinit` reaps the child. Does
// nothing once the child has exited.
pub fn kill(self: &Child) Result((), ProcessError) {
    if self.__finished {
        return Ok(())
    }
    #if platform.os == "windows" {
        let err: i32 = 0
        if __flang_proc_kill(self.__handle, &err) != 0 {
            return Err(err as ProcessError)
        }
        return Ok(())
    }
    #if platform.os != "windows" {
        const unit = stopped_unit(self.__handle as i32)
        defer unit.deinit()
        return signal_all(&unit, SIGKILL)
    }
}

#if platform.os != "windows" {
    const SIGTERM: i32 = 15
    const SIGKILL: i32 = 9

    #if platform.os == "linux" {
        const SIGSTOP: i32 = 19
    }
    #if platform.os != "linux" {
        const SIGSTOP: i32 = 17
    }

    // A process and its parent.
    type ProcessEntry = struct {
        pid: i32
        parent: i32
    }

    // Stops every process of the unit rooted at `root` and returns them. A stopped process cannot
    // fork, so once a fresh look finds no member it has not stopped, none can appear.
    fn stopped_unit(root: i32) List(i32) {
        let stopped = list(4)
        loop {
            const unit = unit_of(root)
            defer unit.deinit()
            let grew = false
            for pid in unit {
                if !stopped.contains(pid) {
                    let _sent = __flang_proc_signal(pid, SIGSTOP)
                    stopped.push(pid)
                    grew = true
                }
            }
            if !grew {
                return stopped
            }
        }
    }

    // Sends `signo` to every process in `unit`, the root first, and fails only when the root cannot
    // be signalled: the others may have exited meanwhile.
    fn signal_all(unit: &List(i32), signo: i32) Result((), ProcessError) {
        const err = __flang_proc_signal(unit[0], signo)
        for pid in unit[1..unit.len] {
            let _sent = __flang_proc_signal(pid, signo)
        }
        if err != 0 {
            return Err(err as ProcessError)
        }
        return Ok(())
    }

    // The unit rooted at `root`: `root`, then every process it started, transitively.
    fn unit_of(root: i32) List(i32) {
        const table = process_table()
        defer table.deinit()
        let unit = list(4)
        unit.push(root)
        let i = 0usize
        while i < unit.len {
            const parent = unit[i]
            for &e in table {
                if e.parent == parent {
                    unit.push(e.pid)
                }
            }
            i = i + 1
        }
        return unit
    }

    fn process_table() List(ProcessEntry) {
        let cap = 512usize
        loop {
            let table = filled_list(cap, ProcessEntry { pid = 0, parent = 0 })
            const n = __flang_proc_table(table.as_slice().ptr, cap as i32) as usize
            if n <= cap {
                table.truncate(n)
                return table
            }
            table.deinit()
            cap = n + 64
        }
    }
}

// Kills the child and reaps it.
fn stop(self: &Child) {
    let _killed = self.kill()
    let _reaped = self.reap()
}

// Parks on the reactor until `exit_fd` reports the exit, then reaps the child.
fn park_until_exit(self: &Child, exit_fd: i32) Result(i32, ProcessError) {
    loop {
        if readable(exit_fd).await().is_err() {
            return Err(ProcessError.Cancelled)
        }
        self.try_reap()? match {
            Some(code) => return Ok(code)
            None => {}
        }
    }
}

// Checks for the exit between short sleeps, for a system that offers no descriptor to wait on.
fn poll_until_exit(self: &Child) Result(i32, ProcessError) {
    loop {
        if sleep(milliseconds(EXIT_POLL_MS)).await().is_err() {
            return Err(ProcessError.Cancelled)
        }
        self.try_reap()? match {
            Some(code) => return Ok(code)
            None => {}
        }
    }
}

const EXIT_POLL_MS: i64 = 5

// Reaps the child if it has exited, without waiting.
fn try_reap(self: &Child) Result(i32?, ProcessError) {
    let exit: i32 = 0
    let err: i32 = 0
    const status = __flang_proc_try_wait(self.__handle, &exit, &err)
    if status < 0 {
        return Ok(null)
    }
    if status != 0 {
        return Err(err as ProcessError)
    }
    self.__finished = true
    self.__exit_code = exit
    return Ok(Some(exit))
}

// Blocks the thread until the child exits, and reaps it.
fn reap(self: &Child) Result(i32, ProcessError) {
    let exit: i32 = 0
    let err: i32 = 0
    const status = __flang_proc_wait(self.__handle, &exit, &err)
    if status != 0 {
        return Err(err as ProcessError)
    }
    self.__finished = true
    self.__exit_code = exit
    return Ok(exit)
}

// Closes the pipes still held, kills the process if it still runs, reaps it, and releases the
// handle. Releasing a child ends its work: wait for it first to let it finish.
pub fn deinit(self: move Child) {
    if self.__stdin_fd >= 0 {
        __flang_proc_close_fd(self.__stdin_fd)
    }
    if self.__stdout_fd >= 0 {
        __flang_proc_close_fd(self.__stdout_fd)
    }
    if self.__stderr_fd >= 0 {
        __flang_proc_close_fd(self.__stderr_fd)
    }
    if !self.__finished {
        self.stop()
    }
    __flang_proc_release(self.__handle)
    // The pipes and the handle left through the calls above.
    leak(self)
}

// Returns the child's stdout stream if it was configured with Stdio.Pipe, otherwise null. Reading
// transfers ownership of the fd to the returned handle; subsequent calls return null.
pub fn stdout(self: &Child) ChildStdout? {
    if self.__stdout_fd < 0 {
        return null
    }
    const s = ChildStdout { __fd = self.__stdout_fd }
    self.__stdout_fd = -1
    return Some(move s)
}

pub fn stderr(self: &Child) ChildStderr? {
    if self.__stderr_fd < 0 {
        return null
    }
    const s = ChildStderr { __fd = self.__stderr_fd }
    self.__stderr_fd = -1
    return Some(move s)
}

pub fn stdin(self: &Child) ChildStdin? {
    if self.__stdin_fd < 0 {
        return null
    }
    const s = ChildStdin { __fd = self.__stdin_fd }
    self.__stdin_fd = -1
    return Some(move s)
}

// =============================================================================
// The captured streams
// =============================================================================

pub fn try_read(self: &ChildStdout, buf: u8[]) Result(usize?, IoError) {
    return os_try_read(self.__fd, buf)
}

pub fn fd(self: &ChildStdout) i32 {
    return self.__fd
}

pub fn try_read(self: &ChildStderr, buf: u8[]) Result(usize?, IoError) {
    return os_try_read(self.__fd, buf)
}

pub fn fd(self: &ChildStderr) i32 {
    return self.__fd
}

pub fn try_write(self: &ChildStdin, data: u8[]) Result(usize?, IoError) {
    return os_try_write(self.__fd, data)
}

pub fn fd(self: &ChildStdin) i32 {
    return self.__fd
}

// The stream as a `Reader`. A failed read reads as the end.
pub fn reader(self: &ChildStdout) Reader {
    return .{ _ctx = self as &u8, _vtable = &STDOUT_READER }
}

// The stream as a `Reader`. A failed read reads as the end.
pub fn reader(self: &ChildStderr) Reader {
    return .{ _ctx = self as &u8, _vtable = &STDERR_READER }
}

// The stream as a `Writer`. A failed write reports nothing written.
pub fn writer(self: &ChildStdin) Writer {
    return .{ _ctx = self as &u8, _vtable = &STDIN_WRITER }
}

const STDOUT_READER = ReaderVtable { read = stdout_read }
const STDERR_READER = ReaderVtable { read = stderr_read }
const STDIN_WRITER = WriterVtable { write = stdin_write }

fn stdout_read(ctx: &u8, buf: u8[]) usize {
    const s = ctx as &ChildStdout
    return s.read(buf).await().unwrap_or(0)
}

fn stderr_read(ctx: &u8, buf: u8[]) usize {
    const s = ctx as &ChildStderr
    return s.read(buf).await().unwrap_or(0)
}

fn stdin_write(ctx: &u8, data: u8[]) usize {
    const s = ctx as &ChildStdin
    return s.write(data).await().unwrap_or(0)
}

pub fn close(self: move ChildStdout) {
    if self.__fd >= 0 {
        __flang_proc_close_fd(self.__fd)
    }
    leak(self)
}

pub fn close(self: move ChildStderr) {
    if self.__fd >= 0 {
        __flang_proc_close_fd(self.__fd)
    }
    leak(self)
}

pub fn close(self: move ChildStdin) {
    if self.__fd >= 0 {
        __flang_proc_close_fd(self.__fd)
    }
    leak(self)
}

// =============================================================================
// Tests
// =============================================================================

fn __process_test_sh(script: String) Command {
    let cmd = command("/bin/sh")
    cmd.arg("-c").arg(script)
    return cmd
}

fn __process_test_run(script: String) i32 {
    let cmd = __process_test_sh(script)
    defer cmd.deinit()
    let child = cmd.spawn().unwrap()
    defer child.deinit()
    return child.await().unwrap()
}

fn __process_test_echo(input: String) OwnedString {
    let cmd = command("/bin/cat")
    defer cmd.deinit()
    cmd.stdin_mode(Stdio.Pipe).stdout_mode(Stdio.Pipe)
    let child = cmd.spawn().unwrap()
    defer child.deinit()
    let to = child.stdin().unwrap()
    to.write_all(input.as_raw_bytes()).await().unwrap()
    to.close()
    let from = text(child.stdout().unwrap(), Encoding.Utf8)
    const out = from.read_all(1024, context.allocator).await().unwrap()
    from.close()
    assert_eq(child.await().unwrap(), 0, "cat exits cleanly")
    return out
}

fn __process_test_wait_cancelled(child: &Child) bool {
    return child.await() match {
        Err(ProcessError.Cancelled) => true
        _ => false
    }
}

test "spawning a program that does not exist fails instead of starting a child" {
    let missing = command("flang-no-such-program")
    defer missing.deinit()
    const refused = missing.spawn() match {
        Ok(c) => {
            c.deinit()
            false
        }
        Err(ProcessError.NotFound) => true
        Err(_) => false
    }
    assert_true(refused, "the spawn failed with NotFound")
}

test "wait outside every scope blocks and returns the exit code" {
    #if platform.os != "windows" {
        assert_eq(__process_test_run("exit 3"), 3, "the exit code")
        assert_eq(__process_test_run("kill -9 $$"), 137, "128 plus the signal")
    }
}

test "waits inside a scope park, so two children run side by side" {
    #if platform.os != "windows" {
        const start = monotonic_ns()
        let a = 0
        let b = 0
        concurrent {
            scope.launch { a = __process_test_run("sleep 0.3; exit 1") }
            scope.launch { b = __process_test_run("sleep 0.3; exit 2") }
        }
        assert_eq(a, 1, "the first child's exit code")
        assert_eq(b, 2, "the second child's exit code")
        assert_true(
            monotonic_ns() - start < 550_000_000u64,
            "the children ran side by side instead of one after another",
        )
    }
}

test "a child's pipes are streams: write its stdin, read its stdout" {
    #if platform.os != "windows" {
        const inside: OwnedString = concurrent { __process_test_echo("inside a scope\n") }
        defer inside.deinit()
        assert_eq(inside.view(), "inside a scope\n", "read back through a parked read")
        const outside = __process_test_echo("outside every scope\n")
        defer outside.deinit()
        assert_eq(outside.view(), "outside every scope\n", "read back through a blocking read")
    }
}

test "releasing a running child kills it instead of waiting" {
    #if platform.os != "windows" {
        let cmd = __process_test_sh("exec sleep 10")
        defer cmd.deinit()
        const start = monotonic_ns()
        let child = cmd.spawn().unwrap()
        child.deinit()
        assert_true(monotonic_ns() - start < 5_000_000_000u64, "it returned without waiting")
    }
}

test "a child's exit is a select arm, and losing leaves the child running" {
    #if platform.os != "windows" {
        let quick = __process_test_sh("exit 4")
        defer quick.deinit()
        let done = quick.spawn().unwrap()
        defer done.deinit()
        const code = concurrent {
            select {
                on(&done) { r => r.unwrap() }
                on(sleep(seconds(5))) { _ => -1 }
            }
        }
        assert_eq(code, 4, "the exit won with its code")
        let slow = __process_test_sh("exec sleep 10")
        defer slow.deinit()
        let running = slow.spawn().unwrap()
        defer running.deinit()
        const winner: i32 = concurrent {
            select {
                on(&running) { _ => 1 }
                on(sleep(milliseconds(20))) { _ => 2 }
            }
        }
        assert_eq(winner, 2, "the sleep won")
        running.terminate().unwrap()
        assert_eq(running.await().unwrap(), 143, "the child was still there to terminate")
    }
}

test "cancelling the scope kills the child it waits on" {
    #if platform.os != "windows" {
        let cmd = __process_test_sh("exec sleep 10")
        defer cmd.deinit()
        let child = cmd.spawn().unwrap()
        defer child.deinit()
        const start = monotonic_ns()
        let cancelled = false
        concurrent {
            scope.launch { cancelled = __process_test_wait_cancelled(&child) }
            let _y = yield_now()
            scope.cancel()
        }
        assert_true(cancelled, "the wait reports the cancellation")
        assert_eq(child.await().unwrap(), 137, "the cancelled wait killed and reaped the child")
        assert_true(monotonic_ns() - start < 5_000_000_000u64, "it stopped at the cancel")
    }
}

// Runs `script`, whose first output line says everything it starts is running, then calls `end` on
// it. Asserts that its stdout ends within 5 seconds, which takes every process holding the pipe to
// have ended, and returns the child's exit code.
fn __process_test_stop_unit(script: String, end: fn(&Child)) i32 {
    let cmd = __process_test_sh(script)
    defer cmd.deinit()
    cmd.stdout_mode(Stdio.Pipe)
    let child = cmd.spawn().unwrap()
    defer child.deinit()
    let out = text(child.stdout().unwrap(), Encoding.Utf8)
    defer out.close()
    out.read_line(64, context.allocator).await().unwrap().unwrap().deinit()
    end(&child)
    const ended = with_timeout(seconds(5)) {
        out.read_all(1024, context.allocator).await() match {
            Ok(rest) => {
                rest.deinit()
                true
            }
            Err(_) => false
        }
    }
    assert_true(ended ?? false, "every process holding the child's stdout has ended")
    return child.await().unwrap()
}

test "terminate reaches every process the child started" {
    #if platform.os != "windows" {
        const code = __process_test_stop_unit("sleep 30 & echo started; wait") {
            it.terminate().unwrap()
        }
        assert_eq(code, 143, "the child ended on the request")
    }
}

test "kill ends every process of a unit that ignores the request to stop" {
    #if platform.os != "windows" {
        const script = "trap '' TERM; sleep 30 & echo started; wait"
        const code = __process_test_stop_unit(script) {
            it.terminate().unwrap()
            it.kill().unwrap()
        }
        assert_eq(code, 137, "the child was killed")
    }
}
