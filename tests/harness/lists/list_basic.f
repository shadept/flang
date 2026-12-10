//! TEST: list_basic
//! EXIT: 15

import std.collections.list
import std.option

pub fn main() i32 {
    let list: List(i32)

    // Test push and len
    list.push(5)
    list.push(10)

    let len1 = list.len
    if (len1 != 2) {
        return 1
    }

    // Test get - op_index returns the element by value.
    let first = list[0]
    let second = list[1]

    // Test set
    list.set(0, 7)
    let updated = list[0]
    if (updated != 7) {
        return 2
    }

    // Test pop
    let popped = list.pop()
    let pop_val = unwrap_or(popped, 0)
    if (pop_val != 10) {
        return 3
    }

    let len2 = list.len
    if (len2 != 1) {
        return 4
    }

    // Clean up
    list.deinit()

    // first(5) + second(10) = 15
    return first + second
}
