//! TEST: owned_on_bound
//! COMPILE-ERROR: E2168 not a bound
//! EXIT: 1

// `owned` describes a parameter's type, not a bound on a type parameter.
fn run(f: $F) where F: owned fn() {} // error E2168

pub fn main() i32 {
    return 0
}
