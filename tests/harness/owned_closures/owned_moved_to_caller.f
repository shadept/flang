//! TEST: owned_moved_to_caller
//! EXIT: 10

import std.option

type Box = struct {
    b: Option(owned fn() i32)
}

// An owned closure moved into the caller's storage carries its frame along.
fn stash(bx: &Box, body: owned fn() i32) {
    install(&bx.b, Some(move body))
}

pub fn main() i32 {
    let bx: Box
    stash(&bx) { 10i32 }
    let b: owned fn() i32 = replace(&bx.b, null).unwrap()
    const r: i32 = b()
    b.deinit()
    return r
}
