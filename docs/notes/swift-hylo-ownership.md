# FLang's parameter modes and ownership against Swift and Hylo

Comparison notes. FLang claims cite the spec section or RFC; Swift and Hylo claims cite their
primary source inline, with the full list at the bottom. Claims I could not confirm are marked
**unverified**. The small Swift and FLang programs quoted here were compiled and run (see "How
the claims were checked").

## Summary

FLang's modes are the Swift/Hylo set under other names. `x: T` is Hylo `let` and Swift
`borrowing`, `move T` is `sink` and `consuming`, and `&move T` is exactly Hylo's and Swift's
`inout`: take the value out, put one back on every exit. FLang's `&T` has no counterpart in either.
It is a first-class mutable pointer, which in Swift terms is an unsafe pointer, the one place Swift
switches exclusivity enforcement off. Every gap below comes from that one difference. Swift and Hylo
keep "passed by reference, reads as a value" sound with the law of exclusivity: a write to a
location may not overlap any other access to it. Hylo checks it statically because its references
are second-class, so a syntactic path names the storage. Swift checks it statically for locals and
at run time for globals, class properties and escaping captures. FLang checks it only where owned
state overlaps (E2133). So a by-value parameter can change under the callee: through another
argument (SH-158), through a closure that captures by reference, or through a mutable global. A
match binding can also be retyped when the arm assigns the scrutinee. All four reproduce on the
current compiler. Three close cheaply with information the checker already has, and the global case
closes with a caller-side copy. Aliasing through a stored `&T` cannot be closed without
second-class references or lifetimes. On non-copyable values FLang is stricter than both (linear
with a warning, W2006, where Swift and Hylo destroy implicitly). Frame-bound closures and `#stack`
are FLang's versions of Swift's non-escaping closures and `~Escapable`.

## Mode mapping

| Intent | FLang | Hylo | Swift | Mismatch |
| --- | --- | --- | --- | --- |
| Read; caller keeps the value | `x: T` (default) | `let` (default) | `borrowing` (default except initializers and setters) | A copyable FLang `x: T` may be written as the callee's own copy (spec 3.2). Hylo `let` is "truly immutable". In Swift, a `borrowing` parameter is "not implicitly copyable" |
| Take ownership | `move T` | `sink` | `consuming` | On a copyable type, FLang `move T` copies. A Swift `consuming` parameter may be mutated in the body |
| Take the value out and put one back before returning | `&move T` (declared only in `core`) | `inout` | `inout` | Same semantics. FLang restricts where it can be declared because it has no exclusivity rule (see 3) |
| Mutate in place; caller keeps the storage | `&T` | `inout` | `inout` | FLang `&T` is first-class (storable, returnable), never exclusive, and cannot move a value out |
| Initialize uninitialized storage | none (a return value; `fill_slot` unchecked) | `set` | none (an out convention is a related direction in SE-0377) | Hylo `set` is not FLang `&move`: a `set` parameter starts dead |
| Reference that outlives the call | `&T`, any position | stored projection types `[let T]` / `[inout T]`, the source frozen while one lives | `~Escapable` values; lifetime dependence is future work; unsafe pointers | FLang tracks no lifetime for `&T` |

Sources for the table:
- FLang: spec 3.2 "Parameter modes (RFC-033)", spec 4.1, RFC-050.
- Hylo: [language tour, functions and methods](https://docs.hylo-lang.org/language-tour/functions-and-methods), and the [Hylo spec](https://github.com/hylo-lang/specification/blob/main/spec.md) sections "Function implementations" (para 3), "Projections" (paras 8 and 10) and "Stored projection type expressions".
- Swift: [SE-0377](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0377-parameter-ownership-modifiers.md) and [SE-0446](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0446-non-escapable.md).

## 1. By-value parameters: copy-on-write against borrow-under-exclusivity

**FLang.** A `x: T` argument crosses by address. The callee shadow-copies it only if its own body
writes the parameter or lets its address escape (spec 3.2, RFC-026). The escape analysis is
intraprocedural and looks only at the parameter (RFC-026 "What actually landed"). It therefore
guarantees one direction: the callee never mutates the caller's value. It does not guarantee the
other: the caller's storage may change during the call while the callee reads it in place. Spec
3.2 says both "the guarantee is value semantics: a parameter reads as a value" and "whether a
read-only parameter shares the caller's storage is unspecified". The results below show that the
second sentence is observable, so the spec has to say which one wins.

**Swift.** The book defines `inout` as "copy-in copy-out or call by value result". Passing the
caller's memory directly is an optimization, and code must be written "using the model given by
copy-in copy-out, without depending on the call-by-reference optimization"
([TSPL, Declarations: In-Out Parameters](https://docs.swift.org/swift-book/documentation/the-swift-programming-language/declarations/#In-Out-Parameters)).
Exclusivity makes the optimization unobservable: "A function has long-term write access to all
of its in-out parameters", so any other access to the original conflicts
([TSPL, Memory Safety](https://docs.swift.org/swift-book/documentation/the-swift-programming-language/memorysafety/)).
For by-value parameters, `borrowing` and `consuming` "impact only the relative efficiency of
particular usage patterns, not correctness" (TSPL, Declarations). Run on Swift 6.4, the SH-158
shape with a copyable `S` returns the old value, whether the parameter is plain or `borrowing`: the
caller copies. With a non-copyable `S` the same call is a compile-time error, "overlapping accesses
to 't', but modification requires exclusive access".

**Hylo.** "The language encourages the programmer to think of a `let` parameter as being passed
by value", and the compiler "ensures that `v` and `delta` can't be modified by any other means
during the call"
([tour](https://docs.hylo-lang.org/language-tour/functions-and-methods)). The spec states it as
projections: arguments to `let` parameters "are projected immutably in the entire call
expression", and an object projected immutably "is immutable for the duration of `p`'s lifetime"
(spec "Call expressions" para 4, "Projections" para 8). Hylo therefore rejects `f(s, &s)`
statically. This follows from the spec text; I did not run it (**unverified**: no Hylo compiler).

**Why theirs is sound and FLang's is not.** Racordon et al. state the mechanism directly. Because
`inout` parameters are second-class ("lexically-bounded lifetimes", must "appear in person"),
aliases can be prevented by checking that the same path never appears twice in one call. "If
references were granted first-class status, the type system would have to reason about the
possible set of values that a variable may have ... as a path alone would not be sufficient"
([JOT 2022, section 3](https://doi.org/10.5381/jot.2022.21.2.a2)). FLang has first-class `&T`, so
its path check (E2133, and the SH-158 fix) is necessarily partial. The useful question is which
channels it can still close.

Channels through which a FLang `x: T` parameter can change during the call. The first three were
reproduced on `dist/darwin-arm64/flang` at `767737d`, with `S` a four-`i64` struct:

| Channel | Repro | Cheap fix within FLang's constraints |
| --- | --- | --- |
| Another argument of the same call | `fn f(a: S, b: &S) { b.n = 99; return a.n }`, `f(s, &s)` returns 99 | SH-158 as decided: the caller copies and warns on syntactic overlap. This is Swift's behaviour for copyable values |
| A capturing closure passed in the same call | `fn g(a: S, poke: fn()) { poke(); return a.n }`, `g(s) { s.n = 77 }` returns 77 | Yes. A lambda's captures are known where it is written, so the overlap check can treat a capturing lambda argument as a `&` of each binding it captures. Not covered: a type-erased `fn` value built earlier, whose captures the call site cannot see (untested) |
| A mutable global | module-level `let G`, `h(G)` where `h` calls something that writes `G.n`: the callee sees the write | Yes. The caller copies any global place it passes to a `T` parameter: one memcpy, at a call the caller can see. Swift enforces globals at run time (SE-0176); Hylo globals must be `let` (Hylo spec "Binding declarations" para 4.1) |
| A `&T` stored anywhere (a heap field, a context field) | not run; the same mechanism | No. Closing it needs alias tracking, meaning second-class references or lifetimes. It stays the programmer's responsibility, which is the stance Swift takes for unsafe pointers |

A callee-side alternative is to copy a read-only aggregate parameter when the body reads it after
any call or any write through a reference. This would also close the last row for leaf readers, but
it would give back part of the 2002 copies RFC-026 removed. The cost is not measured
(**unverified**).

## 2. Exclusivity

- **Swift** ([SE-0176](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0176-enforce-exclusive-access-to-memory.md)):
  "two accesses to the same variable are not allowed to overlap unless both accesses are reads".
  Enforcement is static for "local variables, inout parameters, and struct properties" and
  dynamic for "class properties and global variables" and for escaping captures. "Unsafe pointers
  will not use any active enforcement; it is the programmer's responsibility to follow the rule."
  Disjoint stored properties of a local struct may overlap. Two element accesses into one array
  always conflict, so `swap(&array[0], &array[1])` is refused. Observed: `swapIt(&x, &x)` gives
  "inout arguments are not allowed to alias each other".
- **Hylo**: "`inout` arguments must be unique"
  ([tour](https://docs.hylo-lang.org/language-tour/functions-and-methods)). More generally,
  "Hylo allows access to a mutable value through exactly one binding at any given time"
  ([tour, bindings](https://docs.hylo-lang.org/language-tour/bindings)). It is all static, through
  the projection rules.
- **Swiftlet**, the formal core in JOT 2022, accepts two indexes into one array only when they are
  provably distinct: `swap(&x[0], &x[1])` is accepted, `swap(&x[f(0)], &x[1])` is rejected.
- **FLang E2133** (spec 3.2, RFC-033 rule 9): one call cannot move or share a place that another
  argument reaches through owned state. It is Swift's static half restricted to non-copyable
  overlap, so it never fires on plain data. On arrays it is the most permissive of the three: an
  index the check cannot read counts as different (spec 3.2), where Swift refuses and Swiftlet
  refuses unless it can prove the indexes differ. That is consistent with FLang leaving run-time
  aliasing to the programmer (spec 3.6).

## 3. `&move` is `inout`; `set` has no FLang counterpart

- Swift: an `inout` parameter may be consumed, and "Correct code therefore *must* reassign inout
  parameters after they are consumed from"
  ([SE-0366](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0366-move-function.md)).
  For non-copyable types, a mutating operation "may consume the current value of its operand, but if
  it does, it must replace it with a new value before completing"
  ([SE-0390](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0390-noncopyable-structs-and-enums.md)).
  Observed: consuming an `inout` without refilling it is "missing reinitialization of inout
  parameter 'h' after consume", which is FLang's E2137.
- Hylo: "a callee is entitled to do anything with the value of such parameters, including
  destroying them", and `inout` parameters "must be alive at the end of every terminating
  execution path" (tour; spec "Function implementations" 3.2). The spec's own example ends the
  lifetime of an `inout` parameter and starts a new one (spec "Binding declarations", lifetime
  example 9).
- Hylo `set` is different: "`set` parameters are dead and mutable, and they must be alive at the
  end of every terminating execution path" (spec "Function implementations" 3.3). FLang has no such
  mode. It initializes through return values, and through `fill_slot` on spare container capacity,
  which is unchecked (spec 4.1).

**Why FLang confines `&move` to `core`.** RFC-033 states the reason: it "does not claim
exclusivity: a second alias reading the slot inside the emptied window sees dead bytes". Swift and
Hylo can make `inout` the everyday mutable mode because exclusivity guarantees that nobody observes
the window. Without exclusivity, restricting where `&move` is declared (E2136) and exposing it only
through `swap`, `replace` and `install` is the right price. Opening it wider would need the very
exclusivity rule FLang has ruled out.

FLang refused `take(slot)` because a zeroed stand-in can be a live resource (fd 0, RFC-033).
Rust's [`mem::take`](https://doc.rust-lang.org/std/mem/fn.take.html) answers the same problem by
requiring `T: Default`. FLang's `replace` makes the caller name the stand-in instead. `swap` and
`replace` are Rust's `mem::swap` and `mem::replace`.

## 4. Non-copyable values: linear in FLang, affine in Swift and Hylo

- **FLang**: a non-copyable value a scope owns has to leave it on every path. One still live at
  an exit is W2006, a warning (spec 3.5). A temporary that reaches no owner is an error (E2132).
  `deinit(self: move T)` consumes (spec 4.1 rule 6). `leak(move $T)` is the one trusted end of an
  ownership chain (spec 4.1 rule 3c, RFC-043).
- **Swift**: "`deinit` runs at the end of the binding's lexical scope". `discard self` ends a
  lifetime without running `deinit`, and only in a consuming method, in the type's own file, and
  for types without reference-counted, generic or existential fields (SE-0390). Observed: a
  non-copyable `let` that is never used draws only the generic unused-value warning.
- **Hylo**: the lifetime of a local binding "ends after its last use in an operation, or after
  any consuming operation" (spec "Binding declarations" para 5). The spec does not say in what I
  read that the compiler inserts the `deinit` call there (**unverified**). Either way Hylo, like
  Swift, does not require an explicit release.
- **Prior work for must-use**: Austral: "a value of a linear type must be used once and only once";
  it "cannot be used zero times", and release is an explicit destructor call
  ([Austral spec, Linear Types](https://austral-lang.org/spec/spec.html)). Rust drops implicitly,
  and its [`mem::forget`](https://doc.rust-lang.org/std/mem/fn.forget.html) is safe for any `T`.

FLang sits with Austral on release (explicit, checked), softened to a warning. On skipping release
it sits with Rust: `leak` works on any `T` from any module, where Swift limits `discard self` to the
type's file. Neither choice is a memory-safety gap. Explicit release also pays off elsewhere. Swift
refuses partial consumption of types that have a `deinit`, and does not let a field be reinitialized
after it is consumed
([SE-0429](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0429-partial-consumption.md)).
FLang allows both (RFC-033 rule 10), because nothing implicit runs on an incomplete value.

The generic default is the reverse of Swift's. In a FLang generic body, an unbounded `T` is
non-copyable unless `where T: copyable` says so (RFC-033 "Generic bodies"). In Swift, generic
parameters are `Copyable` unless suppressed with `~Copyable`
([SE-0427](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0427-noncopyable-generics.md)).

## 5. References: first-class `&T` against projections

- **Hylo**: an `inout` binding is a projection, "not a reference in the usual sense": "it has full
  ownership over the value it projects, which cannot be accessed except through that projection"
  ([tour, bindings](https://docs.hylo-lang.org/language-tour/bindings)). Subscripts yield
  projections and resume "after the last use of the yielded projection" (spec "Yield statements").
  An object, a closure included, "may capture a projection at its initialization". The source is
  then immutable (or inaccessible, for a mutable projection) until the capturing object dies (spec
  "Projections" paras 8 and 10). So Hylo does store references, but every stored one freezes its
  source for as long as it lives.
- **Swift**: shared values and `inout` bindings are "ephemerals", and "our design does not attempt
  to provide first-class facilities for ephemerals". Accessors project with `read`/`modify`
  coroutines that yield
  ([Ownership Manifesto](https://github.com/swiftlang/swift/blob/main/docs/OwnershipManifesto.md)).
  "A closure or nested function that captures an in-out parameter must be nonescaping" (TSPL,
  Declarations). SE-0446 `~Escapable`: a value "cannot be returned from the current scope", an
  escapable type "can only contain escapable values", and escaping closures cannot capture one;
  lifetime-dependence annotations are left to "a future proposal".
- **FLang**: `&T` is a C pointer. What FLang has made second-class is a set of individual values,
  not references:
  - Frame-bound values (spec 7.3, RFC-048): a closure or `fn` value, and anything holding one, is
    derived frame-bound and may not outlive its home block (E2166, E2167). This is Swift's
    non-escaping closures generalized to aggregates, which is close to `~Escapable`, except that
    FLang derives the property where Swift requires declaring it on the type. "A value whose home
    is the parameter list goes back to the caller" is a one-rule version of Swift's planned
    lifetime dependence.
  - `#stack` types and bindings (RFC-099, proposed) are `~Escapable` declared by hand. Both forbid
    returning outright, RFC-099 by choice (its 2.4) and SE-0446 until lifetime dependence lands.
  - `&move` is parameter-only, which makes it a second-class `inout` (RFC-033).

What FLang will not get without second-class references: a `&T` returned by `op_index_ref` or
`get_ref` that dangles after a later `push` grows the container. E2133 catches `g(xs[0], &xs)`
inside one call, but not across statements. Hylo's projection or Swift's `modify` scope the access
so that this cannot be written.

## 6. Pattern bindings name the scrutinee's storage

- **FLang** (spec 7.5): a binding names the part's storage; ownership follows the scrutinee; a
  temporary scrutinee belongs to the match. Under a reference, a binding may be read, shared and
  written.
- **Swift** ([SE-0432](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0432-noncopyable-switch.md)):
  a switch over a stored variable borrows it "for the duration of the `switch` block"; over a
  temporary it consumes; `consume x` as the subject consumes. Bindings cannot be `inout` yet, which
  is listed as a future direction. Hylo allows `inout` bindings in a match case head (Hylo spec
  "Initialization" para 3), and the projection rules then freeze or block the subject.
- FLang reached the same three-way split (borrow stored, own a temporary, move out only of owned
  storage) and goes further than Swift with writable bindings. What it lacks is the subject
  protection both peers have. Reproduced: an arm assigns the scrutinee while its binding is live.
  With `e = E.Text(xs)` and the arm `Text(s) => { e = E.Num(4096); s.ptr as usize }`, the arm
  returns 4096. The slice binding now reads another variant's integer as its pointer, with no cast
  anywhere. This is the laundering E2122 exists to prevent (RFC-026). A copyable struct payload
  likewise reads the new value, both on a local and through `&Option(P)`. Cheap fix: inside an
  arm with live bindings, refuse assigning, sharing or mutating-calling the scrutinee place or any
  prefix of it. The check is syntactic within the function, as the rest of the ownership pass is.
  Writes through another alias stay untracked.

## What FLang rediscovered

- **Read-by-default, consume-declared parameters.** These are Swift's and Hylo's conventions.
  RFC-033 cites them, so this was borrowed rather than rediscovered.
- **`&move` equals Swift and Hylo `inout`**, with E2137 as Swift's "missing reinitialization of
  inout parameter after consume".
- **Copy-on-write parameters as an unobservable optimization**: Swift's "call-by-reference
  optimization" of copy-in copy-out, applied to by-value parameters.
- **E2133**: the static half of Swift's exclusivity (SE-0176), narrowed to owned state. Different
  elements of one container are allowed, which Swift's struct-property exception does for
  properties and Swiftlet does for provably distinct indexes.
- **Pattern ownership**: SE-0432's split, a stored subject borrowed and a temporary consumed.
- **Frame-bound values and `#stack`**: Swift non-escaping closures and `~Escapable` (SE-0446),
  down to forbidding returns before lifetime dependence exists.
- **Must-release non-copyable values**: linear types (Austral), as a warning.
- **`swap`/`replace` and the refusal of a zeroed `take`**: Rust `mem::swap`/`mem::replace`; Rust
  solves `take` with `Default`.

## What FLang lacks that its peers use for soundness

Cheap within FLang's constraints:

1. **Exclusivity for a by-value parameter against other arguments**, copyable data included
   (SH-158, decided).
2. **Closure captures in the same overlap check**: count a capturing lambda argument as a `&` of
   each captured binding.
3. **Globals passed by value**: copy at the caller. Swift checks globals at run time; Hylo forbids
   mutable globals.
4. **Subject protection during a match arm**: no syntactic write to the scrutinee or its prefixes
   while the arm's bindings are live. Today this is type confusion, not just a stale read.
5. **Pick one sentence in spec 3.2**: "reads as a value" or "sharing is unspecified". Swift's book
   picks the first and makes the optimization unobservable.

Needs second-class references or lifetimes, which FLang has ruled out:

6. **Full exclusivity** (Hylo's static law, Swift's dynamic checks for escaping and shared state):
   writes through a stored `&T`, or a type-erased `fn` value, while a by-value parameter reads the
   same storage in place.
7. **Scoped projections instead of returned references**: `get_ref` and `op_index_ref` dangling
   after the container grows.
8. **Opening `&move` beyond `core`**: safe in Swift and Hylo only because exclusivity hides the
   empty window.

## How the claims were checked

- Swift 6.4 (`swiftc`, `-Onone` and `-O`). `f(t, &t)` with `func f(_ a: S, _ b: inout S) -> Int { b.n = 99; return a.n }`
  returns 1 for a plain and for a `borrowing` copyable `a`. With `S: ~Copyable` it is a compile
  error. `swapIt(&x, &x)` is a compile error. An `inout` parameter that is consumed and then
  reassigned compiles; one consumed without reassignment does not.
- FLang, `dist/darwin-arm64/flang` at `767737d`, programs built in a scratch directory: the
  argument, closure, global and match repros quoted in sections 1 and 6.
- The JOT 2022 paper proves type soundness for Swiftlet, a Swift core, not for Hylo. It gives
  progress and preservation lemmas and a Wright-Felleisen soundness theorem, with full proofs in
  its Appendix A, plus a semantics-equivalence theorem with a proof sketch. Its well-formed memory
  state requires every pair of local bindings to reach disjoint memory. The proofs are written by
  hand; the paper names no proof assistant, and I found no mechanized version. The ICOOOLPS 2021
  paper (MVSL) is a 4-page implementation paper whose abstract claims no proof. I found no paper
  with a soundness result for Hylo itself.

## Sources

- [Swift Ownership Manifesto](https://github.com/swiftlang/swift/blob/main/docs/OwnershipManifesto.md): Law of Exclusivity, ephemerals, generalized accessors, non-copyable types destroyed implicitly.
- [SE-0176 Enforce Exclusive Access to Memory](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0176-enforce-exclusive-access-to-memory.md): static and dynamic enforcement, unsafe pointer exemption, struct and array rules.
- [SE-0366 `consume` operator](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0366-move-function.md): eligible bindings, `inout` reinitialization.
- [SE-0377 `borrowing` and `consuming`](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0377-parameter-ownership-modifiers.md): conventions, defaults, ABI.
- [SE-0390 Noncopyable structs and enums](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0390-noncopyable-structs-and-enums.md): `deinit` at end of scope, `discard self`, required conventions.
- [SE-0427 Noncopyable generics](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0427-noncopyable-generics.md): `~Copyable` on generic parameters.
- [SE-0429 Partial consumption](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0429-partial-consumption.md): no partial consumption of types with `deinit`, no field reinitialization.
- [SE-0432 Borrowing and consuming pattern matching](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0432-noncopyable-switch.md): borrow stored subject, consume temporary, `inout` bindings future.
- [SE-0446 Nonescapable types](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0446-non-escapable.md): `~Escapable`, lifetime dependence deferred.
- [TSPL, Declarations (In-Out Parameters; Borrowing and Consuming Parameters)](https://docs.swift.org/swift-book/documentation/the-swift-programming-language/declarations/#In-Out-Parameters) (source: `swiftlang/swift-book`, `TSPL.docc/ReferenceManual/Declarations.md`).
- [TSPL, Memory Safety](https://docs.swift.org/swift-book/documentation/the-swift-programming-language/memorysafety/) (source: `TSPL.docc/LanguageGuide/MemorySafety.md`).
- [Hylo tour: functions and methods](https://docs.hylo-lang.org/language-tour/functions-and-methods), [bindings](https://docs.hylo-lang.org/language-tour/bindings), [subscripts](https://docs.hylo-lang.org/language-tour/subscripts).
- [Hylo specification](https://github.com/hylo-lang/specification/blob/main/spec.md): Projections, Binding declarations, Function implementations, Call expressions, Stored projection type expressions.
- Racordon, Shabalin, Zheng, Abrahams, Saeta. [Implementation Strategies for Mutable Value Semantics](https://doi.org/10.5381/jot.2022.21.2.a2). JOT 21(2), 2022.
- Racordon, Shabalin, Zheng, Abrahams, Saeta. [Native Implementation of Mutable Value Semantics](https://arxiv.org/abs/2106.12678). ICOOOLPS 2021.
- [Austral specification](https://austral-lang.org/spec/spec.html): Linear Types.
- Rust [`std::mem::take`](https://doc.rust-lang.org/std/mem/fn.take.html), [`std::mem::forget`](https://doc.rust-lang.org/std/mem/fn.forget.html).
