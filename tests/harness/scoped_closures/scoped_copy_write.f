//! TEST: scoped_copy_write
//! COMPILE-ERROR: E2170 `n` is captured by copy
//! EXIT: 1

type Pad = struct {
    base: i32
}

fn snap(self: &Pad, f: move $F) i32 where F: #scoped fn() i32 {
    const r: i32 = f()
    release(f)
    return r + self.base
}

// A closure writes nothing it holds by copy: its creator would never see the write.
fn helper(pad: &Pad) i32 {
    let n: i32 = 5i32
    return pad.snap {
        n = 6i32 // error E2170
        n
    }
}

pub fn main() i32 {
    let pad: Pad = Pad { base = 0i32 }
    return helper(&pad)
}
