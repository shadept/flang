//! TEST: iter_ref_through_reference_local
//! EXIT: 6

import std.collections.dict
import std.collections.list
import std.option

pub fn main() i32 {
    let d = dict()
    let xs = list(3)
    xs.push(1)
    xs.push(2)
    xs.push(3)
    d.set("k", xs)

    // The local holds a reference to the stored list; iterating it by reference must borrow the
    // pointee, not the local's own address.
    let lst = d.get_ref("k").unwrap()
    let sum = 0
    for &x in lst {
        sum = sum + x.*
    }
    return sum
}
