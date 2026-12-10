//! TEST: list_range_index
//! STDOUT: PASS

import std.collections.list
import std.io.print

pub fn main() i32 {
    let xs = list(4)
    defer xs.deinit()
    xs.push(10i32)
    xs.push(20)
    xs.push(30)
    xs.push(40)

    let tail = xs[1..]
    let sum = 0
    for v in tail {
        sum = sum + v
    }
    if sum != 90 {
        println("FAIL tail")
        return 1
    }

    let mid = xs[1..3]
    let sum2 = 0
    for v in mid {
        sum2 = sum2 + v
    }
    if sum2 != 50 {
        println("FAIL mid")
        return 1
    }

    println("PASS")
    return 0
}
