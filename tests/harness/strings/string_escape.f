//! TEST: string_escape
//! EXIT: 11
//! STDOUT: hello
//! STDOUT: world
import core.string

import std.io.print

pub fn main() i32 {
    let s = "hello\nworld"
    println(s)
    return s.len as i32
}
