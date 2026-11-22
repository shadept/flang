//! TEST: frame_bound_outer_assign
//! COMPILE-ERROR: E2167 borrows `v`
//! EXIT: 1

// Assigning a closure to a binding of an enclosing block outlives what the closure borrows.
pub fn main() i32 {
    let f: fn() i32 = { => 0i32 }
    if true {
        const v: i32 = 7i32
        f = { => v } // error E2167
    }
    return f()
}
