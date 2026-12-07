//! TEST: lambda_bound_return_pins_result
//! EXIT: 0

// A generic result fixed only by the return of a trailing lambda in a bounded `$F` slot is inferred
// at the call, so the unannotated binding can be matched on at once.

import std.option

type Event = enum {
    Got(i32)
    Stop
}

type Arms(R) = struct {
    result: R?
    done: bool
}

fn first_arm(body: fn(&Arms($R))) R {
    let a = Arms(R) { result = null, done = false }
    body(&a)
    return a.result.unwrap()
}

fn arm(self: &Arms($R), value: i32, handler: $F) where F: fn(i32) R {
    if !self.done {
        install(&self.result, Some(handler(value)))
        self.done = true
    }
}

pub fn main() i32 {
    const e = first_arm { on =>
        on.arm(41) { Event.Got(it) }
    }
    return e match {
        Got(n) => n - 41
        Stop => 1
    }
}
