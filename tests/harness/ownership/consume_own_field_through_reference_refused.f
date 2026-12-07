//! TEST: consume_own_field_through_reference_refused
//! COMPILE-ERROR: E2131
//! EXIT: 1

type Handle = struct {
    owned fd: i32
}

fn close(self: move Handle) i32 {
    return self.fd
}

type Box = struct {
    owned h: Handle
}

// A reference lends the box, not its fields: handing one to a `move` parameter is refused even in
// the module that declares the type.
fn empty_into(b: &Box) i32 {
    return close(b.h) // error E2131
}

pub fn main() i32 {
    let b = Box { h = Handle { fd = 7 } }
    return empty_into(&b)
}
