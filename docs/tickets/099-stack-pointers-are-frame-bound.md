---
type: language
created: 2026-08-27
linear: SH-69
requires: [RFC-048]
relates: [RFC-005, RFC-033, RFC-045, RFC-050]
---

# RFC-099: Stack pointers are frame-bound

## Summary

A pointer into a call frame cannot outlive the block it points into. A pointer into the heap or
into static storage goes anywhere, and whether it dangles stays the programmer's responsibility
(spec 3.6).

The compiler tells the two apart where the pointer is made, never by tracking memory: `&place` on
a local is a stack pointer. From there RFC-048's frame-bound rules apply unchanged: a stack pointer
is not returned from its frame (E2166) and not stored where it outlives its block (E2167). The
signature says where a pointer may go with the mode FLang already has: a parameter that keeps or
returns its pointer is `move`, and every other parameter only uses it for the duration of the call.

There are no lifetime annotations and no inference across functions. Every check reads one
function body and the signatures it calls.

The first draft of this RFC declared stack-only types and bindings (`#stack`, after C#'s
`ref struct` and `scoped`). That is withdrawn: what needs restricting is the pointer, and a value
holding one is restricted by derivation, as a value holding a borrowing closure already is
(RFC-048).

## Motivation

All three of these compile today and read freed stack memory:

```flang
fn dangle() &i32 {
    let x = 7i32
    return &x                    // pointer into a dead frame
}

fn keep(out: &List(&i32)) {
    let y = 9i32
    out.push(&y)                 // stored in the caller's list, dead on return
}

fn view() u8[] {
    let arr = [1u8, 2u8, 3u8]
    return arr[0..3]             // a slice is a pointer too
}
```

RFC-048 closed this for closures: a closure that captures by reference is frame-bound, and the
checker keeps it inside the block it borrows. It made references leaves, so a `&T` is never
frame-bound and these three are unchecked (spec 7.3, RFC-048 "Frame-bound values"). Leaves were
chosen so that a container holding an `Allocator`, which reaches its vtable through a reference,
would not become frame-bound. This RFC keeps that property by deciding frame-boundness per value,
from where its pointers came, instead of per type.

A second gain is aliasing. When stack pointers cannot be stored, every alias of a local during a
call is visible in the calling frame: an argument path, a capture, or a value derived from one. The
caller-side overlap check that SH-158 adds then covers stack storage completely instead of only
the aliases it happens to see.

## Design

### Pointers never own

Unchanged, and stated because the rest depends on it. A pointer never owns the value it points to
(RFC-050). Ownership moves only through `move T` on a non-pointer `T`. `ptr.*` reads a copy, so it
is refused for a non-copyable `T` (E2124), and `move ptr.*` is refused (E2125). `move` on a pointer
parameter (below) keeps the pointer, never the value behind it.

### Pointer-carrying values have a home

RFC-048 gives each frame-bound value a **home**: the innermost block among the bindings it borrows.
This RFC extends homes from closures to every value that carries a pointer: `&T`, `T[]`, `String`,
`fn(...)` values, and any aggregate holding one. "References are leaves" is removed. A value whose
pointers all lead to the heap or to static storage has no home and goes anywhere.

Where a pointer's home comes from:

| Pointer | Home |
| --- | --- |
| `&place` or `place[a..b]`, the place rooted at a local binding | that binding's block |
| the same, rooted at a by-value parameter | the function's top block (the parameter's own slot) |
| `&GLOBAL`, a string literal, a named function | none |
| read from a parameter or a context field | the parameter list: the caller lent it |
| a call result, a context rebind's value | see "Calls", below |
| a binding | the innermost home among everything assigned or stored into it (RFC-048) |
| an aggregate | the innermost home among its parts (RFC-048) |

A value read through a pointer belongs to wherever that pointer leads, not to the pointer: a
`String` field read out of `p.*` has the home of what was stored there, not the home of `p`.

### The rules

RFC-048's rules apply to every value with a home, with no change in wording:

- It is not returned while its home is a block of the function body (E2166).
- It is not stored where it outlives its home (E2167): assigned into a place rooted outside that
  block, used to initialize a binding of an enclosing block, or handed to a call that keeps it in
  storage rooted outside that block (see "Calls").
- It does not initialize a module-level binding.

The roots of stores are read as RFC-048 reads them ("Roots").

### Parameters: `move` means kept

A parameter without `move` lends its pointer for the duration of the call. Inside the callee:

- the parameter itself, and any pointer formed from its address (`&p.field`, `p[a..b]`), has the
  function's top block as home. The callee may read and write through it and pass it to other
  calls, but may not return it or store it;
- values read through it have the parameter list as home: they are the caller's, and the callee
  may return them or store them where the caller's other arguments lead.

A `move` parameter keeps its pointer: the parameter and pointers formed from it have the parameter
list as home, so the callee may return it or store it in storage reached through its other
arguments.

```flang
fn first(xs: &List($T)) &T { return xs.get_ref(0) }   // a pointer read through xs: allowed
fn self_ref(b: &Builder) &Builder { return b }        // E2166: b is only lent
fn chain(b: move &Builder) &Builder { return b }      // kept, so returned
```

On a copyable value `move` copies (spec 3.2), so a caller passing a pointer to a `move` parameter
keeps its own copy. Only signatures change; call sites do not. E2130, which refuses `move &T`
today because a reference owns nothing, is lifted: `move` on a pointer says the pointer is kept,
not that its target is owned.

### Calls

The caller derives everything from the signature it calls:

- **A call result** has the innermost home among: the homes of the arguments filling `move`
  parameters, and the homes of the values reachable through every argument. An argument filling a
  parameter without `move` contributes what it points to, not itself: `lx.next()` with
  `next(self: &Lexer)` has the home of what `lx` holds, not `lx`'s block, because `next` cannot
  return its `self`.
- **A store through a call.** An argument filling a `move` parameter may be stored in storage the
  call's other `&` arguments reach, so E2167 compares its home with their roots: `outer.push(&y)`
  is refused when `outer` is rooted outside `y`'s block. An argument filling a parameter without
  `move` is never stored, so it is never compared. This narrows RFC-048's rule, which counts every
  argument of a call with a `&` argument rooted outside (`kept.contains(f)` would be refused); the
  narrowing applies to closures as well.
- **A context rebind** is a call for this purpose: the value of `context(f = v) { ... }` has the
  innermost home among the body's value and the rebound values, since code in the body read the
  fields as values lent to it.

The allocator chain the first draft needed `#stack` for is now derived:

```flang
let backing = [0u8; 8192]
let fba = fixed_buffer_allocator(backing)   // keeps `buf: move u8[]`: home is backing's block
const scratch = fba.allocator()            // `self: move &FixedBuffer`: home is fba's block
let handles = list(0, &scratch)            // keeps `allocator: move &Allocator`
return handles                             // E2166: handles' home is the function body
```

The same `list(0, &global_allocator)` has no home and returns freely.

### Function values and `#foreign`

A function type's pointer parameters are lent unless declared `move`, so a callback cannot keep what
it is handed. A lambda body is checked as a function whose parameters are lent, as RFC-048 already
does for frame-bound parameters. A named function converts to a function type whose modes match,
as today (spec 7.3).

`#foreign` functions are trusted: passing a stack pointer to C code that keeps it is the
programmer's responsibility, as the rest of the FFI boundary is.

### Casts

A cast is unchecked, as in RFC-048: a pointer cast to another pointer type, or to an integer and
back where allowed, loses its home. This is the escape hatch, and it is visible in the source.

## What this covers

- Returning or storing a pointer into the current frame, directly or inside any value: the three
  examples in Motivation become E2166, E2167 and E2166.
- Frame-bound allocators, cursors over local arrays, slices of local buffers, and task handles
  pointing into a scope's bookkeeping, all by derivation. RFC-005's uses of `#stack` on `Task` and
  `Scope` become derived homes (to be confirmed against RFC-005 D3, open question 5).
- Every alias of a local during a call is visible to the caller (SH-158).

## Not covered

- **Heap pointers dangle.** `return xs.get_ref(0)` after `xs.deinit()`, or a view kept past
  `sb.deinit()`, is accepted: a container's elements live on the heap, so their pointers have no
  home. This is the line the RFC draws, deliberately (spec 3.6).
- **Aliasing through heap and static storage.** A by-value parameter can still change under the
  callee through a heap or global alias (SH-158's residue).
- **Pointers into a frame through a cast**, and pointers handed to `#foreign` code.

## Cost

The RFC-048 walk runs today only for bindings of frame-bound types. With homes on every
pointer-carrying value it runs on most bindings of most functions: `String`, slices and `&T` are
everywhere. It is still one body at a time, a fixpoint where homes only grow (RFC-048). Measure on
the self-hosted compiler before accepting; the budget is open question 4.

Signatures change wherever a function keeps or returns a pointer parameter: the `std.iter`
adapters (they store their callback), `list` and the managed constructors (they store their
allocator), the allocator constructors, and builders that return `self`. The count needs the check
implemented; the stdlib's `push(self, value: move T)` already complies.

## Decisions

| # | Decision |
| --- | --- |
| 1 | The kind of a pointer is decided where it is made, from the syntax, never by tracking what memory it points into. |
| 2 | `move` on a parameter marks a pointer the callee keeps or returns. No other annotation exists. |
| 3 | A parameter without `move` cannot be returned, so a call result never borrows from a lent argument itself, only from what it points to (C# makes a struct method's `this` scoped by default for the same reason). |
| 4 | Heap and static pointers are unrestricted; their dangling stays the programmer's. |
| 5 | Stack-only types and bindings (`#stack`) are withdrawn. |

## Open questions

1. **Globals.** Storing a value with a home into a module-level binding is E2167. In a callee, a
   `move` parameter's home is the parameter list, so storing it into a global is always refused.
   Is there a real need (a registry of callbacks), or is the context the answer everywhere?
2. **Interior pointers through a lent `self`.** Decision 3 refuses `fn get(self: &SmallVec) &T`
   returning a pointer into an inline array field. Such a function must take `self: move &SmallVec`.
   Acceptable for the rare inline-storage type?
3. **Narrowing RFC-048's store rule for closures** (Calls): any existing code that relied on the
   broader rule to refuse a store?
4. **Compile-time budget** for running the walk on every pointer-carrying binding.
5. **RFC-005.** Confirm `Task` and `Scope` handles get the right homes from `launch` and `spawn`
   call results without any declaration.
6. **Diagnostics.** A refused return or store should name where the home came from
   ("`handles` holds `&scratch`, declared at line N"), since the chain can run through several
   bindings and calls.

## Sources

- RFC-048, "Frame-bound values" and "Roots"; spec 7.3.
- RFC-033 and spec 3.2, parameter modes; RFC-050, pointers never own.
- [C# 11 low-level struct improvements](https://learn.microsoft.com/en-us/dotnet/csharp/language-reference/proposals/csharp-11.0/low-level-struct-improvements):
  a struct method's `this` is `scoped` by default, so it cannot return a reference into itself.
- `docs/notes/csharp-ref-struct.md`, C#'s safe-context rules; `docs/notes/swift-hylo-ownership.md`,
  second-class references in Hylo and Swift.
