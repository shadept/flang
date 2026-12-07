//! TEST: assign_through_reference_refused
//! COMPILE-ERROR: E2126
//! EXIT: 1

type FileHandle = struct {
    owned fd: i32
}

fn open(n: i32) FileHandle {
    return .{ fd = n }
}

// A store through a reference overwrites what the slot holds, so a non-copyable value goes in
// through `install` or `replace`; a copyable one is still stored with `=`.
fn reopen(slot: &FileHandle, count: &i32) {
    count.* = count.* + 1
    slot.* = open(9)               // error E2126
}

pub fn main() i32 {
    let h = open(1)
    let n: i32 = 0
    reopen(&h, &n)
    return n
}
