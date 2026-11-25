//! TEST: owned_bound_needs_move
//! COMPILE-ERROR: E2168 declare it `move`
//! EXIT: 1

// The callee holds an owned closure by value, so its parameter is declared `move`.
fn run(body: $F) i32 where F: owned fn() i32 { // error E2168
    return body()
}

pub fn main() i32 {
    return run { 3i32 }
}
