//! TEST: owned_fn_value_refused
//! COMPILE-ERROR: E2134 not callable as `owned fn
//! EXIT: 1

fn run(body: move $F) i32 where F: owned fn() i32 {
    const r: i32 = body()
    body.deinit()
    return r
}

// Only a lambda written in the slot becomes an owned closure: a function value's frame is on the
// stack.
pub fn main() i32 {
    const f: fn() i32 = { => 1i32 }
    return run(f) // error E2134
}
