//! TEST: owned_frame_outlives_call
//! EXIT: 109
//! STDOUT: body returned
//! STDOUT: 8
//! STDOUT: released

import std.io

#intrinsic
pub fn deinit(self: move owned fn($A) $R) {}

type Later = struct {
    f: fn() i32
}

// An owned body's locals outlive its call: a closure it leaves behind reads them, and its top-scope
// defer runs at the release.
fn run(body: owned fn(&Later) i32) i32 {
    let later: Later = Later { f = { => 0i32 } }
    const r: i32 = body(&later)
    println("body returned")
    const late: i32 = later.f()
    body.deinit()
    println("released")
    return r * 100i32 + late
}

pub fn main() i32 {
    return run { l =>
        let count: i32 = 7i32
        defer println(count)
        l.f = { => count + 1i32 }
        count = count + 1i32
        1i32
    }
}
