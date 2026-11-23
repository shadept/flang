//! TEST: owned_moved_to_caller
//! EXIT: 10

import std.option

type Box(F) = struct {
    b: Option(F)
}

// An owned closure moved into storage carries its frame along, and is released from there.
fn keep(body: move $F) i32 where F: owned fn() i32 {
    let bx: Box(F)
    install(&bx.b, Some(move body))
    let b = replace(&bx.b, null).unwrap()
    const r: i32 = b()
    b.deinit()
    bx.b.deinit()
    return r
}

pub fn main() i32 {
    return keep { 10i32 }
}
