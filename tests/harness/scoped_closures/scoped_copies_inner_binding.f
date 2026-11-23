//! TEST: scoped_copies_inner_binding
//! EXIT: 74

type Pad = struct {
    base: i32
}

fn snap(self: &Pad, f: move $F) i32 where F: #scoped fn() i32 {
    const r: i32 = f()
    release(f)
    return r + self.base
}

fn run(body: move $F) i32 where F: owned fn(&Pad) i32 {
    let pad: Pad = Pad { base = 0i32 }
    const r: i32 = body(&pad)
    body.deinit()
    return r
}

// A scoped closure copies a binding of a block nested in the owned body and borrows the rest: 330 =
// 100 + 110 + 120, read as an exit code modulo 256.
pub fn main() i32 {
    const k: i32 = 100i32
    return run { pad =>
        let total: i32 = 0i32
        for i in 0i32..3i32 {
            let v: i32 = i
            total = total + pad.snap { v * 10i32 + k }
        }
        total
    }
}
