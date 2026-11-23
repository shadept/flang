//! TEST: owned_bound_copy_refused
//! COMPILE-ERROR: E2124 cannot be copied
//! EXIT: 1

// A closure held through an `owned` bound cannot be copied: its frame has one owner.
type Later = struct { v: i32 }

fn twice(body: move $F) R where F: owned fn(&Later) $R {
    const b = body // error E2124
    let l = Later { v = 1 }
    return b(&l)
}

pub fn main() i32 {
    return twice { l => l.v }
}
