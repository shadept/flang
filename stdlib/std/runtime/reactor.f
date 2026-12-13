// std.runtime.reactor parks tasks until the OS reports progress (RFC-049).
//
// A task waiting inside a concurrent scope for a descriptor or a deadline registers with the
// reactor and parks, and the worker runs other tasks meanwhile. Once no task is runnable, the
// worker blocks in the OS (kqueue on macOS, epoll on Linux) until a registration fires or the
// earliest deadline passes, wakes the tasks waiting on them, and runs again. Outside every scope
// the same waits block the calling thread. On Windows every wait blocks.
//
// `readable(fd)` and `writable(fd)` wait for a descriptor, and `sleep(d)` for a deadline. Each is
// an operation: `.await()` performs it, and it is a `select` arm. Inside a scope, `.await()`
// returns `Err(Cancelled)` once the scope is cancelled; a cancelled wait leaves nothing registered.
//
// Registrations are one-shot: each wait registers once, and a descriptor reports at most once per
// registration. A registration the OS refuses counts as ready, so the operation's own syscall
// reports why. A descriptor has at most one task waiting to read it and one waiting to write it,
// unless the waits are shared: any number of shared waits in one direction, which one report wakes
// together.
//
// There is one reactor per process, created at the first wait that needs it and never freed. Its
// memory comes from the heap, not `context.allocator`: no caller's allocator is known to live as
// long as the process, and its tables grow during waits made under different allocators.

import std.allocator
import std.collections.list
import std.io.internal.stream
import std.option
import std.result
import std.runtime.coro
import std.task
import std.test
import std.time.clock
import std.time.duration

#foreign fn __flang_reactor_create() i32
#foreign fn __flang_reactor_arm(rfd: i32, fd: i32, mask: i32) i32
#foreign fn __flang_reactor_wait(rfd: i32, timeout_ns: i64, fds: &i32, masks: &i32, cap: i32) i32
#foreign fn __flang_reactor_sleep(ns: i64)

// The direction a wait on a descriptor waits for.
pub type Interest = enum {
    Read
    Write
}

// A `readable` or `writable` not yet performed; `.await()` performs it.
pub type ReadyOp = struct {
    __fd: i32
    __interest: Interest
}

// A `sleep` not yet performed; `.await()` performs it.
pub type SleepOp = struct {
    __duration: Duration
}

// Where a wait is in its life.
type WaitState = enum {
    Idle
    Armed
    Fired
}

// One task's wait for one descriptor. It lives in the waiting operation's frame or select arm,
// which stays put while it is armed.
pub type FdWait = struct {
    __fd: i32
    __interest: Interest
    __coroutine: &Coroutine
    __state: WaitState
}

// One task's wait for a deadline, in the same places an `FdWait` lives.
type Timer = struct {
    // On the monotonic clock, in nanoseconds.
    deadline: u64
    // Orders timers with one deadline by when they were armed.
    seq: u64
    coroutine: &Coroutine
    state: WaitState
    // The timer's position in the heap while it is armed.
    index: usize
}

// The waits armed on one descriptor, by direction.
type FdSlot = struct {
    readers: List(&FdWait)
    writers: List(&FdWait)
}

// Whether other waits may share a descriptor's direction with a wait.
type Sharing = enum {
    Exclusive
    Shared
}

type Reactor = struct {
    // The kqueue or epoll descriptor.
    fd: i32
    // Indexed by descriptor number.
    slots: List(FdSlot)
    // How many descriptor waits are armed.
    armed: usize
    // A binary min-heap by deadline, then by arming order.
    timers: List(&Timer)
    next_seq: u64
}

type ReactorCell = struct {
    // Created at the first wait that needs it, and kept for the life of the process.
    reactor: &Reactor?
}

const cell = ReactorCell { reactor = null }

// Returns an operation that waits until a read of `fd` would not wait: data has arrived, the stream
// ended, or it failed.
pub fn readable(fd: i32) ReadyOp {
    return .{ __fd = fd, __interest = Interest.Read }
}

// Returns an operation that waits until a write to `fd` would not wait: there is room, or it
// failed.
pub fn writable(fd: i32) ReadyOp {
    return .{ __fd = fd, __interest = Interest.Write }
}

// Performs the wait. See `readable` and `writable`.
pub fn await(self: move ReadyOp) Result((), Cancelled) {
    context.job.check_cancelled()?
    #if platform.os == "windows" {
        return Ok(())
    }
    if current_coroutine().is_none() {
        block_on(self.__fd, self.__interest)
        return Ok(())
    }
    let w = fd_wait(self.__fd, self.__interest)
    w.__arm()
    loop {
        if w.__fired() {
            return Ok(())
        }
        park()
        if !w.__fired() and context.job.is_cancelled() {
            w.__disarm()
            return Err(Cancelled {})
        }
    }
}

// Returns an operation that waits `d` on the monotonic clock, counted from when it is awaited or
// registered as a select arm. A duration of zero or less completes at once.
pub fn sleep(d: Duration) SleepOp {
    return .{ __duration = d }
}

// Performs the sleep. See `sleep`.
pub fn await(self: move SleepOp) Result((), Cancelled) {
    context.job.check_cancelled()?
    const ns = nanos(self.__duration)
    if ns == 0 {
        return Ok(())
    }
    #if platform.os == "windows" {
        __flang_reactor_sleep(ns as i64)
        return Ok(())
    }
    if current_coroutine().is_none() {
        __flang_reactor_sleep(ns as i64)
        return Ok(())
    }
    let t = timer(ns)
    reactor().add_timer(&t)
    loop {
        park()
        if t.state == WaitState.Fired {
            return Ok(())
        }
        if context.job.is_cancelled() {
            reactor().remove_timer(&t)
            return Err(Cancelled {})
        }
    }
}

// Registers a select arm that wins once the descriptor is ready. Its handler takes what `.await()`
// on the operation would return.
pub fn op_call(self: &Selector($R), op: move ReadyOp, handler: move $F)
where F: #scoped fn(move Result((), Cancelled)) R {
    if self.__won() {
        release(handler)
        return
    }
    if context.job.is_cancelled() {
        self.__decide(handler(Err(Cancelled {})))
        return
    }
    #if platform.os == "windows" {
        self.__decide(handler(Ok(())))
        return
    }
    const ops = ArmOps {
        done = { p: &u8 => (p as &ReadyArm(R, F)).wait.__fired() },
        cancels = true,
        withdraw = { p: &u8 => (p as &ReadyArm(R, F)).wait.__disarm() },
        finish = { p: &u8, cancelled: bool => (p as &ReadyArm(R, F)).finish(cancelled) },
    }
    const arm = self.__wait(size_of(ReadyArm(R, F)), align_of(ReadyArm(R, F)), ops)
    const a = arm.__record as &ReadyArm(R, F)
    arm.__fill(ReadyArm(R, F) {
        wait = fd_wait(op.__fd, op.__interest),
        handler = move handler,
        out = self.__result,
    })
    a.wait.__arm()
}

// Registers a select arm that wins once the sleep has elapsed. Its handler takes what `.await()` on
// the operation would return.
pub fn op_call(self: &Selector($R), op: move SleepOp, handler: move $F)
where F: #scoped fn(move Result((), Cancelled)) R {
    if self.__won() {
        release(handler)
        return
    }
    if context.job.is_cancelled() {
        self.__decide(handler(Err(Cancelled {})))
        return
    }
    const ns = nanos(op.__duration)
    if ns == 0 {
        self.__decide(handler(Ok(())))
        return
    }
    #if platform.os == "windows" {
        __flang_reactor_sleep(ns as i64)
        self.__decide(handler(Ok(())))
        return
    }
    const ops = ArmOps {
        done = { p: &u8 => (p as &SleepArm(R, F)).timer.state == WaitState.Fired },
        cancels = true,
        withdraw = { p: &u8 => reactor().remove_timer(&(p as &SleepArm(R, F)).timer) },
        finish = { p: &u8, cancelled: bool => (p as &SleepArm(R, F)).finish(cancelled) },
    }
    const arm = self.__wait(size_of(SleepArm(R, F)), align_of(SleepArm(R, F)), ops)
    const a = arm.__record as &SleepArm(R, F)
    arm.__fill(SleepArm(R, F) { timer = timer(ns), handler = move handler, out = self.__result })
    reactor().add_timer(&a.timer)
}

// A wait for `fd` by the running coroutine, not yet armed.
//
// Panics outside a coroutine.
pub fn fd_wait(fd: i32, interest: Interest) FdWait {
    return .{
        __fd = fd,
        __interest = interest,
        __coroutine = current_coroutine() ?? panic("fd_wait: outside a coroutine"),
        __state = WaitState.Idle,
    }
}

// Registers the wait. If the OS refuses the registration, the wait counts as fired at once.
//
// Panics if another task already waits on the descriptor in the same direction.
pub fn __arm(self: &FdWait) {
    reactor().arm(self, Sharing.Exclusive)
}

// Registers a wait that any number of tasks may hold on the descriptor in the same direction at
// once: one report wakes them all. If the OS refuses the registration, the wait counts as fired at
// once.
pub fn __arm_shared(self: &FdWait) {
    reactor().arm(self, Sharing.Shared)
}

// Takes back a wait that has not fired. Does nothing to one that has fired or was never armed.
pub fn __disarm(self: &FdWait) {
    if self.__state == WaitState.Armed {
        reactor().disarm(self)
    }
}

// Whether the descriptor has reported ready since the wait was last armed.
pub fn __fired(self: &FdWait) bool {
    return self.__state == WaitState.Fired
}

// Runs coroutines until none is runnable and nothing waits on the reactor, blocking in the OS
// whenever every task waits. For std.task only.
pub fn __run_until_idle() {
    loop {
        run_coroutines()
        const r = cell.reactor ?? return
        if r.armed == 0 and r.timers.len == 0 {
            return
        }
        r.wait_once()
    }
}

// ReadyArm is a select's arm waiting for a descriptor.
type ReadyArm(R, F: fn(move Result((), Cancelled)) R) = struct {
    wait: FdWait
    handler: F
    out: &Option(R)
}

fn finish(self: &ReadyArm($R, $F), cancelled: bool) {
    self.wait.__disarm()
    const outcome: Result((), Cancelled) = if cancelled { Err(Cancelled {}) } else { Ok(()) }
    leak(replace(self.out, Some(self.handler(outcome))))
}

// SleepArm is a select's arm waiting for a deadline.
type SleepArm(R, F: fn(move Result((), Cancelled)) R) = struct {
    timer: Timer
    handler: F
    out: &Option(R)
}

fn finish(self: &SleepArm($R, $F), cancelled: bool) {
    reactor().remove_timer(&self.timer)
    const outcome: Result((), Cancelled) = if cancelled { Err(Cancelled {}) } else { Ok(()) }
    leak(replace(self.out, Some(self.handler(outcome))))
}

fn block_on(fd: i32, interest: Interest) {
    interest match {
        Read => os_wait_readable(fd)
        Write => os_wait_writable(fd)
    }
}

fn nanos(d: Duration) u64 {
    if d.ticks <= 0 {
        return 0
    }
    return (d.ticks as u64) * 100
}

// A timer for the running coroutine, `ns` from now, not yet armed.
fn timer(ns: u64) Timer {
    return .{
        deadline = monotonic_ns() + ns,
        seq = 0,
        coroutine = current_coroutine().unwrap(),
        state = WaitState.Idle,
        index = 0,
    }
}

fn reactor() &Reactor {
    return cell.reactor ?? {
        const fd = __flang_reactor_create()
        if fd < 0 {
            panic("reactor: the OS refused to create an event queue")
        }
        const r = box(
            heap_allocator(),
            Reactor {
                fd = fd,
                slots = list(0, heap_allocator()),
                armed = 0,
                timers = list(0, heap_allocator()),
                next_seq = 0,
            },
        )
        cell.reactor = Some(r)
        r
    }
}

fn arm(self: &Reactor, w: &FdWait, sharing: Sharing) {
    const fd = w.__fd
    if fd < 0 {
        w.__state = WaitState.Fired
        return
    }
    while self.slots.len <= fd as usize {
        self.slots.push(FdSlot {
            readers = list(0, heap_allocator()),
            writers = list(0, heap_allocator()),
        })
    }
    const slot = &self.slots[fd as usize]
    const waits = slot.waits(w.__interest)
    if sharing == Sharing.Exclusive and waits.len > 0 {
        panic("reactor: two tasks wait on one descriptor in the same direction")
    }
    waits.push(w)
    if __flang_reactor_arm(self.fd, fd, slot.mask()) != 0 {
        let _w = waits.pop()
        w.__state = WaitState.Fired
        return
    }
    w.__state = WaitState.Armed
    self.armed = self.armed + 1
}

// The OS may still report the descriptor once; with no wait in the slot, the report is dropped.
fn disarm(self: &Reactor, w: &FdWait) {
    const waits = self.slots[w.__fd as usize].waits(w.__interest)
    for i in 0..waits.len {
        if waits[i] == w {
            let _w = waits.remove_at(i)
            break
        }
    }
    w.__state = WaitState.Idle
    self.armed = self.armed - 1
}

fn waits(self: &FdSlot, interest: Interest) &List(&FdWait) {
    return interest match {
        Read => &self.readers
        Write => &self.writers
    }
}

fn mask(self: &FdSlot) i32 {
    const r = if self.readers.len > 0 { 1 } else { 0 }
    const w = if self.writers.len > 0 { 2 } else { 0 }
    return r | w
}

// Blocks until a registration fires or the earliest deadline passes, and wakes what is due.
fn wait_once(self: &Reactor) {
    let fds = [0i32; 64]
    let masks = [0i32; 64]
    const n = __flang_reactor_wait(self.fd, self.timeout(monotonic_ns()), fds.ptr, masks.ptr, 64)
    if n < 0 {
        panic("reactor: waiting on the event queue failed")
    }
    for i in 0..(n as usize) {
        self.dispatch(fds[i], masks[i])
    }
    self.expire(monotonic_ns())
}

// Nanoseconds until the earliest deadline, or -1 when no timer is armed.
fn timeout(self: &Reactor, now: u64) i64 {
    if self.timers.len == 0 {
        return -1
    }
    const deadline = self.timers[0].deadline
    if deadline <= now {
        return 0
    }
    return (deadline - now) as i64
}

// Wakes the waits a report covers. On epoll a report silences the whole descriptor, so the waits it
// did not cover are armed again; one the OS then refuses counts as fired.
fn dispatch(self: &Reactor, fd: i32, mask: i32) {
    if fd < 0 or fd as usize >= self.slots.len {
        return
    }
    const slot = &self.slots[fd as usize]
    if (mask & 1) != 0 {
        self.fire(&slot.readers)
    }
    if (mask & 2) != 0 {
        self.fire(&slot.writers)
    }
    const rest = slot.mask()
    if rest != 0 and __flang_reactor_arm(self.fd, fd, rest) != 0 {
        self.fire(&slot.readers)
        self.fire(&slot.writers)
    }
}

fn fire(self: &Reactor, waits: &List(&FdWait)) {
    for w in waits.iter() {
        w.__state = WaitState.Fired
        self.armed = self.armed - 1
        w.__coroutine.wake()
    }
    waits.clear()
}

// Wakes every timer whose deadline has passed, earliest first.
fn expire(self: &Reactor, now: u64) {
    while self.timers.len > 0 and self.timers[0].deadline <= now {
        const t = self.timers[0]
        self.remove_at(0)
        t.state = WaitState.Fired
        t.coroutine.wake()
    }
}

fn add_timer(self: &Reactor, t: &Timer) {
    t.seq = self.next_seq
    self.next_seq = self.next_seq + 1
    t.state = WaitState.Armed
    t.index = self.timers.len
    self.timers.push(t)
    self.sift_up(t.index)
}

// Takes back a timer that has not fired. Does nothing to one that has.
fn remove_timer(self: &Reactor, t: &Timer) {
    if t.state != WaitState.Armed {
        return
    }
    self.remove_at(t.index)
    t.state = WaitState.Idle
}

fn remove_at(self: &Reactor, i: usize) {
    const last = self.timers.pop().unwrap()
    if i == self.timers.len {
        return
    }
    self.timers[i] = last
    last.index = i
    self.sift_down(i)
    self.sift_up(last.index)
}

fn sift_up(self: &Reactor, start: usize) {
    let i = start
    while i > 0 {
        const parent = (i - 1) / 2
        if !before(self.timers[i], self.timers[parent]) {
            return
        }
        self.swap_timers(i, parent)
        i = parent
    }
}

fn sift_down(self: &Reactor, start: usize) {
    let i = start
    loop {
        const l = 2 * i + 1
        if l >= self.timers.len {
            return
        }
        const r = l + 1
        const child = if r < self.timers.len
            and before(self.timers[r], self.timers[l]) { r } else { l }
        if !before(self.timers[child], self.timers[i]) {
            return
        }
        self.swap_timers(i, child)
        i = child
    }
}

fn swap_timers(self: &Reactor, i: usize, j: usize) {
    const a = self.timers[i]
    const b = self.timers[j]
    self.timers[i] = b
    self.timers[j] = a
    b.index = i
    a.index = j
}

fn before(a: &Timer, b: &Timer) bool {
    return a.deadline < b.deadline or (a.deadline == b.deadline and a.seq < b.seq)
}

fn __reactor_test_record_after(ms: i64, order: &List(i64)) {
    sleep(milliseconds(ms)).await().unwrap()
    order.push(ms)
}

test "sleeps wake in deadline order, and run side by side" {
    let order: List(i64) = list(3)
    defer order.deinit()
    const start = monotonic_ns()
    concurrent {
        scope.launch { __reactor_test_record_after(150, &order) }
        scope.launch { __reactor_test_record_after(50, &order) }
        scope.launch { __reactor_test_record_after(100, &order) }
    }
    const elapsed = monotonic_ns() - start
    assert_eq(order.len, 3usize, "every sleeper woke")
    assert_eq(order[0], 50i64, "the earliest deadline first")
    assert_eq(order[1], 100i64, "then the next")
    assert_eq(order[2], 150i64, "the latest last")
    assert_true(elapsed >= 150_000_000u64, "the longest sleep elapsed")
    assert_true(
        elapsed < 290_000_000u64,
        "the sleeps overlapped instead of running one after another",
    )
}

test "a cancelled sleep returns Cancelled without waiting it out" {
    const start = monotonic_ns()
    let cancelled = false
    concurrent {
        scope.launch { cancelled = sleep(seconds(10)).await().is_err() }
        let _y = yield_now()
        scope.cancel()
    }
    assert_true(cancelled, "the sleep reports the cancellation")
    assert_true(monotonic_ns() - start < 5_000_000_000u64, "it stopped at the cancel")
}

test "of two sleep arms the shorter wins, and the loser is withdrawn" {
    const got: i32 = concurrent {
        const first: i32 = select {
            on(sleep(seconds(10))) { 1 }
            on(sleep(milliseconds(5))) { 2 }
        }
        let _again = sleep(milliseconds(1)).await()
        first
    }
    assert_eq(got, 2, "the shorter sleep")
}

test "sleep outside every scope blocks the thread" {
    const start = monotonic_ns()
    sleep(milliseconds(10)).await().unwrap()
    assert_true(monotonic_ns() - start >= 10_000_000u64, "it waited")
}
