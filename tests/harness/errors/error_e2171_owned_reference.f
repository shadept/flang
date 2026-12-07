//! TEST: error_e2171_owned_reference
//! COMPILE-ERROR: E2171
//! EXIT: 1

// A reference only borrows, so `owned` on a field that holds one - directly or inside a by-value
// field - is refused.

type Window = struct {
    at: &i32
    len: usize
}

type Direct = struct {
    owned at: &i32                 // error E2171
}

type Nested = struct {
    owned view: Window             // error E2171
}

type Slice = struct {
    owned items: i32[]             // error E2171
}

pub fn main() i32 {
    return 0
}
