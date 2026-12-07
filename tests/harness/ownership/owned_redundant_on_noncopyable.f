//! TEST: owned_redundant_on_noncopyable
//! COMPILE-WARNING: W2007 changes nothing
//! EXIT: 0

type Handle = struct {
    owned fd: i32
}

// A field of a non-copyable type already makes its struct non-copyable, so `owned` adds nothing.
// A type parameter field is not redundant: without `owned` the struct copies when `T` does.
type Pair(T) = struct {
    owned first: Handle            // warning W2007
    owned second: T
}

pub fn main() i32 {
    let p = Pair(i32) { first = Handle { fd = 1 }, second = 2 }
    leak(p)
    return 0
}
