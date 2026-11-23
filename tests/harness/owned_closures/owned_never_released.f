//! TEST: owned_never_released
//! COMPILE-WARNING: W2006 `body` is never released
//! EXIT: 3

// An owned closure is non-copyable: one left unreleased warns like any owned value.
fn run(body: move $F) i32 where F: owned fn() i32 {
    return body() // warning W2006
}

pub fn main() i32 {
    return run { 3i32 }
}
