//! TEST: generics_identity_basic
//! EXIT: 42

pub fn identity(x: move $T) T {
    return x
}

pub fn main() i32 {
    let v = identity(42)
    return v
}
