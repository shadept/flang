//! TEST: aggregate_payload_binds_by_reference
//! STDOUT: 1
//! STDOUT: 2
//! STDOUT: 7
//! EXIT: 0

import std.collections.list
import std.io.print
import std.option

type Holder = enum {
    Empty
    Items(List(i32))
}

// A payload binding names the scrutinee's own storage, so `&xs` is a pointer into the enum rather
// than into a copy that dies with this frame.
fn items_of(h: &Holder) &List(i32)? {
    return h.* match { Items(xs) => Some(&xs), else => null }
}

// Writing through the binding reaches the scrutinee.
fn push_seven(h: &Holder) {
    h.* match {
        Items(xs) => xs.push(7)
        else => {}
    }
}

pub fn main() i32 {
    let xs = list(4)
    xs.push(1)
    let h = Holder.Items(move xs)

    const got = items_of(&h)
    if got.is_none() {
        return 1
    }
    got.unwrap().push(2)
    push_seven(&h)

    const items = items_of(&h).unwrap()
    for i in 0..items.len {
        println(items[i])
    }
    return 0
}
