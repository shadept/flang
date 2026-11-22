//! TEST: frame_bound_allowed
//! EXIT: 39

import std.collections.iter
import std.collections.list

// Borrowing closures stay usable where their lifetime is known: called at once, kept in the block,
// or capturing nothing.
fn evens(xs: &List(i32)) FilterIter(SliceIterator(i32)) {
    return xs.iter().filter { it % 2i32 == 0i32 }
}

fn pass_on(f: fn() i32) fn() i32 {
    return f
}

pub fn main() i32 {
    let xs: List(i32) = list(4)
    defer xs.deinit()
    xs.push(2i32)
    xs.push(3i32)
    xs.push(4i32)
    let total: i32 = 0i32
    xs.each { total = total + it }
    const floor: i32 = 2i32
    const big = xs.iter().filter { it > floor }
    for x in big {
        total = total + x
    }
    for x in evens(&xs) {
        total = total + x
    }
    const seven: i32 = 7i32
    const g: fn() i32 = pass_on({ => seven })
    let fs: List(fn() i32) = list(2)
    defer fs.deinit()
    fs.push(g)
    for &f in fs {
        total = total + f.* ()
    }
    return total + 10i32
}
