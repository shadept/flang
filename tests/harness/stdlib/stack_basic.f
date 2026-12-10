//! TEST: stack_basic
//! EXIT: 0

import std.collections.stack
import std.option

pub fn main() i32 {
    let s: Stack(i32) = stack(0)
    defer s.deinit()

    if !s.is_empty() {
        return 1
    }
    if s.pop().is_some() {
        return 2
    }
    if s.peek().is_some() {
        return 3
    }

    s.push(10)
    s.push(20)
    s.push(30)

    if s.len() != 3 {
        return 4
    }
    if s.peek().unwrap_or(0) != 30 {
        return 5
    }
    if s.len() != 3 {
        return 6
    }

    // peek_ref mutates the top in place
    s.peek_ref() match {
        Some(p) => p.* = 99
        None => return 7
    }
    if s.pop().unwrap_or(0) != 99 {
        return 8
    }
    if s.pop().unwrap_or(0) != 20 {
        return 9
    }
    if s.pop().unwrap_or(0) != 10 {
        return 10
    }
    if !s.is_empty() {
        return 11
    }

    // clear preserves the buffer so subsequent pushes reuse it
    s.push(1)
    s.push(2)
    s.clear()
    if !s.is_empty() {
        return 12
    }
    s.push(7)
    if s.pop().unwrap_or(0) != 7 {
        return 13
    }

    // as_slice walks bottom-to-top
    s.push(1)
    s.push(2)
    s.push(3)
    let view = s.as_slice()
    if view.len != 3 {
        return 14
    }
    if view[0] != 1 {
        return 15
    }
    if view[2] != 3 {
        return 16
    }

    return 0
}
