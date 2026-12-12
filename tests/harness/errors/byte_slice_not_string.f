//! TEST: byte_slice_not_string
//! COMPILE-ERROR: E2011
//! EXIT: 1

// A byte slice never becomes a `String` implicitly: the conversion is an explicit `as String`.

import core.string

fn len_of(s: String) usize {
    return s.len
}

pub fn main() i32 {
    let b: u8[] = [104, 105]
    return len_of(b) as i32   // error[E2011]
}
