//! TEST: deref_assign
//! EXIT: 99

pub fn main() i32 {
    let x = 42
    let ptr = &x
    ptr.* = 99
    return x
}
