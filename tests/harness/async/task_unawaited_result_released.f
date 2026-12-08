//! TEST: task_unawaited_result_released
//! EXIT: 2

import std.result
import std.task

type Token = struct {
    released: &i32
    __unique: NoCopy
}

pub fn deinit(self: move Token) {
    self.released.* = self.released.* + 1
    leak(self)
}

fn token(released: &i32) Token {
    return Token { released = released, __unique = no_copy() }
}

// The scope owns each task's result: one nobody awaited is released when the scope ends, and one
// that was awaited is released by whoever took it.
pub fn main() i32 {
    let released: i32 = 0
    concurrent {
        const ignored: Task(Token) = scope.spawn { token(&released) }
        leak(ignored)
        const awaited: Task(Token) = scope.spawn { token(&released) }
        awaited.await().unwrap().deinit()
    }
    return released
}
