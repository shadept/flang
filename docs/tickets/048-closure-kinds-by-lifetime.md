---
type: language
created: 2026-11-22
linear: SH-98
requires: [RFC-045]
relates: [RFC-005, RFC-014, RFC-033, RFC-037, RFC-099]
---

# RFC-048: Closure kinds by lifetime

**Deviations.** `#scoped` appears only on a bound (`where F: #scoped fn(...)`), never on a
parameter's type: the callee must hold the closure by value to copy it out of the creating frame,
which a `fn` value does not allow, so the size header below is not needed. A callable other than a
lambda written in the slot, a `fn` value among them, is taken as it is rather than refused.

## Summary

How a closure captures follows from how long it can run, and the slot it fills says how long that
is:

| Slot | Runs | Captures |
| --- | --- | --- |
| `fn(...)` | while the block that made it lives | by reference |
| `#scoped fn(...)` | after the call returns, before the owning scope ends | by reference what outlives the scope, by copy the rest |

A value holding a by-reference closure is **frame-bound**, derived as non-copyable is: it cannot
leave the block whose bindings it borrows. A lazy iterator chain is such a value.

```flang
for &url in urls {
    scope.launch { pages.push(fetch(url)) }    // borrows `pages`, copies `url`
}
```

This fixes closures collected in a loop, tasks started in a loop, and lazy chains returned from the
function that built them. It does not address data races between tasks on several workers, which
need their own RFC.

## Motivation

Every capture is by reference (RFC-033, spec 7.3). A capturing closure is a struct of references,
lowered as an aggregate temporary in the creating frame, one per lambda site. A `fn` value is
`{ code, env }` with `env` that temporary's address (RFC-037). Nothing checks that either outlives
its use, and three things break:

**Closures collected in a loop.** Every closure reads the same slot, after the block declaring it
has ended:

```flang
let fs: List(fn() i32) = list(4)
for i in 0i32..3 {
    const v = i * 10
    fs.push({ => v })
}
for &f in fs { println(f.*()) }                // 20 20 20
```

**Tasks started in a loop.** `for url in urls { scope.launch { fetch(url) } }` fetches the last
`url` in every task (RFC-005 section 9, SH-84). `spawn` and `launch` keep the `fn` value they are
given, so even a closure holding its own copy of `url` would be read through the one temporary each
iteration overwrites.

**Lazy chains returned.** `return xs.iter().filter { it % k == 0 }` returns an adapter whose
closure points into the returned-from frame (known issue "A `fn` Value That Outlives Its Closure
Dangles").

### How other languages handle it

| Language | Default capture | Loop binding | Result |
| --- | --- | --- | --- |
| C | hand-written env struct | programmer's choice | `pthread_create(..., &i)` is the classic bug; nothing checks |
| C++ | per lambda: `[x]`, `[&x]`, `[=]`, `[&]`, init-capture | range-for: fresh per iteration | a stored `[&]` closure dangles (undefined behaviour); convention: `[&]` only for callbacks called at once |
| Rust | weakest mode the body needs; `move` forces copy or move | fresh per iteration | a borrowing closure that outlives the binding is a lifetime error; `thread::spawn` requires `'static`, `thread::scope` lets tasks borrow |
| Swift | by reference (boxed) | fresh per iteration | closure parameters are non-escaping unless marked `@escaping`; only non-escaping ones may capture `inout` |
| Java | copy; captured locals must be effectively final | enhanced for: fresh | the bug cannot be written |
| Kotlin | by reference | `for (x in xs)`: fresh `val` | structured concurrency: a scope's children finish before it returns |
| C#, JS, Go | by reference | fresh since C# 5, ES2015 `let`, Go 1.22 | each fixed the shared loop variable with a breaking change |
| Python | by reference (late binding) | one variable | still has the bug; `lambda i=i: i` is the workaround |

GC languages fixed the bug with a fresh variable per iteration, which works because the GC keeps
each one alive. Without a GC a fresh variable is stack storage that dies with its iteration, so a
by-reference closure that outlives it dangles instead of sharing. Languages without a GC copy into
the closures that escape (C++ `[x]`, Rust `move`, Objective-C blocks). Rust also proves the
borrowing ones safe with lifetimes. FLang has no lifetimes, so the slot states the lifetime, as
Swift's `@escaping` does, and a task's lifetime is its scope's, as in Kotlin.

FLang has been on both sides: RFC-014 captured by copy, read-only (E2112); RFC-033 moved to by
reference. This RFC keeps by reference where the lifetime is known and copies where it is not.

## Design

### The kinds

| | `fn` | `#scoped fn` |
| --- | --- | --- |
| Runs | during the call, or while the frame-bound value holding it lives | after the call returns, before the owning scope ends |
| Captures | everything by reference | by reference: bindings of the owning lambda's top block and outside it; by copy: bindings of inner blocks |
| Writes to captures | yes | borrowed: yes; copied: no |
| Non-copyable captures | yes | borrowed: yes; copied: error |
| Callee may | call it, pass it to a `fn` parameter, store it in a frame-bound value | copy the closure and run the copy until the scope ends |
| Used by | `each`, `fold`, `map`, `sort`, the `std.iter` adapters | `spawn`, `launch`, `select` arms |

`#scoped` modifies a function type as `#foreign` does: `body: #scoped fn() $T`. It is allowed in a
parameter's type and in a bound on a parameter's type variable (`where F: #scoped fn(move T) R`),
nowhere else. A lambda takes its kind from the slot it fills; a lambda is never marked.

A lambda body valid in a `#scoped` slot is valid in a `fn` slot, and a `#scoped` value converts to
`fn` by borrowing, as an owned closure does through `&body` (RFC-045). Never the other way.

### Loop bindings

A loop binding is a new binding each iteration (spec 3.5). No closure that borrows one can outlive
its iteration (frame-bound values, below), and a `#scoped` closure copies it, so the one storage
slot lowering gives it stays unobservable.

### `fn`: borrowing closures

Unchanged from RFC-033: captures are by reference, writes reach the enclosing binding, moving a
capture out is refused. What is new is that the value is frame-bound.

### Frame-bound values

A value is frame-bound when it may borrow bindings of a frame: a closure that captures by
reference, any `fn(...)` value, and any struct, enum, tuple or array that holds one by value, or
any instance with one among its type arguments, since a container keeps its elements behind a
pointer its fields do not type. `FilterIter(I)`, which stores `f: fn(I.Item) bool`, is
frame-bound; so is `List(fn() i32)`. One frame-bound part makes the whole frame-bound.

References are leaves, as they are for copyability: a `&T` is not frame-bound whatever `T` is.
Otherwise `Allocator`, which reaches a table of `fn` fields through a reference, would make every
container frame-bound. Where a reference points is tracked instead (Roots, below). A type
parameter is a leaf too: in a generic body a value of a parameter type comes from the caller,
whose own check covers where it goes, so its home is never deeper than the parameter list.

Each frame-bound value has a **home block**, the innermost block among the bindings it borrows:

- a lambda: the innermost block declaring a binding it captures, where a parameter binding counts
  as declared in the function's top block, since its slot dies with the call; none when it
  captures nothing;
- a frame-bound value read from a parameter or a context field: the parameter list. It borrows
  only what the caller, or an enclosing rebind, lent;
- a binding: the innermost home among everything assigned to it or stored into a place rooted at
  it;
- an aggregate or a call result: the innermost home among its frame-bound parts and arguments.

A value with no home borrows nothing and is unrestricted: `fs.push(inc)` with a named `inc` is
fine. Otherwise the value may live in local bindings and in other frame-bound values, and it may
not:

- be returned when its home is a block of the function's body. A value whose home is the
  parameter list goes back to the caller, which gives the call result the innermost home among
  its arguments: `filter` returns the `fn` it was given inside its adapter;
- be stored where it outlives its home block: assigned into a place whose root is declared
  outside that block, initialize a binding of an enclosing block, or be passed to a call one of
  whose `&` arguments refers to a place rooted outside that block (`kept.push(v)`). The call's
  arguments are counted together; its callee is not, since calling a closure stores nothing into
  its arguments;
- be captured by copy;
- initialize a module-level `const`.

**Roots.** A place's root is read where the store is written, as for `move` (spec 3.2):

- a local or a parameter binding, at its block;
- through a `&T` parameter, the parameter list, so storing a frame-bound parameter through another
  parameter is left to the caller, whose own check compares the arguments;
- through a reference binding, where the reference was taken: `const p = &kept` roots
  `p.push(v)` at `kept`, and `for &x in xs` roots stores through `x` at `xs`. A binding assigned
  references to two different places keeps the outermost and can no longer name it, so it counts
  as the parameter list;
- through a cast, unchecked: a cast erases what the type system tracks, as type erasure, FFI and
  the allocator boundary already do;
- through any other reference (a call result, a field holding a reference), the parameter list:
  storage the frame cannot trace belongs to the caller's world, as references do (spec 3.6). What
  the caller lent may be stored there; what borrows this frame may not.

A lambda is checked as a function whose captured bindings are declared outside its parameter
list, so `{ c => kept.push(c) }` with a frame-bound `c` is refused in its own body: its caller
cannot see where `kept` lives.

The check walks a function's body once, and again only while a binding's home or target changes:
homes only grow and targets only shrink, so the walks reach a fixpoint, and the last one reports.
It is RFC-099's rule set for `#stack` bindings, derived instead of declared.

### `#scoped fn`: closures bounded by a scope

A task or a `select` handler runs after the call that registered it, but not after its scope:
`concurrent` joins its tasks before it releases its body, and `select` runs the winning handler
before it releases its body (RFC-045). Which bindings outlive that point is visible in the source.

**Receiver rule.** When the call's receiver is a parameter of an owned lambda (RFC-045) that
lexically encloses the call, a closure filling a `#scoped` slot of that call:

- borrows bindings declared in the owned lambda's top block or outside it. Those live in the owned
  frame, released only after every task and handler has finished, or in a frame still waiting
  inside the `concurrent` or `select` call;
- copies bindings declared in a block nested in the owned lambda: loop bodies, `if` and `match`
  arms, plain blocks. They die while the closure may still run.

With any other receiver (a parameter of a plain function, a binding aliasing one, a field) the
closure copies every capture. A helper that takes `s: &Scope` therefore copies everything its tasks
capture, which is correct: its locals die when it returns.

**Copies.** A copied capture is read-only in the body. A non-copyable or frame-bound one is an
error; share such a value through a reference taken outside the lambda and captured by copy
(`const l = &log`), which leaves its lifetime to the programmer (spec 3.6).

**The callee** copies the closure into memory it owns (a task slot, a select arm) and may run the
copy until the owned lambda's owner releases it. A `fn` value does not say how large its
environment is, so a `#scoped` closure's environment starts with its size and alignment. Copied
captures are copyable and read-only, so a copy needs no release. A generic `$F` slot bounded by
`#scoped fn` holds the closure by value and copies it as any value.

### Not covered

- **Data races.** `pages.push` from several tasks is sound on one worker and a race on several.
  Which types may cross a worker or be shared across workers (Rust's `Send` and `Sync`) is its
  own RFC, with locks and atomics (SH-87). Scoping settles lifetimes, not sharing.
- **Closures of unknown lifetime** (Swift's `@escaping`): a kind that copies every capture and
  may be stored anywhere. No stdlib function needs one; it comes with a use case, together with
  who owns and releases the stored copy. Until then, a function that stores a `fn` parameter
  through a reference it cannot trace is unchecked (Roots).
- **Declared stack-only types** (RFC-099 part 1) for values that are frame-bound for reasons other
  than a closure, such as a cursor into a local array.

## Worked examples

User functions (`fetch`, `open`, `job_tag`, ...) are placeholders.

**Callbacks that run at once.** Unchanged.

```flang
fn summarize(orders: &List(Order), vip: &Set(CustomerId)) Summary {
    let total = 0i64
    let vip_count = 0usize
    orders.each {
        total = total + it.amount                  // borrows and writes `total`
        if vip.contains(it.customer) { vip_count = vip_count + 1 }
    }
    return Summary { total, vip_count }
}
```

**Lazy chains.** Usable in the block that builds them, never returned.

```flang
fn vip_total(orders: &List(Order), vip: &Set(CustomerId)) i64 {
    const big = orders.iter().filter { vip.contains(it.customer) }
    let total = 0i64
    for o in big { total = total + o.amount }
    return total
}

fn vip_orders(orders: &List(Order), vip: &Set(CustomerId)) List(Order) {
    return orders.iter().filter { vip.contains(it.customer) }.to_list()
    // returning the chain itself is an error: its closure borrows `vip`
}

let kept = list(4)
for batch in batches {
    const min = batch.threshold
    kept.push(batch.items.iter().filter { it.amount > min })
    // error: the chain borrows `min`, which ends with this iteration, and is
    //        stored in `kept`, which outlives it
    const p = &kept
    p.push(batch.items.iter().filter { it.amount > min })
    // error: stored through a reference, whose target may outlive `min`
}
```

**Closures collected in a loop.** Refused: the closures would outlive the bindings they borrow.
Collect results instead, or keep the list inside the iteration.

```flang
let fs: List(fn() i32) = list(4)
for i in 0i32..3 {
    fs.push({ => i })
    // error: the closure borrows `i`, which ends with this iteration, and is
    //        stored in `fs`, which outlives it
}
```

**Tasks.** `log` lives in the owned body's top block and `pages` outside it, so both are borrowed;
`url` is a loop binding, so it is copied (a `&OwnedString` into `urls`, which outlives the scope).

```flang
fn fetch_all(urls: &List(OwnedString)) List(Page) {
    let pages = list(urls.len)
    concurrent {
        let log = open(log_path)
        defer log.close()
        for &url in urls {
            scope.launch {
                log.write(url)
                pages.push(fetch(url))
            }
        }
    }
    return pages
}

fn start_all(s: &Scope, urls: &List(OwnedString)) {
    let n = 0
    for &url in urls {
        s.launch { fetch(url) }                    // `s` is a plain parameter: copies `url`
        s.launch { n = n + 1 }
        // error: `n` is copied, since a task may outlive `start_all`, and a copy is read-only
    }
}
```

**`select`.** A handler borrows the body's locals, as RFC-045 intends.

```flang
const event = select {
    const tag = job_tag(id)
    let log = open(log_path)
    defer log.close()
    for &ch in extra {
        on(ch.recv()) { log.write(tag); Event.Extra(tag, it) }   // copies `ch`, borrows `log`
    }
    on(stop.recv()) { Event.Stop(tag) }
}
```

## What changes in the stdlib

- `spawn(self: &Scope, body: #scoped fn() $T)`, both overloads, and
  `launch(self: &Scope, body: #scoped fn())`. The slot holds a copy of the closure instead of the
  `fn` value.
- `select` arms: `handler: move $F where F: #scoped fn(...)`. Arms already keep the handler by
  value.
- `concurrent` and `select` take owned bodies (`where F: owned fn(...)`, RFC-045), which the
  receiver rule needs.
- The `std.iter` adapters keep their `fn` fields; their values become frame-bound.
- The colocated tests in `list.f`, `iter.f`, `dict.f` and `set.f` mutate through a captured
  reference under a comment from RFC-014 ("Captures are by value and read-only"); they write the
  binding directly.

## Error codes

New entries in `docs/error-codes.md`; the ones without a number are numbered when implemented:

- E2166: a frame-bound value returned that borrows the function's own bindings;
- E2167: a frame-bound value stored where it outlives its home block, or in a module-level `const`;
- a frame-bound value captured by copy;
- a non-copyable value captured by copy;
- a write to a copied capture;
- `#scoped` outside a parameter type or a bound;
- a `fn` value where a `#scoped` one is expected;
- `#scoped` together with `#foreign` or `owned`.

## Implementation

Requires RFC-045's owned closures, which give `#scoped` its receiver.

1. **Parser** (`flang_parser`). `#scoped` before `fn` in type position, as `#foreign`; the
   function type node gains its kind.
2. **Checker** (`flang_typer`). Function type identity includes the kind, with the conversion
   above. A lambda's capture mode per capture, from its slot, the receiver rule and the capture's
   block. The frame-bound bit, derived beside the copyable bit. Home blocks and the escape checks,
   per function, only where frame-bound values occur. Writes to copied captures.
3. **Lowering.** A copied capture is a by-value field of the closure struct instead of a `&T`
   field. A `#scoped` closure struct starts with its size and alignment.
4. **Runtime.** `spawn` and `launch` size their slot from the header and copy the closure into it.
5. **Harness.** One test per error; closures collected in a loop refused; a returned chain
   refused; a chain stored through a local reference, and through a lambda capturing the target,
   refused; tasks started in a loop see distinct bindings; the helper copying everything.
6. **Promote**, then the stdlib changes above (seed rule).

## Decisions

### Decided (2026-11-22, by the owner)

| # | Decision |
| --- | --- |
| 1 | A loop binding is a new binding each iteration; closures must observe that. |
| 2 | The slot decides how a closure captures: `fn` borrows, `#scoped` borrows what outlives the scope and copies the rest. |
| 3 | A copied capture is read-only, and a non-copyable value is never captured by copy. |
| 4 | A `fn` closure has a defined lifetime: it captures by reference, may write captures, and may capture non-copyable values. |
| 5 | Frame-bound values are derived, not declared. A lazy chain cannot leave the block that built it; returnable chains wait for a use case that cannot be written otherwise. |
| 6 | No kind for closures of unknown lifetime until a use case needs one; the copy-everything rule lives on as the `#scoped` fallback. |
| 7 | An explicit reference for shared state in tasks is acceptable where the receiver rule does not hold; `#scoped` removes it where it does, as Kotlin's structured concurrency bounds children by their scope. |

### Decided (2026-11-23, by the owner)

| # | Decision |
| --- | --- |
| 8 | A write to a binding after a `#scoped` closure copied it is a snapshot (C++ `[x]`): the closure keeps the value it copied. Refusing it would need a second analysis. |
| 9 | Any module may declare a `#scoped` bound; the callee's obligation is documented, as an owned closure's owner's is. |

### Open
3. RFC-099: replace its binding rules with this RFC's derived ones and keep part 1 (declared
   stack-only types) as its subject, or drop it?
4. Collecting closures across iterations has no form until a kind for closures of unknown lifetime
   exists. Acceptable until a use case appears?
5. Spelling: `#scoped`.
