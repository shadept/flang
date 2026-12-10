//! TEST: scoped_helper_copies_all
//! EXIT: 12

type Pad = struct {
    base: i32
}

fn snap(self: &Pad, f: move $F) i32 where F: #scoped fn() i32 {
    const r = f()
    release(f)
    return r + self.base
}

// With a receiver that is no owned body's parameter, a scoped closure copies every capture: the
// helper's locals end when it returns.
fn helper(pad: &Pad) i32 {
    let n = 5
    const r = pad.snap { n + 7 }
    n = 0
    return r
}

pub fn main() i32 {
    let pad = Pad { base = 0 }
    return helper(&pad)
}
