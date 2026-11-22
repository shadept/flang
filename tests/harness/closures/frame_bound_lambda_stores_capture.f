//! TEST: frame_bound_lambda_stores_capture
//! COMPILE-ERROR: E2167 borrows `c`
//! EXIT: 1

import std.collections.list

// A lambda cannot store its parameter into a binding it captures: its caller cannot see that
// binding.
pub fn main() i32 {
    let fs: List(fn() i32) = list(4)
    defer fs.deinit()
    const add: fn(fn() i32) = { c: fn() i32 => fs.push(c) } // error E2167
    add({ => 1i32 })
    return 0
}
