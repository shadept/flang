//! TEST: scoped_copy_not_copyable
//! COMPILE-ERROR: E2169 `s` is captured by copy
//! EXIT: 1

import std.string

type Pad = struct {
    base: i32
}

fn snap(self: &Pad, f: move $F) i32 where F: #scoped fn() i32 {
    const r: i32 = f()
    release(f)
    return r + self.base
}

// A copy is a duplicate, so a non-copyable binding that must be copied cannot be captured.
fn helper(pad: &Pad) i32 {
    let s: OwnedString = from_view("x")
    defer s.deinit()
    return pad.snap { s.view().len as i32 } // error E2169
}

pub fn main() i32 {
    let pad: Pad = Pad { base = 0i32 }
    return helper(&pad)
}
