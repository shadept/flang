---
type: language
created: 2026-12-14
linear: SH-190
relates: [RFC-013, RFC-020, RFC-023, RFC-030]
---

# RFC-053: Dot calls and operators find the receiver type's functions without an import

## Summary

The file that declares a type works as that type's class. A dot call `x.f(...)` also searches
the module that declares the type of `x`, alongside everything the calling file imports. Syntax
that the compiler rewrites into a call on its first operand (operators, indexing, `for`, calling a
value, `?`, automatic `deinit`) is a dot call for this rule.

```flang
// b.f
pub type Box = struct { v: i32 }
pub fn op_eq(a: Box, b: Box) bool { return a.v == b.v }
pub fn doubled(self: Box) i32 { return self.v * 2 }

// a.f
import proto.b
pub fn make(v: i32) Box { return Box { v = v } }

// main.f: imports only a
import proto.a
pub fn main() i32 {
    println(make(1) == make(1))   // today E2017; with this RFC, b's op_eq
    println(make(1).doubled())    // today E2004; with this RFC, b's doubled
    return 0
}
```

The rule adds no syntax, no declaration and no new kind of item. The same lookup gives the
language server its list for `x.`: every function a dot call on `x` can reach.

## Motivation

FLang has free functions and UFCS (spec §7.2), and no methods owned by a type. Imports are flat
and non-transitive (spec §6, RFC-013). Together they mean that a value handed to a file through a
function call carries none of its behaviour with it:

- `make(1) == make(1)` fails in `main.f` above, though `Box` keeps `op_eq` beside its declaration,
  as the convention asks. `+`, `x[i]`, `for x in v` and `v(1)` fail the same way (SH-189).
- `make(1).doubled()` fails too. The file can hold a `Box`, but nothing short of importing a
  module it never referenced tells it what a `Box` can do.
- An editor cannot list what `x.` offers, because "what can be called on `x`" has no answer
  except "whatever the imports happen to bring".

Java and C# draw the same line: a file cannot spell a type it does not import, but it can use a
value of that type, methods included. The class is what carries the methods. In FLang the file
is the class.

## Design

### The receiver's module

A call in receiver position resolves among the functions visible to the calling file plus the
`pub` functions of the **receiver's module**: the module that declares the receiver type's
nominal head.

- References are peeled: `Box`, `&Box` and `move Box` all reach `b`.
- Only the head counts: `List(Box)` reaches the module that declares `List`, not `b`.
- Primitives, slices, tuples and function types have no receiver module. Their functions are in
  core, which every file sees already.
- Each receiver shape the dot already tries (spec §6, "receiver tiers") brings its own module:
  the receiver as written, the receiver adapted between value and `&T` (same head, so the same
  module), and each `op_deref` target. `rc.doubled()` with `rc` dereferencing to `Box` reaches `b`.
- A receiver whose type is a type parameter has no head until instantiation. Under
  instantiation the concrete type's module applies.

Private functions of the receiver's module stay private. Ranking is unchanged: the receiver's
module only adds candidates to the set that §6 ranks.

### Receiver position

An operator is a function with sugar on the calling side, under the same rules as any other
function: `a + b` is `op_add(a, b)`, and so `a.op_add(b)`. Every syntax the compiler rewrites
into a call is a dot call on its first argument:

| Written | Call | Receiver |
| --- | --- | --- |
| `x.f(a)` | `f(x, a)` | `x` |
| `a == b`, `a + b`, every binary operator | `op_eq(a, b)`, ... | `a` |
| `-a`, `!a` | `op_neg(a)`, ... | `a` |
| `v[i]`, `v[i] = x` | `op_index`, `op_set_index` | `v` |
| `for x in v` | `iter(v)`, then `next` on the iterator | `v`, then the iterator |
| `v(a)` | `op_call(v, a)` | `v` |
| `e?`, `e ?? d` | `op_try(e)` | `e` |
| `*p`, auto-deref | `op_deref(p)` | `p` |
| end of scope | `deinit(&x)` | `x` |

`2 * v` is `2.op_mul(v)`: the receiver is `2`, which has no receiver module, so `op_mul(i32, Vec)`
resolves through the imports, as `op_mul(2, v)` does today.

### What does not change

- A free call `f(x)` resolves through the imports only. The file spells `f`, so it imports it.
- A function used as a value (`xs.map(doubled)`) resolves through the imports only.
- Type names: `Box { v = 1 }` or a `b: Box` annotation still needs the import (or the full path).
- An operator defined outside the type's module, such as `op_call` for a type from another
  library, stays behind an import. The file opts into the extension by importing it.
- `$"..."` builds with `string_builder()` and appends each hole into the builder: the hole is an
  argument, not a receiver. Interpolation still needs `std.string_builder` in view, which the
  std prelude provides.

### Consequences

- **The dot can change the result.** Today "the dot never changes which overload wins" (§6). Now
  `x.f()` can resolve where `f(x)` is E2004, and can pick the receiver module's `f(Box)` over an
  imported catch-all `f($T)` that `f(x)` would take. The dot is the method form; the free call is
  the function form.
- **Ambiguity is reported as today.** An imported `f(Box)` and the receiver module's `f(Box)` with
  the same signature tie, and the call is ambiguous at the call site.
- **Operators follow the type.** A type's operators work wherever its values go, which is what
  the convention of keeping them beside the type already assumes.

### One query for the checker and the editor

The typer gets one query: given a receiver type and the calling module, the functions a dot call
can reach. That is the visible functions plus the receiver modules, kept when their first
parameter takes the receiver in one of its tiers.

- The checker's receiver-position lookups resolve a name against it.
- The language server's completion after `x.` lists all of it, with the struct's fields.

Both read the same answer, so the editor never offers a call the compiler rejects, nor hides one
it accepts.

## Spec changes

- §6, the visibility bullet ("A symbol is visible in module M iff ..."): add that a call in
  receiver position also sees the `pub` functions of the receiver's module.
- §6, the overload bullet: replace "The dot therefore never changes which overload wins" with the
  receiver-module rule and its consequence.
- §7.2: state that the dot searches the receiver's module, with the receiver-position table.

## Implementation

The checker builds function visibility as a set of module names (`fn_visibility`). Receiver
position goes through a handful of lookups: dot calls, parked dot calls, operator picks, operand
chains, `op_call` dispatch, deref retries and receiver picks. Each takes the visibility extended
with the receiver modules of the shapes it tries. Free calls, identifiers and function values keep
the plain visibility.

The extension must not copy the visible set per call: the receiver modules travel beside it, at
most one per receiver shape.

Language server completion is a separate issue. The parser already recovers `x.` into a member
access with no member; the checker types its receiver, and the server answers
`textDocument/completion` from the query above.

## Alternatives

- **An explicit `impl` block or member declaration.** New syntax for what the file already
  expresses.
- **Transitive imports.** Brings every name of every dependency into scope, free calls included,
  and undoes RFC-013.
- **Importing the modules of every type in a signature.** Same breadth problem: `make` returning
  `Box` would bring all of `b` into free-call scope.
- **Operators only (the first reading of SH-189).** Fixes `==` but leaves `x.doubled()` and
  completion where they are.

## Open questions

1. Should completion list catch-all functions (`f(self: $T)`), which accept every receiver, or
   rank them after the receiver's own?
