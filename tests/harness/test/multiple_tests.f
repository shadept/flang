//! TEST: multiple_tests
//! EXIT: 0

import std.test

test "test one" {
    assert_true(true, "test one should pass")
}

test "test two" {
    let a: i32 = 42
    let b = 42
    assert_eq(a, b, "42 should equal 42")
}

test "test three" {
    let x: i32 = 10
    let y = 5
    let sum = x + y
    let expected = 15
    assert_eq(sum, expected, "10 + 5 should equal 15")
}

pub fn main() i32 {
    return 0
}
