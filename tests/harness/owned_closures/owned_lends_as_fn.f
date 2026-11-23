//! TEST: owned_lends_as_fn
//! EXIT: 12

fn apply(f: fn(i32) i32, x: i32) i32 {
    return f(x)
}

// An owned closure lends itself through a reference where a plain function value is expected; its
// owner still releases it.
fn run(body: move $F) i32 where F: owned fn(i32) i32 {
    const r: i32 = apply(&body, 5i32)
    body.deinit()
    return r
}

pub fn main() i32 {
    const k: i32 = 7i32
    return run { it + k }
}
