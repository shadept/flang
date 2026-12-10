//! TEST: reference_basic
//! EXIT: 42

pub fn main() i32 {
    let x = 42
    let ptr = &x
    let value = ptr.*
    return value
}
