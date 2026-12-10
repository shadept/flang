//! TEST: bool_no_integer_widening
//! COMPILE-ERROR: E2002
//! EXIT: 1

// A bool never widens to an integer: the conversion is an explicit `as`.

fn inc(x: i32) i32 {
    return x + 1
}

pub fn main() i32 {
    return inc(true)   // error[E2002]
}
