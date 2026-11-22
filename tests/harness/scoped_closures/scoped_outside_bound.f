//! TEST: scoped_outside_bound
//! COMPILE-ERROR: E2168 describes a bound
//! EXIT: 1

// `#scoped` lives on a bound, where the callee holds the closure by value and so can copy it.
fn run(f: #scoped fn() i32) i32 { // error E2168
    return f()
}

pub fn main() i32 {
    return run { 1i32 }
}
