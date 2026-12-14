//! TEST: local_fn_shadows_module_fn
//! EXIT: 0
//! STDOUT: 2
//! STDOUT: 3
//! STDOUT: 101

import std.io.print

// A function-valued parameter or local shadows a module function of the same name in call position.

fn stop(x: i32) i32 {
    return x + 100
}

fn run(stop: fn(i32) i32) i32 {
    return stop(1)
}

pub fn main() i32 {
    println(run { it + 1 })
    const stop = { x: i32 => x + 2 }
    println(stop(1))
    println(outer())
    return 0
}

fn outer() i32 {
    return stop(1)
}
