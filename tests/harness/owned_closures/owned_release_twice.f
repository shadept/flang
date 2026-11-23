//! TEST: owned_release_twice
//! COMPILE-ERROR: E2123
//! EXIT: 1

// Releasing consumes the closure: a second release is a use after move.
fn run(body: move $F) where F: owned fn() {
    body.deinit()
    body.deinit() // error E2123
}

pub fn main() i32 {
    run {}
    return 0
}
