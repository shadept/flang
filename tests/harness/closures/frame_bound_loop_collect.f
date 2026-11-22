//! TEST: frame_bound_loop_collect
//! COMPILE-ERROR: E2167 borrows `v`
//! EXIT: 1

import std.collections.list

// A closure borrowing a loop binding cannot be stored in a list that outlives the iteration.
pub fn main() i32 {
    let fs: List(fn() i32) = list(4)
    defer fs.deinit()
    for i in 0i32..3i32 {
        const v: i32 = i * 10i32
        fs.push({ => v }) // error E2167
    }
    return 0
}
