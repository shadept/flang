//! TEST: owned_outside_bound
//! COMPILE-ERROR: E2168 `owned` describes a bound
//! EXIT: 1

// `owned` is a bound kind: no value has the type `owned fn`.
type Holder = struct {
    f: owned fn() i32 // error E2168
}

pub fn main() i32 {
    return 0i32
}
