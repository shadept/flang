//! TEST: owned_never_released
//! COMPILE-WARNING: W2006 `body` is never released
//! EXIT: 3

#intrinsic
pub fn deinit(self: move owned fn() $R) {}

#intrinsic
pub fn deinit(self: move owned fn($A) $R) {}

// An owned closure is non-copyable: one left unreleased warns like any owned value.
fn run(body: owned fn() i32) i32 {
    return body() // warning W2006
}

pub fn main() i32 {
    return run { 3i32 }
}
