//! TEST: op_eq_basic
//! EXIT: 1

// Test op_eq for struct

type Point = struct {
    x: i32
}

pub fn op_eq(lhs: Point, rhs: Point) bool {
    return true
}

pub fn main() i32 {
    let a = Point { x = 1 }
    let b = Point { x = 2 }
    let result = a == b
    let code = if (result) { 1 } else { 0 }
    return code
}
