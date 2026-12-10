//! TEST: format_nested_values
//! EXIT: 0
//! STDOUT: Pair(P(1,2), P(3,4))

// One `format` reaching another through the generic append: the inner type's impl is found from the
// outer impl's body.

import std.io.print
import std.io.writer
import std.string
import std.string_builder

type Point = struct {
    x: i32
    y: i32
}

type Pair = struct {
    a: Point
    b: Point
}

pub fn format(self: &Point, w: Writer, spec: String) {
    w.write_str("P(")
    self.x.format(w, "")
    w.write_str(",")
    self.y.format(w, "")
    w.write_str(")")
}

pub fn format(self: &Pair, w: Writer, spec: String) {
    w.write_str("Pair(")
    self.a.format(w, "")
    w.write_str(", ")
    self.b.format(w, "")
    w.write_str(")")
}

pub fn main() i32 {
    let p = Pair { a = Point { x = 1, y = 2 }, b = Point { x = 3, y = 4 } }
    const s = $"{p}"
    defer s.deinit()
    println(s.view())
    return 0
}
