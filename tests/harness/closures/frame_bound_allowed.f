//! TEST: frame_bound_allowed
//! EXIT: 39

import std.collections.iter
import std.collections.list

// Borrowing closures stay usable where their lifetime is known: called at once, kept in the block,
// or capturing nothing.
fn evens(xs: &List(i32)) FilterIter(SliceIterator(i32)) {
    return xs.iter().filter { it % 2 == 0 }
}

fn pass_on(f: fn() i32) fn() i32 {
    return f
}

pub fn main() i32 {
    let xs = list(4)
    defer xs.deinit()
    xs.push(2)
    xs.push(3)
    xs.push(4)
    let total = 0
    xs.each { total = total + it }
    const floor = 2
    const big = xs.iter().filter { it > floor }
    for x in big {
        total = total + x
    }
    for x in evens(&xs) {
        total = total + x
    }
    const seven = 7
    const g = pass_on({ => seven })
    let fs = list(2)
    defer fs.deinit()
    fs.push(g)
    for &f in fs {
        total = total + f.* ()
    }
    return total + 10
}
