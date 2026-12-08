---
type: language
created: 2026-12-08
linear: SH-149
relates: [RFC-009, RFC-024, RFC-040, RFC-049]
---

# RFC-051: Anonymous enums: `A | B` composes error types

## Summary

`?` returns early only when the operand's error type is exactly the function's (spec §5.3,
RFC-009), and nothing combines two error types. This RFC adds one type former:

```flang
fn total(t: Task(usize), src: &FileStream, buf: u8[]) Result(usize, IoError | Cancelled) {
    const n = t.await()?               // Cancelled widens into IoError | Cancelled
    const m = src.read(buf).await()?   // IoError widens into IoError | Cancelled
    return Ok(n + m)
}
```

1. **Errors are enums.** An error type is an enum. A struct used where an enum is expected counts
   as an enum with one variant, named after the type and carrying the value, so
   `Cancelled = struct {}` is an enum with the single variant `Cancelled`.
2. **`A | B` is an anonymous enum** whose variants are its members. It is structural: its members
   are flattened, deduplicated and sorted, so `A | B`, `B | A` and `(B | A) | A` are one type with
   one layout in every compilation unit.
3. **Widening is implicit.** A member, or an anonymous enum over a subset of the members, converts
   to the anonymous enum wherever one is expected. In a generic body the bound `where E: F` lets
   `E` widen to a union `F`, which is how `op_try` widens the error it returns, so `?` needs no
   conversion code.
4. **Matching is flat.** A pattern names a member (`Cancelled`, `IoError(e)`) or a member's own
   variant (`IoError.NotFound`, or `NotFound` where no other member has a variant of that name).

## Motivation

`Task(T).await()` returns `Result(T, Cancelled)` (SH-141), but most callers return
`Result(_, IoError)` or their own error type. The early return that should be the norm,
`t.await()?`, does not type-check, so every call site writes `.map_err(...)?` or
`?? return Err(IoError.Cancelled)`. The same happens wherever one module's errors cross into
another's: `ProcessError` and `IoError` in SH-143, and `any`, which returns
`Result(Result(T, E), Cancelled)` because it has no type for "an `E` or `Cancelled`".

The stdlib already works around it by copying `Cancelled` into each error enum: `IoError.Cancelled`,
`RecvError.Cancelled`, `SendError.Cancelled(T)`. Each copy is a variant that means the same thing as
`Cancelled` and has to be translated by hand where the types meet.

### Why not Zig's error sets or Rust's `From`

Zig merges error sets with `||` because a Zig error is a payload-less tag numbered across the whole
program. FLang errors carry data (`IoError.Other(errno)`, `SendError(T)` hands the value back) and
may own memory, and a program-wide numbering cannot survive separate compilation (spec §7.1.1).

Rust's `From` conversion in `?` works with payloads, but every combination needs a named wrapper
enum and a conversion per member: the boilerplate `thiserror` exists to generate. An anonymous enum
is that wrapper, written in the signature and built by the compiler.

## Design

### Errors are enums

Every type used as an error is treated as an enum. An enum is itself. A struct `S` counts as an enum
with one variant `S` whose payload is the struct's value. This is a reading, not a conversion: a
struct's layout and meaning do not change. It lets the rest of this RFC speak only of enums.

### The type

`A | B` is written in type position. Its members are named struct or enum types, or type parameters
that instantiate to one; references, slices, tuples, functions and primitives are not members (new
error).

Canonical form, computed before anything else looks at the type:

1. **Flatten.** A member that is itself an anonymous enum contributes its members.
2. **Deduplicate.** `A | A` is `A`.
3. **Sort** by the member's mangled name (spec §7.1.1), which is self-contained and the same in
   every compilation unit. A generic member sorts by its instantiated name (`SendError(i32)`).
4. **Collapse.** An anonymous enum of one member is that member.

Type identity is the canonical member list, so the permutations of a union are one type, and an
alias of one (`type AppError = IoError | Cancelled`, spec §2.3.1) is the same type. Under the
interned types of RFC-024, the canonical list is the interning key.

In a generic body, `E | Cancelled` is canonicalized per instantiation. With `E = Cancelled` it
collapses to `Cancelled`: an error that is `Cancelled` and a `Cancelled` are the same thing.

### Variants

An anonymous enum has one variant per member, named by the member's type name and carrying the
member's value: `IoError | Cancelled` has the variants `Cancelled(Cancelled)` and
`IoError(IoError)`. Construction is widening (below), never a variant call.

### Layout

A member's index is its position in the canonical list. The tag word (`i32`, the enum tag type of
spec §2.5) holds the member index in its top 16 bits and the member's own tag in its low 16 bits;
a struct member's own tag is 0. The payload area is a C union of the members' payload areas.

```c
struct IoError_or_Cancelled {
    int32_t tag;                 /* (member index << 16) | member's own tag */
    union { /* IoError's payloads */ int32_t Other; } p;
};
```

So one switch over the tag word covers every member's every variant, and the members keep their own
tags, which spec §2.5 lets FFI code depend on. A member whose own tags do not fit in 16 bits (a
naked enum with a value outside `i16`) cannot be a member (new error).

Tag values are not ABI. Renaming or moving a member type changes its mangled name, the sort order,
and the indices. That is harmless for code compiled together, and breaks only code that stores or
hard-codes tag values, which spec §2.7 already rules out for enums.

### Widening

Widening is a coercion applied where a value meets an expected type: a binding's annotation, an
argument, a `return`, a struct field initializer, and the `return` in `?`'s desugar. It never
happens between two values whose types are both inferred (`if` arms, match arms) unless an expected
type is known.

A value of member type `A`, or of an anonymous enum whose members are a subset, converts to the
anonymous enum. The compiler sets the member index (from a member: a constant; from a smaller
anonymous enum: a table indexed by the old member index, known at compile time) and copies the
payload. Nothing else widens: `Result(T, A)` does not convert to `Result(T, A | B)`, and `List(A)`
does not convert to `List(A | B)`.

### Bounds on a type

Today a `where` bound names a contract, and anything else is E2135 (spec §2.3). This RFC lets the
right side be a type, with a meaning chosen by what it resolves to:

- **A contract:** `E` implements it, as today.
- **An anonymous enum** (written `A | B`, or a type parameter or alias that resolves to one): `E` is
  that anonymous enum, one of its members, or an anonymous enum over a subset of its members. In the
  body, a value of type `E` widens wherever the anonymous enum is expected.
- **Any other type:** `E` is exactly that type. `where T: T` holds for every type, and
  `where A: B`, with `A` a type parameter and `B` concrete, requires `A` to be `B`.

A struct or enum on the right gets no meaning of its own: only an anonymous enum adds members.

`op_try` on `Result` uses the bound to solve its error type from the function's return type, as it
already solves `U`:

```flang
pub fn op_try(self: move Result($T, $E)) TryResult(T, Result($U, $F)) where E: F {
    return self match {
        Ok(v) => TryResult.Continue(move v)
        Err(e) => TryResult.Return(Err(move e))   // e widens from E to F
    }
}
```

- In a function returning `Result(_, IoError)`, `?` on a `Result(_, IoError)` solves `F` to
  `IoError`, which is not an anonymous enum, so the bound requires `E` to be exactly `F`: today's
  exact match.
- In a function returning `Result(_, IoError | Cancelled)`, `?` on a `Result(_, Cancelled)` solves
  `F` to the anonymous enum, the bound holds by membership, and `Err(e)` widens `e` at the
  constructor argument.
- In a function returning `Result(_, IoError)`, `?` on a `Result(_, Cancelled)` fails the bound at
  the `?`, and the error names it. RFC-009's exact check of the residual against the return type
  (E2071) becomes this failure.

`??` needs nothing: it releases the residual. A `Result` already in hand does not widen as a whole:
`return r` with `r: Result(T, IoError)` in a function returning `Result(T, IoError | Cancelled)` is
written `return Ok(r?)`.

Widening moves the value. A non-copyable member stays non-copyable inside the anonymous enum.

### Narrowing and matching

A match over an anonymous enum takes these patterns, besides `_` and `else`:

- **A member.** `Cancelled` matches the member whatever its value; `IoError(e)` binds it.
- **A member's variant.** `IoError.NotFound`, `IoError.Other(errno)` match through the member.
  A bare variant name (`NotFound`) is accepted when exactly one member has a variant of that name;
  otherwise it must be qualified (new error).
- **A sub-union.** `(IoError | ProcessError)(e)` binds the value narrowed to the smaller anonymous
  enum.

Exhaustiveness counts members: a member is covered by its member pattern or by covering every one of
its variants. Arms match in order, as today.

### Ownership

An anonymous enum is copyable exactly when every member is (RFC-028). Releasing it releases the
member it holds, through that member's `deinit` if it has one. A binding taken from a match follows
the scrutinee's ownership (spec §7.5).

### What the stdlib gains

Each is a follow-up, listed so the design can be judged by them:

- `any(tasks: List(Task(Result(T, E)))) Result(T, E | Cancelled)`.
- An `await` on a task whose body returns `Result(U, E)` that returns `Result(U, E | Cancelled)`, so
  one `?` covers both failures.
- `IoError.Cancelled`, `RecvError.Cancelled` and `SendError.Cancelled(T)` can be dropped in favor of
  `IoError | Cancelled`, `RecvError | Cancelled` and `SendError(T) | Cancelled`.

## Not in this RFC

- **Inferred error sets** (Zig's `!T`): a function's error type worked out from its body. It has to
  fit the demand-driven checker (RFC-022) and generic bodies (RFC-029), and explicit unions work
  without it. A later RFC.
- **Conversions in `?`** (Rust's `From`): widening covers combining errors; converting one error
  into another stays an explicit `map_err`.
- **Anonymous enums of non-nominal types** (`i32 | String`). Nothing needs them yet.
- **Calls on an anonymous enum.** A function is not called on an anonymous enum by dispatching to
  each member's overload, and an anonymous enum satisfies no contract. Both depend on how the
  members' return types combine, which is a question of variance for a later RFC. A program takes
  an anonymous enum apart with `match`.

## Unresolved questions

1. **Syntax in expression position.** A type name is a value there (`size_of(i32)`, spec §2.9), so
   `size_of(A | B)` reads as `|` on two `Type` values. Options: parse `|` between two type names as
   the type former everywhere, or require an alias outside type position.
2. **Member name clashes.** Two members with the same type name from different modules
   (`a.Error | b.Error`), or two instantiations of one generic (`SendError(i32) | SendError(u8)`),
   give two variants of one name. Qualify with the module alias, or refuse the union?
3. **Overload between `await(Task($T))` and `await(Task(Result($U, $E)))`.** Does the more specific
   overload win, or does the flattening form get its own name?
4. **Tag split.** 16 and 16 bits is the proposal. Is a naked enum member with values outside 16 bits
   worth supporting with a wider tag word, or is the error enough?
