//! TEST: enum_void_payload_runs
//! EXIT: 0
//! STDOUT: built
//! STDOUT: built

// A void payload stores nothing, but the expression that makes it still runs, and a binding of it
// can be read back.

import std.io
import std.option

fn build() {
    println("built")
}

fn wrap(f: fn() $R) Option(R) {
    return Some(f())
}

pub fn main() i32 {
    const direct: Option(void) = Some(build())
    const generic: Option(void) = wrap(build)
    if direct.is_none() or generic.is_none() {
        return 1
    }
    generic.unwrap()
    return 0
}
