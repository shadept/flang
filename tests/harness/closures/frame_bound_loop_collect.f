//! TEST: frame_bound_loop_collect
//! COMPILE-ERROR: E2167 borrows `v`
//! EXIT: 1

import std.collections.list

// A closure borrowing a loop binding cannot be stored in a list that outlives the iteration.
pub fn main() i32 {
    let fs: List(fn() i32) = list(4)
    defer fs.deinit()
    for i in 0..3 {
        const v = i * 10
        fs.push({ => v }) // error E2167
    }
    return 0
}
