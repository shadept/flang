//! TEST: scoped_copies_inner_binding
//! EXIT: 180

type Pad = struct {
    base: i32
}

fn snap(self: &Pad, f: move $F) i32 where F: #scoped fn() i32 {
    const r = f()
    release(f)
    return r + self.base
}

fn run(body: move $F) i32 where F: owned fn(&Pad) i32 {
    let pad = Pad { base = 0 }
    const r = body(&pad)
    body.deinit()
    return r
}

// A scoped closure copies a binding of a block nested in the owned body and borrows the rest: 180 =
// 50 + 60 + 70.
pub fn main() i32 {
    const k = 50
    return run { pad =>
        let total = 0
        for i in 0..3 {
            let v = i
            total = total + pad.snap { v * 10 + k }
        }
        total
    }
}
