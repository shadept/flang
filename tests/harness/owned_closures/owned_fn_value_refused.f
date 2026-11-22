//! TEST: owned_fn_value_refused
//! COMPILE-ERROR: E2011
//! EXIT: 1

#intrinsic
pub fn deinit(self: move owned fn() $R) {}

#intrinsic
pub fn deinit(self: move owned fn($A) $R) {}

fn run(body: owned fn() i32) i32 {
    const r: i32 = body()
    body.deinit()
    return r
}

// Only a lambda written in the slot becomes an owned closure: a function value's frame is on the
// stack.
pub fn main() i32 {
    const f: fn() i32 = { => 1i32 }
    return run(f) // error E2011
}
