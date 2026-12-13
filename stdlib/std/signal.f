// std.signal waits for signals from the OS (RFC-052 §1).
//
// `wait_signal(s)` returns an operation: `.await()` performs it, and it is a `select` arm. Inside a
// scope the wait parks the task, and returns `Err(Cancelled)` once the scope is cancelled; outside
// every scope it blocks the thread.
//
// The first `wait_signal` for a signal takes it over for the rest of the process: its default
// action, usually ending the process, no longer happens. An arrival completes every wait parked on
// the signal. An arrival with no wait parked is kept and completes the next wait; arrivals between
// two waits count as one. A spawned child starts with every signal at its default action whatever
// this process took over.
//
// `Signal` holds the signals every platform has. `PosixSignal` exists only on POSIX, so naming it
// in a Windows build fails to compile.

import std.io.internal.stream
import std.option
import std.process
import std.result
import std.runtime.coro
import std.runtime.reactor
import std.task
import std.test
import std.time.duration

#foreign fn __flang_signal_wait(signo: i32) i32
#foreign fn __flang_signal_consume(fd: i32)

// A request to stop or a lost terminal, on every platform.
pub type Signal = enum {
    // The user asked to stop, from the keyboard: SIGINT, or CTRL_C_EVENT on Windows.
    Interrupt
    // Another process asked this one to stop: SIGTERM, or CTRL_BREAK_EVENT and CTRL_SHUTDOWN_EVENT
    // on Windows.
    Terminate
    // The terminal or session went away: SIGHUP, or CTRL_CLOSE_EVENT and CTRL_LOGOFF_EVENT on
    // Windows.
    Hangup
}

#if platform.os != "windows" {
    // Signals only POSIX has.
    pub type PosixSignal = enum {
        // SIGQUIT.
        Quit
        // SIGUSR1.
        User1
        // SIGUSR2.
        User2
        // SIGWINCH: the terminal changed size.
        WindowChange
    }

    // Returns an operation that waits for `s`, and takes `s` over for the rest of the process.
    pub fn wait_signal(s: PosixSignal) SignalOp {
        return wait_signal_impl(number(s))
    }

    // Linux and macOS agree on SIGQUIT and SIGWINCH, and number SIGUSR1 and SIGUSR2 differently.
    fn number(s: PosixSignal) i32 {
        #if platform.os == "linux" {
            return s match {
                Quit => 3
                User1 => 10
                User2 => 12
                WindowChange => 28
            }
        }
        return s match {
            Quit => 3
            User1 => 30
            User2 => 31
            WindowChange => 28
        }
    }
}

// A `wait_signal` not yet performed; `.await()` performs it.
pub type SignalOp = struct {
    __fd: i32
}

// Returns an operation that waits for `s`, and takes `s` over for the rest of the process.
pub fn wait_signal(s: Signal) SignalOp {
    return wait_signal_impl(number(s))
}

// POSIX fixes these three numbers on every system.
fn number(s: Signal) i32 {
    return s match {
        Interrupt => 2
        Terminate => 15
        Hangup => 1
    }
}

// Performs the wait. See `wait_signal`.
pub fn await(self: move SignalOp) Result((), Cancelled) {
    context.job.check_cancelled()?
    if current_coroutine().is_none() {
        os_wait_readable(self.__fd)
        __flang_signal_consume(self.__fd)
        return Ok(())
    }
    let w = fd_wait(self.__fd, Interest.Read)
    w.__arm_shared()
    loop {
        if w.__fired() {
            __flang_signal_consume(self.__fd)
            return Ok(())
        }
        park()
        if !w.__fired() and context.job.is_cancelled() {
            w.__disarm()
            return Err(Cancelled {})
        }
    }
}

// Registers a select arm that wins once the signal arrives. Its handler takes what `.await()` on
// the operation would return.
pub fn op_call(self: &Selector($R), op: move SignalOp, handler: move $F)
where F: #scoped fn(move Result((), Cancelled)) R {
    if self.__won() {
        release(handler)
        return
    }
    if context.job.is_cancelled() {
        self.__decide(handler(Err(Cancelled {})))
        return
    }
    const ops = ArmOps {
        done = { p: &u8 => (p as &SignalArm(R, F)).wait.__fired() },
        cancels = true,
        withdraw = { p: &u8 => (p as &SignalArm(R, F)).wait.__disarm() },
        finish = { p: &u8, cancelled: bool => (p as &SignalArm(R, F)).finish(cancelled) },
    }
    const arm = self.__wait(size_of(SignalArm(R, F)), align_of(SignalArm(R, F)), ops)
    const a = arm.__record as &SignalArm(R, F)
    arm.__fill(SignalArm(R, F) {
        wait = fd_wait(op.__fd, Interest.Read),
        handler = move handler,
        out = self.__result,
    })
    a.wait.__arm_shared()
}

// SignalArm is a select's arm waiting for a signal.
type SignalArm(R, F: fn(move Result((), Cancelled)) R) = struct {
    wait: FdWait
    handler: F
    out: &Option(R)
}

fn finish(self: &SignalArm($R, $F), cancelled: bool) {
    self.wait.__disarm()
    if !cancelled {
        __flang_signal_consume(self.wait.__fd)
    }
    const outcome: Result((), Cancelled) = if cancelled { Err(Cancelled {}) } else { Ok(()) }
    leak(replace(self.out, Some(self.handler(outcome))))
}

// The descriptor of each signal by signal number, or -1 before its first wait.
const signal_fds = [-1i32; 32]

// `wait_signal` for signal number `signo`: opens the signal's descriptor first if no wait has.
fn wait_signal_impl(signo: i32) SignalOp {
    const known = signal_fds[signo as usize]
    if known >= 0 {
        return .{ __fd = known }
    }
    const fd = __flang_signal_wait(signo)
    if fd < 0 {
        panic("wait_signal: the OS refused a descriptor for the signal")
    }
    signal_fds[signo as usize] = fd
    return .{ __fd = fd }
}

fn __signal_test_run(script: String) i32 {
    let cmd = command("/bin/sh")
    defer cmd.deinit()
    cmd.arg("-c").arg(script)
    let child = cmd.spawn().unwrap()
    defer child.deinit()
    return child.await().unwrap()
}

fn __signal_test_send_after(ms: i64, script: String) {
    sleep(milliseconds(ms)).await().unwrap()
    const _code = __signal_test_run(script)
}

test "a signal from a child wakes the parked wait" {
    #if platform.os != "windows" {
        const op = wait_signal(Signal.Hangup)
        concurrent {
            scope.launch { __signal_test_send_after(50, "kill -HUP $PPID") }
            op.await().unwrap()
        }
    }
}

test "a select over a signal and a timer takes the signal" {
    #if platform.os != "windows" {
        const got: i32 = concurrent {
            scope.launch { __signal_test_send_after(50, "kill -WINCH $PPID") }
            select {
                on(wait_signal(PosixSignal.WindowChange)) { 1 }
                on(sleep(seconds(5))) { 2 }
            }
        }
        assert_eq(got, 1, "the signal arm won")
    }
}

test "one arrival completes every parked wait" {
    #if platform.os != "windows" {
        let woken: i32 = 0
        concurrent {
            scope.launch {
                wait_signal(PosixSignal.User1).await().unwrap()
                woken = woken + 1
            }
            scope.launch {
                wait_signal(PosixSignal.User1).await().unwrap()
                woken = woken + 1
            }
            scope.launch { __signal_test_send_after(50, "kill -USR1 $PPID") }
        }
        assert_eq(woken, 2, "both waits completed")
    }
}

test "arrivals with no wait parked are kept for the next wait, as one" {
    #if platform.os != "windows" {
        const op = wait_signal(PosixSignal.User2)
        const _sent = __signal_test_run("kill -USR2 $PPID; kill -USR2 $PPID")
        op.await().unwrap()
        const again: i32 = concurrent {
            select {
                on(wait_signal(PosixSignal.User2)) { 1 }
                on(sleep(milliseconds(50))) { 2 }
            }
        }
        assert_eq(again, 2, "the two arrivals counted as one")
    }
}

test "a child starts with the default action for a signal its parent took over" {
    #if platform.os != "windows" {
        const _taken = wait_signal(PosixSignal.User2)
        const code = __signal_test_run("kill -USR2 $$; exit 0")
        assert_true(code > 128, "the signal ended the child")
    }
}
