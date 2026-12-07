---
type: language
created: 2026-12-07
linear: SH-136
relates: [RFC-005, RFC-028, RFC-031, RFC-033, RFC-043]
---

# RFC-050: Pointers never own

**Deviations.** `spec.md` governs. Where the shipped design differs from the text below:

- The new error is E2171.
- `Buffer(T)` has no `deinit`: it is data, not an object. Its holder releases the elements it
  keeps and hands the block back to its allocator, as `Memory` holders already did.
- The checker trusts no module. `take_slot`, `fill_slot` and `relocate` move a value as its bytes
  (a byte copy, then `leak`), so `core.memory` needs no exemption. They take a `&Buffer($T)`;
  containers hold typed storage (`Buffer(T)`) and reach a slot by indexing it, `b[i]`.
- `Buffer.ptr` is private by convention only. `OwnedString` keeps `mem: Memory`, and converting a
  `Buffer(T)` of non-copyable `T` to `Memory` (`untyped`) is not refused.
- `&T?` reads as `Option(&T)`, so a pointer to an optional slot is written `&Option(T)`.

## Summary

Today an `owned` pointer field lets its declaring module `move` a value out through the pointer,
and the checker does not mark the source dead (spec §3.2). Each of these moves is balanced by a
`leak` written by hand on the owner the checker still treats as live. `Rc`, `Arc`, `Task`,
`Channel` and the channel waiters all depend on this.

This RFC removes the untracked move, so only values own and pointers only borrow:

1. **`owned` cannot mark a reference.** A field whose type holds a reference (`&T`, `&T?`, a
   slice) cannot be `owned` (new error). A type that needs a pointer and is non-copyable holds the
   pointer as a plain field and adds a `NoCopy` field, or owns its storage through a `Buffer`.
2. **Through a reference, values are exchanged, never taken or put.** `move p.*` and its
   keyword-free form through a `move` parameter are refused for every module (E2125 and E2127
   lose their `owned`/`Memory` exemption), and `=` of a non-copyable value through a reference is
   refused (E2126). Code uses `replace`, `swap` or `install` instead, which never leave a slot
   empty (E2137). A slot that may be empty has type `T?`. The one exception is array storage in
   `core.memory`, reached through named trusted functions.

The stdlib gains a typed owned array, `Buffer(T)`, and `Memory` becomes its type-erased form:

```flang
// core.memory
pub type Buffer(T) = struct { ... }    // `len` live elements of `T`; deinit releases each, then frees
pub type Memory = Buffer(u8)           // what an allocator hands out
```

## Motivation

### What `owned` on a pointer field does today

An `owned` field has two effects in the checker, and only the first is tracked.

1. **The enclosing type is not copyable** (RFC-028). Binding, passing or returning a value of it
   moves it, and reusing the source is E2124. `owned p: &T` behaves here exactly like
   `owned fd: i32`.
2. **The declaring module may `move` out through it.** Inside the module that declares the type,
   `move` accepts a place reached through an `owned` or `Memory` field (`move self.__state.*`,
   `move (self.slots + i).*`), and so does a `move` parameter given that place with no keyword
   (spec §3.2 "What `move` may take"; E2125, E2127). Outside the module both are refused.

The second effect is unchecked by design. Spec §3.2: "Inside `owned` storage the module is trusted
rather than tracked: the move does not mark the slot dead, so reading it again is the module's own
error to avoid." After `let v = move p.*` the checker still treats `*p` as live. It does not
refuse a second `move p.*`, a read of `*p`, or the release that whoever owns the storage behind
`p` performs at scope end. The only thing between that and a double release is a `leak` call
written by hand on the binding that storage belongs to.

The first effect does not stop aliasing either. Non-copyability applies to the struct, not to the
pointer in it: `&T` is copyable, so a field read hands out a second pointer that the new value then
declares `owned` again. `Rc.retain` (`std/rc.f`) does exactly that, and it is intended:

```flang
return .{ __inner = self.__inner, __allocator = self.__allocator }   // N handles, one block
```

### Where the hand-placed `leak`s are

`std/channel.f` hands a value from a waiting sender to a receiver without copying it. The sender's
value stays in the sender's frame; the waiter points at it through an `owned` field:

```flang
type SendWaiter(T) = struct {
    coroutine: &Coroutine
    owned value: &T          // points at `value` in the sender's `await` frame
    ...
}
```

The receiver takes it in `try_recv`:

```flang
const v = move w.value.*                 // allowed: `owned` field, module std.channel
s.buffer.push_back(w.value.*)            // same move, through a `move` parameter, no keyword
```

Neither marks anything dead. The sender's `value` binding is still live as far as the checker
knows, so the sender cancels its own release by hand once it wakes, in `SendOp.await`:

```flang
Done => {
    leak(w)
    leak(value)        // the receiver took it; without this, `value` is released at scope end
    return Ok(())
}
```

The correctness of every handoff rests on the sender choosing the right branch: `leak(value)` on
`Done`, `move value` into the error on `Closed` and `Cancelled`. Get the status wrong, or forget
the `leak`, and the value is released twice, once by the receiver and once by the sender's scope.
The checker accepts every one of these mistakes. `RecvWaiter` has the mirror-image invariant:
`leak(received)` on `Closed` and `Cancelled`, where `received` was declared but never written.

The same pattern elsewhere:

- **`Rc`, `Arc`** (`std/rc.f`): N handles each hold the block as `owned`. What actually owns it is
  the count; `deinit` moves the value out only when the count reaches zero, and every handle ends
  with `leak(self)`.
- **`Task`** (`std/task.f`): `owned __result: &T` points at `slot.result` in a block the scope's
  arena holds. The task does not own that storage. `await` does `move self.__result.*` then
  `leak(self)`; a task that is never awaited never releases its result.
- **`SendArm`** (`std/channel.f`) holds `value: T`, and its waiter holds `value = &a.value` as
  `owned`. Two fields claim the same value, and the checker accepts releasing it through either.
- **`Channel`** has one owner, but `deinit` copies the whole `ChannelState` onto the stack
  (`let state = move self.__state.*`) only to get a binding the checker will let it release.

Authors reached for `owned` pointers because nothing else got past the checker: an `owned` field
was the only source of non-copyability (`NoCopy` is itself `owned __marker: ()`), and an `owned`
pointer was the only way past E2125.

### What the draft changes

The gap is a value leaving storage through a pointer while the storage's owner still counts it as
live. The draft removes that operation outside `core.memory` instead of trying to track it:

- **Through a reference, a value is exchanged, not taken.** `replace(&slot, v)` returns the old
  value and leaves `v` in the slot; `install` releases the old one; `swap` trades two. All three go
  through `&move`, which never leaves a slot empty (E2137). Each side ends with exactly one owned
  value, so no `leak` is needed to balance the books.
- **A slot that may be empty is a `T?`.** The channel handoff becomes
  `let v = replace(w.value, None)` on the receiver's side. The sender's binding is a `T?` that
  now holds `None`; at scope end it is released like any other value, and releasing `None` does
  nothing. The `Done` / `Closed` / `Cancelled` branches no longer need different cleanup.
- **Owners are values the checker already tracks.** `Channel` owns its state through a
  `Buffer(ChannelState(T))`, `Task` results sit in a scope-owned `T?`, and `Rc` / `Arc` hold a plain
  pointer plus `NoCopy`, rebuilding an owner with `from_raw` only when the count reaches zero.

What stays trusted is a short list of named `core.memory` functions (see "What remains trusted").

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

The checker tracks single ownership. `Rc` and `Arc` implement shared ownership on top of it: the
release point depends on a runtime count, which the checker cannot see. The design keeps that
unchecked step in one place per type:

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
