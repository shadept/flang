//! TEST: owned_call_after_release
//! COMPILE-ERROR: E2123 `body` was moved
//! EXIT: 1

// Calling a released owned closure is a use after move.
fn run(body: move $F) i32 where F: owned fn() i32 {
    body.deinit()
    return body() // error E2123
}

pub fn main() i32 {
    return run { 3i32 }
}
