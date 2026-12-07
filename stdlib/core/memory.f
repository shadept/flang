// Heap memory as an owned resource (RFC-043), and moving values through a single slot.
//
// An allocator hands out a `Memory` and takes one back; nothing else creates or ends one. A slice
// is only ever a borrow: `as_slice` lends a block as elements of any type.
//
// A value behind a reference is exchanged, never taken (RFC-050): `swap`, `replace`, `install`.
// Storage with slots that are legitimately empty, a container's spare capacity, is a `Buffer(T)`:
// indexing reaches a slot, and `take_slot`, `fill_slot` and `relocate` move a value as its bytes,
// so every transfer the ownership check cannot follow is one of these named calls.

import core.panic
import core.range
import core.rtti
import core.slice

import std.test

// `len` elements of `T` at `ptr`, owned by whoever holds the value. It is data, not an object: it
// has no `deinit`, so its holder releases the elements it keeps there and hands the block back to
// the allocator it came from. Treat `ptr` as private to this module.
pub type Buffer(T) = struct {
    ptr: &T
    len: usize
    __unique: NoCopy
}

// `len` bytes, the form an allocator hands out and takes back. The zero value, with a null `ptr`,
// was never allocated: it owns nothing and every allocator releases it as a no-op.
pub type Memory = Buffer(u8)

// Take ownership of `value` and release nothing. The end of every ownership chain: an allocator
// that has handed a block back to C, a region reclaiming a block it already owns, a handle whose
// resource left through a syscall.
#intrinsic
pub fn leak(value: move $T) {}

// Take ownership of `len` bytes at `ptr`: memory a foreign library handed over, or a block rebuilt
// from a pointer that was carried in its place.
pub fn from_raw(ptr: &u8, len: usize) Memory {
    return .{ ptr = ptr, len = len, __unique = no_copy() }
}

// The block that was never allocated: owns nothing, and every allocator releases it as a no-op.
pub fn unallocated() Memory {
    return .{ ptr = 0usize as &u8, len = 0, __unique = no_copy() }
}

// Whether `m` holds a block, rather than being `unallocated()`.
pub fn is_allocated(m: &Memory) bool {
    return m.ptr != 0usize as &u8
}

// The block as `len / size_of(T)` elements of `T`, borrowed for as long as `m` is. Elements past
// what the owner initialized are uninitialized.
//
// Panics when the block's address is not aligned to `align_of(T)`.
#allow(W2004)
pub fn as_slice(m: &Memory) $T[] {
    if size_of(T) == 0 or m.len == 0 {
        return slice_from_raw_parts(m.ptr as &T, 0)
    }
    if (m.ptr as usize) % align_of(T) != 0 {
        panic("memory: slice of a block not aligned to its element type")
    }
    return slice_from_raw_parts(m.ptr as &T, m.len / size_of(T))
}

// The block as storage for elements of `T`, as many as fit whole. Which slots hold a value is still
// the holder's to track.
pub fn typed(m: move Memory) Buffer($T) {
    const len = if size_of(T) == 0 { 0usize } else { m.len / size_of(T) }
    const out = Buffer(T) { ptr = m.ptr as &T, len = len, __unique = no_copy() }
    leak(m)
    return out
}

// The block `b` spans, as the bytes an allocator takes back.
pub fn untyped(b: move Buffer($T)) Memory {
    const out = from_raw(b.ptr as &u8, b.len * size_of(T))
    leak(b)
    return out
}

// Slot `i` of `b`. Which slots hold a value is the holder's to track.
//
// Panics when `i` is past the slots `b` spans. A zero-size `T` takes no storage, so every index is
// in range.
#inline
pub fn op_index_ref(b: &Buffer($T), i: usize) &T {
    if size_of(T) != 0 and i >= b.len {
        panic("buffer: index out of bounds")
    }
    return b.ptr + i
}

// Slots `r.start` up to `r.end` of `b`. Which slots hold a value is the holder's to track.
//
// Panics when the range is reversed or reaches past the slots `b` spans. A zero-size `T` takes no
// storage, so every range is in reach.
pub fn op_index(b: &Buffer($T), r: Range(usize)) T[] {
    if r.start > r.end or (size_of(T) != 0 and r.end > b.len) {
        panic("buffer: range out of bounds")
    }
    return slice_from_raw_parts(b.ptr + r.start, r.end - r.start)
}

// Moves the value out of slot `i` of `storage` and leaves the slot empty. The caller keeps track of
// which slots hold a value: taking from an empty one reads uninitialized memory.
#inline
pub fn take_slot(storage: &Buffer($T), i: usize) T {
    let out: T
    copy_to(bytes_at(&storage[i]), bytes_at(&out))
    return out
}

// Moves `value` into slot `i` of `storage`. The slot must be empty: whatever it held is
// overwritten, not released.
#inline
pub fn fill_slot(storage: &Buffer($T), i: usize, value: move T) {
    copy_to(bytes_at(&value), bytes_at(&storage[i]))
    leak(value)
}

// Moves the elements of `src` into the front of `dst` and leaves the source slots empty. The two
// may overlap, so it shifts elements within one block as well as between two.
//
// Panics when `dst` is shorter than `src`.
pub fn relocate(src: $T[], dst: T[]) {
    if dst.len < src.len {
        panic("relocate: destination shorter than source")
    }
    const n = src.len * size_of(T)
    move_to(slice_from_raw_parts(src.ptr as &u8, n), slice_from_raw_parts(dst.ptr as &u8, n))
}

// The bytes of the one `T` at `p`. A move is a copy of these that leaves the source unread.
fn bytes_at(p: &$T) u8[] {
    return slice_from_raw_parts(p as &u8, size_of(T))
}

// =============================================================================
// Slots
// =============================================================================

// Exchanges the values in two slots. `&move` says the values leave their storage, so an owning `T`
// swaps with no copy and no second owner; the caller keeps both slots, each holding the other's
// value.
pub fn swap(a: &move $T, b: &move T) {
    let tmp = move a.*
    a.* = move b.*
    b.* = move tmp
}

// Puts `value` into the slot and hands back what was there. The caller names what goes in, so an
// owning type is never left holding a zeroed stand-in.
pub fn replace(slot: &move $T, value: move T) T {
    let old = move slot.*
    slot.* = move value
    return old
}

// Puts `value` into the slot and releases what was there: the assign-over-a-live-value the language
// refuses on its own (E2126), with the release the refusal is about.
pub fn install(slot: &move $T, value: move T) {
    let old = replace(slot, value)
    release(old)
}

test "a slice counts whole elements of the block" {
    let words = [0u32; 4]
    const slots: u32[] = words
    const m = from_raw(slots.ptr as &u8, 16)
    const xs: u32[] = m.as_slice()
    assert_eq(xs.len, 4 as usize, "sixteen bytes are four u32")
    const bytes: u8[] = m.as_slice()
    assert_eq(bytes.len, 16 as usize, "and sixteen u8")
    leak(m)
}

test "the unallocated block is an empty slice" {
    let m = unallocated()
    const xs: u64[] = m.as_slice()
    assert_eq(xs.len, 0 as usize, "nothing to slice")
    leak(m)
}
