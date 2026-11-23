//! TEST: owned_bound_lend
//! EXIT: 6

// An owned closure lends itself to a plain `fn` parameter through a reference, and its owner still
// releases it.
type Later = struct { v: i32 }

#intrinsic
fn deinit(self: move $F) where F: owned fn($A) $R {}

fn apply(f: fn(&Later) i32) i32 {
    let l = Later { v = 3 }
    return f(&l)
}

fn lend(body: move $F) i32 where F: owned fn(&Later) i32 {
    const r = apply(&body)
    body.deinit()
    return r
}

pub fn main() i32 {
    return lend { l => l.v * 2 }
}
