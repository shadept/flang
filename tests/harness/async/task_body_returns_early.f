//! TEST: task_body_returns_early
//! EXIT: 0
//! STDOUT: task reads message
//! STDOUT: body defer

import std.io
import std.task

// A scope body may return while its tasks run: its locals stay alive, and its defers wait, until
// the scope has joined them.
pub fn main() i32 {
    concurrent {
        const msg: String = "task reads message"
        defer println("body defer")
        scope.launch { println(msg) }
    }
    return 0
}
