//! TEST: scoped_shorthand
//! EXIT: 9

// A parameter typed `#scoped fn` is a `move` parameter of a type parameter bounded by it.
fn twice(f: #scoped fn() i32) i32 {
    return f() + f()
}

pub fn main() i32 {
    const x: i32 = 4i32
    return twice { x } + 1i32
}
