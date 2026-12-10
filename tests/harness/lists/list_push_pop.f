//! TEST: list_push_pop
//! EXIT: 12

import std.collections.list
import std.option

pub fn main() i32 {
    let list: List(i32)
    list.push(3)
    list.push(4)
    list.push(5)

    let a = list.get(0).unwrap_or(0)
    let b = list.get(1).unwrap_or(0)
    let c_opt = list.pop()
    let c = unwrap_or(c_opt, 0)

    list.deinit()

    return a + b + c
}
