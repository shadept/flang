//! TEST: error_missing_string_builder
//! COMPILE-ERROR: E2004 string interpolation needs `import std.string_builder`

// Interpolation builds its String with std.string_builder, so a module without that import gets one
// error at the literal.

pub fn main() i32 {
    const name = "x"
    const s = $"name = {name}" // error[E2004]
    return 0
}
