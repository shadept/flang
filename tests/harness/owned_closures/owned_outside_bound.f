//! TEST: owned_outside_bound
//! COMPILE-ERROR: E2168 `owned` describes a bound
//! EXIT: 1

// `owned` is a bound kind: no value has the type `owned fn`.
fn run(body: owned fn() i32) i32 { // error E2168
    return body()
}

pub fn main() i32 {
    return run { 3i32 }
}
