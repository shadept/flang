//! TEST: void_param_runs
//! EXIT: 0
//! STDOUT: built
//! STDOUT: built
//! STDOUT: built
//! STDOUT: built
//! STDOUT: built

// A void parameter takes no bytes, but its argument still runs, through a direct call, a generic
// one, a function value and a lambda, and the parameter can be handed on.

import std.io

fn build() {
    println("built")
}

fn count(u: void, n: i32) i32 {
    return n
}

fn forward(u: void, n: i32) i32 {
    return count(u, n)
}

fn ignore(v: $T) i32 {
    return 1
}

pub fn main() i32 {
    const direct: i32 = count(build(), 2)
    const generic: i32 = ignore(build())
    const f: fn(void, i32) i32 = count
    const through_value: i32 = f(build(), 3)
    const handed_on: i32 = forward(build(), 4)
    const g: fn(void) i32 = { u: void => 5 }
    const through_lambda: i32 = g(build())
    return direct + generic + through_value + handed_on + through_lambda - 15
}
