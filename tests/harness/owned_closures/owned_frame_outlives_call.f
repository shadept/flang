//! TEST: owned_frame_outlives_call
//! EXIT: 109
//! STDOUT: body returned
//! STDOUT: 8
//! STDOUT: released

import std.io

type Later = struct {
    f: fn() i32
}

// An owned body's locals outlive its call: a closure it leaves behind reads them, and its top-scope
// defer runs at the release.
fn run(body: move $F) i32 where F: owned fn(&Later) i32 {
    let later = Later { f = { => 0 } }
    const r = body(&later)
    println("body returned")
    const late = later.f()
    body.deinit()
    println("released")
    return r * 100 + late
}

pub fn main() i32 {
    return run { l =>
        let count = 7
        defer println(count)
        l.f = { => count + 1 }
        count = count + 1
        1
    }
}
