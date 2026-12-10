//! TEST: frame_bound_return_chain
//! COMPILE-ERROR: E2166 borrows `k`
//! EXIT: 1

import std.collections.iter
import std.collections.list

// A lazy chain whose closure captures a parameter cannot be returned: the parameter's slot ends
// with the call.
fn multiples(xs: &List(i32), k: i32) FilterIter(SliceIterator(i32)) {
    return xs.iter().filter { it % k == 0 } // error E2166
}

pub fn main() i32 {
    let xs = list(4)
    defer xs.deinit()
    let n = 0
    for x in multiples(&xs, 2) {
        n = n + x
    }
    return n
}
