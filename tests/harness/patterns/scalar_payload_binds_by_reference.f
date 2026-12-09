//! TEST: scalar_payload_binds_by_reference
//! STDOUT: 9
//! STDOUT: 8
//! STDOUT: 7
//! STDOUT: 3
//! EXIT: 0

import std.io.print
import std.option

type Pair = struct {
    a: i32
    b: i32
}

// A scalar payload binding names the scrutinee's storage too, so `&v` points into the Option
// rather than into a copy that dies with this frame.
fn payload_of(o: &Option(i32)) &i32 {
    return o.* match {
        Some(v) => &v
        None => panic("empty")
    }
}

fn field_of(p: &Pair) &i32 {
    return p.* match { Pair { b, .. } => &b }
}

fn element_of(t: &(i32, i32)) &i32 {
    return t.* match { (_, y) => &y }
}

fn some_three() Option(i32) {
    return Some(3i32)
}

pub fn main() i32 {
    let o: Option(i32) = Some(1i32)
    payload_of(&o).* = 9i32
    println(o.unwrap())

    let p = Pair { a = 0i32, b = 1i32 }
    field_of(&p).* = 8i32
    println(p.b)

    let t: (i32, i32) = (0i32, 1i32)
    element_of(&t).* = 7i32
    println(t.1)

    // A temporary scrutinee has no storage to name: its binding is a copy.
    const three: i32 = some_three() match {
        Some(v) => v
        None => 0i32
    }
    println(three)
    return 0
}
