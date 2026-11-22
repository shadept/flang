//! TEST: owned_defers_by_scope
//! EXIT: 0
//! STDOUT: inner block
//! STDOUT: called
//! STDOUT: second
//! STDOUT: first

import std.io

#intrinsic
pub fn deinit(self: move owned fn() $R) {}

#intrinsic
pub fn deinit(self: move owned fn($A) $R) {}

// An inner block's defer runs when the block ends; the top scope's run at the release, last first.
fn run(body: owned fn()) {
    body()
    println("called")
    body.deinit()
}

pub fn main() i32 {
    run {
        defer println("first")
        if true {
            defer println("inner block")
        }
        defer println("second")
    }
    return 0
}
