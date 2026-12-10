//! TEST: op_coalesce_some
//! EXIT: 10

// Test null-coalescing operator when Option has a value

import std.option

pub fn main() i32 {
    // Test with Some value - should return inner value, not fallback
    let a: i32? = Some(10)
    let fallback = 99
    let result = a ?? fallback
    return result
}
