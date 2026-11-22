//! TEST: task_loop_binding_copied
//! EXIT: 30

import std.channel
import std.result
import std.task

// A task started in a loop copies the loop body's bindings: each runs after its iteration has ended
// and still sees that iteration's value.
pub fn main() i32 {
    let results: Channel(i32) = channel(3)
    concurrent {
        for i in 0i32..3i32 {
            const v: i32 = i * 10i32
            scope.launch {
                let _sent: Result((), TrySendError(i32)) = results.try_send(v)
            }
        }
    }
    let sum: i32 = 0i32
    for _k in 0i32..3i32 {
        sum = sum + (results.try_recv() ?? 0i32)
    }
    results.deinit()
    return sum
}
