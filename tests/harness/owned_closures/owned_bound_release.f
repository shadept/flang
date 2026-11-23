//! TEST: owned_bound_release
//! EXIT: 16

// A lambda in an `owned` bound slot keeps its frame, and releasing it runs its top-scope defers.
type Later = struct { v: i32 }

#intrinsic
fn deinit(self: move $F) where F: owned fn($A) $R {}

fn run_owned(body: move $F) R where F: owned fn(&Later) $R {
    let l = Later { v = 5 }
    const r = body(&l)
    body.deinit()
    return r
}

pub fn main() i32 {
    let hits = 0
    const r = run_owned { l =>
        let x = l.v + 1
        defer hits = hits + 10
        x
    }
    return r + hits
}
