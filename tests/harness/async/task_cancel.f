//! TEST: task_cancel
//! EXIT: 0

// Cancelling a scope reaches its tasks and nested scopes, a cancelled task's defers run, and
// awaiting a task that finished cancelled reports Cancelled.

import std.result
import std.task

type Log = struct {
    cleaned: i32
    rounds: i32
    inner_saw: bool
}

fn worker(log: &Log) i32 {
    defer log.cleaned = log.cleaned + 1
    loop {
        yield_now() ?? return 1
        log.rounds = log.rounds + 1
    }
}

fn nested_watcher(log: &Log) bool {
    return concurrent {
        scope
            .spawn {
                loop {
                    yield_now() ?? break
                }
                log.inner_saw = context.job.is_cancelled()
                2i32
            }
            .await()
            .is_err()
    }
}

fn cancel_after_rounds(s: &Scope) i32 {
    for _i in 0i32..3i32 {
        let _y = yield_now()
    }
    s.cancel()
    return 4
}

pub fn main() i32 {
    let log: Log = Log { cleaned = 0, rounds = 0, inner_saw = false }
    const cancelled: bool = concurrent {
        const w: Task(i32) = scope.spawn { worker(&log) }
        const n: Task(bool) = scope.spawn { nested_watcher(&log) }
        const c: Task(i32) = scope.spawn { cancel_after_rounds(scope) }
        w.await().is_err() and n.await().is_err() and c.await().is_err()
    }
    if !cancelled {
        return 1
    }
    if log.cleaned != 1 {
        return 2
    }
    if log.rounds < 1 {
        return 3
    }
    if !log.inner_saw {
        return 4
    }
    if context.job.is_cancelled() {
        return 5
    }
    return 0
}
