// std.task runs concurrent work as tasks inside scopes (RFC-005).
//
// `concurrent` opens a scope: it runs a body with the scope and returns the body's value once every
// task the scope started has finished. Inside the body, `spawn` starts a task and returns a `Task`,
// whose `await` yields the task's result, or `Cancelled` if its job was cancelled by the time it
// finished; `launch` starts a task that has no result, and `join` waits for every task the scope
// started. A task whose job is cancelled before it starts never runs. Called outside any scope,
// `concurrent` starts the runtime and blocks the calling thread; called inside a task, it opens a
// nested scope and blocks only that task.
//
// `select` waits for the first of several operations: tasks finishing, channel operations, and the
// reactor's operations (std.runtime.reactor), which this module exports: `sleep`, `readable` and
// `writable`. `with_timeout` runs a body in a scope that a timer cancels. `race` returns the result
// of the first of several tasks to finish, and `any` the first success; both cancel the rest.
//
// Cancellation is cooperative. `cancel` cancels a scope's tasks and every scope nested in them,
// never the scope's parent; on a task, it cancels that task alone. A task observes cancellation
// only by asking its job, through `context.job.is_cancelled()` or `context.job.check_cancelled()`,
// or by suspending, as `yield_now`, channel operations and IO operations do. Nothing interrupts a
// task, so it returns normally and its deferred calls run.
//
// Each task runs with `context.temp_allocator` bound to an arena of its own, emptied when the task
// is freed: a launched task when it finishes, a spawned one when it is awaited, or when its scope
// ends if it never is. Nothing allocated there may outlive the task. In builds other than release
// the arena is overwritten when emptied, so a value that escaped reads garbage rather than stale
// data.
//
// A task's function may refer to locals of the body that started it. Therefore:
//
//   - A scope's body must not return while a task it started is still running. Await or join
//     first; a body that returns early panics.
//   - A `Task` must not be used after its scope has ended. Awaiting or starting it then panics.
//
// A panic inside a task ends the process. Under the test runner it fails the test that opened the
// outermost scope instead.

import std.allocator
import std.collections.list
import std.option
import std.result
import std.runtime.coro
pub import std.runtime.reactor
import std.test
import std.time.duration

// A Job is a scope's cancellation state. A job counts as cancelled when it, or any job above it, is
// cancelled.
pub type Job = struct {
    // The job of the enclosing scope, or null for the background job.
    parent: &Job?
    cancelled: bool
}

// background is the job outside every scope. It is never cancelled.
const background = Job { parent = null, cancelled = false }

// job is the job of the innermost scope the current code runs in, or the background job outside
// every scope.
pub context job: &Job = &background

// Start says when a spawned task begins running.
pub type Start = enum {
    // Runnable as soon as it is spawned.
    Eager
    // Runnable once first awaited or started.
    Lazy
}

// Cancelled is the error a job's `check_cancelled`, `yield_now` and channel operations return once
// the current scope has been cancelled.
pub type Cancelled = struct {}

// A Scope is the handle a body of `concurrent` starts its tasks through. It is valid only while
// that body runs.
pub type Scope = struct {
    __record: &ScopeRecord
    // The context link every task of the scope runs under.
    __ctx: &u8
    // The start mode `spawn` uses when none is given.
    __start: Start
}

// A Task is a handle to the result of a spawned task. `await` consumes it. A Task that is never
// awaited is reported by W2006, and its result is released when the scope ends. A Task must not be
// used after its scope has ended.
pub type Task(T) = struct {
    // Where the task stores its result, in the slot the task's arena holds.
    __result: &Option(T)
    // The task record holding the task, and that record's generation; the pair stops matching once
    // the record is reused.
    __index: u32
    __gen: u64
    __unique: NoCopy
}

// The runtime keeps a record for every task and every scope, apart from the handles programs hold.
// Records are reused, never freed. Task records live in one table that moves when it grows, so they
// are named by index and generation, never by address.

// TaskStatus is where a task record is in its life.
type TaskStatus = enum {
    Free
    Lazy
    // Started while its scope ran as many tasks as it allows: it starts when one finishes.
    Queued
    Started
    Done
}

// TaskRecord is the runtime's record of one task.
type TaskRecord = struct {
    // Incremented each time the record is freed.
    gen: u64
    status: TaskStatus
    // Whether the task's function ended in a panic.
    panicked: bool
    // Whether the task's job was cancelled when it finished, or it never ran because it was: its
    // result is then released, not returned.
    cancelled: bool
    scope: &ScopeRecord?
    // The coroutine running the task, or null before it starts and after it finishes.
    coroutine: &Coroutine?
    // The coroutine blocked in `await` on this task, if any.
    awaiter: &Coroutine?
    // The job the task runs under: its own for a spawned task, its scope's for a launched one.
    job: &Job
    // Calls the task's function and stores its result in the slot.
    entry: fn(&u8)
    // Releases what the slot still holds, before the arena holding it is reused.
    drop: fn(&u8)
    slot: &u8
    // Holds the slot and serves as the task's `temp_allocator`; released with the record.
    arena: &PooledArena
    // Whether a `Task` handle names the record: it is then freed when awaited, not when it
    // finishes.
    handle: bool
    // The context link the task runs under.
    ctx: &u8
    // The neighbours in the scope's task list while in use; `next` links the free list.
    prev: u32
    next: u32
    // The next task in its scope's queue while queued.
    next_queued: u32
}

// ScopeRecord is the runtime's record of one open scope.
type ScopeRecord = struct {
    job: Job
    // The number of started tasks that have not finished.
    live: usize
    // The coroutine blocked in `join` on this scope, if any.
    joiner: &Coroutine?
    // Whether any task of the scope ended in a panic.
    panicked: bool
    // The first record of the scope's task list.
    tasks: u32
    // The most started tasks that may run at once, or null for no limit.
    max_concurrency: usize?
    // The coroutines parked in `spawn` or `launch` until a task finishes.
    starters: &Starter?
    // The queued tasks, first to start first. Non-empty only while the scope is full.
    queue_head: u32
    queue_tail: u32
    // The coroutine running the scope's body.
    opener: &Coroutine?
    // The next scope in the list of open scopes.
    next_open: &ScopeRecord?
    next_free: &ScopeRecord?
}

// Starter is a coroutine parked until its scope runs fewer tasks than it allows. It lives in the
// parked frame.
type Starter = struct {
    coroutine: &Coroutine
    next: &Starter?
    // Whether it is in its scope's list; a finishing task takes every starter out as it wakes them.
    queued: bool
}

// TaskSlot holds a spawned task's job and function and, once it has run, its result. `temp` is the
// allocator over the task's own arena, which holds the slot.
type TaskSlot(T, F) = struct {
    job: Job
    temp: Allocator
    body: F
    result: T?
}

// LaunchSlot holds a launched task's function and the allocator over its arena.
type LaunchSlot(F) = struct {
    temp: Allocator
    body: F
}

// ValueTaskSlot is a TaskSlot whose function takes `value`, moved in when the task is spawned and
// out when it runs.
type ValueTaskSlot(T, A, F) = struct {
    job: Job
    temp: Allocator
    value: A?
    body: F
    result: T?
}

// ValueLaunchSlot is a LaunchSlot whose function takes `value`, moved in when the task is launched
// and out when it runs.
type ValueLaunchSlot(A, F) = struct {
    temp: Allocator
    value: A?
    body: F
}

// RootSlot holds the body of an outermost scope until the coroutine running it takes it, and then
// its value.
type RootSlot(F, R) = struct {
    start: Start
    max_concurrency: usize?
    body: Option(F)
    result: R?
}

// TaskPools holds the task-record table and the free lists of task and scope records. Its memory,
// and that of the scopes' arenas, comes from its own allocator, never from the context's.
type TaskPools = struct {
    tasks: &u8?
    len: u32
    cap: u32
    free_task: u32
    free_scope: &ScopeRecord?
    // Every open scope, so that a cancellation can reach the coroutines waiting in them.
    open_scopes: &ScopeRecord?
    free_arenas: &PooledArena?
    // The allocator the pools grow from, or null for the heap allocator.
    allocator: &Allocator?
}

const NO_TASK: u32 = 4294967295

const FREED_FILL: u8 = 0xA5u8

const task_pools = TaskPools {
    tasks = null,
    len = 0,
    cap = 0,
    free_task = NO_TASK,
    free_scope = null,
    open_scopes = null,
    free_arenas = null,
    allocator = null,
}

// Runs `body` with a new scope and returns its value once every task the scope started has
// finished. Called outside any scope, it starts the runtime and blocks the calling thread until
// then; called inside a task, it blocks only that task. The body may return while its tasks still
// run: its locals stay alive, and its defers wait, until the scope has joined them.
//
// Panics if a task of the scope panicked, or if the scope can never finish.
pub fn concurrent(#it(scope) body: move $F) R where F: owned fn(&Scope) $R {
    return enter(Start.Eager, null, body)
}

// Runs `body` like `concurrent(body)`, with `start` as the scope's default start mode.
pub fn concurrent(start: Start, #it(scope) body: move $F) R where F: owned fn(&Scope) $R {
    return enter(start, null, body)
}

// Runs `body` like `concurrent(body)`, with at most `max_concurrency` of the scope's tasks running
// at once. While that many run, `spawn` and `launch` park the caller until one finishes. A task
// started meanwhile without parking waits in line and starts as running tasks finish, first come
// first served: a lazy task started by `start`, `await` or a select, or the task of a caller that
// stopped parking because it was cancelled. A lazy task counts once it starts.
//
// Panics if `max_concurrency` is zero.
pub fn concurrent(max_concurrency: usize, #it(scope) body: move $F) R where F: owned fn(&Scope) $R {
    return concurrent(Start.Eager, max_concurrency, body)
}

// Runs `body` like `concurrent(max_concurrency, body)`, with `start` as the scope's default start
// mode.
//
// Panics if `max_concurrency` is zero.
pub fn concurrent(start: Start, max_concurrency: usize, #it(scope) body: move $F) R
where F: owned fn(&Scope) $R {
    if max_concurrency == 0 {
        panic("concurrent: max_concurrency must be at least 1")
    }
    return enter(start, Some(max_concurrency), body)
}

fn enter(start: Start, max_concurrency: usize?, body: move $F) R where F: owned fn(&Scope) $R {
    if current_coroutine().is_some() {
        return run_scope(start, max_concurrency, body)
    }
    let root: RootSlot(F, R)
    root.start = start
    root.max_concurrency = max_concurrency
    leak(replace(&root.body, Some(move body)))
    const entry: fn(&u8) = { p: &u8 =>
        const r = p as &RootSlot(F, R)
        leak(replace(
            &r.result,
            Some(run_scope(r.start, r.max_concurrency, replace(&r.body, null).unwrap())),
        ))
    }
    const c = spawn(entry, &root as &u8)
    __run_until_idle()
    if !c.is_done() {
        panic("concurrent: the scope waits on something nothing will ever finish")
    }
    const panicked = c.panicked
    c.deinit()
    root.body.deinit()
    if panicked {
        panic("concurrent: a task panicked")
    }
    return root.result.unwrap()
}

// Runs `body` in a new scope and returns its value, or null if `d` elapses first. When `d` elapses
// the scope is cancelled: from then on `body`'s operations return their cancellation errors, and
// whatever `body` returns is released.
pub fn with_timeout(d: Duration, body: move $F) T? where F: owned fn() $T {
    const out: T? = concurrent {
        let fired = false
        const timer = scope.spawn { cancel_after(d, scope, &fired) }
        const r = body()
        timer.cancel()
        let _timer = timer.await()
        let got: T? = null
        if fired {
            release(r)
        } else {
            got = Some(move r)
        }
        got
    }
    release(body)
    return out
}

// Cancels the scope once `d` has elapsed, and records that it did.
fn cancel_after(d: Duration, scope: &Scope, fired: &bool) {
    if sleep(d).await().is_err() {
        return
    }
    fired.* = true
    scope.cancel()
}

// Starts `body` as a task of the scope, in the scope's default start mode, and returns a handle to
// its result.
pub fn spawn(self: &Scope, body: move $F) Task($T) where F: #scoped fn() T {
    return spawn(self, self.__start, body)
}

// Starts `body` as a task of the scope and returns a handle to its result. An eager task is
// runnable at once. A lazy task starts when first awaited or started, and never runs if neither
// happens before the scope ends.
pub fn spawn(self: &Scope, start: Start, body: move $F) Task($T) where F: #scoped fn() T {
    const entry: fn(&u8) = { p: &u8 => run_spawned(p as &TaskSlot(T, F)) }
    const drop: fn(&u8) = { p: &u8 => release(replace(&(p as &TaskSlot(T, F)).result, null)) }
    if start == Start.Eager {
        wait_for_room(self.__record)
    }
    const arena = acquire_arena()
    const slot = arena_place(
        &arena.arena,
        TaskSlot(T, F) {
            job = Job { parent = Some(&self.__record.job), cancelled = false },
            temp = allocator(&arena.arena),
            body = move body,
            result = null,
        },
    )
    const i = add_task(self, &slot.job, entry, drop, slot as &u8, arena, true)
    return self.begin(start, i, &slot.result)
}

// Starts `body` as a task of the scope, in the scope's default start mode, with `value` moved into
// it as the body's argument, and returns a handle to its result. A lazy task that never runs
// releases `value` when its scope ends.
pub fn spawn(self: &Scope, value: move $A, body: move $F) Task($T) where F: #scoped fn(move A) T {
    const entry: fn(&u8) = { p: &u8 => run_spawned_with(p as &ValueTaskSlot(T, A, F)) }
    const drop: fn(&u8) = { p: &u8 =>
        const slot = p as &ValueTaskSlot(T, A, F)
        release(replace(&slot.result, null))
        release(replace(&slot.value, null))
    }
    if self.__start == Start.Eager {
        wait_for_room(self.__record)
    }
    const arena = acquire_arena()
    const slot = arena_place(
        &arena.arena,
        ValueTaskSlot(T, A, F) {
            job = Job { parent = Some(&self.__record.job), cancelled = false },
            temp = allocator(&arena.arena),
            value = Some(move value),
            body = move body,
            result = null,
        },
    )
    const i = add_task(self, &slot.job, entry, drop, slot as &u8, arena, true)
    return self.begin(self.__start, i, &slot.result)
}

// Starts `body` as a task of the scope that has no result. The task is runnable at once, whatever
// the scope's default start mode; `join` waits for it.
pub fn launch(self: &Scope, body: move $F) where F: #scoped fn() {
    const entry: fn(&u8) = { p: &u8 => run_launched(p as &LaunchSlot(F)) }
    wait_for_room(self.__record)
    const arena = acquire_arena()
    const slot = arena_place(
        &arena.arena,
        LaunchSlot(F) { temp = allocator(&arena.arena), body = move body },
    )
    start_task(add_task(self, &self.__record.job, entry, drop_nothing, slot as &u8, arena, false))
}

// Starts `body` like `launch(body)`, with `value` moved into the task as the body's argument.
pub fn launch(self: &Scope, value: move $A, body: move $F) where F: #scoped fn(move A) {
    const entry: fn(&u8) = { p: &u8 => run_launched_with(p as &ValueLaunchSlot(A, F)) }
    const drop: fn(&u8) = { p: &u8 => release(replace(&(p as &ValueLaunchSlot(A, F)).value, null)) }
    wait_for_room(self.__record)
    const arena = acquire_arena()
    const slot = arena_place(
        &arena.arena,
        ValueLaunchSlot(A, F) {
            temp = allocator(&arena.arena),
            value = Some(move value),
            body = move body,
        },
    )
    start_task(add_task(self, &self.__record.job, entry, drop, slot as &u8, arena, false))
}

fn begin(self: &Scope, start: Start, i: u32, result: &Option($T)) Task(T) {
    const gen = task_record(i).gen
    if start == Start.Eager {
        start_task(i)
    }
    return .{ __result = result, __index = i, __gen = gen, __unique = no_copy() }
}

fn drop_nothing(slot: &u8) {}

// The task slot holds its function by value, copied out of the frame that wrote it (RFC-048).
fn run_spawned(slot: &TaskSlot($T, $F)) where F: fn() T {
    context(job = &slot.job, temp_allocator = &slot.temp) {
        leak(replace(&slot.result, Some(slot.body())))
    }
}

fn run_spawned_with(slot: &ValueTaskSlot($T, $A, $F)) where F: fn(move A) T {
    context(job = &slot.job, temp_allocator = &slot.temp) {
        const value = replace(&slot.value, null).unwrap()
        leak(replace(&slot.result, Some(slot.body(value))))
    }
}

fn run_launched(slot: &LaunchSlot($F)) where F: fn() {
    context(temp_allocator = &slot.temp) {
        slot.body()
    }
}

fn run_launched_with(slot: &ValueLaunchSlot($A, $F)) where F: fn(move A) {
    context(temp_allocator = &slot.temp) {
        const value = replace(&slot.value, null).unwrap()
        slot.body(value)
    }
}

// Parks the calling coroutine while the scope runs as many tasks as it allows. Returns once the
// caller is cancelled, leaving its task to wait in line.
fn wait_for_room(s: &ScopeRecord) {
    if !s.full() {
        return
    }
    let me = Starter { coroutine = current_coroutine().unwrap(), next = null, queued = false }
    while s.full() and !context.job.is_cancelled() {
        if !me.queued {
            me.next = s.starters
            s.starters = Some(&me)
            me.queued = true
        }
        park()
    }
    if me.queued {
        unqueue(s, &me)
    }
}

// Wakes every parked starter of the scope, each to check again for room.
fn wake_starters(s: &ScopeRecord) {
    let at = s.starters
    s.starters = null
    loop {
        const w = at ?? break
        at = w.next
        w.queued = false
        w.coroutine.wake()
    }
}

#allow(W2004)
fn unqueue(s: &ScopeRecord, w: &Starter) {
    let place = &s.starters
    loop {
        const at = place.* ?? return
        if (at as usize) == (w as usize) {
            place.* = w.next
            return
        }
        place = &at.next
    }
}

// Starts a lazy task. Does nothing if the task has already started.
//
// Panics if the task's scope has ended.
pub fn start(self: &Task($T)) {
    const r = task_record(self.__index)
    if r.gen != self.__gen {
        panic("start: the task's scope has ended")
    }
    if r.status == TaskStatus.Lazy {
        start_task(self.__index)
    }
}

// Blocks the calling task until the task has finished, then returns its result. A lazy task is
// started first. Returns at once if the task has already finished. Returns `Err(Cancelled)` if the
// task's job was cancelled by the time it finished, releasing what it returned; a task cancelled
// before it started never runs.
//
// Panics if the task's scope has ended, if called outside every scope, or if the task panicked.
pub fn await(self: move Task($T)) Result(T, Cancelled) {
    await_task(self.__index, self.__gen) match {
        0 => {}
        1 => panic("await: the task's scope has ended")
        2 => panic("await: outside a concurrent scope")
        _ => panic("await: the task panicked")
    }
    const cancelled = task_record(self.__index).cancelled
    const r = replace(self.__result, null)
    free_task(self.__index)
    leak(self)
    if cancelled {
        release(r)
        return Err(Cancelled {})
    }
    return Ok(r.unwrap())
}

// Blocks the calling task until every task the scope started has finished. Returns at once if none
// is running.
//
// Panics if called outside every scope, or if a task of the scope panicked.
pub fn join(self: &Scope) {
    const me = current_coroutine() match {
        Some(c) => c
        None => panic("join: outside a concurrent scope")
    }
    wait_for_tasks(self.__record, me)
    if self.__record.panicked {
        panic("join: a task panicked")
    }
}

fn wait_for_tasks(s: &ScopeRecord, me: &Coroutine) {
    loop {
        if s.live == 0 {
            break
        }
        s.joiner = Some(me)
        park()
    }
}

// Cancels the scope. Its tasks, and every scope nested in them, observe cancellation from then on;
// a task waiting in a channel operation stops waiting. The scope's parent is not affected.
pub fn cancel(self: &Scope) {
    self.__record.job.cancelled = true
    wake_cancelled()
}

// Cancels the task. It, and every scope nested in it, observe cancellation from then on; the rest
// of its scope is not affected. Does nothing if the task has finished.
//
// Panics if the task's scope has ended.
pub fn cancel(self: &Task($T)) {
    const r = task_record(self.__index)
    if r.gen != self.__gen {
        panic("cancel: the task's scope has ended")
    }
    r.job.cancelled = true
    wake_cancelled()
}

// Returns whether the job, or any job above it, has been cancelled.
pub fn is_cancelled(self: &Job) bool {
    let j: &Job? = Some(self)
    loop {
        const at = j match {
            Some(x) => x
            None => return false
        }
        if at.cancelled {
            return true
        }
        j = at.parent
    }
}

// Returns `Err(Cancelled)` if the job, or any job above it, has been cancelled, and `Ok(())`
// otherwise.
pub fn check_cancelled(self: &Job) Result((), Cancelled) {
    if self.is_cancelled() {
        return Err(Cancelled {})
    }
    return Ok(())
}

// Suspends the calling task so that every other runnable task runs before it resumes. Returns
// `Err(Cancelled)` without suspending if the current scope is already cancelled, or after resuming
// if it was cancelled meanwhile.
//
// Panics if called outside every scope.
pub fn yield_now() Result((), Cancelled) {
    if context.job.is_cancelled() {
        return Err(Cancelled {})
    }
    if current_coroutine().is_none() {
        panic("yield_now: outside a concurrent scope")
    }
    reschedule()
    return context.job.check_cancelled()
}

// A Selector is the handle a body of `select` registers its arms through. It is valid only while
// that body runs.
pub type Selector(R) = struct {
    __select: &Select
    // Where the winning arm's handler stores the select's value.
    __result: &Option(R)
}

// ArmOps is what a select does with one kind of arm. Each operation takes the arm's record.
pub type ArmOps = struct {
    // Whether the operation has completed on its own, as a task finishing does.
    done: fn(&u8) bool
    // Whether the operation reports the scope's cancellation, so that the arm can win by it.
    cancels: bool
    // The arm lost: leaves every queue it waits in and releases what it holds.
    withdraw: fn(&u8)
    // The arm won: leaves every queue it waits in and runs its handler. The flag says whether it
    // won by the scope's cancellation.
    finish: fn(&u8, bool)
}

// An Arm is an operation a select waits on. A counterpart that completes the operation calls
// `__win` first, and completes it only if that returns true.
pub type Arm = struct {
    __record: &u8
    __ops: ArmOps
    __select: &Select
    __next: &Arm?
}

// Select is a select in progress.
type Select = struct {
    // The arms that wait, in registration order.
    arms: &Arm?
    last: &Arm?
    won: &Arm?
    // Whether an arm completed while the body ran, its handler already run.
    decided: bool
    // Whether the race has been decided, after the body returned.
    waited: bool
    // Whether the winner won by the scope's cancellation.
    cancelled: bool
    arena: &PooledArena
}

// PooledArena is an arena the pools keep for reuse: a select's arm records, or a task's slot and
// temporary allocations.
type PooledArena = struct {
    arena: ArenaAllocator
    next: &PooledArena?
}

// Runs `body`, which registers arms with `on(op) { ... }`, and returns the value the handler of the
// one arm whose operation completes first returns. Arms are tried in order as they register: the
// first whose operation can complete at once wins, and later arms are dropped unperformed. Once the
// body returns, if none has won, the calling task blocks until one completes. The winner's handler
// then runs, while the body's locals are still alive, and every other operation is withdrawn
// without taking effect; a send that loses releases its value. The body is released last.
//
// Once the current scope is cancelled, the first channel arm completes with a cancellation error. A
// select whose arms are all tasks keeps waiting, as `await` does.
//
// Panics if the body registers no arm, if an arm registers once the race is decided, or if an arm
// that cannot complete at once registers outside every scope.
pub fn select(#it(on) body: move $F) R where F: owned fn(&Selector($R)) {
    let result: R? = null
    let state = Select {
        arms = null,
        last = null,
        won = null,
        decided = false,
        waited = false,
        cancelled = false,
        arena = acquire_arena(),
    }
    let sel = Selector(R) { __select = &state, __result = &result }
    body(&sel)
    state.finish()
    release(body)
    release_arena(state.arena)
    return result.unwrap()
}

// Registers a select arm that wins once the task has finished. A lazy task is started. The handler
// takes no argument; `await` the task for its result.
//
// Panics if the task's scope has ended.
pub fn op_call(self: &Selector($R), task: &Task($T), handler: move $F) where F: #scoped fn() R {
    if self.__won() {
        release(handler)
        return
    }
    const r = task_record(task.__index)
    if r.gen != task.__gen {
        panic("select: the task's scope has ended")
    }
    if r.status == TaskStatus.Lazy {
        start_task(task.__index)
    }
    if r.status == TaskStatus.Done {
        self.__decide(handler())
        return
    }
    const ops = ArmOps {
        done = { p: &u8 => (p as &TaskArm(F, R)).done() },
        cancels = false,
        withdraw = { p: &u8 => (p as &TaskArm(F, R)).withdraw() },
        finish = { p: &u8, cancelled: bool => (p as &TaskArm(F, R)).finish() },
    }
    const arm = self.__wait(size_of(TaskArm(F, R)), align_of(TaskArm(F, R)), ops)
    arm.__fill(TaskArm(F, R) { index = task.__index, handler = move handler, out = self.__result })
    r.awaiter = current_coroutine()
}

// Returns whether an arm of the select has already won.
//
// Panics once the race is decided: every arm registers before it, from the body.
pub fn __won(self: &Selector($R)) bool {
    if self.__select.waited {
        panic("select: an arm registered after the body returned")
    }
    return self.__select.won.is_some() or self.__select.decided
}

// Makes `value` the select's value, for an arm that completed while the body runs.
pub fn __decide(self: &Selector($R), value: move R) {
    self.__select.decided = true
    leak(replace(self.__result, Some(move value)))
}

// Adds an arm that waits, with a record of `size` bytes at `align` and the operations `ops`, and
// returns it. The record is valid until the select returns.
//
// Panics outside every scope.
pub fn __wait(self: &Selector($R), size: usize, align: usize, ops: ArmOps) &Arm {
    if current_coroutine().is_none() {
        panic("select: outside a concurrent scope")
    }
    const s = self.__select
    let a = allocator(&s.arena.arena)
    const arm = box(
        &a,
        Arm {
            __record = arena_slot(&s.arena.arena, size, align),
            __ops = ops,
            __select = s,
            __next = null,
        },
    )
    s.last match {
        Some(l) => l.__next = Some(arm)
        None => s.arms = Some(arm)
    }
    s.last = Some(arm)
    return arm
}

// Moves `record` into the arm's record, which holds nothing yet: `__wait` handed it out of the
// select's arena, sized for `record`.
pub fn __fill(self: &Arm, record: move $A) {
    const b: Buffer(A) = typed(from_raw(self.__record, size_of(A)))
    fill_slot(&b, 0, record)
    leak(b)
}

// Makes the arm the select's winner. Returns false if another arm has already won.
pub fn __win(self: &Arm) bool {
    const s = self.__select
    if s.won.is_some() or s.decided {
        return false
    }
    s.won = Some(self)
    return true
}

// TaskArm is a select's arm waiting for a task to finish.
type TaskArm(F, R) = struct {
    index: u32
    handler: F
    out: &Option(R)
}

fn done(self: &TaskArm($F, $R)) bool {
    return task_record(self.index).status == TaskStatus.Done
}

fn withdraw(self: &TaskArm($F, $R)) {
    task_record(self.index).awaiter = null
}

fn finish(self: &TaskArm($F, $R)) where F: fn() R {
    task_record(self.index).awaiter = null
    leak(replace(self.out, Some(self.handler())))
}

// Waits for a winner unless the body decided the select, then withdraws every other arm and
// finishes the winner.
fn finish(self: &Select) {
    self.waited = true
    if !self.decided {
        self.await_winner()
    }
    self.withdraw_losers()
    self.won match {
        Some(w) => w.finish()
        None => {}
    }
}

fn withdraw_losers(self: &Select) {
    let at = self.arms
    loop {
        const a = at ?? break
        if !self.won_by(a) {
            a.withdraw()
        }
        at = a.__next
    }
}

// Blocks until an arm wins: one a counterpart completes, one whose operation completes on its own,
// or, once the current scope is cancelled, the first that reports cancellation.
fn await_winner(self: &Select) {
    if self.arms.is_none() {
        panic("select: no arms")
    }
    loop {
        if self.won.is_some() or (self.win_first { it.done() }) {
            return
        }
        if context.job.is_cancelled() and (self.win_first { it.__ops.cancels }) {
            self.cancelled = true
            return
        }
        park()
    }
}

// Makes the first arm, in registration order, for which `pred` holds the winner, and returns
// whether there was one.
fn win_first(self: &Select, pred: fn(&Arm) bool) bool {
    let at = self.arms
    loop {
        const a = at ?? return false
        if pred(a) {
            self.won = Some(a)
            return true
        }
        at = a.__next
    }
}

#allow(W2004)
fn won_by(self: &Select, a: &Arm) bool {
    return self.won match {
        Some(w) => (w as usize) == (a as usize)
        None => false
    }
}

fn done(self: &Arm) bool {
    return self.__ops.done(self.__record)
}

fn withdraw(self: &Arm) {
    self.__ops.withdraw(self.__record)
}

fn finish(self: &Arm) {
    self.__ops.finish(self.__record, self.__select.cancelled)
}

fn acquire_arena() &PooledArena {
    return task_pools.free_arenas match {
        Some(a) => {
            task_pools.free_arenas = a.next
            a
        }
        None => box(
            pools_allocator(),
            PooledArena { arena = arena_allocator(pools_allocator()), next = null },
        )
    }
}

// In builds other than release, what the arena handed out is overwritten, so a value that escaped
// its task or select reads the pattern.
fn release_arena(a: &PooledArena) {
    #if runtime.release {
        reset(&a.arena)
    } else {
        reset_filled(&a.arena, FREED_FILL)
    }
    a.next = task_pools.free_arenas
    task_pools.free_arenas = Some(a)
}

// Returns what awaiting the first of `tasks` to finish returns, then cancels the others and waits
// for them, releasing their results. Lazy tasks are started.
//
// Panics if `tasks` is empty, if called outside every scope, if a task's scope has ended, or if the
// winning task panicked.
pub fn race(tasks: move List(Task($T))) Result(T, Cancelled) {
    const i = first_done(&tasks)
    const winner = tasks.remove_at(i).unwrap()
    cancel_rest(tasks)
    return winner.await()
}

// Runs `first` and `second` as tasks of a new scope and returns the result of the one that finishes
// first. The other is cancelled; its result is released once it returns.
pub fn race(first: fn() $T, second: fn() T) Result(T, Cancelled) {
    return concurrent {
        let tasks = list(2)
        tasks.push(scope.spawn(Start.Eager, first))
        tasks.push(scope.spawn(Start.Eager, second))
        race(tasks)
    }
}

// Returns the first `Ok` result of `tasks`, in the order they finish, then cancels the others and
// waits for them, releasing their results. If none succeeds, returns the result of the last to
// fail, or `Err(Cancelled)` when every task was cancelled. Lazy tasks are started.
//
// Panics if `tasks` is empty, if called outside every scope, if a task's scope has ended, or if an
// awaited task panicked.
pub fn any(tasks: move List(Task(Result($T, $E)))) Result(Result(T, E), Cancelled) {
    let failed: Result(T, E)? = null
    loop {
        const i = first_done(&tasks)
        tasks.remove_at(i).unwrap().await() match {
            Ok(r) => r match {
                Ok(v) => {
                    release(failed)
                    cancel_rest(tasks)
                    return Ok(Ok(move v))
                }
                Err(e) => release(replace(&failed, Some(Err(move e))))
            }
            Err(_) => {}
        }
        if tasks.len == 0 {
            free_tasks(tasks)
            return failed match {
                Some(r) => Ok(move r)
                None => Err(Cancelled {})
            }
        }
    }
}

// Returns the position of the first of `tasks` found finished, starting the lazy ones and blocking
// the calling task until one finishes.
fn first_done(tasks: &List(Task($T))) usize {
    if tasks.len == 0 {
        panic("race: no tasks")
    }
    const me = current_coroutine() ?? panic("race: outside a concurrent scope")
    for &t in tasks {
        const r = task_record(t.__index)
        if r.gen != t.__gen {
            panic("race: a task's scope has ended")
        }
        if r.status == TaskStatus.Lazy {
            start_task(t.__index)
        }
    }
    loop {
        const i = done_index(tasks)
        if i.is_some() {
            for &t in tasks {
                task_record(t.__index).awaiter = null
            }
            return i.unwrap()
        }
        for &t in tasks {
            task_record(t.__index).awaiter = Some(me)
        }
        park()
    }
}

fn done_index(tasks: &List(Task($T))) usize? {
    let i = 0usize
    for &t in tasks {
        if task_record(t.__index).status == TaskStatus.Done {
            return Some(i)
        }
        i = i + 1
    }
    return null
}

// Cancels every task, then waits for each and releases its result.
fn cancel_rest(tasks: move List(Task($T))) {
    for &t in tasks {
        t.cancel()
    }
    for t in tasks.drain() {
        release(t.await())
    }
    free_tasks(tasks)
}

// Frees an emptied list of tasks. `Task` declares no `deinit`, so the list's own cannot be called.
fn free_tasks(tasks: move List(Task($T))) {
    tasks.allocator.dealloc(untyped(replace(&tasks.__storage.mem, typed(unallocated()))))
    leak(tasks)
}

// The body is released inside the scope's context, once its tasks have finished: its top-scope
// defers run under the context its call ran in, and nothing it started still reads its frame.
fn run_scope(start: Start, max_concurrency: usize?, body: move $F) R where F: owned fn(&Scope) $R {
    const record = acquire_scope(context.job, max_concurrency)
    context(job = &record.job) {
        let s = Scope { __record = record, __ctx = context_address(), __start = start }
        const r = body(&s)
        wait_for_tasks(record, current_coroutine().unwrap())
        release(body)
        close_scope(record) match {
            0 => {}
            _ => panic("concurrent: a task panicked")
        }
        return r
    }
}

fn task_record(i: u32) &TaskRecord {
    return (task_pools.tasks.unwrap() as &TaskRecord) + (i as usize)
}

fn grow_tasks() {
    const cap: u32 = if task_pools.cap == 0 { 64 } else { task_pools.cap * 2 }
    const bytes = (cap as usize) * size_of(TaskRecord)
    const grown = task_pools.tasks match {
        Some(old) => {
            let m = from_raw(old, (task_pools.cap as usize) * size_of(TaskRecord))
            if !realloc(pools_allocator(), &m, bytes) {
                panic("out of memory growing the task table")
            }
            move m
        }
        None => alloc(pools_allocator(), bytes, align_of(TaskRecord)) match {
            Some(m) => move m
            None => panic("out of memory growing the task table")
        }
    }
    const base: &u8 = grown.ptr
    task_pools.tasks = Some(base)
    task_pools.cap = cap
    leak(grown)
}

fn acquire_task() u32 {
    if task_pools.free_task != NO_TASK {
        const i = task_pools.free_task
        task_pools.free_task = task_record(i).next
        return i
    }
    if task_pools.len == task_pools.cap {
        grow_tasks()
    }
    const i = task_pools.len
    task_pools.len = task_pools.len + 1
    task_record(i).gen = 0
    return i
}

fn release_task(i: u32) {
    const r = task_record(i)
    r.status = TaskStatus.Free
    r.gen = r.gen + 1
    r.scope = null
    r.coroutine = null
    r.awaiter = null
    r.next = task_pools.free_task
    task_pools.free_task = i
}

fn add_task(
    scope: &Scope,
    job: &Job,
    entry: fn(&u8),
    drop: fn(&u8),
    slot: &u8,
    arena: &PooledArena,
    handle: bool,
) u32 {
    const i = acquire_task()
    const r = task_record(i)
    r.status = TaskStatus.Lazy
    r.job = job
    r.panicked = false
    r.cancelled = false
    r.scope = Some(scope.__record)
    r.coroutine = null
    r.awaiter = null
    r.entry = entry
    r.drop = drop
    r.slot = slot
    r.arena = arena
    r.handle = handle
    r.ctx = scope.__ctx
    r.prev = NO_TASK
    r.next = scope.__record.tasks
    if r.next != NO_TASK {
        task_record(r.next).prev = i
    }
    scope.__record.tasks = i
    return i
}

// Takes a finished task out of its scope and gives its arena and record back to the pools.
fn free_task(i: u32) {
    const r = task_record(i)
    if r.prev == NO_TASK {
        r.scope.unwrap().tasks = r.next
    } else {
        task_record(r.prev).next = r.next
    }
    if r.next != NO_TASK {
        task_record(r.next).prev = r.prev
    }
    r.drop(r.slot)
    release_arena(r.arena)
    release_task(i)
}

// Runs the task, queues it while its scope is full, or skips it if its job is cancelled.
fn start_task(i: u32) {
    const r = task_record(i)
    if r.job.is_cancelled() {
        skip_task(i)
        return
    }
    const s = r.scope.unwrap()
    if s.full() {
        enqueue(s, i)
        return
    }
    run_task(i)
}

fn enqueue(s: &ScopeRecord, i: u32) {
    const r = task_record(i)
    r.status = TaskStatus.Queued
    r.next_queued = NO_TASK
    if s.queue_tail == NO_TASK {
        s.queue_head = i
    } else {
        task_record(s.queue_tail).next_queued = i
    }
    s.queue_tail = i
}

// Finishes a task that has not started, without running it, because its job is cancelled.
fn skip_task(i: u32) {
    const r = task_record(i)
    r.status = TaskStatus.Done
    r.cancelled = true
    r.awaiter match {
        Some(a) => a.wake()
        None => {}
    }
    if !r.handle {
        free_task(i)
    }
}

// Skips every queued task of the scope whose job is cancelled.
fn skip_cancelled_queued(s: &ScopeRecord) {
    let i = s.queue_head
    s.queue_head = NO_TASK
    s.queue_tail = NO_TASK
    while i != NO_TASK {
        const next = task_record(i).next_queued
        if task_record(i).job.is_cancelled() {
            skip_task(i)
        } else {
            enqueue(s, i)
        }
        i = next
    }
}

fn run_task(i: u32) {
    const r = task_record(i)
    r.status = TaskStatus.Started
    const c = __spawn_in(r.entry, r.slot, r.ctx, task_done, i as u64)
    r.coroutine = Some(c)
    const s = r.scope.unwrap()
    s.live = s.live + 1
}

fn full(self: &ScopeRecord) bool {
    return self.max_concurrency match {
        Some(max) => self.live >= max
        None => false
    }
}

// Starts queued tasks, first come first served, in the room a finished task left.
fn run_queued(s: &ScopeRecord) {
    while !s.full() and s.queue_head != NO_TASK {
        const i = s.queue_head
        s.queue_head = task_record(i).next_queued
        if s.queue_head == NO_TASK {
            s.queue_tail = NO_TASK
        }
        start_task(i)
    }
}

fn task_done(c: &Coroutine) {
    const r = task_record(c.tag as u32)
    r.status = TaskStatus.Done
    r.panicked = c.panicked
    r.cancelled = r.job.is_cancelled()
    r.coroutine = null
    c.deinit()
    const s = r.scope.unwrap()
    if r.panicked {
        s.panicked = true
    }
    s.live = s.live - 1
    run_queued(s)
    if !s.full() {
        wake_starters(s)
    }
    if s.live == 0 {
        s.joiner match {
            Some(j) => {
                s.joiner = null
                j.wake()
            }
            None => {}
        }
    }
    r.awaiter match {
        Some(a) => a.wake()
        None => {}
    }
    if !r.handle {
        free_task(c.tag as u32)
    }
}

// Returns 0 once the task has finished, 1 if the handle outlived its scope, 2 outside every scope,
// and 3 if the task panicked.
fn await_task(i: u32, gen: u64) i32 {
    if task_record(i).gen != gen {
        return 1
    }
    const me = current_coroutine() match {
        Some(c) => c
        None => return 2
    }
    if task_record(i).status == TaskStatus.Lazy {
        start_task(i)
    }
    loop {
        if task_record(i).status == TaskStatus.Done {
            break
        }
        task_record(i).awaiter = Some(me)
        park()
    }
    const r = task_record(i)
    r.awaiter = null
    return if r.panicked { 3 } else { 0 }
}

fn ignore_done(c: &Coroutine) {}

// Wakes every coroutine of an open scope whose job is now cancelled: the one running the scope's
// body if the scope's job is, and each task whose own job is. Queued tasks whose job is cancelled
// are skipped. A coroutine woken without cause goes back to waiting.
fn wake_cancelled() {
    let at = task_pools.open_scopes
    loop {
        const s = at match {
            Some(s) => s
            None => break
        }
        if s.job.is_cancelled() {
            s.opener match {
                Some(c) => c.wake()
                None => {}
            }
        }
        skip_cancelled_queued(s)
        let i = s.tasks
        loop {
            if i == NO_TASK {
                break
            }
            const r = task_record(i)
            if r.job.is_cancelled() {
                r.coroutine match {
                    Some(c) => c.wake()
                    None => {}
                }
            }
            i = r.next
        }
        at = s.next_open
    }
}

#allow(W2004)
fn same_scope(a: &ScopeRecord, b: &ScopeRecord) bool {
    return (a as usize) == (b as usize)
}

fn remove_open_scope(s: &ScopeRecord) {
    const head = task_pools.open_scopes match {
        Some(h) => h
        None => return
    }
    if same_scope(head, s) {
        task_pools.open_scopes = s.next_open
        return
    }
    let at = head
    loop {
        const n = at.next_open match {
            Some(n) => n
            None => return
        }
        if same_scope(n, s) {
            at.next_open = s.next_open
            return
        }
        at = n
    }
}

fn pools_allocator() &Allocator {
    return task_pools.allocator match {
        Some(a) => a
        None => heap_allocator()
    }
}

// Moves `value` into fresh memory from `arena` and returns where it lives. The arena owns the
// bytes; what the value owns is released by whoever ends it.
fn arena_place(arena: &ArenaAllocator, value: move $T) &T {
    let a = allocator(arena)
    const m = alloc(&a, size_of(T), align_of(T)) match {
        Some(m) => move m
        None => panic("out of memory for a task")
    }
    const b: Buffer(T) = typed(m)
    fill_slot(&b, 0, value)
    const p = &b[0]
    leak(b)
    return p
}

fn arena_slot(arena: &ArenaAllocator, size: usize, align: usize) &u8 {
    let a = allocator(arena)
    const m = alloc(&a, size, align) match {
        Some(m) => move m
        None => panic("out of memory for a task")
    }
    const p = m.ptr
    leak(m)
    return p
}

fn acquire_scope(parent: &Job, max_concurrency: usize?) &ScopeRecord {
    const s = task_pools.free_scope match {
        Some(f) => {
            task_pools.free_scope = f.next_free
            f
        }
        None => box(
            pools_allocator(),
            ScopeRecord {
                job = Job { parent = null, cancelled = false },
                live = 0,
                joiner = null,
                panicked = false,
                tasks = NO_TASK,
                max_concurrency = null,
                starters = null,
                queue_head = NO_TASK,
                queue_tail = NO_TASK,
                opener = null,
                next_open = null,
                next_free = null,
            },
        )
    }
    s.job.parent = Some(parent)
    s.job.cancelled = false
    s.live = 0
    s.joiner = null
    s.panicked = false
    s.tasks = NO_TASK
    s.max_concurrency = max_concurrency
    s.starters = null
    s.queue_head = NO_TASK
    s.queue_tail = NO_TASK
    s.opener = current_coroutine()
    s.next_open = task_pools.open_scopes
    task_pools.open_scopes = Some(s)
    s.next_free = null
    return s
}

// Returns 1, leaving the scope open, if a started task is still running. Otherwise drops the
// unstarted tasks, frees every record and the scope for reuse, and returns 3 if a task panicked or
// 0 if none did.
fn close_scope(s: &ScopeRecord) i32 {
    if s.live > 0 {
        return 1
    }
    const panicked = s.panicked
    while s.tasks != NO_TASK {
        free_task(s.tasks)
    }
    remove_open_scope(s)
    s.opener = null
    s.next_free = task_pools.free_scope
    task_pools.free_scope = Some(s)
    return if panicked { 3 } else { 0 }
}

fn __task_test_add(a: i32, b: i32) i32 {
    return a + b
}

fn __task_test_spin(rounds: &i32) i32 {
    loop {
        yield_now() ?? return rounds.*
        rounds.* = rounds.* + 1
    }
}

fn __task_test_mark(flag: &bool) i32 {
    flag.* = true
    return 1
}

fn __task_test_noop() {}

fn __task_test_launch_many(n: usize) usize {
    return concurrent {
        for _i in 0..n {
            scope.launch { __task_test_noop() }
        }
        scope.join()
        n
    }
}

test "spawned tasks hand their results back through await" {
    const sum = concurrent {
        const a = scope.spawn { __task_test_add(1, 2) }
        const b = scope.spawn { __task_test_add(3, 4) }
        a.await().unwrap() + b.await().unwrap()
    }
    assert_eq(sum, 10, "sum")
}

test "a cancelled scope's task stops at its next check" {
    let rounds = 0
    const got = concurrent {
        const spinner = scope.spawn { __task_test_spin(&rounds) }
        for _i in 0usize..3usize {
            let _y = yield_now()
        }
        scope.cancel()
        spinner.await()
    }
    assert_true(got.is_err(), "a task that finished cancelled reports Cancelled")
    assert_true(rounds >= 1, "the spinner ran before the cancel")
    assert_true(!context.job.is_cancelled(), "the caller's scope is untouched")
}

test "a lazy task never awaited does not run" {
    let ran = false
    const before = concurrent(Start.Lazy) {
        const t = scope.spawn { __task_test_mark(&ran) }
        leak(t)
        ran
    }
    assert_true(!before and !ran, "dropped unstarted")
}

test "a repeated scope allocates nothing once the pools are warm" {
    let _warm = __task_test_launch_many(100)
    let counter = counting_allocator(heap_allocator())
    let counted = allocator(&counter)
    task_pools.allocator = Some(&counted)
    let _again = __task_test_launch_many(100)
    task_pools.allocator = null
    assert_eq(counter.allocs + counter.reallocs, 0, "no allocation through the pools")
}

fn __task_test_launch_waves(waves: usize) {
    concurrent {
        for _w in 0..waves {
            for _i in 0usize..4usize {
                scope.launch { __task_test_noop() }
            }
            scope.join()
        }
    }
}

fn __task_test_spawn_waves(waves: usize) i32 {
    return concurrent {
        let sum = 0
        for _w in 0..waves {
            const t = scope.spawn { __task_test_add(1, 1) }
            sum = sum + t.await().unwrap()
        }
        sum
    }
}

test "a scope that keeps launching tasks reuses their records" {
    const before = task_pools.len
    __task_test_launch_waves(1000)
    assert_true(
        task_pools.len - before <= 4,
        "records grow with live tasks, not with tasks started",
    )
}

test "a scope that keeps awaiting spawned tasks reuses their records" {
    const before = task_pools.len
    assert_eq(__task_test_spawn_waves(1000), 2000, "every result arrived")
    assert_true(task_pools.len - before <= 1, "an awaited task gives its record back")
}

#allow(W2004)
fn __task_test_temp(seen: &&u8, outer: &Allocator, same: &bool) {
    same.* = (context.temp_allocator as usize) == (outer as usize)
    const block = context.temp_allocator.alloc(8, 8).unwrap()
    block.ptr.* = 7u8
    seen.* = block.ptr
    leak(block)
}

test "a task allocates from its own temp arena, emptied when it ends" {
    let seen = 0usize as &u8
    let same = true
    const outer = context.temp_allocator
    concurrent {
        scope.launch { __task_test_temp(&seen, outer, &same) }
    }
    assert_true(!same, "the task's temp allocator is its own")
    #if !runtime.release {
        assert_eq(seen.*, FREED_FILL, "the arena was overwritten when the task ended")
    }
}

fn __task_test_after(rounds: i32, v: i32) i32 {
    for _i in 0..rounds {
        let _y = yield_now()
    }
    return v
}

fn __task_test_fail_after(rounds: i32, v: i32) Result(i32, i32) {
    for _i in 0..rounds {
        let _y = yield_now()
    }
    return Err(v)
}

fn __task_test_ok_after(rounds: i32, v: i32) Result(i32, i32) {
    for _i in 0..rounds {
        let _y = yield_now()
    }
    return Ok(v)
}

test "select over tasks wins on the first to finish" {
    const got = concurrent {
        const slow = scope.spawn { __task_test_after(5, 1) }
        const fast = scope.spawn { __task_test_after(1, 2) }
        const which = select {
            on(&slow) { 10 }
            on(&fast) { 20 }
        }
        which + slow.await().unwrap() + fast.await().unwrap()
    }
    assert_eq(got, 23, "fast won; both still awaitable")
}

test "cancelling a task leaves its siblings running" {
    let rounds = 0
    const got = concurrent {
        const spinner = scope.spawn { __task_test_spin(&rounds) }
        const other = scope.spawn { __task_test_after(3, 7) }
        let _y = yield_now()
        spinner.cancel()
        let _seen = spinner.await()
        other.await().unwrap()
    }
    assert_eq(got, 7, "the sibling finished")
}

test "race returns the first result and cancels the rest" {
    let rounds = 0
    const got = concurrent {
        let tasks = list(2)
        tasks.push(scope.spawn { __task_test_spin(&rounds) })
        tasks.push(scope.spawn { __task_test_after(2, 42) })
        race(tasks).unwrap()
    }
    assert_eq(got, 42, "the finite task won; the spinner stopped")
}

test "race over two functions" {
    const got = concurrent {
        race({ __task_test_after(4, 1) }, { __task_test_after(1, 2) }).unwrap()
    }
    assert_eq(got, 2, "the faster one")
}

test "any skips failures and returns the first success" {
    const got = concurrent {
        let tasks = list(3)
        tasks.push(scope.spawn { __task_test_fail_after(1, 1) })
        tasks.push(scope.spawn { __task_test_ok_after(3, 5) })
        tasks.push(scope.spawn { __task_test_ok_after(6, 9) })
        any(tasks).unwrap()
    }
    assert_true(got.is_ok() and got.unwrap() == 5, "the first Ok")
}

test "any returns the last error when every task fails" {
    const got = concurrent {
        let tasks = list(2)
        tasks.push(scope.spawn { __task_test_fail_after(1, 1) })
        tasks.push(scope.spawn { __task_test_fail_after(3, 2) })
        any(tasks).unwrap()
    }
    assert_true(got.is_err() and got.unwrap_err() == 2, "the last to fail")
}

test "with_timeout returns null once the body outlasts it" {
    const r = with_timeout(milliseconds(10)) { sleep(seconds(10)).await().is_ok() }
    assert_true(r.is_none(), "the timer won")
}

test "with_timeout returns the body's value when the body finishes first" {
    const r: i32? = with_timeout(seconds(10)) { 42 }
    assert_eq(r.unwrap(), 42, "the body won")
}

fn __task_test_bounded(running: &i32, peak: &i32) {
    running.* = running.* + 1
    if running.* > peak.* {
        peak.* = running.*
    }
    for _i in 0usize..3usize {
        let _y = yield_now()
    }
    running.* = running.* -1
}

fn __task_test_hold(open: &bool) {
    while open.* {
        let _y = yield_now()
    }
}

fn __task_test_launch_note(s: &Scope, open: &bool, noted: &bool) {
    s.launch { __task_test_note(open, noted) }
}

fn __task_test_note(open: &bool, noted: &bool) {
    noted.* = open.*
}

type TaskTestToken = struct {
    released: &i32
    __unique: NoCopy
}

pub fn deinit(self: move TaskTestToken) {
    self.released.* = self.released.* + 1
    leak(self)
}

fn __task_test_token(released: &i32) TaskTestToken {
    return .{ released = released, __unique = no_copy() }
}

test "a scope never runs more tasks than max_concurrency" {
    let running = 0
    let peak = 0
    concurrent(max_concurrency = 3) {
        for _i in 0usize..10usize {
            scope.launch { __task_test_bounded(&running, &peak) }
        }
    }
    assert_eq(running, 0, "every task finished")
    assert_eq(peak, 3, "three ran at once, never more")
}

test "a starter parks while the scope is full and resumes once a task finishes" {
    let trace: List(i32) = list(3)
    defer trace.deinit()
    concurrent(max_concurrency = 1) {
        scope.launch {
            let _y = yield_now()
            trace.push(1)
        }
        scope.launch { trace.push(3) }
        trace.push(2)
    }
    assert_eq(trace.len, 3usize, "every step ran")
    assert_eq(trace[0], 1, "the first task finished before the second started")
    assert_eq(trace[1], 2, "the starter resumed")
    assert_eq(trace[2], 3, "then the second task ran")
}

test "a cancelled starter stops parking, and its task waits in line" {
    let open = true
    let noted = false
    concurrent(max_concurrency = 2) {
        scope.launch { __task_test_hold(&open) }
        const t = scope.spawn { __task_test_launch_note(scope, &open, &noted) }
        let _a = yield_now()
        t.cancel()
        let _t = t.await()
        let _b = yield_now()
        open = false
    }
    assert_true(noted, "the task ran once its starter finished, before the holder did")
}

test "lazy tasks started together run at most max_concurrency at a time" {
    let running = 0
    let peak = 0
    const sum: i32 = concurrent(Start.Lazy, max_concurrency = 10) {
        let tasks: List(Task(i32)) = list(100)
        for _i in 0usize..100usize {
            tasks.push(scope.spawn {
                __task_test_bounded(&running, &peak)
                1
            })
        }
        for &t in tasks {
            t.start()
        }
        let total = 0
        for t in tasks.drain() {
            total = total + t.await().unwrap()
        }
        free_tasks(tasks)
        total
    }
    assert_eq(sum, 100, "every task ran")
    assert_eq(peak, 10, "ten ran at once, never more")
}

test "a value moved into each task from a loop is released by that task" {
    let released = 0
    concurrent {
        for _i in 0usize..5usize {
            const token = __task_test_token(&released)
            scope.launch(token) { t => release(t) }
        }
    }
    assert_eq(released, 5, "each launched task released its token")
    const got: i32 = concurrent {
        const t = scope.spawn(__task_test_token(&released)) { t =>
            release(t)
            7
        }
        t.await().unwrap()
    }
    assert_eq(got, 7, "the spawned task's result")
    assert_eq(released, 6, "the spawned task released its token")
}

test "a task started once its scope is cancelled never runs" {
    let ran = false
    let released = 0
    const got = concurrent {
        scope.cancel()
        scope.launch(__task_test_token(&released)) { t => leak(t) }
        const t = scope.spawn { __task_test_mark(&ran) }
        t.await()
    }
    assert_true(got.is_err(), "the spawned task awaits as Cancelled")
    assert_true(!ran, "the spawned body never ran")
    assert_eq(released, 1, "the launched body never ran, and its value was released")
}

test "a lazy task cancelled before it starts is skipped" {
    let ran = false
    const got = concurrent(Start.Lazy) {
        const t = scope.spawn { __task_test_mark(&ran) }
        t.cancel()
        t.await()
    }
    assert_true(got.is_err(), "it awaits as Cancelled")
    assert_true(!ran, "its body never ran")
}

test "cancelling a scope skips its queued tasks" {
    let open = true
    let ran = false
    let skipped = false
    concurrent {
        const inner = scope.spawn { __task_test_queue_then_cancel(&open, &ran) }
        let _y = yield_now()
        open = false
        skipped = inner.await().unwrap()
    }
    assert_true(skipped, "the queued task awaited as Cancelled")
    assert_true(!ran, "and never ran")
}

fn __task_test_queue_then_cancel(open: &bool, ran: &bool) bool {
    return concurrent(Start.Lazy, max_concurrency = 1) {
        scope.launch { __task_test_hold(open) }
        const queued = scope.spawn { __task_test_mark(ran) }
        queued.start()
        scope.cancel()
        queued.await().is_err()
    }
}
