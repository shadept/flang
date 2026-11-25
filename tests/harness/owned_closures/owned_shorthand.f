//! TEST: owned_shorthand
//! EXIT: 12

import core.deinit

// A parameter typed `owned fn` is a `move` parameter of a type parameter bounded by it.
fn run(body: owned fn(i32) $R) R {
    const r: R = body(5i32)
    release(body)
    return r
}

pub fn main() i32 {
    const k: i32 = 7i32
    return run { it + k }
}
