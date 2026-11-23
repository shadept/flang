//! TEST: owned_bound_named_refused
//! COMPILE-ERROR: E2134 not callable as `owned fn
//! EXIT: 1

// Only a lambda written in the slot satisfies an `owned` bound: a named function has no frame to
// own.
type Later = struct { v: i32 }

fn run_owned(body: move $F) R where F: owned fn(&Later) $R {
    let l = Later { v = 5 }
    return body(&l)
}

fn named(l: &Later) i32 {
    return l.v
}

pub fn main() i32 {
    return run_owned(named) // error E2134
}
