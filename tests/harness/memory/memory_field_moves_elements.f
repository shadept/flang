//! TEST: memory_field_moves_elements
//! EXIT: 3

// A type that keeps its storage in a `Buffer` field moves non-copyable elements into its slots, out
// of them, and along them with `relocate`, which leaves the slots it vacates empty.

import std.allocator
import std.option
import std.string

type Ring = struct {
    mem: Buffer(OwnedString)
    len: usize
}

fn drop_front(self: &Ring) {
    let first: OwnedString = take_slot(&self.mem, 0)
    first.deinit()
    relocate(self.mem[1..self.len], self.mem[0..self.len - 1])
    self.len = self.len - 1
}

pub fn main() i32 {
    const a = context.allocator
    const block: Memory = a.alloc(3 * size_of(OwnedString), align_of(OwnedString)).unwrap()
    let r = Ring { mem = typed(block), len = 3 }
    fill_slot(&r.mem, 0, from_view("a"))
    fill_slot(&r.mem, 1, from_view("bb"))
    fill_slot(&r.mem, 2, from_view("ccc"))
    drop_front(&r)
    let x: OwnedString = take_slot(&r.mem, 0)
    let y: OwnedString = take_slot(&r.mem, 1)
    const n = (x.view().len + y.view().len) as i32 - 2
    x.deinit()
    y.deinit()
    a.dealloc(untyped(r.mem))
    return n
}
