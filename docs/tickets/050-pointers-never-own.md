---
type: language
created: 2026-12-07
linear: SH-132
relates: [RFC-005, RFC-028, RFC-031, RFC-033, RFC-043]
---

# RFC-050: Pointers never own

## Summary

Ownership belongs to values, never to pointers. A type owns something because it is non-copyable,
and a pointer inside it is only how it reaches what it owns. Two rules follow:

1. **`owned` never marks a reference.** A field whose type holds a reference (`&T`, `&T?`, a slice)
   cannot be `owned`. A type that needs a pointer and an obligation holds the pointer plainly and
   takes a `NoCopy` field, or owns its storage through a `Buffer`.
2. **No ownership enters or leaves storage through a pointer.** Through a reference, a value is
   exchanged (`replace`, `swap`, `install`), never taken out leaving the slot empty, and never put
   into a slot that holds nothing. The one exception is the array storage in `core.memory`.

The stdlib gains a typed owned array, `Buffer(T)`, and `Memory` becomes its type-erased form:

```flang
// core.memory
pub type Buffer(T) = struct { ... }    // `len` live elements of `T`; deinit releases each, then frees
pub type Memory = Buffer(u8)           // what an allocator hands out
```

## Motivation

`owned` on a pointer promised something the checker never delivered. It does two jobs today:

- **It makes the type non-copyable.** This part works, and is all the checker tracks.
- **It lets the declaring module `move` a value out through the pointer** (E2125, E2127). The move
  does not mark anything dead (spec §3.2: "trusted rather than tracked"). The code stays correct
  only because each author balances the books by hand with `leak`.

Library authors were forced into it: an `owned` field was the only way to be non-copyable (even
`NoCopy` is `owned __marker: ()`), and an `owned` pointer was the only way past E2125. So every
type that needed either one put ownership on a pointer, and in three of the four cases the
annotation describes the ownership wrongly:

- **`Rc`, `Arc`** (`std/rc.f`): `retain` copies the `owned` pointer, so N handles each "own" the
  same block. The count owns it, not any handle.
- **`Task`** (`std/task.f`): `__result` points into a slot in the scope's arena. The task does not
  own that storage, and a result nobody awaits is never released.
- **Channel waiters** (`std/channel.f`): `SendWaiter.value` points at a local in the sender's frame.
  The receiver moves the value out (`move w.value.*`, and with no `move` keyword at all in
  `s.buffer.push_back(w.value.*)`), and the sender cancels its own obligation with `leak(value)`.
  `SendArm` holds `value: T` and also `waiter.value = &a.value`, two claims on one value; the
  checker would accept releasing it through either.
- **`Channel`** itself is a single owner, but `deinit` copies the whole `ChannelState` onto the
  stack (`let state = move self.__state.*`) only to get past the checker.

Pointers alias. A value cannot be owned twice if pointers are never allowed to own it at all.

## Design

### Owners are values

- **A value owns what its non-copyable fields own.** Non-copyability comes from an `owned` field of
  a type with no references in it (`owned fd: i32`, `owned __marker: ()`), from `NoCopy`, or from a
  `Buffer`/`Memory` field. The derived `copyable` bit (RFC-028) is unchanged.
- **A pointer is a borrow.** Copying one never creates an owner. `List(&T)` owns its buffer and no
  `T`; `List(T)` owns its buffer and every `T`; `List(Rc(T))` owns one count per element. A
  container owns exactly what its element type owns, and `release` (`core.deinit`) already behaves
  this way.
- **Aliasing stays the programmer's.** A pointer can outlive its target, as in C (§3.6). What this
  RFC removes is an alias that also claims ownership.

### `owned` never marks a reference

A field declared `owned` whose type holds a reference, directly or through a by-value field, is a
new error (**E21xx**, number assigned at implementation). Slices count: a slice is a pointer.

The fix the diagnostic suggests: hold the pointer as a plain field and add `__unique: NoCopy`, or
own the storage through a `Buffer`.

### Exchange, not transfer, through a pointer

- `move p.*`, `move p.field` and passing such a place to a `move` parameter are refused when `p` is a
  reference, in every module. The exemption for "a place reached through an `owned` or `Memory`
  field of a type the current module declares" (spec §3.2, E2125, E2127) is removed.
- Storing a non-copyable value through a reference with `=` is refused, as assigning over a live
  binding already is (E2126). `install(&slot, v)` releases the old value; `replace(&slot, v)` hands
  it back. Both already exist and go through `&move`, whose slot is never left empty (E2137).
- Copyable values read and write through pointers as today.

"Empty" becomes a value where code needs one. A slot that may or may not hold a `T` is a `T?`;
the other side takes with `replace(slot, None)` and gives with `replace(slot, Some(v))`. The slot
is always live, so the owner's binding stays visible to the checker, and releasing a leftover
`None` costs nothing.

### `Buffer(T)` and `Memory`

```flang
// core.memory
pub type Buffer(T) = struct {
    ptr: &T          // visible only inside core.memory
    len: usize       // elements
    __unique: NoCopy
}

pub type Memory = Buffer(u8)
```

- **`Buffer(T)` is `len` live elements.** `deinit` releases each through `release`, then frees the
  block. Borrowing is `as_slice(&b) T[]`.
- **`Memory` is `Buffer(u8)`.** Any bytes are a valid `u8` and releasing one does nothing, so a
  dropped `Memory` only frees its block, as today. The allocator interface is unchanged in shape:
  `alloc(...) Memory?`, `dealloc(move Memory)`.
- **The pointer is private to `core.memory`.** Outside it, storage is reached through `as_slice`.
  `OwnedString.view` reading `self.mem.ptr` (`std/string.f`) goes through the slice instead.
- **Conversions:**

  | From | To | Rule |
  | --- | --- | --- |
  | `Buffer(T)` | `Memory` | only for copyable `T`; otherwise the elements' releases would be lost |
  | `Memory` | `Buffer(T)` | trusted: the caller asserts the bytes are initialised `T`s |
  | `Buffer(T)` / `Memory` | `T[]` / `u8[]` | a borrow |
  | `&T` + length | `Buffer(T)` | trusted: `from_raw`, rebuilding an owner from a pointer |

- **Containers with spare capacity** (`List`, `Dict`, `Deque`, `StringBuilder`) hold a `Memory` and
  track which slots are live. Element moves into and out of that storage go through trusted
  `core.memory` functions over a `Memory` (taking slot `i`, filling slot `i`) instead of a `move`
  through a pointer. This is the array exception in rule 2: only array storage has slots that are
  legitimately empty.
- **`OwnedString`** becomes `{ text: Buffer(u8), allocator }`: an owned array of bytes, the text
  plus its terminator.

### Shared ownership is the escape hatch

The checker tracks single ownership. `Rc` and `Arc` exist to provide shared ownership on top of
it, so by definition they cannot be checked, and no rule should pretend to check them. The design
makes their escape explicit and local:

- `rc(v)` builds a one-element `Buffer(RcInner(T))` and gives it up as a raw pointer (`leak`).
- A handle holds that pointer plainly, plus `NoCopy`. It owns one count, not the block.
- The last handle out rebuilds the buffer from the pointer (`from_raw`) and drops it, which releases
  the value and frees the block.

Nothing moves through a pointer. The only trusted step is rebuilding an owner from a pointer,
which `from_raw` already is.

### Channel and Task

- **`Channel`** owns its state as a one-element `Buffer(ChannelState(T))`. The block keeps a fixed
  address for waiters and `&Channel` users, and `deinit` drops the buffer. No trusted code.
- **Waiters** point at a `T?` slot instead of a `T`. A receiver takes from a waiting sender with
  `replace(w.value, None)`; a sender gives to a waiting receiver with `replace(r.slot, Some(v))`.
  Neither side calls `leak` on a value, and the handoff stays zero-copy apart from the tag.
- **`SendArm`** owns `value: T?`; its waiter only points at it. One claim per value.
- **`Task`** results live in a `result: T?` the scope owns. `await` takes with `replace`, and when
  the scope ends it releases whatever is left, so a result nobody awaited is no longer dropped
  unreleased.

### What remains trusted

- `core.memory`: `leak`, `from_raw`, `Memory` to `Buffer(T)`, the slot functions over `Memory`, and
  the `&move` slot behind `replace` / `swap` / `install`.
- `Rc` / `Arc`: rebuilding the owner when the last count goes.
- Nothing else. Each remaining trusted operation is a named function call, so `git grep` finds every
  unchecked transfer.

### Error codes

- **New:** `owned` on a field that holds a reference.
- **Changed:** E2125 and E2127 lose the `owned`/`Memory` field exemption. E2126 extends to a store
  through a reference.
- E2124, E2131, E2133, E2137 are unchanged.

## Migration

| Site | Today | After |
| --- | --- | --- |
| `core.memory` | `Memory { owned ptr: &u8, len }` | `Buffer(T)`; `type Memory = Buffer(u8)` |
| `UnmanagedList`, `UnmanagedDict`, `UnmanagedDeque` | `owned mem: Memory` | `mem: Memory` (`owned` was already redundant) |
| `OrderedDict`, `StringBuilder` | `Memory` field, moves through it | `core.memory` slot functions |
| `OwnedString` | `mem: Memory`, reads `mem.ptr` | `text: Buffer(u8)` |
| `Rc`, `Arc` | `owned __inner: &RcInner(T)` | `__inner: &RcInner(T)`, `NoCopy`, `from_raw` at the end |
| `Channel` | `owned __state: &ChannelState(T)` | `__state: Buffer(ChannelState(T))` |
| `SendWaiter`, `RecvWaiter` | `owned value/slot: &T` | `value/slot: &T?` |
| `SendArm` | `value: T` plus a waiter claiming it | `value: T?`, waiter points at it |
| `Task` | `owned __result: &T` | `__result: &T?` into a scope-owned slot, released at scope end |
| harness tests with `owned x: &T` | 8 files | rewritten to `NoCopy` or `Buffer` |

The seed rule applies: the new error and the removed exemption land in the compiler and are
promoted before the stdlib stops relying on the exemption. The order is: add `Buffer` and the
`core.memory` slot functions; move the stdlib onto them; then turn on the new error and remove the
exemption.

## Alternatives

- **A built-in unsized array type** (`[T]` without a length, or a flexible array member). An owned
  dynamic array is `{ptr, len}` either way; the language version adds implicit slice decay and a new
  type kind across the checker, the self-hosted compiler and the seed. `Buffer(T)` in the library
  gives the same ownership.
- **One name for both forms** (`type Buffer = Buffer(u8)`): refused today, E2005 (a generic and a
  plain type cannot share a name). `Memory` keeps the allocator interface reading as it does.
- **Keep `owned` pointers and track them.** Following ownership through pointers is a borrow
  checker. The language chose single ownership of values with C-style borrows; this RFC makes the
  rules say that.
- **A core `destroy(p)` for `Rc` teardown.** Not needed: `from_raw` plus the buffer's own `deinit`
  covers it.

## Open questions

1. **Does `owned` survive on non-reference fields?** `owned fd: i32` and `owned __marker: ()` are
   resource handles with no pointer, and about 220 harness uses rely on the form. The draft keeps
   them. The alternative is removing the keyword, with `NoCopy` as the only source of
   non-copyability.
2. **`=` through a reference to a non-copyable value: refuse, or mean `install`?** The draft refuses,
   to match E2126. Meaning `install` would keep `list[i] = v` working for owning `T` without a call.
3. **Names of the `core.memory` slot functions** for containers with spare capacity.

## Bugs this fixes

Filed separately so they are tracked even if the design changes:

- `SendArm` holds two claims on the value it sends.
- A spawned task's result is never released when nobody awaits it.
