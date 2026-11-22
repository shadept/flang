//! TEST: frame_bound_try_return
//! COMPILE-ERROR: E2166 borrows `k`
//! EXIT: 1

import std.result

// `?` returns its operand's error, which here is a closure borrowing a parameter's slot.
fn pick(k: i32) Result(i32, fn() i32) {
    const r: Result(i32, fn() i32) = Err({ => k })
    const v: i32 = r? // error E2166
    return Ok(v)
}

pub fn main() i32 {
    return pick(1i32) match {
        Ok(v) => v
        Err(f) => f()
    }
}
