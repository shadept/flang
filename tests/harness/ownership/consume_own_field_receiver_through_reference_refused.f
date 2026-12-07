//! TEST: consume_own_field_receiver_through_reference_refused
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

// The receiver form is refused the same way: `b.h.close()` would consume a field of a lent box.
fn empty_into(b: &Box) i32 {
    return b.h.close() // error E2131
}

pub fn main() i32 {
    let b = Box { h = Handle { fd = 7 } }
    return empty_into(&b)
}
