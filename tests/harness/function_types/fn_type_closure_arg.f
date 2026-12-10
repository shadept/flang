//! TEST: fn_type_closure_arg
//! EXIT: 42

// A capturing closure converts to a `fn` parameter (RFC-037): the callee is compiled once and
// calls it through the `{ code, env }` pair, reading and writing the captures in place.

fn apply(x: i32, f: fn(i32) i32) i32 {
    return f(x)
}

fn both(x: i32, a: fn(i32) i32, b: fn(i32) i32) i32 {
    return a(x) + b(x)
}

fn twice(x: i32) i32 {
    return x * 2
}

pub fn main() i32 {
    let off = 10
    let count = 0
    const a = apply(1) { it + off }
    const b = apply(1, { it + off })
    const c = both(3, twice) {
        count = count + 1
        it
    }
    off = 20
    const d = apply(1) { it + off }
    return a + b + c + d + count - 11
}
