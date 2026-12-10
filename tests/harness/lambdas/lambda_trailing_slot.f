//! TEST: lambda_trailing_slot
//! EXIT: 42

// RFC-039: a trailing lambda fills the last callable parameter, past defaulted ones before it, with
// defaulted ones after it, beside named arguments and other callables.

fn stepped(x: i32, step: i32 = 1, f: fn(i32) i32) i32 {
    return f(x + step)
}

fn scaled(x: i32, f: fn(i32) i32, scale: i32 = 2) i32 {
    return f(x) * scale
}

fn zero() i32 {
    return 0
}

fn both(f: fn() i32, g: fn() i32 = zero) i32 {
    return f() * 10 + g()
}

pub fn main() i32 {
    const a = stepped(1) { it * 2 }
    const b = scaled(3) { it + 1 }
    const c = scaled(x = 2) { it }
    const d = 1.scaled { x => x }
    const e = both({ => 1 }) { => 2 }
    return a + b + c + d + e + 12
}
