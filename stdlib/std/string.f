// TODO file doc

import core.string // explicit import for clarity

import std.allocator
import std.collections.list
import std.encoding.utf8
import std.option
import std.result
import std.string_builder
import std.string_reader
import std.test

// =============================================================================
// String stdlib functions
// =============================================================================

// **1. String manipulation (HIGH PRIORITY)**
// - `split()`, `trim()`, `find()`, `contains()`, `replace()`
// - `ends_with()` (commented out)
// - Substring search
// - Character classification (`is_digit`, `is_alpha`, `is_whitespace`)
// - String-to-integer parsing (`parse_int`)

pub fn find(s: String, c: char) usize? {
    let buf = [0u8; 4]
    const n = encode_char(c, buf as u8[])
    if n == 1 {
        for i in 0..s.len {
            if s[i] == buf[0] {
                return Some(i)
            }
        }
        return null
    }
    return find(s, from_c_string(buf.ptr, Some(n)))
}

pub fn find(s: String, needle: String) usize? {
    let h = s.as_raw_bytes()
    let n = needle.as_raw_bytes()

    if n.len == 0 {
        return Some(0)
    }
    if n.len > h.len {
        return null
    }

    // Build table
    // Would need to support dynamic stack allocated arrays
    let table = [0usize; 1024] // TODO support dynamic stack allocations and replace 1024 with n.len
    let j: usize = 0 // TODO handle multi statement inference
    for i in 1..n.len {
        loop {
            if n[i] == n[j] {
                j = j + 1
                table[i] = j
                break
            }
            if j == 0 {
                table[i] = 0
                break
            }
            j = table[j - 1]
        }
    }

    // Search
    j = 0
    for i in 0..h.len {
        loop {
            if h[i] == n[j] {
                j = j + 1
                if j == n.len {
                    return Some(i - n.len + 1)
                }
                break
            }
            if j == 0 {
                break
            }
            j = table[j - 1]
        }
    }

    return null
}

pub fn starts_with(s: String, prefix: String) bool {
    if (s.len < prefix.len) {
        return false
    }
    for i in 0..prefix.len {
        const i = i as usize
        if (s[i] != prefix[i]) {
            return false
        }
    }
    return true
}

pub fn rfind(s: String, c: char) usize? {
    let buf = [0u8; 4]
    const n = encode_char(c, buf as u8[])
    if n == 1 {
        let i: usize = s.len
        while i > 0 {
            i = i - 1
            if s[i] == buf[0] {
                return Some(i)
            }
        }
        return null
    }
    return rfind(s, from_c_string(buf.ptr, Some(n)))
}

pub fn rfind(s: String, needle: String) usize? {
    let h = s.as_raw_bytes()
    let n = needle.as_raw_bytes()

    if n.len == 0 {
        return Some(s.len)
    }
    if n.len > h.len {
        return null
    }

    // Reverse linear scan
    let i = h.len - n.len + 1
    while i != 0 {
        i = i - 1

        let found = true
        for j in 0..n.len {
            const j = j as usize
            if h[i + j] != n[j] {
                found = false
                break
            }
        }
        if found {
            return Some(i)
        }
    }
    return null
}

pub fn contains(s: String, needle: String) bool {
    return find(s, needle).is_some()
}

pub fn ends_with(s: String, suffix: String) bool {
    if s.len < suffix.len {
        return false
    }
    let h = s.as_raw_bytes()
    let n = suffix.as_raw_bytes()
    let start = s.len - suffix.len
    for i in 0..suffix.len {
        const i = i as usize
        if h[start + i] != n[i] {
            return false
        }
    }
    return true
}

fn is_ascii_whitespace(c: u8) bool {
    return c == 32 or c == 9 or c == 10 or c == 13
}

pub fn trim_start(s: String) String {
    let h = s.as_raw_bytes()
    let start: usize = 0
    while start < h.len and is_ascii_whitespace(h[start]) {
        start = start + 1
    }
    return .{ ptr = s.ptr + start, len = s.len - start }
}

pub fn trim_end(s: String) String {
    let h = s.as_raw_bytes()
    let end = h.len
    while end != 0 and is_ascii_whitespace(h[end - 1]) {
        end = end - 1
    }
    return .{ ptr = s.ptr, len = end }
}

pub fn trim(s: String) String {
    return trim_end(trim_start(s))
}

// =============================================================================
// Split
// =============================================================================
//
// Byte- and String-delimiter overloads. Byte form is declared first for the same
// overload-resolution reason documented above (char literals bind to an unconstrained type variable
// and tie with the String overload - first wins).

// Split a string by a byte delimiter. Returns a List of non-owning views.
//   split("a,b,c", ',')    → ["a", "b", "c"]
//   split("a,b,c", ',', 1) → ["a", "b,c"]
pub fn split(s: String, delimiter: u8, max: i32 = -1) List(String) {
    let result: List(String) = list(0)
    let start: usize = 0
    let splits: i32 = 0
    for i in 0..s.len {
        if s[i] == delimiter and (max < 0 or splits < max) {
            result.push(s[start..i])
            start = i + 1
            splits = splits + 1
        }
    }
    result.push(s[start..s.len])
    return result
}

// Split a string by a String delimiter. Returns a List of non-owning views. An empty delimiter is
// treated as "no split" - the result is one element.
//   split("a::b::c", "::")    → ["a", "b", "c"]
//   split("a::b::c", "::", 1) → ["a", "b::c"]
pub fn split(s: String, sep: String, max: i32 = -1) List(String) {
    let result: List(String) = list(0)
    if sep.len == 0 {
        result.push(s)
        return result
    }
    let start: usize = 0
    let i: usize = 0
    let splits: i32 = 0
    loop {
        if i + sep.len > s.len {
            break
        }
        if max >= 0 and splits >= max {
            break
        }
        let matched: bool = true
        for k in 0..sep.len {
            if s[i + k] != sep[k] {
                matched = false
                break
            }
        }
        if matched {
            result.push(s[start..i])
            start = i + sep.len
            i = start
            splits = splits + 1
            continue
        }
        i = i + 1
    }
    result.push(s[start..s.len])
    return result
}

// =============================================================================
// Char-overload count (find / rfind already declared above the String overloads)
// =============================================================================

pub fn count(s: String, c: char) usize {
    let buf = [0u8; 4]
    const n = encode_char(c, buf as u8[])
    if n == 1 {
        let total: usize = 0
        for i in 0..s.len {
            if s[i] == buf[0] {
                total = total + 1
            }
        }
        return total
    }
    return count(s, from_c_string(buf.ptr, Some(n)))
}

pub fn count(s: String, needle: String) usize {
    if needle.len == 0 {
        return 0
    }
    let total: usize = 0
    let i: usize = 0
    loop {
        if i + needle.len > s.len {
            break
        }
        const tail = s[i..s.len]
        const f = find(tail, needle)
        f match {
            Some(off) => {
                total = total + 1
                i = i + off + needle.len
            }
            None => break
        }
    }
    return total
}

// =============================================================================
// Prefix / suffix
// =============================================================================

// Returns the remainder after `prefix` if `s` starts with `prefix`, else null.
//   "core.option".strip_prefix("core.") -> Some("option")
//   "std.io".strip_prefix("core.")      -> None
pub fn strip_prefix(s: String, prefix: String) String? {
    if !s.starts_with(prefix) {
        return null
    }
    return Some(s[prefix.len..s.len])
}

pub fn strip_suffix(s: String, suffix: String) String? {
    if !s.ends_with(suffix) {
        return null
    }
    return Some(s[0..s.len - suffix.len])
}

// =============================================================================
// Bisect / classification
// =============================================================================

// Splits `s` into (left, right) at byte index `i`. `i` is clamped to s.len.
pub fn split_at(s: String, i: usize) (String, String) {
    let cut: usize = i
    if cut > s.len {
        cut = s.len
    }
    return (s[0..cut], s[cut..s.len])
}

pub fn is_ascii(s: String) bool {
    for i in 0..s.len {
        if s[i] >= 0x80 {
            return false
        }
    }
    return true
}

fn ascii_lower(b: u8) u8 {
    if b >= 'A' and b <= 'Z' {
        return b + 32
    }
    return b
}

pub fn eq_ignore_ascii_case(a: String, b: String) bool {
    if a.len != b.len {
        return false
    }
    for i in 0..a.len {
        if ascii_lower(a[i]) != ascii_lower(b[i]) {
            return false
        }
    }
    return true
}

// =============================================================================
// Lines iterator
// =============================================================================
//
// Yields each line of `s` as a non-owning String view. The trailing newline is stripped - both `\n`
// and `\r\n` produce the same line content. A final line without a trailing newline is still
// yielded.
//
//   for line in s.lines() { ... }

pub type Lines = struct {
    buf: u8[]
    pos: usize
    done: bool
}

pub fn lines(s: String) Lines {
    return .{ buf = s.as_raw_bytes(), pos = 0, done = false }
}

pub fn iter(self: &Lines) &Lines {
    return self
}

pub fn next(self: &Lines) String? {
    if self.done {
        return null
    }
    if self.pos > self.buf.len {
        return null
    }

    const start = self.pos
    let i: usize = start
    while i < self.buf.len and self.buf[i] != '\n' {
        i = i + 1
    }

    let line_end: usize = i
    // Strip trailing \r from CRLF.
    if line_end > start and self.buf[line_end - 1] == '\r' {
        line_end = line_end - 1
    }
    const line = from_c_string(self.buf.ptr + start, Some(line_end - start))

    if i >= self.buf.len {
        // Final segment without trailing \n. Yield once more only if non-empty; otherwise yield
        // empty and stop (so "a\n" yields just "a", "a" yields "a").
        self.done = true
        if start == self.buf.len {
            return null
        }
        return Some(line)
    }

    self.pos = i + 1
    return Some(line)
}

// =============================================================================
// OwnedString
// =============================================================================

// OwnedString - owning UTF-8 string
//
// Owns its buffer and frees it on `deinit`. Null-terminated for C FFI; `len` excludes the
// terminator. Fixed size, with no spare capacity: build strings with `StringBuilder`.
//
// The owning counterpart to [core.string.String]: `view()` is the text.
pub type OwnedString = struct {
    // The text and its terminator, exactly; the zero block for the empty zero value.
    mem: Memory
    allocator: &Allocator
}

// The text, without its terminator. Valid while the string is and is not given away.
pub fn view(self: OwnedString) String {
    if self.mem.len == 0 {
        return ""
    }
    return .{ ptr = self.mem.ptr, len = self.mem.len - 1 }
}

// The bytes `from_memory` refused, handed back for the caller to release.
pub type Utf8Error = struct {
    bytes: Memory
}

// The string whose text is the first `len` bytes of `mem`, a block from `allocator` that `deinit`
// gives back to. Takes ownership of `mem`. The terminator is written at `len`: a byte already there
// is overwritten, a block with no room is grown by one, and a larger block is shrunk to fit, or
// copied into one that does when the allocator cannot resize it.
//
// Fails when the text is not valid UTF-8, handing `mem` back inside the error. Panics when `len` is
// past the end of `mem`.
pub fn from_memory(
    mem: move Memory,
    len: usize,
    allocator: &Allocator,
) Result(OwnedString, Utf8Error) {
    if len > mem.len {
        panic("from_memory: length past the end of the block")
    }
    const bytes: u8[] = mem.as_slice()
    if !is_valid_utf8(bytes[..len]) {
        return Err(.{ bytes = move mem })
    }
    return Ok(from_memory_unsafe(mem, len, allocator))
}

// `from_memory` without the UTF-8 check: the caller guarantees the first `len` bytes of `mem` are
// valid UTF-8. Text that is not breaks every string operation that decodes it.
//
// Panics when `len` is past the end of `mem`.
pub fn from_memory_unsafe(mem: move Memory, len: usize, allocator: &Allocator) OwnedString {
    if len > mem.len {
        panic("from_memory: length past the end of the block")
    }
    const fits = mem.len == len + 1 or allocator.realloc(&mem, len + 1)
    if !fits {
        const exact = allocator.alloc(len + 1, align_of(u8))
            .expect("OwnedString.from_memory: allocation failed")
        const from: u8[] = mem.as_slice()
        const to: u8[] = exact.as_slice()
        copy_to(from[..len], to)
        allocator.dealloc(replace(&mem, exact))
    }
    const bytes: u8[] = mem.as_slice()
    bytes[len] = 0
    return .{ mem = move mem, allocator = allocator }
}

// An owned copy of a string view, one allocation of `s.len + 1` for the terminator.
//
// - `s`: the view to copy. An empty view still allocates its terminator byte.
// - `allocator`: allocates the buffer and is remembered on the result, so `deinit` returns the
//   memory to the same place. Null selects the global allocator.
//
// Returns an OwnedString the caller must `deinit()`. Panics if the allocation fails.
pub fn from_view(s: String, allocator: &Allocator = context.allocator) OwnedString {
    const buf = allocator.alloc(s.len + 1, align_of(u8))
        .expect("OwnedString.from_view: allocation failed")
    if s.len > 0 {
        copy_to(s.as_raw_bytes(), buf.as_slice())
    }
    return from_memory_unsafe(buf, s.len, allocator)
}

// Returns a copy of `s` in `arena`, null-terminated like a literal, valid until the arena is reset
// or deinited. Panics if the allocation fails.
pub fn copy_string(arena: &ArenaAllocator, s: String) String {
    let a = arena.allocator()
    const buf = a.alloc(s.len + 1, align_of(u8)).expect("copy_string: allocation failed")
    const out: u8[] = buf.as_slice()
    if s.len > 0 {
        copy_to(s.as_raw_bytes(), out)
    }
    out[s.len] = 0
    leak(buf)
    return .{ ptr = out.ptr, len = s.len }
}

// Frees the buffer. The binding is dead afterwards (RFC-033), so a second release is E2123 rather
// than a run-time no-op.
pub fn deinit(self: move OwnedString) {
    self.allocator.dealloc(self.mem)
}

// The element form: containers release their elements with an allocator in hand. The string frees
// through the allocator it remembers, so `allocator` is ignored.
pub fn deinit(self: move OwnedString, allocator: &Allocator) {
    self.deinit()
}

// An independent copy on `allocator`, or on the global allocator when null.
pub fn clone(self: &OwnedString, allocator: &Allocator = context.allocator) OwnedString {
    return from_view(self.view(), allocator)
}

// Declared rather than peeled: the catch-all `hash(val: $T)` takes an `OwnedString` as written and
// would hash the struct's bytes, not the text.
pub fn hash(s: OwnedString) usize {
    return hash(s.view())
}

pub fn op_eq(a: OwnedString, b: OwnedString) bool {
    return a.view() == b.view()
}

// A `String` probe finds an `OwnedString` key.
pub fn op_eq(a: OwnedString, b: String) bool {
    return a.view() == b
}

pub fn op_cmp(a: OwnedString, b: OwnedString) Ord {
    return a.view().op_cmp(b.view())
}

// =============================================================================
// Bytes Iterator
// =============================================================================

type Bytes = struct {
    buf: u8[]
    idx: usize
}

pub fn bytes(s: String) Bytes {
    // TODO fix String to Slice(u8) coersion
    const slice = s.as_raw_bytes()
    return .{ buf = slice, idx = 0 }
}

pub fn iter(b: &Bytes) Bytes {
    // TODO allow iter without reference
    return b.*
}

pub fn next(it: &Bytes) u8? {
    if (it.idx >= it.buf.len) {
        return null
    }

    const elem = it.buf[it.idx]
    it.idx = it.idx + 1
    return Some(elem)
}

// =============================================================================
// Chars Iterator
// =============================================================================

type Chars = struct {
    buf: u8[]
    idx: usize
}

pub fn chars(s: String) Chars {
    // TODO fix String to Slice(u8) coersion
    const slice = s.as_raw_bytes()
    return .{ buf = slice, idx = 0 }
}

pub fn iter(c: &Chars) Chars {
    return c.*
}

pub fn next(it: &Chars) char? {
    if (it.idx >= it.buf.len) {
        return null
    }

    const res = decode_char(it.buf[it.idx..])
    it.idx = it.idx + res.1
    return Some(res.0)
}

// =============================================================================
// Partition
// =============================================================================

// Split at the first occurrence of delimiter. Returns (before, after) as a tuple. No heap
// allocation. If delimiter not found, returns (s, "").
pub fn partition(s: String, delimiter: u8) (String, String) {
    for i in 0..s.len {
        if s[i] == delimiter {
            const before = s[0..i] as String
            const after = s[(i + 1)..s.len] as String
            return (before, after)
        }
    }
    return (s, "")
}

// Concatenates the views in `parts` with `sep` between them into a new owned string.
//
// - `allocator`: where the result is allocated. Null is the global allocator.
pub fn join(parts: String[], sep: String, allocator: &Allocator = context.allocator) OwnedString {
    let sb = string_builder(0, allocator)
    defer sb.deinit()
    for i in 0..parts.len {
        if i > 0 {
            sb.append(sep)
        }
        sb.append(parts[i])
    }
    return sb.to_string()
}

test "copy_string copies into the arena, null-terminated" {
    let arena = arena_allocator(context.allocator)
    defer arena.deinit()
    let src = from_view("name")
    const copy = arena.copy_string(src.view())
    src.deinit()
    assert_eq(copy, "name", "the copy outlives its source")
    assert_eq((copy.ptr + 4usize).*, 0u8, "and ends in a null byte")
    assert_eq(arena.copy_string("").len, 0 as usize, "an empty string copies to an empty string")
}

test "from_memory adopts valid text and writes its terminator over a byte already there" {
    let a = context.allocator
    const block = a.alloc(4, 1).unwrap()
    const b: u8[] = block.as_slice()
    copy_to("abc".as_raw_bytes(), b)
    b[3] = 0
    const s = from_memory(block, 3, a).unwrap()
    assert_eq(s.view(), "abc", "the trailing NUL is the terminator, not text")
    s.deinit()
}

test "from_memory grows an exact block by its terminator" {
    let a = context.allocator
    const block = a.alloc(2, 1).unwrap()
    const b: u8[] = block.as_slice()
    copy_to("hi".as_raw_bytes(), b)
    const s = from_memory(block, 2, a).unwrap()
    assert_eq(s.view(), "hi", "the same text")
    s.deinit()
}

test "from_memory hands invalid UTF-8 back inside the error" {
    let a = context.allocator
    const block = a.alloc(2, 1).unwrap()
    const b: u8[] = block.as_slice()
    b[0] = 0xC3
    b[1] = 0x28
    from_memory(block, 2, a) match {
        Ok(s) => {
            s.deinit()
            assert_true(false, "0xC3 0x28 is not UTF-8")
        }
        Err(e) => a.dealloc(e.bytes)
    }
}
