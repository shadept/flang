//! TEST: frame_bound_through_reference
//! COMPILE-ERROR: E2167 borrows `v`
//! EXIT: 1

import std.collections.list

// A store through a reference taken inside the loop reaches the list outside it.
pub fn main() i32 {
    let fs: List(fn() i32) = list(4)
    defer fs.deinit()
    for i in 0..3 {
        const v = i
        const p = &fs
        p.push({ => v }) // error E2167
    }
    return 0
}
