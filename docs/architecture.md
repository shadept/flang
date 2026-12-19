# FLang Compiler Architecture

## Compilation Pipeline

```
Source → Lexer → CST → AST → Source Generators → Checker → Lowering (FIR) → Optimizations → C Backend → C99 → cc → Native
```

| phase | lives in |
|---|---|
| Lexer, CST, AST projection, comptime | `lib/flang_parser` |
| Manifest/import resolution, the module loader | `lib/flang_analysis` |
| Type inference, registries | `lib/flang_typer` |
| AST → FIR lowering, symbols, layout, the build driver | `lib/flang_driver` |
| FIR, optimization passes, C backend | `lib/flang_codegen` |

`AnalyzedProject` carries a load's module set, its `TypeCheckResult`, and the registries the next demand reuses; phases hand it along rather than referencing each other.

### Imports and visibility

`Compilation.ModuleImports[M]` records the modules `M` imports (private + public); `ModuleReExports[M]` is the subset declared with `pub import`. `GetVisibleModules(M)` is a cached transitive closure: starting from `{M} ∪ ModuleImports[M]`, follow `ModuleReExports` edges only — never `ModuleImports` — and union the result. This implements the spec's rule that bare imports are non-transitive while `pub import` re-exports propagate.

Lookup is filtered through this set: `FunctionRegistry.Lookup` and `TypeRegistry.LookupNominalType` accept a `visibleModules` argument; symbols defined outside the visible set are excluded from candidates. FQN-style references (containing a dot) bypass the filter — an explicit dotted name is unambiguous.

Generic body checking pushes the call-site module onto `InferenceContext.SpecializationCallers`. `GetVisibleModules()` unions this stack with the current module's visibility, so a generic body can dispatch to user-defined overloads imported by the caller (e.g. UFCS extensions) even when the generic's defining module does not import them.

Module origin (`Stdlib`, `Project`, `External`) is tagged at load time in `ModuleOrigins` and used to scope project-level features. `flang.toml [imports].global` lists modules that are injected as implicit private imports into every `Project`-origin file, and the manifest reader adds `std.prelude` to that list unless `[imports].std = false` or the project is the stdlib's own; stdlib and (future) third-party modules are unaffected.

### Project kind (`[project].kind`)

`kind` is a **mandatory** field in `[project]`, one of `"exe"` or `"lib"`:

- `exe` — `flang build` compiles and links a native executable. A `main` entry point is required (the C linker errors otherwise).
- `lib` — `flang build` compiles the generated C to an object for validation but does **not** link, and no entry point is required. A library is consumed by *source* (see Dependencies), so no binary artifact is needed; the object is the proof it compiles. The output lands at `<output>/<name>.obj` (or `.o`).

`flang init` writes `kind = "exe"` and a `src/main.f`; `flang init <name> --lib` writes `kind = "lib"` and a `src/<name>.f` exporting a `pub fn`. `flang test` is kind-agnostic — it always synthesizes a test runner with its own entry point.

The source root for a `**/*.f`-style glob with no static prefix is the project directory itself; this is what lets a project (e.g. `std`) whose files sit directly under its root resolve its own `import <name>.foo` to source rather than re-loading a packaged copy off the stdlib path.

### Dependencies (`[dependencies]`)

Path-based libraries are declared under `[dependencies]` in `flang.toml`:

```toml
[dependencies]
flang_parser = { path = "../lib/flang_parser" }
```

`DependencyResolver.ResolveDirect` loads each dep's own `flang.toml`, validates that `[project].name` matches the table key, and resolves the dep's source root. The mapping `(dep_name → source_root)` is threaded into `Compilation.DependencySourceRoots` and consumed by two symmetric paths:

- `Compilation.TryResolveImportPath` — when the first segment of an import path matches a dep name, the remainder resolves against the dep's source root (`import flang_parser.lexer` → `<dep_src>/lexer.f`).
- `TemplateExpander.DeriveModulePath` — when a parsed file is under a dep's source root, its module path is prefixed with the dep's name (so the symbol registry agrees with the import side).

The dep's `[project].name` IS its import namespace; library files live directly under the source root, never inside a redundant `<source_root>/<name>/` subfolder. This mirrors how the current project resolves its own imports. Resolution is flat (no transitive deps), path-only (no registry, semver, or lockfile). Per-dep `[build.<os>]` libs/cflags/headers carry through to the consuming project's link line.

### Self-hosted library layout

The self-hosted compiler is its pipeline libraries plus the `compiler` exe. Edges run one way; `flang_driver` is the only one that sees both halves of the pipeline. `flang_fmt` (the formatter) sits outside the pipeline chain: it depends only on `flang_parser` + `flang_core` and is consumed by `compiler` for `flang fmt`:

```
        flang_core        flang_codegen   flang_bindgen
         ^      ^              ^               ^
         |      |              |               |
  flang_parser  |              |               |
         ^      |              |               |
         |      |              |               |
    flang_typer |              |               |
         ^   ^  |              |               |
         |   |  |              |               |
         | flang_analysis      |               |
         |   ^                 |               |
         |   |                 |               |
        flang_driver ----------+---------------+
             ^
          compiler
```

| library | holds | job |
|---|---|---|
| `flang_core` | spans, diagnostics | shared vocabulary |
| `flang_parser` | lexer, parser, projector, comptime | text to AST |
| `flang_typer` | checker, inference engine, registries | AST to `TypeCheckResult` |
| `flang_analysis` | `analyze.f`, `resolver.f`, `project.f` | manifest and import resolution, the BFS loader, the front half end to end |
| `flang_driver` | `lower.f`, `symbol_table.f`, `layout.f`, `compile.f` | checked program to FIR, then drives codegen, `cc` and the link |
| `flang_codegen` | FIR types, C backend | FIR to C |
| `flang_fmt` | `fmt.f` | CST-trivia rewriting formatter behind `flang fmt` |
| `flang_bindgen` | `lexer.f`, `parser.f`, `consteval.f`, `macros.f`, `emit.f` | preprocessed C to a `vendor/` binding module; no dependencies, no IO |

`flang_bindgen` stands outside the chain too, depending on nothing: `flang_driver/bindings.f` runs the preprocessor through `flang_codegen` and hands the text over.

`flang_driver` depends on `flang_analysis` rather than the reverse: lowering needs a checked program, and `compile.f` orchestrates both halves. Keeping `compile.f` on the lowering side is what stops the two libraries forming a cycle - the lowering `test {}` blocks build their fixtures through `analyze_source_set`.

### Self-hosted import resolution (`flang_analysis`)

`flang_analysis/resolver.f` owns import resolution: `resolve_import` applies the project-name, dependency-name, then include-path rules (stdlib root via the `--stdlib-path` flag, then the working dir), and `module_fqn` is its inverse, classifying a file path under the project / dependency / stdlib roots. Dependency source roots come from reading each dep's `flang.toml` and taking the static prefix of its `source` glob.

`flang_analysis/analyze.f::analyze_project` is the BFS loader: it seeds the queue with the project's globbed entry sources plus the auto-imported `core.prelude`, follows each module's imports, deduplicates by file path, and type-checks the whole set through a single `check_all`. The module FQNs (not file paths) are passed as the per-module paths so symbol registration and visibility agree. Visibility is built in `flang_typer/checker.f::build_visibility` from the modules' `ImportDecl`s — `{M} ∪ imports(M)` then the `pub import` re-export closure, matching `GetVisibleModules`. `compile.f::build_program` lowers every module into one FIR program for a single link. `examples/multimod` is the end-to-end witness. Each module's text comes from `analyze.f::read_source`, which returns a supplied buffer when the caller named that path in `analyze_project`'s optional `overrides` map (an editor's unsaved text) and reads the file otherwise; keys are the forward-slash paths `resolver.normalize_sep` produces, so a key spelled any other way misses silently and compiles the stale file. `flang build` passes no overrides. (Known gap: structs crash the typer — see [known-issues.md](known-issues.md).)

## `std.io` layering

Split by what the caller holds, with every syscall under `std.io.internal`:

```
std.io.types             FileKind, FileInfo, FsError, IoError   no deps, no syscalls
std.io.internal.fs       filesystem #foreigns + fs.c            raw_* over FsError
std.io.internal.stream   descriptor #foreigns + stream.c        os_* over IoError
std.io.fs                a path      stat, exists, rename, walk_dir, glob, cwd
std.io.file              a File / FileStream   queries, open, stdin/stdout/stderr
std.io.dir               an open Dir    entries, create_dir, remove_dir
std.io.stream            a stream    ReadStream/WriteStream, operations, Text(S)
```

`internal.fs` declares every filesystem `#foreign`, and
`internal/fs.c` is the only place three per-platform disagreements are
resolved: errno / Win32 codes (translated to `FsError`), `O_*` open flags
(selected from a portable mode integer), and NUL-terminated C strings (copied
from the caller's `String` view, so no caller can forget). `file` translates
`FsError` into `IoError` through `internal.stream`'s `io_error_from_fs`, and
`dir` into `DirError`, one function each, so a new errno mapping is added once,
in the shim, and lands everywhere.

`std.io.file` follows RFC-049 §4.5. A `File` is a path with queries (`exists`,
`size`, `kind`, `absolute_path`, `rename`, `remove`) and no OS handle; `stream`
or `open` returns a `FileStream`, which owns its descriptor, or a
`Text(FileStream)`. `stdin`, `stdout` and `stderr` are `StdStream` constants:
copyable, never closed from FLang, so each always means its descriptor number.
`FileStream` and `StdStream` also offer `Reader` / `Writer` (the interfaces
formatting and codecs use) through hand-written vtables, because `#implement`
would need byte-level `read` / `write` functions that shadow the stream
operations.

`std.io.stream` is RFC-049's stream layer. A stream type implements the
`ReadStream` / `WriteStream` contracts (`try_read` / `try_write`, which never
wait, and `fd`); `read`, `write`, `read_all`, `read_exact`, `write_all`, `copy`
and the `Text(S)` reads are written once over them and return operations whose
`.await()` performs the call. Waiting lives in two private functions,
`read_once` and `write_once`: on `Ok(null)` they await the reactor's
`readable` / `writable` and retry, which parks the task inside a scope and is a
blocking `poll(2)` outside one. `read` and `write` are also select arms: an arm
waits for readiness, and its `done` performs the syscall, so it wins only once
the syscall completes and arms again if it would still block. A readiness wait
cannot fail: an error counts as ready and the syscall that follows reports it.
`StdStream` polls with a zero timeout before each `try_` call, because the
inherited descriptors are blocking and making them non-blocking would change
them for every process sharing them. `internal/stream.c`
returns raw errno and sorts it into an `IoError` tag, so `Other(errno)` keeps
the number.

`std.io.types` exists because the lowest module cannot import the ones above
it, and because a qualified variant (`FileKind.Dir`) only resolves when its
declaring module is imported directly — see `docs/known-issues.md`.

Traversal (`walk_dir`, `glob`) lives in `fs` rather than `dir`: it yields
paths, and the directory handles it holds are an implementation detail. `Dir`
re-exposes both as `d.walk()` / `d.glob(pattern)` rooted at itself.

`std.path` is deliberately outside this tree. It is pure string algebra with
no filesystem access, which is what lets the compiler use it for `#line`
directives, module-path resolution, `flang.toml` globs and cache keys without
touching a disk. The two functions that did read the world, `cwd` and
`to_absolute`, moved to `std.io.fs`.

## AST Design

- **Top-down only.** No parent pointers. Context is passed down during traversal, never looked up.
- **Two-phase properties:** Parser creates immutable syntactic data (names, operators, structure). `HmTypeChecker` later writes mutable semantic fields (resolved types, targets, operators). Semantic fields are nullable, null until type checking.
- **Analysis logic lives in dedicated solvers/visitors**, never in AST node methods.
- **Recursive children are `&T` into the module arena.** A category enum is as
  large as its largest arm, and an arm is as large as the nodes it stores by
  value, so one fat field sets the price of every node in the category: a bare
  `break` used to cost 440 bytes because `LetStmt` carried an `Expr` (240) and
  a `TypeExpr?` (112) inline. Every recursive child - `Expr`, `TypeExpr`,
  `Pattern`, `BlockExpr` - is therefore stored as a reference, boxed into the
  module arena at projection time (`Projector.boxed` / `boxed_opt`). Boxing
  moves bytes *within* the arena; it introduces no lifetime and no free
  obligation, and `Module.deinit` still reclaims everything in one call.

  | | before | after |
  |---|---|---|
  | `Expr` | 240 | 104 |
  | `Stmt` | 440 | 104 |
  | `Decl` | 408 | 136 |
  | `FunctionParam` | 400 | 64 |
  | `LetStmt` | 432 | 88 |
  | `ExpressionStmt` | 264 | 32 |
  | `IfExpr` | 168 | 56 |
  | `LambdaExpr` | 232 | 72 |

  `Expr`'s floor is now `InterpolatedStringExpr` (96) and `Stmt`'s is
  `IfDirectiveStmt` (96); both are `List`-shaped, so the next move on either is
  the list header, not another box.
- **Brace lambdas (RFC-039).** The parser decides `{` with fixed lookahead:
  in call-argument position it is always a lambda; after a lowercase name,
  a call through one, or a `.name` member on the same line (and outside an
  `if`/`while`/`for` header, `Parser.stop_at_brace`) it is a trailing lambda;
  elsewhere it is a lambda only when `=>`, `ident =>`, `ident ,` or
  `ident :` follows. An uppercase name or a primitive before `{` is
  construction. In the CST a brace lambda is a `LambdaExpr` opening with `{`
  whose body is a `BlockExpr` without its own opening brace that holds the
  lambda's `}`, so the body's span (a node id) never equals its trailing
  expression's. The projector appends a trailing lambda as the call's last
  positional argument (`LambdaExpr.trailing`); overload resolution maps it
  to each candidate's `DeclParams.trailing_slot` (its last callable
  parameter with only defaulted ones after it), and the call records a
  parameter-ordered argument list for lowering. An arrow-less lambda projects
  with one `it` parameter spanning its `{`; the checker types it after the
  call resolves (`DeferredLambda`), from the function type or `fn` bound of
  the slot it fills, and `LambdaExpr.params_at` drops `it` at arity zero for
  every pass after it. A parameter's `#it(name)` (RFC-045) lands in
  `FunctionParam.it_name`; when the call commits, `note_it_names` maps each
  arrow-less argument to its parameter and parks the name in
  `Checker.it_names`, `check_lambda` binds the parameter under it, and
  `LambdaInfo.it_name` carries it to lowering, which binds by name.
- **Child collections are `T[]` slices into the module arena.** The projector
  runs with the module arena as the context allocator, builds each list there
  and freezes it (`arena.freeze`), so a node holds no
  owning container and every AST type is copyable: the module, its chunk
  modules, the checker's tables and synthetic nodes share nodes by plain copy.
  Only `Module.decls` stays a list, since the module owns it and appends to it.
  A pattern it cannot project is recorded by span and reported (E2115) after
  the projection leaves the module arena, so no diagnostic text lands there.
- **Loop labels (RFC-042) are resolved by the parser.** It keeps the open
  loops as a stack (a lambda body raises its floor, so outer loops are out of
  reach), reports E1006/E1007 and E1055-E1057 and W1005, and records every
  label occurrence with its declaration in `Cst.labels`, which the projector
  turns into `Module.labels` for the LSP. The AST carries only the names
  (`label: String?` on `ForStmt`, `WhileStmt`, `LoopStmt`, `BreakStmt`,
  `ContinueStmt`): the ownership pass (`OwnPass.loops`) and lowering
  (`LowerCtx.loops`) each keep a stack of loop frames and pick the innermost
  frame carrying the name, trusting the parser that one exists.

## Type System

- **`InferenceEngine`** handles type unification and resolution. Short-lived per function scope. Holds active generic substitutions. Coercion rules (e.g., `u8` → `u16`, `comptime_int` → `i32`) are implemented via `IInferenceCoercionRule`.
- **Eager monomorphization.** Generic functions are instantiated with concrete types during type checking. `HmTypeChecker.EnsureSpecialization()` deep-clones the generic body, substitutes type parameters, and type-checks the specialization. Generic templates never reach IR.
- **Iterator protocol:** Any type used in `for` must have `iter()` returning a type with `next()` returning `Option[E]`.
- **`TypeLayoutService`** computes memory layouts (alignment, offsets) for struct types, used by lowering for implicit reference passing of large values.
- **`op_deref` peel:** For field access, when `member_deref_retry` can't find a field on a nominal type it resolves `op_deref(&Type)` and retries on the target, hop by hop. For UFCS calls `resolve_overload` probes the receiver's shapes in tiers across all candidates - as written, then adapted value<->`&T`, then each `op_deref` hop by reference and by value (`RecvAlt`, built by `deref_alternatives`) - and moves to the next tier only when nothing matched (`peel_needed`). Arguments peel in `probe_candidate`: a failed unify retries through `peel_arg` (by reference, then by value when the peeled type is copyable, fewest hops first, `2 * hops` of penalty), and the winner's chain is recorded per argument node by `commit_arg_peel`, which `lower_arg` replays. Binary operators peel through `binary_dispatch`: operand chains from `operand_chain`, fewest hops first, hops recorded on the operator node and replayed by `lower_operand`. The winner's `hops` selects the chain prefix `commit_deref_chain` records on the call node (`receiver_derefs`); lowering replays it as function calls before the field GEP or function call. The protocol operators go through the same path via `receiver_pick`: `check_index` (`op_index_ref`/`op_index`, chain on the index node), `try_set_index_assignment` (`op_set_index`, chain on the assignment node) and `resolve_for_protocol` (`iter`/`iter_ref`, chain on the body node beside the `iter` pick), and `index_operator_call`, `set_index_operator_call` and `lower_for_iter` replay them through `lower_deref_receiver`. So `xs[i]` and `for x in xs` on a wrapper compile exactly as `xs.op_index_ref(i)` and `xs.iter()` would.

**Scoped types (RFC-046).** The projector records every `type` in a block (as a `Stmt.Type`) or in a
struct or enum body (on the body's `types`) on `Module.local_types`, with its scope: blocks and type
bodies share one tree, `Module.scope_parents` linking each to the one around it. Each entry carries
its display path (`Tree`, `Node`) and the type parameters of every enclosing scope, outermost first
(the function's `$T` names, then each enclosing type's). The checker registers them in the module's
two passes beside its own declarations, as `{module}.#{path}#{k}` (`k` their index in
`local_types`): `module_of` ends the module at `.#`, so retirement and re-demands treat them like
declared names, and no bare-name lookup can match the last segment (`is_scoped_fqn` keeps their
variants out of `lookup_variant`; `declared_name` shows the path). Bodies resolve with the frames of
the scopes around them open (`open_scope_chain`, plus `open_body_types` for the type's own body);
`check_block` opens a frame for the types a block declares (`local_scopes`), and
`find_nominal`/`find_variant` and `resolve_named` consult those frames before the registry. A scoped
nominal takes the enclosing parameters as leading type parameters (`local_generics`), filled at
every bare use from the bindings in scope (`local_implicit_args`). `link_nested_types` maps each
struct or enum to its body's types (`nested`) and checks `pub`; `resolve_nested` answers
`Owner(args).Name`, the owner's arguments leading, and `enum_receiver`/`nested_type_value` the same
paths in expressions. The parser turns `Owner.Name { ... }` into a construction whose head the
projector reads back as a projection.

**Contracts (RFC-035).** A contract declaration is a `type` whose body is `contract { ... }` or a
`+` combination; it lives in the alias table, so lookup, visibility and re-demand change detection
are an alias's, and naming one where a type is resolved is E2138 - except while a parameter's own
type resolves (`sugar_ok`, kept through `&` and `[]`): there `contract_param` mints a type
parameter named by the occurrence's span, lowers the contract onto it (`sig_sugar`, appended to the
signature's atoms) and pushes it to `sig_tps`, so the rigid check and instantiations bind it like a
`$T`. Such a function has no `$` in its AST, so the body pass (`template_id_of`) and lowering (a
scheme that quantifies) ask the registry rather than `declares_generic`. `validate_contract_decl` checks
the declaration against a placeholder `Self` in the body pass. A signature's `where` clause is
lowered once, in `register_function_sig`, to `fn_bounds[id]`: a flat list of `BoundAtom`s
(`Copyable`, `Callable` with a function type, `Require` with a name and a function type), all over
the signature's own variables, with `Self` bound to the constrained parameter and each associated
type a fresh variable; the variables only atoms mention are added to the scheme's quantified set.
`check_bounds` instantiates the atoms with a call's bindings and asks each for a `Verdict`: a
`Require` resolves its call through `satisfy_pick` (the method-call path of `receiver_pick`,
without recording, and never taking a by-value receiver's address) and unifies the declared return
exactly, or, for an operator name, holds where the operator applies (`operator_verdict`: a
payload-less enum's tag compare, `operator_match`'s derivations); a `Callable` matches a function type,
a closure's signature or an `op_call`. It runs speculatively in three places: `probe_candidate`
(a failing bound drops the candidate; the atoms that held become `ProbeCost.held`, a ranking key
after specificity), the commit in `resolve_overload` (what the atoms solved is kept, which is how
`$T` and a lambda's parameters get pinned), and `check_call_bounds` in the drain (E2134). Nested
bound checks are depth-limited (`MAX_BOUND_DEPTH`) and decide `copyable` too, and a candidate whose
bound fails stays refused there; diagnostics raised while probing are dropped.

**Associated types and type-parameter bounds (RFC-036).** Lowering a bound also returns the
associated types it declares as `Member`s, by path relative to the subject (`Item`, `Iter.Item`).
They are bound as type bindings named by their full path (`I.Item`, interned in `paths`), and in a
signature pushed to `sig_tps` beside the `$T`s, so an instantiation (`instantiate`) and the rigid
check (`bind_rigid_params`) bind a projection exactly as they bind a `$T`. A projection is a lookup
of that path (`resolve_projection`). While a signature resolves (`sig_open`), a path no bound has
declared yet gets a placeholder its later declaration unifies with (`bind_member`), and one never
declared is E2142. A struct's or enum's parameter bounds are lowered in `lower_type_params` to
`nom_bounds[id]`. `apply_nominal_bounds` runs at every application `resolve_named` builds: in a
signature it appends the instantiated atoms to the function's (`sig_implied`; those a parameter's
type implies are marked `from_param`, and `check_call_bounds` reports them only when no error is on
record) and binds the
members under the argument's parameter name. In a body (`check_apps`) it checks them
(`check_app_bounds`). A field typed by a projection keeps the associated variable, which the
definition lists in `assoc_params`. `solve_instance` runs the definition's atoms for a ground
instance and records the solution in `NominalRegistry.assoc_solved`, keyed by the instance's
interned `Ty`. Every field substitution reads it through `instance_subst`: the checker's
(`member_subst`, which falls back to the argument's path binding inside a generic body),
copyability, and layout's `member_ty`. The checker solves lazily (field lookup, patterns,
`ty_copyable`) and, before the result is handed on, `solve_all_instances` sweeps every type
lowering can meet. Variables the resolve pass mints beyond one per type parameter are recorded per
module (`resolve_burn`), so a demand carrying the bodies burns the same count. A re-collected type
whose bounds spell differently (`bound_texts`) invalidates the carried bodies and signatures as an
alias edit does: what other modules implied from it is stale.

**Ownership pass.** After a body is checked, `own_check_body` walks it a
second time to decide liveness for non-copyable values (RFC-028). It is a
separate walk because it needs facts inference produces - every node's
type and every call's target - and because it visits a loop body twice
where inference visits it once. It is an abstract interpretation over the
AST rather than a built CFG: the lattice is the set of moved places, a
declaration node plus a field path ("" for the whole binding, `a.log` for a
field moved out of it, RFC-033 rule 10); branches take the union
of the paths that reach the merge, and a loop takes the union of its entry
with what its back edge carries, silently, before the reporting pass runs
from that state. A binding declared inside the body is live again at the
top of every iteration: a `let` at its declaration, a match arm's pattern
bindings when the arm is entered. The back edge's state therefore reaches
only bindings that outlive the loop. `defer`
bodies are held per open scope and walked where
they fire, on every path that exits: falling off the block, `return`,
`break` and `continue`. Nothing in it unifies, and it reports at the
outermost open instantiation, so a copy rejected inside a generic body
names the caller's line. A generic body is also checked once against rigid
type parameters (`check_template_rigid`, RFC-029): an engine variable that
unifies only with itself or an unbound variable, non-copyable unless the
signature bounds it `copyable`. It runs in scratch tables (results, parked
work, pending specializations, none of which instantiate) and keeps only the
ownership pass's diagnostics, so a copy of `T` is reported at the declaration.

Each expression is walked with the slot it flows into (`OwnSlot`, RFC-033):
a read, a by-value destination, a `move` parameter, the function's result,
a `match` scrutinee, or a slot only a copy fills (`[v; n]` elements, the
`?.` payload). `own_expr` walks the operands (`own_operands`), then makes
the one copy-or-move decision for the expression itself (`own_transfer`):
`own_form` classifies it as a place, a value built where it stands, or a
form that forwards its slot inward (blocks, `if`, `match`, `??`), and the
slot, the form, copyability and a written `move` decide between read, fresh,
copy, move and refusal. Giving a place up is `own_give_up`, one dispatch on
the place form for `move` and owning slots alike. Sugar is classified and
walked as its desugar: a recorded desugar block (interpolation) replaces
the node, a resolved `op_*` operator, `op_index` or `op_set_index` is the
call (`own_op_call`), a `for` iterable and a `?` operand flow into the
recorded `iter` / `op_try` pick's first parameter (`own_protocol`), and
`a ?? b` is a match on `a` whose fallback takes the expression's own slot. A lambda literal reads its captures and
runs a pass of its own over its body (`own_lambda`): a capture of a name
the enclosing body only reads stays lent, any other is `captured` and may
not be moved out (E2131). A call
reads its parameters' modes off the callee - the declared parameters for a
function, the `move` mask on the `NFunc` type for a function value - and
the receiver follows the first parameter. By-value parameters declared
without `move` are collected as lent, and anything that needs ownership of
one is E2131. A non-copyable temporary in a read slot is E2132. After the
arguments, `own_overlaps` compares their places (root binding plus field
and element steps) for E2133. Two checks need no walk and live in the
checker: `move` in argument position (E2129, `report_argument_moves`) and
a `move self` receiver matched through a reference or `op_deref` hop
(E2128, `check_consuming_receiver`).

Each moved record says whether the move holds on every path that reaches
it (`MovedRec.all`): `own_join` keeps a move as soon as either path has
it, for E2123, and keeps `all` only where both do. Every scope records the
non-copyable values it owns (`OwnPass.owned`: `let`s, `move` parameters,
`for` variables), and each exit - the end of a block, `return`, `break`,
`continue`, and `?` through `own_early_exit` - runs its defers and then
`own_check_exit`, which reports W2006 for a value not moved on every path.
A warning from an instantiation is reported at the line in the generic
body, once. An `#intrinsic` body owns nothing it must release, which is
what lets `leak` end a value (RFC-043). A record with `MovedRec.empty`
says the place holds nothing on that path: it counts as released for
W2006 and is skipped by every use-after-move query. `own_match` records
the bindings of an owned scrutinee as parts of it (`OwnedRec.of`): moving
one spends the scrutinee (`own_spend_owner`) and makes the others owed;
an arm whose variant carries nothing owning, `null` and payload-less
inits record an empty place. Nothing moves through a reference, in any
module (RFC-050): `core.memory`'s slot functions move values as bytes,
outside the pass. `check_owned_fields` refuses `owned` on a field whose
type holds a reference (E2171), once per declaration.

A function type's parameter modes are part of its identity: `NFuncNode.moves`
is a bitmask keyed into the interner, so `fn(T)` and `fn(move T)` never
unify.

**Self-host side tables.** The self-hosted checker has no mutable AST
fields, so every semantic decision lands in `InferenceResults`, keyed by
node id (a span fingerprint). Beyond node types, resolved targets and
resolved operators, three tables carry call-shape decisions that
lowering cannot re-derive:

- `default_args` — the callee's default expressions for the parameters a
  call omitted, checked at the call site and appended after the explicit
  arguments.
- `arg_lists` — the COMPLETE parameter-ordered argument list, recorded
  when the AST's own order is not the call's order: a named-argument
  call (names select parameters) or a variadic call (the surplus is
  packed into one synthesized array literal). Lowering emits it in place
  of `call.args`; a call that needs one and has none refuses.
- `receiver_derefs` — the `op_deref` hops a receiver resolved through.
  On a call whose callee is a member access it means "peel the receiver
  through these"; on a call whose callee is NOT a member access it means
  "the callee value IS the receiver" (RFC-014 `op_call`), with an empty
  chain for the direct case.
- `receiver_adapts` — a UFCS receiver the winner took adapted between
  value and reference (`ByRef`, `ByValue`); a call with no entry passes
  its receiver as written. `lower_receiver` acts on it (a `ByRef` scalar
  temporary spills to a slot) and never infers the shape from types,
  which an open receiver bound to the parameter's shape would misreport.

**Self-describing results.** A node id packs `(file_id, start, length)`
into a `u64` and clamps a span longer than 64 KB or a file past 65535, so
it cannot be decoded back to the span it names. Every id the checker
mints goes through `checker.node_of`, which records the span in
`TypeCheckResult.spans`; `get_span` inverts an id, `path_of` maps a
`file_id` to its source path from `TypeCheckResult.file_paths` (owned
copies, so the snapshot names the file of any span it holds without the
project that produced it). `Field.decl_span` and `VariantDef.decl_span`
do the same for a struct field and an enum variant, whose declarations
have no node of their own. Both spans are metadata, outside a type
node's identity, so two records that differ only in where they were
written are still one type.

**CST storage.** The CST is struct-of-arrays: one `Cst` owns `nodes`,
`tokens` and one flat `children` array, and a node names its children as a
`ChildSpan` window into that array. A stored node is 20 bytes and a stored
child 8 (an index plus which array it indexes); the token list is *moved* in
from the lexer rather than copied, so a caller that hands tokens to `parser()`
must not free them itself. Consumers walk with `CstNode`, a stack cursor
carrying the stored record plus a `&Cst`, so `kind`/`start`/`end` read as
fields and children come from `child_count()` / `child(i)`.

The previous shape gave every node its own `List(CstChild)` — one heap
allocation per node — and stored children by value, so parsing copied every
token out of the lexer's array and every finished node into its parent's list.
On the compiler corpus that was 220,513 allocations and 407,353 token copies;
the flat form is three allocations per module, halves lex+parse peak memory
(19.7 MB to 8.4 MB) and cuts allocation count by 52%. It also settles
ownership — see the known-issues entry.

**Trivia is derived, not stored.** A `Token` is 32 bytes - kind, `text`, `offset` - and owns
nothing. Whitespace and comments used to hang off it as two owned `Trivia[]` slices plus the
allocator to free them: 40 of the token's 80 bytes, and a heap allocation per token, recording
views into a buffer that is kept alive anyway. Every byte between one token's text and the next IS
trivia by construction, so `trivia.f` walks it on demand (`trivia_in`, `trailing_end`,
`spans_newline`) and `Cst` exposes `token_leading` / `token_trailing`. `Token.line` went the same
way - the formatter and folding ranges count newlines as they walk, and the diagnostic path already
builds a `LineIndex`.

Two rules make the derivation correct. Every walk is **bounded by the next token's offset**: inside
an interpolated string the bytes after a hole's `}` belong to the segment token, not to the gap, so
an unbounded scan emits them twice. And a consumer must emit a token's **leading trivia before its
text and trailing after**, because the formatter reads `pending_newlines` immediately after a token
and expects the newline that follows it to be counted already. `trailing_end` is the split point:
at most one run of horizontal whitespace, one line comment, one newline.

On the compiler corpus this takes lex+parse from 509,347 allocations to 2,229 (243,408 of them were
trivia slices), churn from 299 MB to 62 MB, and lexing 36% faster. The losslessness invariant is
unchanged - concatenating leading + text + trailing over every token still reproduces the source
byte-for-byte - it is simply no longer materialised.

**AST arenas.** Each `Module` owns an `ArenaAllocator` holding its whole
AST, released in one bulk free (`ast.f`). Arena pages grow geometrically -
the first is `page_size` (4 KB), each subsequent page doubles up to
`ARENA_MAX_PAGE_SIZE` (128 KB). A fixed page size cannot serve both ends:
4 KB pages waste a fraction of every page and cost one `malloc` per page,
while a large fixed page wastes most of the only page a small module ever
allocates. On a compiler self-check the growth curve cuts end-of-page slack
from 32 MB to 11 MB and page allocations from 33,181 to 1,778, while a
module small enough to fit one page still costs 4 KB.

**Arena list growth.** An arena that never reclaims turns `List` growth into
a leak: `reserve` used to allocate a new buffer and free the old one, and
`arena_dealloc` was a no-op, so every buffer a list outgrew stayed for the
arena's lifetime. Three changes remove it.

- `DEFAULT_CAPACITY` is budgeted in **bytes**, not elements
  (`default_capacity`, `list.f`): 1 KB worth of elements, clamped to
  `[1, 8]`. A fixed element count makes the first allocation scale with
  `size_of(T)` - at 16 slots a `List(Stmt)` grabbed 7 KB to hold one
  statement. Rust's `RawVec::MIN_NON_ZERO_CAP` splits its minimum on
  element size for the same reason.
- `reserve` grows through `realloc` rather than alloc-copy-free, and
  `arena_realloc`/`arena_dealloc` handle the block at the bump cursor in
  place - the last allocation grows, shrinks, or is released by moving
  `page.offset`, copying nothing. `fixed_realloc` already did this; the
  arena was the outlier. (`realloc` carries no alignment argument, so a
  block that has to move takes 16-byte alignment rather than guessing the
  caller's.)
- The projector sizes each list from the CST up front
  (`child_capacity` over `node_child_count`, `projector.f`): the node
  children are an exact upper bound on the elements projected out of them,
  so a list is filled without ever growing. Counting the slots directly
  rather than through `child` keeps it under 1% of check time.

On a compiler self-check these take AST arena bytes from 155 MB to 66 MB,
peak RSS from 374 MB to 250 MB, and `flang check` from 717 ms to 413 ms.
With the boxed AST above the arena lands at 33 MB, RSS at 209 MB, and the
check at 388 ms.

**Interned types (RFC-024).** In the self-hosted checker `Ty` is a
4-byte handle (`pub type Ty = u32`) into a `TypeInterner` - one `TyNode`
per distinct type, children as handles sliced out of one flat array,
identity by structure. `Void`, `Never`, `Error` and the 14
primitives hold fixed ids (`type.f`), so the common leaves never hash.
Consequences:

- `a == b` on handles IS type equality; there is no structural `equals`.
- The lookup key is `TyKey`, a fixed-size struct with `#derive(eq, hash)`,
  so `Dict` settles collisions itself and interning allocates nothing on a
  hit. Variable-arity children do not fit a fixed struct, so a child
  sequence is interned separately as a cons chain and enters the key as one
  id; those ids live in their own space and never escape `interner.f`.
  Record fields carry a name and get their own cell type and dict, so the
  common lists do not pay for a `String` they never use.
- Consumers match shapes via `interner.node(t)`; diagnostics render via
  `interner.format`. A `Var` node keys on (id, level) because
  `generalize`'s free-variable walk reads levels off the node.
- The engine owns the table and interns as inference works (`fresh_var`,
  `unify` bindings, `zonk`, `substitute` all produce handles); a per-node
  ground bit makes `zonk` the identity on var-free subtrees.
- `check_all` moves the table into the `TypeCheckResult`, which is the
  single owner of every type's storage; the result's tables hold
  handles. Lowering resolves through `result.interner` (via
  `LowerCtx.it` - see the known-issues entry on reference-crossing
  mutation).
- The table must not outlive the module sources: record keys embed field
  names, which are views into them.

## Intermediate Representation (FIR)

Linear IR: `IrModule` → `IrFunction` → `BasicBlock` → `Instruction`. Merge points use phi-via-alloca (allocate slot, store from each branch).

Complex constructs (`for`, `if` expressions, `defer`, `match`) are desugared into basic blocks and branches during AST → FIR lowering.

Lowering keys locals by name (`HmAstLowering._locals`). A block is a lexical scope: it tracks the `let`/`const` bindings it introduces and undoes them on exit, so a name shadowed inside a block resolves back to the outer binding afterwards. Parameter copy-on-write promotions and pattern bindings are deliberately function-scoped and survive block exit.

### Parameter copy elision

`lib/flang_driver/src/param_escape.f` reads each checked body before `lower_function_body` emits
it, and a by-value aggregate parameter the body neither writes nor lets escape gets no prologue
shadow copy: it keeps the caller's pointer. It runs in lowering because lowering is where the
shadow is emitted, so a read-only parameter never gets one to delete. The elision is what spec
§3.2's value semantics permit, not a promise: whether a parameter shares the caller's storage is
unspecified. E2122 keeps the copy-on-write analysis sound, since a reference fabricated from an
integer could write through a laundered parameter address.

A non-copyable parameter gets no shadow whatever its body does (RFC-033): without `move` the
checker refuses every write (E2131), and with `move` the caller's binding is dead after the call,
so writing the caller's storage is unobservable. The copyable bit is read before the analysis.

The analysis is intraprocedural and reads no callee bodies - any tainted address reaching a call
argument is an escape. Its matches over `Expr`, `Stmt` and `Pattern` are total, so a new variant is
a build error there.

## Runtime Context (RFC-038)

Language rules are spec §4.4; this is how the pipeline carries them.

**Registration and checking.** A pass of its own, right before the signatures and re-run for every module each demand, registers each `ContextDecl` in `Checker.ctx_fields` (an `FqnMap(CtxField)`: type, `pub`, name, span), so a parameter default may read a field declared anywhere. The fields are snapshotted and compared across demands like `constants`, so a changed field set invalidates carried body slots. The constants phase checks each default against its type and refuses anything but a constant initializer (`is_const_init`, E2148), mirroring what lowering's `const_bytes` encodes. `context` types as the `core.runtime.Context` nominal only as a receiver or place (`check_receiver`); anywhere else it is E2149, and so is a method call on it that is not a field of function type. `context.f` resolves through `resolve_context_field` (own module's fields, then `pub` fields of visible modules; none E2150, two E2152) and records `RtContextField(fqn)` on the node, as each rebind `f = v` argument does. No body's check reads the assembled struct, so the LSP has no cross-module invalidation from it.

**Assembly.** At the end of `check_all`, `assemble_context` sorts every registered field by module FQN then source offset and installs them as the fields of `core.runtime.Context`'s definition, so ordinary layout queries size the context; `TypeCheckResult.context_fields` lists their FQNs in that order. Field names may repeat across modules, so lowering finds a field by FQN index, never by name, and `struct_field_lookup` ignores `Context`'s fields.

**Calling conventions.** `fir.CallConv` is `C` (`#foreign`, the generated entry points, constant initializers) or `Flang`. A `Flang` function's last two FIR parameters are the `const Context *` it runs under and `env` (RFC-037), after its own parameters and the sret pointer; lowering adds them in `lower_function_body` (closures and specializations included: a closure body's `env` is its capture struct) and `lower_test_block`. `emit_call` appends `LowerCtx.cur_ctx` and the callee's `env` (null except for a closure body called through its nominal type), and every `CallIndirect` (`cc = Flang`) appends the context and the `fn` value's own `env`. The C backend has no special case: both are ordinary `void*` parameters. A function type carries its convention (`type.f::FnConv`, part of the interned identity, `TAG_CFUNC`): `#foreign fn(...)` is one pointer (layout 8, a scalar for `ir_of`), not the pair. A `#foreign` function, body-less or not, is `ConvC`: a name in value position lowers to its `FuncRef`, a body lowers through `lower_function_body` with `conv = ConvC` (no context or `env` parameters, `cur_ctx` the root, external linkage), and a lambda the checker typed against a `#foreign fn` slot records `LambdaInfo.conv = ConvC` and emits the same way. A call through a `#foreign fn` value is `CallIndirect` with `cc = C` and the arguments alone. No thunk is generated anywhere; a by-value aggregate in a `ConvC` body or call is refused (known-issues).

**Function values** (RFC-037). A `fn(...)` type lays out as a 16-byte `{ code, env }` aggregate (`layout.f`), so it crosses calls by address and returns through sret like any aggregate. `fn_value` builds one in a stack slot: a function name or a non-capturing lambda pairs its `FuncRef` with null, and `closure_fn_value` (in `lower_adapted`) pairs a capturing closure's call body with the closure's address when the closure lands in a function-typed slot. A function name in a constant is a relocation at the pair's offset with a zero `env`. `lower_callee_value_call` loads both words and calls `code` with `env` last. The checker side is the `try_closure_to_fn` coercion in `inference_engine.f`, which reads the checker's closure table (`set_closure_table`).

**Linkage.** Every generated function is `static` except `main` and `Function.exported` ones: the `pub` functions of the build root's own modules when it is `kind = "lib"` (`build_program`'s `exports`). The C compiler then sees every caller, so it can drop an unused hidden parameter and delete a body it inlined everywhere.

**Root and entry.** `lower_root_context` encodes every field's default at its offset into one relocated global, `ROOT_CONTEXT_SYM`, pushed after every other global so the plain globals its relocations name precede it. FIR `main` takes no parameter and runs with `cur_ctx = GlobalRef(root)`, as the `__finit_*` constant initializers do; the test runner passes the root to `std.test.run_test` (lowering finds it by name), which rebinds the test's context and calls the test.

**Rebinding.** `lower_context_bind` builds the new link flat: it copies the current context into a frame slot, stores each named field at its offset, and lowers the body with `cur_ctx` pointing at the slot; afterwards `cur_ctx` is the outer operand again. Exits need no code. A `defer` records the `cur_ctx` of its registration site (`DeferCode.cx`, `IterRelease.cx`) and runs under it wherever it fires. A by-value field handed to a `&T` receiver is copied first (`in_current_context`), so the current context is never written.

## Coroutine Runtime (RFC-005)

The runtime has four layers. `stdlib/std/runtime/coro.c` implements machines, the only part FLang cannot express. `std.runtime.coro` schedules coroutines on machines. `std.runtime.reactor` parks coroutines on the OS (RFC-049 §2). `std.task` implements tasks and scopes on coroutines and re-exports the reactor's operations. Programs use `std.task` only, and adapters `readable` / `writable`. Every build compiles `coro.c` and `reactor.c`, like any other companion `.c`.

**Machines** (`coro.c`). A machine is a stack and the saved registers that resume it.

- `__flang_machine_new` reserves a stack: 1 MiB by default, with a guard page at its low end, committed by the operating system as it is touched. On Windows the stack is a fiber's (`CreateFiberEx`); on POSIX it is an `mmap` with a `PROT_NONE` page. Overflow faults on the guard page; there is no diagnostic yet.
- `__flang_machine_prepare` sets the function a machine runs next: a FLang `fn(&u8)` value, its argument and a context link. The machine calls it with the FLang calling convention, inside a `setjmp` catch point on its own stack.
- `__flang_machine_switch` suspends one machine and resumes another, recording the first as the second's resumer and preserving `errno`. When a function returns or panics, its machine records the outcome (`__flang_machine_finished`) and switches back to its resumer. A finished machine loops into its next function once prepared again, so machines, and their stacks, are reused and never freed.
- Switching uses Fibers on Windows; the calling thread converts itself to a fiber on first use and stays one. On POSIX it uses `flang_coro_switch`, top-level assembly for x86_64 (System V) and arm64 (AAPCS64). It pushes the callee-saved registers on the current stack, swaps stack pointers and pops the other side's, entirely in user mode. x86_64 also saves MXCSR and the x87 control word; arm64 leaves x18 alone, as Apple reserves it. `frame_init` lays out a new stack so that the first switch returns into `coro_main`, behind a null return address or frame pointer that ends backtraces. Other architectures do not compile.
- C never calls a FLang function by name, because the seed does not emit `#foreign fn` bodies; every function reaches C as a value.

**Scheduler** (`std.runtime.coro`). The scheduler's state is one module-level `const` struct whose fields are assigned: the run queue, the running coroutine and a free list of finished coroutines. `run_coroutines` resumes runnable coroutines in queue order until none is left. When a coroutine's machine finishes, `run_coroutines` marks the coroutine done and calls its `on_done` hook. A `wake` that finds its coroutine not parked is kept, so the next `park` returns at once. Finished coroutines return to the free list with their machines.

**Context links.** `spawn` runs its function under the caller's context link; `__spawn_in`, for the standard library only, under a given one. The link's address comes from `context_address()`, an `#intrinsic`: `lower_call` replaces a direct call with `cur_ctx`, and `gate_context_address` in the checker reports E2149 when a module outside `std` and `core` names it, called or as a function value. Its body panics, so an indirect call cannot produce an address. The link is borrowed, not copied; it belongs to the frame of the scope that took it, and that scope outlives every task running under it.

**Tasks and scopes** (`std.task`).

- Runtime memory comes from the pools' own allocators, never from the context's: the scheduler's for coroutines, `TaskPools`'s for the task table, scope records and the pooled arenas. Both default to `heap_allocator()`. A context allocator could be an arena freed after one scope, while the pools live for the process. Task records live in one table. A record is named by index and generation: freeing a record increments its generation, so a `Task` kept past its scope no longer matches.
- A task's function is a non-capturing lambda inside the generic `spawn`, so each result type gets its own and the layers below never know `T`. The task's slot, holding its job, body, result and an allocator over its arena, is the first allocation in an arena taken from the pool, which the task then runs under as `temp_allocator`. A task is freed, its record unlinked from the scope's doubly linked task list and its arena reset and pooled, when it finishes if launched and when awaited if spawned; `close_scope` frees the rest. A reset outside release builds overwrites the arena first (`reset_filled`). A spawned task runs under `context(job = &slot.job)`, a child of its scope's job, so `Task.cancel` reaches it alone; a launched task runs under its scope's job. A task record points at the job its task runs under.
- A scope record holds its job (a parent pointer and a cancelled flag; a job's `is_cancelled` walks the chain up to the constant background job, the default of `context.job`), its count of running tasks and its task list. Scope records are pooled.
- `max_concurrency` is a field of the scope record. A `spawn` or `launch` that finds the scope full links a `Starter` on its own frame into the record's list and parks; every finishing task wakes the whole list, and each starter checks again, leaving the list when it gets room or its job is cancelled. `start_task` queues a task while the scope is full (status `Queued`, a FIFO through `next_queued`), and a finishing task runs the first queued one before waking starters, so the queue is non-empty only while the scope is full and `live == 0` still means every task has run. A task whose job is cancelled is skipped instead of run (`skip_task`: done, never started) wherever it would start, and `wake_cancelled` skips the cancelled tasks still queued. `task_done` records whether the job was cancelled when the task finished; `await` then releases the result and returns `Err(Cancelled)`. `spawn(value)` and `launch(value)` use slots with an `A?` the entry takes the value out of before calling the body.
- `concurrent` opens a scope under `context(job = ...)` and takes `context_address()` inside that rebind, so the scope's tasks run under its link and job. Outside any scope, `concurrent` runs its body as a first coroutine and drives the reactor's `__run_until_idle` on the calling thread.

**Channels** (`std.channel`). A channel's state is a buffer (a `Deque`) and two FIFO queues of waiters; at most one queue is non-empty, and receivers wait only while the buffer is empty. A waiter lives in the frame of the operation that waits and names its coroutine. Whoever completes the wait moves the value through the waiter, which holds it behind an `owned` reference, sets the waiter's status and wakes the coroutine. `cancel` wakes the coroutine running each open scope's body when the scope's job is cancelled, and the coroutine running each task whose job is; open scopes are kept in a list for this. Every wait loops and checks again, so a wake without cause is harmless.

**Select** (`std.task`, `std.channel`). `select` keeps a `Select` on its frame: the arms that wait, in registration order, the arm that won, and an arena from a pool for the arm records. Each `op_call` overload on `&Selector(R)` first tries its operation without waiting (`try_recv`, `try_send`, the task's status). If that completes, `__decide` stores the handler's value at once, while the body runs. Otherwise `__wait` adds an `Arm`: a record holding the operation's state, the handler moved in by value and where the result goes, and an `ArmOps` of non-capturing lambdas inside the generic `op_call` that cast the record back (`done`, `withdraw`, `finish`, plus a `cancels` flag). A channel arm also queues a waiter whose `arm` names it. A counterpart dequeuing a waiter makes its arm the winner first (`__win`); a waiter of a select already won is dropped from the queue instead. `on.wait()` (`Select.finish`) parks until an arm has won, inside the body so that the handlers' captures are alive: through a counterpart, by being `done` (a task arm, which registers as its task's awaiter), or, once the scope is cancelled, as the first arm whose operation `cancels` (a channel arm), whose `finish` is then told so. Then every other arm is withdrawn: it leaves its queue, and a send releases its value. Last, the winner is finished, running its handler on the delivered outcome. A body that returns without `wait` has every arm withdrawn before `select` panics, so no channel queue keeps a record from the freed arena. `race` and `any` wait through `first_done`, which registers as the awaiter of every task in the list and parks until one is done.

**Reactor** (`std.runtime.reactor`, `reactor.c`). One per process, created at the first wait that needs it: a kqueue (macOS) or epoll (Linux) descriptor, a table of descriptor slots indexed by descriptor number, each holding a list of armed read waits and one of armed write waits, which one report wakes together (an exclusive wait, the kind a stream takes, panics when its list is not empty; a shared one, the kind a signal takes, joins it), and a binary min-heap of timers ordered by deadline, then by arming order. A wait (`FdWait`, `Timer`) lives in the frame of the operation that waits, or in its select arm, and names its coroutine; it is armed, fired or idle. `reactor.c` wraps only create, arm (set a descriptor's one-shot interest to a read/write mask: `EPOLL_CTL_MOD`, falling back to `ADD`, on epoll; one `EV_ONESHOT` filter per bit on kqueue), and wait (with a timeout, into an event array). Nothing is ever deleted from the kernel: a cancelled wait only leaves its slot's list, and the report the OS may still deliver finds the slot empty and is dropped. On epoll a report silences the whole descriptor, so after dispatch the waits it did not cover are armed again. A registration the OS refuses (epoll refuses regular files) counts as fired. `__run_until_idle` alternates `run_coroutines` with one wait on the OS, its timeout the earliest deadline, and returns when no coroutine is runnable and nothing is armed, which keeps `concurrent`'s "waits on something nothing will ever finish" panic. A child's exit reaches the reactor as a descriptor that turns readable when the child exits, so the reactor has no process filter: `std.process`'s `child.await()` asks `process.c` for one (a pidfd on Linux, a fresh kqueue holding the child's `EVFILT_PROC`/`NOTE_EXIT` on macOS), awaits `readable` on it, reaps with `waitpid(WNOHANG)` and closes it; with no such descriptor (a kernel before 5.3 or an emulator without `pidfd_open`, a child already a zombie) it parks on a short sleep between non-blocking reaps instead. On Windows `child.await()` blocks. The parent's pipe ends are non-blocking and every pipe end is close-on-exec, so a child never holds a sibling's pipe open. Select arms over the reactor follow the task arm's shape: the event only marks the wait fired and wakes the select's coroutine, and the arm's `done` decides. A signal reaches the reactor the same way, as a descriptor (`std.signal`, `signal.c`): the first `wait_signal` for a signal takes it over once for the process, blocking it and opening a `signalfd` on Linux, or ignoring it and opening a fresh kqueue holding its `EVFILT_SIGNAL` on macOS (the filter records arrivals of an ignored signal). The kernel keeps one pending arrival, so the descriptor stays readable until a completed wait consumes it; every wait on the signal is a shared read wait, so one arrival completes them all, and an arrival with nobody parked waits in the kernel for the next wait. On Linux the block covers only the thread that opened the descriptor. A spawned child that cannot exec writes the errno to a close-on-exec status pipe before exiting; the parent reads that pipe until exec closes it, so `spawn` fails with the reason instead of returning a child that exits 127. Between `fork` and `exec`, `process.c` resets every signal to its default action and empties the blocked mask, since `exec` keeps both. A child's unit is found afresh for each `terminate` or `kill` from the process table `process.c` lists (`/proc/<pid>/stat` on Linux, `proc_listpids` and `proc_pidinfo` on macOS), walked from the child by parent pid; `kill` stops each member it finds with SIGSTOP and looks again until no new member appears, since a stopped process cannot fork, then sends SIGKILL to them all. Sockets (`std.net`, `net.c`) are non-blocking and close-on-exec, and never raise SIGPIPE: writes go through `send` with `MSG_NOSIGNAL` on Linux, and sockets carry `SO_NOSIGPIPE` on macOS. A connect reports only that it started; the socket turns writable when it finishes, and `SO_ERROR` then says how. An accept that finds the connection already reset counts as nothing having arrived. The accept and connect arms work on descriptors and are shared by both families; each public operation passes a function that wraps the descriptor in its stream type. A Unix connect starts the same way as a TCP one, so it completes through the same writable wait. On Windows every wait blocks, so nothing reaches the reactor.

**Panics in tasks.** The generated `__flang_test_abort` first calls `__flang_task_catch_panic`, which jumps to the running machine's catch point. The machine finishes as panicked, the task's `on_done` records it, and `await` and the scope's close each raise a panic of their own, until one is raised on the test runner's stack. Outside a test binary a panic exits the process before any of this. Because the generated code names `__flang_task_catch_panic`, renaming it requires a compiler that already emits the new name.

**Design notes.** `ucontext` is not used: POSIX removed it, macOS deprecates it, musl lacks it, and `swapcontext` costs a signal-mask system call per switch. x86 shadow stacks (CET) would reject the switch's cross-stack return; they are off by default on Linux.

**Tests.** `std.runtime.coro`'s and `std.task`'s `test {}` blocks, `tests/harness/async/`, and the task-panic block in `tests/runner`.

## Optimization Passes

Entry point: `IrOptimizer.Run(module)`. The compiler does not manage passes or cascade loops directly — `IrOptimizer` owns the full lifecycle and iterates internally until the module is stable. Adding, removing, or reordering passes is transparent to `Compiler.cs`.

Each orchestrator iteration runs **function-level optimizations first, then the inliner**. This order matters: the inliner's heuristic uses raw instruction count against a fixed threshold, so shrinking a function before the inliner sees it can turn an ineligible call into an eligible one. It also saves cascade iterations — a shrunk function reaches the inliner the same round it was produced.

Individual passes are **single-pass** and do not iterate internally. Each pass returns `bool` so the orchestrator knows whether to re-run. Cascading eliminations fall to the next orchestrator iteration (capped at 10 iterations as a safety net against oscillation).

- **Inlining** (`InliningPass`): Function inlining with its own internal cascade (leaves first).
- **Peephole** (`PeepholeOptimizer`): Local, sliding-window patterns only — store-load forwarding and copy fusion (load+store → `CopyInstruction`, GEP+load → `CopyFromOffsetInstruction`, GEP+store → `CopyToOffsetInstruction`).
- **Dead code elimination** (`DeadCodeElimination`): Removes side-effect-free instructions with zero-use results.
- **Dead store elimination** (`DeadStoreElimination`): Removes writes to non-escaped allocas whose contents are never read. Alloca identity is tracked by name (`LocalValue` instances aren't reliably reference-equal across the IR).
- **Shared helpers** (`IrInstructionHelpers`): `Resolve`, `GetOperands`, `GetResult`, `RewriteOperands`. Used by all passes and the inliner.

Per-function order inside `IrOptimizer.OptimizeFunction`: Peephole → DCE → DSE → DCE, then a single final `Rebuild` that applies substitutions and removes dead instructions. The second DCE sweeps orphans exposed by DSE in the same iteration; deeper cascades fall to the next orchestrator iteration.

`IrOptimizer` is also the place to gate passes on future compiler flags (`--O0`, `--O2`, debug builds).

### Future IR optimizations

The following are redundancies in the generated IR that Clang eliminates at `-O2` but could be addressed in FIR for better unoptimized debug builds and reduced C output size. `match_arm_control_flow.f` is a good test case — Clang collapses `loop_break()` to `ret i32 33` and `early_return()` to a branchless `select`.

- **Constant enum construction:** `Action.Stop` (payload-less) generates 3 allocas + load + store; could emit a single constant struct.
- **Redundant scrutinee copy:** match lowers the scrutinee into a second alloca for tag extraction even when the original is already addressable.
- **Dead block elimination:** `break`/`continue`/`return` in expression position emit a `dead` basic block for subsequent unreachable code; these could be pruned.
- ~~**Dead stores / unused allocas**~~ — Implemented. See `DeadStoreElimination`. Limitations: (a) large allocas that go through a `memset`-zero-init call are kept alive because the call is treated as a generic escape; recognising `memset`/`memcpy` as writes-only-to-arg would unlock these. (b) Partial dead stores (one field read, another written and never read) conservatively keep the whole alloca live.

## Build Cache — NOT IMPLEMENTED

Companion `.c` files (stdlib's `simd.c`, `bits.c`, `io/internal/fs.c`, `atomic.c`, `runtime/coro.c`, plus any project-local C) are recompiled on every build. `flang_codegen/src/backend.f` reserves the seam — `IrModule` carries pre-compiled objects to link as-is — but nothing populates it, so a warm build pays the same C compile as a cold one.

The design below is the shape to build against, kept because it was implemented once and the constraints still hold. A `build/cache/` directory in a working tree is a leftover, not a live cache.

**Layout.** Colocated with build outputs at `<outputDir>/cache/`:

```
build/
  fcsv.exe
  cache/
    stdlib/simd.obj
    stdlib/bits.obj
    cache.json
```

- Objects live under `<dep>/<basename>.obj`. `dep` is `stdlib` for files under the stdlib tree, else the project name (or `local` for single-file builds).
- `cache.json` is the only metadata. Schema: `{ version, flags_hash, entries: { "<dep>/<basename>.obj": { src, src_mtime_unix, src_size, src_hash } } }`.

**Invalidation.** Two scopes:

- `flags_hash` at the top of `cache.json` — SHA-256 over compiler path + name, profile (release/debug), cflags, target triple (`<os>-<arch>`), and `FlangVersion.Current`. Mismatch on load wipes the cache contents and starts fresh. This is the only thing that triggers a bulk invalidation.
- Per-entry `src_mtime_unix` + `src_size` — cheap freshness check on every lookup. On mismatch we fall back to a content hash before declaring a miss; this tolerates `git checkout`, `cp` without `-p`, NFS clock skew, etc., without forcing a recompile when the bytes are actually unchanged.

**Writes.** Object publication uses atomic temp+rename so a torn write leaves the old `.obj` in place and the next run notices via the freshness check. The manifest is read-modify-written without cross-process coordination — under concurrent writers (test harness) the natural failure mode is a lost manifest entry, which causes one redundant recompile on the next miss. Bounded, self-healing, no correctness risk.

**Lifecycle.** The cache lives inside `build/`; `flang clean` (or `rm -rf build/`) reclaims it. There are no separate `flang cache` subcommands and no TTL/pruning machinery — the build directory is the unit of truth.

## C99 Backend

- **Name mangling only in codegen.** IR carries `SymbolBaseName` — the module-qualified base (`module.path.name`, stamped on `FunctionDeclarationNode.ModulePath` at signature collection) — and `HmCCodeGenerator` applies `IrNameMangling.MangleFunctionName()` (parameter/return tokens) when emitting C. Module qualification is load-bearing: two file-private functions with the same name and signature in different modules used to merge into one C symbol, with one body silently dropped. `main` and foreigns are never mangled.
- **Mangling is total over the module path.** The path comes from the project name and file path, not from a FLang identifier, so both manglers escape rather than pass bytes through — see `docs/spec.md` §7.1.1, property 4. `symbol_table.f::append_module_path`: `.` → `__`, `_` → `_0`, any byte outside `[A-Za-z0-9]` → `_x<hex>`; injective, because a literal `_` always becomes `_0`, so `__` and `_x` can only come from an escape. `#foreign` structs keep their original C name and are exempt. After the parameter tokens, a non-void return appends `__r_<type>` (`m__f__i32__r_bool`), so overloads that differ only in return type stay distinct; a specialization appends `__ret_<type>` instead, keeping it apart from a same-shaped monomorphic overload.
- **Foreign/intrinsic symbols are not mangled.** `#foreign` and `#intrinsic` calls use their declared names directly.
- **By-value aggregates cross C boundaries as real structs.** `IrType.Agg` carries `{name, size, align}`; the matching `AggDef` on `IrModule.aggs` carries the member list the backend emits as a `typedef struct`, nested types first. Members are faithful (a `f32` emits as `float`) because the platform ABI classifies a struct by its member types. Only foreign calls use this — native calls still pass addresses and return through sret. `symbol_table.f::agg_abi_safe` is the single gate, and it tests **layout agreement**: an aggregate may cross only if C's natural layout of its members reproduces the FLang layout, which rules out every `Repr.Auto` struct whose fields got reordered by descending alignment.
- **Foreign structs skip codegen.** `IrStruct.IsForeign` structs have no typedef or definition emitted — the `#include` of the original C header provides them. Their `CName` is the original C name (e.g. `Color`), not mangled.
- **Intrinsics declared in `stdlib/core`** with `#intrinsic` directive.

## Bootstrap Seed (`boot/`)

The committed artifact a clean clone can rebuild the compiler from with only a C99 compiler, and since the reference compiler's retirement the only way in. One directory per target (`boot/win-x64`, `boot/linux-x64`, `boot/darwin-arm64`), each holding `flang.c` — the whole compiler as stage-2-emitted C for that target's `#if` context — plus the stdlib's hand-written runtime sidecar `.c` files, copied so the seed is a closed set even when HEAD's stdlib drifts. `boot/SEED` records version, commit, and date. Cold start: `make` (or `build.bat` on Windows) in the seed directory produces `flang-seed`, which builds the current sources.

- **The only writer is `dotnet run promote.cs`.** It refuses unless stage-2 = stage-3 emitted C is byte-identical and the full harness is green under stage 2, then emits every target's seed via `flang -E -T <os> -A <arch> build` (`-E` stops after writing the generated C — no toolchain runs, so one host emits all targets). Each promote is its own commit, tagged `seed/<YYYYMMDD>`. One tag per date, naming that date's current seed: a second promote on the same date moves it (`git tag -f`, force-pushed), and the superseded promote stays reachable on `main`.
- **Seed rule.** Compiler, `lib/*`, and `stdlib` sources may only use language features the current seed supports. New feature order: implement, harness-test, promote, then use. Promotion is deliberate (feature about to be used in compiler source, runtime/ABI change, periodic refresh), not per-commit.
- **CI skips changes that touch only docs.** A `changes` job diffs the push or PR; when every changed path is under `docs/` or `.claude/`, ends in `.md`, or is `LICENSE`, `build-and-test` and `bootstrap` are skipped (reported as success). Nothing the build or the harness reads lives there.
- **CI `bootstrap` job** (skips until a seed exists): cc the seed, seed builds stage 1, stage 1 builds stage 2, stage 2 builds stage 3, assert stage-2 C == stage-3 C. The diverse-double-compiling check that ran beside it needed a second, independently-rooted compiler; the seed is the only root left, so a compiler that miscompiles itself consistently would satisfy the fixpoint. Restoring root diversity (a second C compiler, an archived binary) is open.

Survey of how other self-hosted compilers bootstrap, and the rationale for this shape: `docs/notes/self-host-bootstrapping.md`.

## Instrumentation (`--stats`)

Every readout the compiler has about its own run is behind one flag, accepted by `build`, `check` and `test`, except the re-check leak report below, which needs re-checks to measure. There are no environment variables: a switch the compiler reads is a CLI option, and a knob the *produced binary* needs is baked in at build time by the generated entry point, which hands it to the runtime sidecar before anything else runs.

`--stats` prints, in this order:

| Line | Source |
|---|---|
| `(N modules, N nodes typed)` | the analyzed project |
| lowering skip report | `IrModule.skip_notes`, one line per function lowering refused, with the reason (temporary scaffold, see `lower.f`) |
| `interner:` | `TypeInterner` counters - distinct types, intern calls, hits, cons cells |
| `memory:` | AST arena capacity against bytes handed out, page count, source bytes, and each side table's own capacity |
| `allocator:` | a `CountingAllocator` wrapped around the global allocator for the run: allocs, reallocs, frees, live, peak, total |
| `timings:` | wall time per phase, the typechecker broken into its own nine |

Under `test` it also arms the ledger in `stdlib/std/test.c`, so a leaking test reports the allocation stack behind each group of leaked blocks (see §Testing).

`live` in the allocator line counts everything still out when the readout runs, the readout's own structures included, so it is a floor on what leaked rather than the leak itself. Arena pages are counted twice across the two lines - once as bytes the arena took from the global allocator, once as arena capacity.

**Re-check leaks (`check --recheck <n> --trace-alloc`).** `--recheck <n>` re-checks the project n more times on unchanged input, its first module dirty, as the language server does on each save (`main.f::recheck_rounds`). `--trace-alloc` wraps the global allocator in a `std.tracing_allocator.TracingAllocator` for the run, one generation per round. What a round keeps is replaced by the next, so the blocks born before the last round and still live are what re-checking leaks: printed per round, then grouped by allocation stack. That covers reachable growth too (a list a re-check appends to and nothing trims). The tracer stores block addresses inverted, so `MallocStackLogging=1 leaks --atExit -- flang check --recheck <n> --trace-alloc` gets the unreachable blocks, with stacks, from the same run.

The profiler is separate (§Profiler): it changes codegen and costs runtime, so it stays its own flag rather than riding on a readout.

## Profiler (`--profile`)

Self-hosted compiler only (RFC-025). `flang build -p` instruments the target program for profiling; the flag implies `--release` so the profile measures optimized codegen. `-p` instruments the application's functions only — stdlib time bills to the calling application function's self time, the way a foreign call's does — and `-P`/`--profile-all` widens to the whole program. At process exit the binary writes a flat table (calls, self ms, inclusive ms, ns/call, sorted by self time) to stderr; with `--profile-out <path>` on the build it also writes folded stacks (`a;b;c <self_ns>` per call path), the input format of speedscope / inferno / flamegraph.pl.

**Display names.** Reports show `module.path.name(&Type,u32)`, not mangled symbols. The pretty form is built where symbols are assigned (`symbol_table.f::pretty_symbol`, the one place holding fqn + typed signature), keyed by mangled symbol, and travels on `IrModule.displays`; parameter types render by short name — the function's fqn already places the frame, and short parameters keep the folded output an order of magnitude smaller. Symbols without an entry (`main`, foreigns, generated helpers) display as themselves.

**Compile side** (`lib/flang_codegen/src/instrument.f`, invoked from `flang_driver.compile::build_program`): a FIR pass that runs after every other FIR transform, so earlier passes (the shim inliner's size budget in particular) see the uninstrumented module and make the same decisions as a plain build. Each instrumented function gets a dense id, `__flang_prof_enter(id)` as its first instruction, and `__flang_prof_exit()` before every `Ret`. Anything erased before the pass runs (inlined-away functions, once self-hosted inlining lands) is never instrumented — its cost bills to the caller, where it actually runs; a function that still exists at instrumentation time is profiled as the call it actually is, `#inline`-annotated or not. `tools/profiler_check` (`check.ps1`) is the acceptance suite: a ground-truth workload with exact call counts and per-function time budgets, validating counts, self/inclusive accuracy under direct and mutual recursion, `?` early returns, `dump()`/`reset()` window separation, folded-file invariants, and overflow degradation. `main` additionally gets `__flang_prof_register(count, names, names_len)` as its very first instruction (ahead of const-init wiring), carrying a newline-separated name-table global. The driver links `stdlib/std/profile.c` as the probe runtime, deduped against the companion-`.c` rule for projects that import `std.profile`.

**Runtime side** (`stdlib/std/profile.c`): probes maintain a call tree — one node per distinct call path, `{func_id, first_child, next_sibling, parent, calls, total_ticks}` in a preallocated pool with move-to-front sibling lists — plus a shadow stack of `{node, t_enter}`. The hot path is two raw cycle-counter reads (`rdtsc` / `cntvct_el0`; OS clock fallback), a usually-one-compare child lookup, and a few stores; ticks-to-ns conversion, name lookup, per-function aggregation, and sorting all happen at dump. Self time is interval-accounted at runtime: every probe event closes an interval billed to the node that was executing. (Deriving self as "span minus child spans" at dump would mis-attribute under recursion collapse — a re-entry's subtree hangs under the outer node, so the frames temporally in between would absorb its whole cost.) Enter reads the clock after its lookup and exit reads it first, so probe bookkeeping bills to the caller, where a startup calibration (timed enter/exit pairs against the empty tree) subtracts it from self times at dump. **Recursion is collapsed at runtime**: re-entering a function whose span is already open reuses the open node (call counted, time covered by the outer span, deeper distinct calls attach under the same node) — without this a recursive checker mints one path per recursion level and any pool drowns; a side effect is that no node ever has a same-function ancestor, so inclusive sums are correct by construction. Pool and stack sizes are baked in at build time (`--profile-nodes`, default 1Mi / `--profile-depth`, default 8Ki), handed to the runtime by the generated entry point before the first probe; overrun never corrupts pairing and is reported in the dump header. The folded file is cut at a fixed 32 MB budget that keeps the heaviest paths — folded lines are order-independent, so the cut drops only the lightest tail, and the dump says how much; the kept lines are written in first-entry order, so a viewer's time-ordered layout shows the program's phases left to right (true aggregates live in the left-heavy view — folded data carries no timestamps). `std.profile` exposes `dump()` / `reset()` for phase-scoped profiling; both are no-ops in uninstrumented builds. Single-threaded, like the FLang runtime.

## C FFI Binding Generation (RFC-044)

`[build.<os>].headers` entries become `vendor/<stem>.f` before `analyze_project` runs, so
`import vendor.<stem>` resolves through the working-directory import rule like any other module.
Semantics and the type mapping: `docs/spec.md` §7.6.1.

```
main.f::build_project
  expand ${VAR} in headers
  flang_driver.bindings::generate_vendor          per header, absolute path
    stamp fresh? -> skip (no discovery, no spawn)
    flang_bindgen.macros::probe_source            #include + one marker line per #define name
    flang_codegen.c_backend::preprocess           cl /E | cc -E, include path = header dir + parent
    flang_bindgen.bindgen::generate_bindings
      lexer.lex_c      tokens, line markers (GNU and MSVC), #pragma lines
      parser.parse_c   CModel: records, enums, typedefs, functions, macro probes
      emit.emit_bindings  library-dir declarations only -> FLang text, warnings, file list
    write vendor/<stem>.f and vendor/<stem>.stamp (tmp + rename)
```

- **No new toolchain.** The build's own C compiler preprocesses; `flang_bindgen` parses the result in
  FLang, so it has no dependency and does no IO. Compiler extensions (`__declspec`,
  `__attribute__`, calling conventions) are skipped by name; a declaration the parser cannot read
  is recorded with its file and line and skipped to the next `;`. System headers hold many such;
  only errors in the library's own files surface, as warnings.
- **Macros.** Preprocessing deletes `#define`s and MSVC has no `-dM`, so object-like names are read
  off the library's header text and the probe file asks the preprocessor to expand each between
  `__flang_probe "NAME"` and `__flang_end`. The compiler does the expansion (`SDL_UINT64_C(1)`
  arrives as `0x1ui64`); `consteval.f` folds integer constant expressions with C's types.
- **Faithful, not safe.** Every pointer is `&T?`. A struct whose C layout FLang cannot reproduce
  (bit-fields, packing, alignment attributes) is written opaque; whatever reaches it by value is
  skipped. Names FLang reserves gain `_`; lowercase type names are capitalized. C never sees
  FLang's type names, so renaming is ABI-neutral.
- **Stamp.** `flang-bindgen 1`, the header path, then `<fnv-1a> <path>` per library header the
  preprocessor visited. Hashing on each build is the only cost of an unchanged header.

## Source Generators## Source Generators

`TemplateExpander` (referred to as "source generators") runs **once**, between nominal-type collection and resolution (RFC-021 §2). One global worklist holds every invocation in import-topological + source order; each expansion's text is parsed as a declaration chunk, its declarations are **appended to the origin `ModuleNode`** (`ModuleNode.Append`) and its nominals collected on the spot, so later invocations see them. There are no synthetic modules, no module-path aliasing and no rounds. An invocation whose `Type` argument is not collected yet is parked and retried only after another expansion made progress (stdlib import cycles rule out a pure ordering); with no progress left it fails E2003. Invocations found inside generated code re-enter the worklist with generation + 1; generation 8 is E2119.

Expansion is entirely in memory. `--emit-generated` writes each origin's combined text to `<origin>.generated.f` for debugging — nothing reads it back. The LSP keeps the same text per analysis (`FileAnalysisResult.GeneratedFiles`): any span inside a generated source becomes a `flang-generated://<origin>.generated.f` location (`PositionUtil.SpanToLocation`), and the editor fetches the document through the custom `flang/generatedContent` request (`GeneratedContentHandler`; the VS Code extension registers a `TextDocumentContentProvider` for the scheme). Diagnostics inside generated code are not yet re-anchored to the invocation (RFC-021 §6). Each chunk is parsed against a `Source` padded with the lines already emitted for its origin, so spans and diagnostics line up with the emitted text without a second parse.

## Project Metadata (`project_info()` intrinsic)

`core.rtti` declares `ProjectInfo { name, version }` and `project_info() ProjectInfo`. The function body is a stub — `HmAstLowering` intercepts every call and substitutes a load from a per-project `GlobalValue` carrying the name + version sourced from that project's `flang.toml`.

Semantics: a call lexically inside module M returns the metadata of the project that owns M. Each project's source root is recorded in `Compilation.ProjectMetadata` (populated by `BuildCommand` and the LSP from each direct dep plus the consuming project). Resolution at lowering time walks `ProjectMetadata` and matches the call site's source file by source-root prefix. Stdlib call sites (and any module outside a known project) fall back to a `("stdlib", "")` sentinel global.

Implementation: see `HmAstLowering.IsProjectInfoIntrinsic` / `LowerProjectInfoIntrinsic` / `EnsureProjectInfoTableExists`. The intercept verifies the resolved target was declared in `core.rtti` to prevent a user-defined `project_info` from being captured. Per-project globals are emitted lazily — no global is added unless something actually calls the intrinsic.

This is how a library exposes its own version without hand-rolling a constant: `pub fn version() String { return project_info().version }`.

## Compile-Time Context

`Compilation.CompileTimeContext` is the closed compile-time context (`platform.*`, `runtime.*`, honoring `--target-os`/`--target-arch` and runtime overrides). There is exactly one evaluator over it — `CompileTimeEvaluator` (`FLang.Frontend`). Declaration-level `#if` (`IfDirectiveDeclarations`), statement-level `#if` (checker and lowering) and the template engine (`#if`, `#for`, `#(expr)`) all call it; templates layer their bindings (parameters, `#for` variables) over the context and pass `type_of`/field lookups. Semantics are FLang's: bool conditions (E2117), unknown names/members (E2116), optionals from dict lookups must be unwrapped with `??` (E2118), operators require matching operand types (E2118). `TemplateEngine` is only text assembly on top of it. Introspection values are `TypeInfoModel` (`FLang.Frontend/TypeInfoBuilder.cs`) — the compiler-side shape of `core.rtti.TypeInfo`. `TypeInfoBuilder` has two entry points that produce the same shape: `FromNominalDeclaration`/`FromTypeNode` over collected declarations (templates; layout unset, E2120 on access) and `FromResolved` over resolved types (the RTTI table in `HmAstLowering.EnsureTypeTableExists`, which adds size/align/offset and pointers). Adding a member to `TypeInfo` means adding it to the model and both builders — templates and the runtime see it together. A `CompileTimeError` raised inside a template is reported at the template expression's span with its own code, naming the invocation.

The self-host mirrors this with `flang_parser/comptime.f` over its own
`ComptimeCtx`. The context is a BUILD property, not a host property:
`--target-os` / `--target-arch` install it on the `ResolveCtx`, which
threads it into the checker AND into `LowerCtx` (`build_program` takes
it explicitly). Lowering evaluating statement-level `#if` against the
host while the checker used the target was a real cross-target
miscompile — the checked branch and the emitted branch differed.

Statement-level `#if` also sees the names in scope: the type parameters
of the specialization being walked, the non-generic nominals visible
from the module, and value bindings (spec §7.7). The evaluator asks for
them through `CtLookup.name`: the checker (`checker_name`) answers from
its `env`, where `instantiate` bound each parameter to its concrete
type, or from the nominal registry, and records on the identifier's node
what the name means in expression position - the reified `Type(T)` for a
type, the value's type for a value (in the specialization's overlay for
a parameter); lowering (`lower_name`) reads the node back through
`ctx_type` and tells the two apart by that shape, so it never resolves a
name of its own and cannot disagree with the checker. `type_info` reads
a type, `type_of` a value; each refuses the other's operand. The value both hand the evaluator is a `CtTypeInfo`
with the `FromTy` source, built by `flang_typer/rtti.f` from the same
functions `static_typeinfo` uses for the runtime descriptor (name, kind,
and the copyable bit from `flang_typer/copyable.f`). Adding a member to
`TypeInfo` means adding it to `CtTypeInfo` (template time, syntax-derived
or refused with E2120), to `rtti.f` (resolved types) and to
`static_typeinfo` (the descriptor) — templates, `#if` and the runtime see
it together. The descriptor is a data-segment global, one per type per
program (`LowerCtx.rtti_syms`), memoized before its members are built so
a type citing itself through a type argument resolves to the entry under
construction; `type_info(T)` calls fold to its address (`intercept_rtti`).

## Formatter (`lib/flang_fmt`)

`flang fmt` formats the project's `flang.toml` source glob (or explicit file
arguments) in place; `--check` writes nothing and exits 1 when a file would
change. The work happens in `lib/flang_fmt`'s `format_source(source, &cfg)`,
a pure text-to-text function; file IO stays in `compiler/src/main.f`.

Design:

- **CST trivia rewriting.** The input is lexed and parsed to the lossless
  CST; style passes rewrite whitespace trivia and re-emit. Token text is
  never touched.
- **Verify gate.** Before returning, the output is re-lexed and re-parsed:
  it must parse cleanly, its token stream must match the input's with
  commas set aside (the one token separator policy may add or drop), and
  the two parse trees must have the same shape. A mismatch discards the
  output (`VerifyFailed`). Files with parse errors are refused, not
  formatted.
- **The layout shows the parse.** FLang has no statement terminator and the
  parser is greedy, so a line opening with a binary operator, `.`, `(` or
  `[` continues the line above rather than starting a statement. Three of
  those tokens - `-`, `(` and `[` - could equally open a statement, so a
  break in front of one draws two statements where the parse has one; they
  are joined back onto the line they continue. The rest cannot be misread
  at the start of a line and keep their authored break, rendered one step
  deeper than statement indent. Joining is conditional on the previous
  token being able to end an expression: after an open brace, `(` opens a
  statement of its own and is left alone.
- **Token spacing.** One space between tokens by default; the exceptions are
  pairs that glue. `(` glues to what it applies to - a name (`f(x)`, `List(T)`,
  `Box(Inner) { ... }`, `Some(x)`), a call's closing bracket (`f()(x)`), or a
  `struct`/`enum`/`fn` opening a parameter list - and stands off after anything
  else: an operator, `=`, `,`, or a keyword such as `return` or `if`, where it
  opens a tuple or a grouping (`fn f() (i32, i32)`, `return (a, b)`). `[` glues
  in `a[i]` and `T[]`; `.`, `&` as a prefix, `#` and `$` glue to what follows.
- **Structure is authored, layout is width-driven.** A newline can end a
  statement, so breaks between statements and inside brace bodies always
  stand, as do blank lines and comment placement. Breaks inside bracketed
  lists and before `and`/`or` are layout: with `join-lines` on they re-flow,
  and `max-width` decides where lines break. A too-long line with nothing
  left to break stays long.
- **Groups.** Every bracketed comma list (call arguments, parameters, type
  arguments, tuples, array and struct literals) is a group, laid out flat or
  broken. Broken puts each element on a line of its own one indent step
  deeper than the opener's line, each ending in a comma, and the closer back
  at the opener's line indent:

      pub fn op_cmp(
          a: ($T1, $T2, $T3, $T4, $T5, $T6, $T7, $T8),
          b: (T1, T2, T3, T4, T5, T6, T7, T8),
      ) Ord {

  A broken array literal whose every element is written on one line in at
  most 10 columns fills its lines instead, breaking after a comma only when
  the next element would not fit (rustfmt's short-array rule):

      let arr = [
          37i32, 12, 88, 4, 21, 77, 56, 9, 63, 42, 11, 84, 29, 55, 18, 73, 66,
          14, 80, 58, 6, 39,
      ]

  Layout is width-driven, as in rustfmt: where the author broke a list does
  not matter. A group is broken when a line it sits on is wider than
  `max-width` and it is the outermost flat group on that line - inner groups
  are only considered once the outer ones are broken - or when a comment or
  a blank line sits between its own elements, which a flat layout would
  lose. A trailing comment does not count toward the width, and neither does
  the `{` opening a function body: a signature fits when it fits up to the
  end of its return type. Overflow is found by rendering: a render that
  breaks a group is rerun under the new set, until one breaks none. A call
  whose one argument is a struct or array literal hands its overflow to the
  literal, and through another one-argument call to that call's list
  (rustfmt's last-argument overflow); only when the hugged line still
  overflows does the call itself break:

      xs.push(Some(Pair {
          left = 1,
          right = 2,
      }))

  A brace body inside a flat group (a lambda argument) keeps the group flat
  on its opening line: `g({ x =>`. A brace lambda keeps `{ params =>` on its
  opening line; a body the semicolon policy splits starts on the next line. With `join-lines` off, an authored break
  after an opener keeps its group broken.
- **Lambda chains.** A call chain where a trailing lambda's `}` is followed
  by another link, standing as a statement or as the value of a binding, an
  assignment or a `return`, breaks before every `.call` from the first
  lambda call on, one step deeper; the head before it (`xs.iter()`) stays
  on the first line (`mark_chains` marks the dots once per file). A brace
  body holding such a chain goes multiline. A chain inside call arguments is
  left to the width rule. `xs.iter().map { it }` ends in its lambda and
  stays on one line.

      const d = xs.iter()
          .filter { it > 0 }
          .map { it * 2 }
          .to_list()
- **Signatures.** A `where` clause is a group the body's `{` closes, and a
  signature holding one is a group around both lists: an overflowing
  signature first moves `where` to a line of its own at the declaration's
  indent, then breaks the parameter list if the head still overflows, then
  breaks the bound list one bound per line, with `{` alone on the line after:

      pub fn merge_by(a: move $I, b: move $J, key: $F) List(I.Item)
      where
          I: Iterator(Item: copyable),
          F: fn(I.Item) $K,
          K: copyable + Ordered,
      {
- **Comment reflow.** Runs of own-line `//` prose re-fill to `max-width`.
  Structure is left alone: lists, rulers, tables, indented example blocks,
  aligned columns, and any line with a non-ASCII byte (box drawing,
  arrows) pass through verbatim, and only a line filled past half of
  `max-width` joins with its successor, so deliberate short lines stay
  put. Comments trailing code are never reflowed.
- **Import order.** The leading import block is regrouped - `core`, `std`,
  everything else (dependencies, declared or not), then the project's own
  modules by the manifest's name - one blank line between groups, alphabetical
  by dotted path within a group so a package façade sits directly above its
  children, `pub import` sorted in with the rest. An own-line comment above an
  import travels with it; a trailing comment is part of its line; exact
  duplicates collapse to the first. The block ends at the first line that is
  not an import, a comment or blank, so an import inside a decl-level `#if`
  stays put. Runs on the text before parsing (`src/imports.f`), so the token
  check sees the sorted source as its input. Redundant imports (a module also
  reached through a façade) are not the formatter's business: a formatter
  never changes what a file imports.
- **Line endings.** The file's prevailing ending (first newline: LF or CRLF)
  is detected once and written at every break the renderer emits, so a
  checkout's eol convention is never a formatting change. It is never applied
  as a pass over finished output: a token's text is emitted verbatim, so a
  blanket rewrite cannot tell a break in the layout from a newline inside a
  multi-line string literal, and would change what the program says.

Configuration lives in a `[fmt]` table in `flang.toml`, parsed by
`flang_analysis/project.f` into verbatim key/value entries and applied via
`set_option` (unknown keys warn and are ignored):

| key | default | meaning |
|---|---|---|
| `indent` | `4` | spaces per indentation level |
| `max-width` | `100` | layout width in columns; `0` disables wrapping, joining, and reflow |
| `max-blank-lines` | `1` | maximum consecutive blank lines |
| `trailing-comma` | `"multiline"` | `no` / `multiline` / `always` - trailing comma in comma lists (call args, parameters, `where` bounds, arrays, struct construction); `multiline` means a broken group |
| `separators` | `"no"` | same values - separators the grammar makes optional (struct fields, enum variants, match arms) |
| `join-lines` | `true` | re-flow layout breaks (groups, `and`/`or`) to `max-width` |
| `sort-imports` | `true` | regroup and sort the leading import block |
| `reflow-comments` | `true` | re-fill own-line comment prose to `max-width` |
| `semicolons` | `"remove"` | `remove` / `keep` - `a(); b()` becomes one statement per line |
| `if-stmt` | `"multiline"` | `multiline` / `keep` - single-line statement `if x { ... }` (guards included) |
| `if-else-stmt` | `"multiline"` | same values - statement `if/else` |
| `if-expr` | `"keep"` | same values - `if` in expression position |

`always` is accepted but its multiline forcing is not implemented yet; it
currently behaves as `multiline`.

Formatting runs to an internal fixpoint (a break inserted by one pass is an
authored break to the next, which can move a separator), capped at four
passes; an output still changing then is refused as a formatter bug.

## Language Server (LSP)

**Self-hosted (`flang lsp [-s <stdlib>]`, `lib/flang_lsp`)** — the successor, in-process in the compiler. Speaks LSP over stdio through `std.rpc.jsonrpc` (Content-Length framing + JSON-RPC 2.0 envelope over `Reader`/`Writer`, so transcripts are testable in-process with `MemReader`). Single-threaded. Implemented so far: initialize/shutdown/exit lifecycle, position-encoding negotiation (utf-8 preferred, utf-16 fallback), full-sync document store (`didOpen`/`didChange`/`didClose`/`didSave`), per-document line index / position codec, `publishDiagnostics` with `$/progress`, the tier-1 features (`documentSymbol`, `foldingRange`, syntax diagnostics per keystroke), one file per feature under `src/handlers/`, and `workspace/symbol` over a per-module symbol index (`src/index.f`: the documentSymbol outline flattened to name/kind/span/container, kept on each open project parallel to its modules, rebuilt after every analysis; project-origin modules only; ASCII case-insensitive substring match, client fuzzy-ranks on top). Feature requests answer MethodNotFound until their phase lands; the roadmap is RFC-023 §Implementation phases.

Cursor-level features (`hover`, `definition`, `typeDefinition`, `references`, `inlayHint`, `signatureHelp`) answer from the last analysis through `src/query.f`: the checker records the span of every node it touched (`TypeCheckResult.spans`), so cursor-to-node is a linear scan for the innermost recorded span at the offset - no AST-finder. Base tables are scanned first, then the specialization overlays (a generic body is checked only per instantiation, so its answers carry one concrete instantiation's types; an uninstantiated template answers nothing). Hover is word-anchored - it answers only with a node starting at the identifier under the cursor and reports the identifier's range, so keywords, annotations and void statement nodes answer null - and renders the node's checked type (or a function target's declaration slice); binder names and parameters have their own typed nodes (`LetStmt.name_span`, `ForStmt.var_span`, param slots; pattern variables and match guards were already per-node). A free variable renders by its declared `$T` name (`checker.type_param_names`); any other open type is never shown. When the label came from one declaration (a function or variant target, a field, a sole registry match), that declaration's docstring (`trivia.f::doc_above`, rendered by `doc_markdown` under the Go-style rules of spec §2.13) follows the code block as markdown; an `import` under the cursor hovers as its path with the named module's docstring (`module_doc`) and never falls through to the name tiers. A variant hovers enum-qualified with its payload as written (`Dir.Up(i32)`), a field reference or initializer as `field x: T`, a context field read or rebind argument as its `context` declaration, and the `context` keyword itself as `context: Context` followed by the assembled `type Context = struct { ... }` - every field with its type and declaring module, since no source declares them together. `src/handlers/hover.f` covers what no checker table resolves. In a `#if` head the compile-time context hovers word by word, as a runtime condition over a constant would: `platform` / `runtime` as `const platform: Platform`, a member as `field os: String`, each with the docstring of its `core.comptime` declaration (`comptime_at`), and definition lands on that declaration; the `#if` keyword and literals answer null like any keyword. A generator's `#name` hovers as its `#define` header with that define's docstring, and the declarations the expansion appended - the chunks whose `// #name(args)` header line spells this invocation - found over a fresh parse that keeps decl-level `#if` (`syntax_diagnostics.f::parse_raw`; the analyzed module has it flattened). Definition tiers: an `import` under the cursor goes to the file whose FQN it names (`query.f::import_at` + `file_id_of_fqn`, no disk lookup - the resolver derives every loaded module's FQN from the same dotted form), as a LocationLink whose origin is the whole dotted path when the client negotiated `linkSupport` (a plain Location otherwise, where the client highlights only the word under the cursor), and never falls through; then the resolved target at the cursor (every type binding resolved in type position records an `RtType` target on the declaration it names - a type parameter's `$T`, the declaration of the struct, enum or contract `Self` names, a contract's `type Item` for a bare `Item` inside it - and so does each segment of a projection `I.Iter.Item` and of a `where I.Item:` subject, never replacing the `RtLocal` a type parameter read as a value carries; every struct or enum name in type position, every `Enum.` qualifier (expressions and patterns) records `RtType` on the nominal's declaration node, and every field access, named struct-literal initializer and named pattern field records `RtStructField` on the field name's own span (`checker.f::record_ref`, which never replaces an expression's own target, so lowering reads nothing new - a shorthand `S { x }` keeps its binding's edge); hover renders a type parameter as `typevar T` and the rest as that declaration's slice and references inverts like any target; the signature and resolve passes log these as `TypeRefFact`s so a demand skipping them replays them); then the identifier against the registries (nominal FQN tails, function overload sets - stdlib included); then the ModuleIndex workspace-wide (template `#name`s, tests, consts). A loop label answers definition, references and rename ahead of every tier, from the module's label links (`Module.labels`: each occurrence paired with its declaration, resolved by the parser and carried through the CST; RFC-042) - a label never leaves its file, so its rename is one document edit. References inverts `resolved_targets` (overlays included, deduped), project-scoped, with a declaration-cursor fallback to the name's overload set. `textDocument/rename` and `prepareRename` (`src/handlers/rename.f`, advertised as `renameProvider: {prepareProvider: true}`) resolve the symbol under the cursor - the target at a reference, or for a declaration's own name the function, nominal, field, variant (a field of `core.runtime.Context` maps to its `RtContextField`), referenced local or type parameter, or unreferenced binder declared there - then rewrite the declaration's name and every reference: each recorded span is narrowed to the name it spells (`name_offset`: at its start, else the first `.name` outside brackets, else the first bare word; a declaration after its keywords), a specialization counts as its template, and a span that does not spell the name (`Self`) is left alone. Every open project that loads the declaring file resolves the symbol by its declaration position and contributes its edits, merged per file. Generated chunks are never edited; renaming a struct or enum renames the generator arguments spelling it in the project's own files, and the next expansion follows. Refused (RequestFailed, message shown by the client): a cursor on no symbol or a `#name`, a declaration that is no open project's own file (stdlib, unopened dependencies, generated code), a `#foreign` function or struct, and any touched buffer that differs from the analyzed text (rename works on the last check, so it asks for a save); a new name that does not lex as one identifier is InvalidParams. The answer is a WorkspaceEdit of `documentChanges` with a `null` version - `changes` would put URIs in map keys, which the camel-casing encoder rewrites. Name collisions are not checked; the next check reports them. signatureHelp works off the live buffer - backward paren scan for the callee and argument index, registry overload set by name, signature labels sliced from each declaration's source up to the body brace. inlayHint walks the module AST for annotation-less `let`/`for` binders and renders their checked types, and shows implied bounds (SH-114): after a function's signature, ` where I: Iterator` (`, ...` beside its own `where`) from what the types it names imply (`checker.implied_bounds`, the `fn_bounds` atoms with an owner), except that a bound on `I` shows just before the first `where` entry projecting through it (`I: Iterator, I.Item: copyable`); after a generic alias's parameter, `: Hash` (` + Hash` beside its own bound) from what the alias body's types carry onto it (`checker.alias_bounds`: `check_alias_decl` expands the body with `alias_open` set so applied bounds collect as in a signature, logged per module in the resolve tier's cache entry). A bound on a compound subject (`List(T): Hash`) is not shown on an alias. Over an edited buffer, declarations pair by name with the analyzed ones (`inlay_hint.f::bound_sites`), as binders do. `textDocument/formatting` runs `lib/flang_fmt`'s `format_source` over the live buffer with the governing manifest's `[fmt]` table applied, answering one whole-document TextEdit. `textDocument/codeLens` puts a "Run test" lens on every `test {}` block (parse-only, live buffer) naming the client command `flang.runTest` with one argument `{dir, file, name}` - project directory, file relative to it, label - for the client to run `flang test <file> --name <name>` from `dir`. The server advertises `codeLensProvider` only when the client lists `flang.runTest` in `capabilities.experimental.commands.commands` (rust-analyzer's convention), so a client that cannot execute the command never sees the lens. Every outgoing message is a typed value from `src/protocol.f` (the LSP wire structs, snake_case members, `#derive(T, serialize)`) sent through jsonrpc's `RpcWriter` (`request` / `notify` / `respond` / `respond_error`), which encodes with `KeyCase.Camel`: members go out camelCase, a `None` member is left out, nothing is hand-encoded and no `Value` tree is built. A `null` result is `&Value.Null`.

Analysis model (`src/workspace.f`): projects open lazily — the first `didOpen` of a file under a `flang.toml` runs `analyze_project` over that project (rooted anywhere via `resolver.f::resolve_ctx_at`), synchronously between messages and behind a `$/progress` spinner. A keystroke, and opening a file, publish that buffer's fresh parse diagnostics (`src/handlers/syntax_diagnostics.f`, milliseconds) together with the project's standing diagnostics for the file, minus the syntax ones the live parse owns (`publish_open_file`); those keep the positions of the text they were found in until the next check, so an edit shifts them but never hides them. The type tier catches up on `didSave` (`reanalyze`, dirty = the saved file) and on `flang/catchUp`, a notification the VS Code extension sends when its window regains focus: each project whose `flang.toml` text or source-glob file set changed since its load rebuilds whole (`workspace.f::set_changed`), and each other project re-checks the modules whose disk text differs from the analyzed text (`disk_changes`, open buffers excepted). `workspace/didChangeWatchedFiles` events are dropped (parked until the checker's re-demand leak is fixed; every agent write burst re-analyzed). Open buffers always win over disk: every analysis passes the document store's buffers as overrides. Each open project keeps the diagnostics it stands on in a `DiagTable` (`OpenProject.diags`, `flang_analysis/src/diag_table.f`): a re-check emits only the passes it ran, so every analysis is merged in, replacing the slots it reported and the unslotted rest. Every project-origin file's diagnostics are (re)published from that table after each analysis, empty lists included — that is what clears fixed errors. URIs convert to resolver-convention paths in `src/uri.f` (forward slashes, lowercase drive). The RFC's idle-path demand driving and ~300 ms debounce await stdin polling, which stdio `Reader` cannot do yet; until then a request arriving mid-analysis waits (LSP clients tolerate this — no request timeouts).

The server also emits a custom `flang/serverStatus` notification (after `initialized` and after every analysis): compiler version, workspace folder names, and each open project with its error count. The VS Code extension renders it as a status-bar item, launching the server as `flang lsp -s <p>`.

## Diagnostics

All phases report errors via `Diagnostic` objects with `SourceSpan` locations. Phases add diagnostics and continue when possible — exceptions are not used for user-facing errors. The CLI aggregates and prints diagnostics before exiting.

**Rendering.** `flang_core.render` turns one `Diagnostic` into the framed form — header, `-->`
location, gutter, source lines, caret run — and returns it as a string. It is pure: the path, the
source, a `flang_core.line_index` over it, and a `RenderStyle` all arrive through the signature, so
the whole layout is covered by ordinary test blocks. Caret columns are display columns, so a line
carrying tabs or non-ASCII still gets carets under the right characters.

`compiler/src/frontend.f` is the IO edge: it picks the source by the span's file id, builds each
file's line index once, resolves the style, and writes to **stderr** (build progress goes to
stdout). Color is decided once per run from `--color=auto|always|never`, where `auto` means stderr
is a terminal, `NO_COLOR` is unset and `TERM` is not `dumb`; on Windows, saying yes also enables the
console's escape handling through `std.terminal.enable_ansi`.

The LSP does not use the renderer — it ships structured diagnostics and lets the editor draw them.

**`#allow(CODE, ...)`.** A declaration may name diagnostic codes to silence within its own span.
The filter runs in `flang_analysis` over the assembled list, after every phase has contributed, so
one directive covers parse, resolution, type and warning diagnostics alike. Declaration-level only.

## Testing

Data-driven lit-style tests. Self-contained `.f` files with embedded metadata:

```flang
//! TEST: test_name
//! EXIT: 0
//! STDOUT: expected output
//! STDERR: expected error
//! COMPILE-ERROR: E0001
//! COMPILE-WARNING: W0001
//! NO-COMPILE-WARNING: W0001
//! SKIP: reason
```

The harness compiles and runs each test, asserting exit code, stdout, and stderr match metadata. `COMPILE-ERROR`/`COMPILE-WARNING` tests assert compilation fails or warns with the specified error code; `NO-COMPILE-WARNING` asserts the given warning code is *not* emitted (regression guard for false-positive warnings).

**Execution mode.** Every test compiles by subprocessing `$FLANG build --stdlib-path <repo>/stdlib <test.f>` and running the produced executable against its expectations; `$FLANG` defaults to `dist/<rid>/flang`. Compile-diagnostic expectations match textually against the compiler's rendered `severity[CODE]` output; a failing test's message includes the compiler's full stdout/stderr. The harness therefore holds no compiler code of its own — it is a process driver, which is what lets it score any binary, including a stage-2 built minutes ago.

**Test placement:** Language feature tests go in `tests/harness/`. Stdlib and self-hosted library tests (flang_core, flang_parser, flang_typer) are colocated in `.f` source files using `test "name" { ... }` blocks, run by `flang test` from the project directory. `flang test` resolves `[dependencies]` the same way `flang build` does, so a library's blocks can import its sibling libs.

`flang test` runs **only the project's own** `test {}` blocks — those in modules the loader marked `project_origin`. A dependency's (and stdlib's) blocks are that dependency's concern, tested from its own directory; otherwise every consumer re-runs the whole transitive suite. A project with no blocks of its own still links and reports zero tests, which is a success: nothing failed.

**Checking test bodies is opt-in.** `ResolveCtx.check_tests` decides whether phase 3 visits `test {}` bodies at all. A build leaves it off, so a test-only call records no resolution edge and instantiates no specialization — which is why W1003 roots test-bearing modules conservatively there. `flang test`, `flang check` and the LSP turn it on. It widens the *check*, never the module set: the same files load either way, so no filter can change what compiles.

**Filtering.** Both knobs apply at **lowering**, not at glob: a positional path filter keeps blocks whose source path contains it, and `--name <substr>` (alias `-n`) keeps blocks whose label contains it, case-sensitively. Filtering therefore shrinks the binary to exactly what will run while leaving the project's module set whole — a filtered-out file is still compiled and still imported. It also means the compiler knows the match count before the C compiler runs, so `found 0 test(s)` is reported without a link.

**The runner.** Lowering emits each block as a nullary void `__ftest_<n>__` and records `(label, symbol)` on `IrModule.tests`; the backend generates the C entry point from that list. Nothing recovers test identity by parsing instructions. In test mode the project's own `main` is not lowered at all — the runner is the entry point — and the constant initializers, which an ordinary build splices into `main`, become a `__flang_const_init` the runner calls first. A block whose body lowering refuses is reported and dropped from the list, so the runner can never name a symbol that is not in the binary.

The runner is table-driven: one `setjmp` site over an array of function pointers rather than an unrolled block per test, which keeps the generated C small for a suite of any size (the tree has ~1000 blocks). Every counter it mutates lives at file scope, because a local modified between `setjmp` and `longjmp` is indeterminate afterwards (C99 7.13.2.1p3). The header line is flushed *before* the block runs, so a test that crashes the process still names itself.

**Failure and recovery.** `core.panic.panic` calls `__flang_test_abort` under `#if runtime.testing`. The backend defines that in every translation unit: inside a test binary it `longjmp`s back to the runner, which marks the test failed and continues; anywhere else the flag is never set and it is a plain `exit(1)`. Only panics take this route — a deliberate `exit` remains a process exit even under a runner.

**Leak tracking.** The runner calls each test through `std.test.run_test`, which runs it under `context(allocator = <tracking allocator>, temp_allocator = <arena>)`, so every allocation the code under test makes without naming an allocator is tracked. The arena is reset before each test, so temp allocations are reclaimed between tests and never reported. The ledger itself is C (`stdlib/std/test.c`): FLang keeps the vtable, which needs the `u8[]?` layout, and C keeps the list of live blocks, which does not. After a passing test the runner reports the blocks still out; after a failing one it only resets, because a `longjmp` unwind skips every `defer` and what is still allocated says nothing. Resetting forgets the ledger entries but never frees the memory — a lazily-initialized global built by one test is still live for the next, and reclaiming it would hand that test a dangling pointer. Leaks are reported, not failed.

**Leak attribution.** `flang test --stats` makes the ledger record a native stack for every block, and makes the runner print the allocation stacks behind a test's leaked blocks, grouped so identical stacks report once with their block and byte totals. Generated functions carry external linkage and mangled FLang FQNs, so the frames read as the FLang call chain that allocated:

```
  leaked 1 block(s), 16 byte(s)
    1 block(s), 16 byte(s) allocated at:
      std__string_0builder__to_0string__ref_std__string_0builder__StringBuilder +0x11d
      std__string__from_0view__core__string__String__... +0xf8
      flang_0lsp__workspace__canonical_0root__... +0x1a1
```

Capture and symbols are `stdlib/std/tracing_allocator.c`'s, shared with `TracingAllocator`: dbghelp on MSVC and `backtrace_symbols` on glibc/macOS; elsewhere the frames print as bare addresses. Off by default — a stack per allocation costs both the capture and the memory to hold it.

**Driver model.** `dotnet test-all.cs` runs every project's blocks through `dist/<rid>/flang`, or `$FLANG` when set.

**Option placement.** The self-hosted CLI is `flang <command> [options] [args]`. The command comes first and every option is parsed against it, from a format built as the shared set (`-h -V -v -s -T -A`) plus that command's own — `test` has `-n/--name`, `build` has `-p/--profile`, `fmt` has `--check`. An option ahead of the command belongs to no command and is refused, `--help` and `--version` excepted. This is what lets two commands use the same letter for different things, and it means one `getopts` pass handles long forms, `--name=value`, clustering and `--` uniformly instead of each handler re-parsing `argv` by hand. The reference CLI accepts either order.

**Compiler layout.** `dotnet run build.cs` builds `compiler/` and installs the result as `dist/<rid>/flang`. The script first rebuilds the cold-start seed `boot/<rid>/flang-seed` whenever any `.c` beside it is newer (a checkout that brings in a promote does exactly that), then builds with the installed compiler unless the seed is newer than it — the seed rule lets the sources use whatever the seed supports, so an older builder is not trusted with them. A stale seed does not fail loudly: it miscompiles into a binary that segfaults on everything. Installing a *copy* into `dist/` is what stops a self-build from overwriting the binary running it: `flang build` in `compiler/` writes `compiler/build/flang`, never the one in `dist/`.

Stage 1 additionally runs from a copy of the builder (`dist/<rid>/flang-builder`) whenever the builder and the install target are the same file. Windows keeps an executable's image open for a moment after the process exits, so copying onto it races that release — intermittently, which is the worst way to find out.

**Build incrementality.** A no-change `dotnet run build.cs` costs ~2s. `flang build` has no whole-project up-to-date check, so build.cs guards the ~7s stage-1 compile with a timestamp comparison against `compiler/`, `lib/` and `stdlib/` (ignoring `build`/`bin`/`obj` directories). `--force` rebuilds anyway.

**Version.** `--version` and `--help` render `<name> <version> (self-hosted compiler, FLang; flang_parser <version>)` from `project_info()`. Both names and both versions come out empty today — `project_info` is not intercepted at lowering, so the call returns its stdlib body's zero value (docs/known-issues.md §"Minimal RTTI"). Ordinary diagnostics carry a plain `flang:` prefix.

**Lazy demand.** `flang build` checks bodies only for the demand set (RFC-022 §6): the project's own modules, `core.prelude`, the `[imports].global` modules, and everything transitively imported from any of them (`analyze.f::demand_mask` over the loader's import edges). A module outside the set gets no phase-3 slot at all - no node types, no diagnostics, no specializations - which is safe because identifier, operator and constant resolution are import-scoped, so nothing demanded can name it. Everything before phase 3 still runs for every module: type names resolve program-wide (leniently), and phase 2.5 stays eager so preamble literal verdicts are demand-independent. Lowering skips undemanded modules except their `#foreign` declarations (globally-linkable symbols, callable without an import) and skips specializations whose template lives in an undemanded module. `--eager` restores total demand; the LSP and the in-process analysis entry points run eager by default (`ResolveCtx.lazy_bodies`).

**W1003 unused functions.** `flang_analysis/src/unused.f` runs reachability over the recorded resolution edges - `resolved_targets`, `resolved_ops`, receiver-deref chains, and each specialization's overlay tables, with each site attributed to its enclosing function by span containment against the registry's declaration spans. Roots: `main`; every `pub fn` under `kind = "lib"`; sites outside any function body (constant initializers). Opt-in on a build (`-W`/`--warn-unused`), where `test {}` bodies are unchecked and every non-`pub` function of a test-bearing module is therefore rooted conservatively; the LSP checks test bodies and runs it with real test edges (`tests_checked = true`). `_`-prefixed names suppress, matching W1001.

**W1004 unused imports.** Same evidence, aggregated per importing file: the recorded edges, plus the modules whose nominals a file's node types cite, plus what its own declarations cite through the registries (struct fields, enum payloads, function signatures - a foreign or unreachable function's body is never checked, so nothing else records those), plus `std.string_builder` for any file with an interpolation desugar (its calls resolve on synthesized, fileless nodes). An `import M` warns when no edge from the file lands in M or in M's transitive `pub import` closure. Skips where a build is blind: test-bearing modules, generator declarers/invokers, targets exporting type aliases; `pub import` never warns. The first sweep over the tree found 26 dead imports (all removed) and zero false positives after the declaration-citation and interpolation attributions landed.

**The checker outlives one check.** `AnalyzedProject` owns the `Checker`, and `checker.f::begin_demand` readies it for the next demand. What carries is everything registered by a stable key: the nominal registry whole (`nominal_registry.f::carried_copy` - declared and generated names WITH their resolved bodies, plus the anonymous-record definitions and the map that interns them), the function registry whole (`function_registry.f::carried_copy` - schemes at their ids and list positions, with the instantiation templates, declared parameter lists and deprecations beside them), the constant types, the alias bodies, and each module's carry record (`ModuleCarry`: the errors each carried pass reported when it last ran, and the resolve pass's variable burn and logged edges), signature facts and body slot (`ModuleBodyCache`). Closure environments are rebuilt by every body pass - run or replayed - so `check_all` retires their ids into `recycled` on the way out and the next demand's identically-ordered registrations reclaim them. Everything else a check computes names variables of the engine that inferred it, and that engine goes.

**Memory lifetimes.** Every allocation in a check belongs to one of two lifetimes (RFC-043, amendment). Session memory is what a re-check reuses: the `AnalyzedProject` lists (sources, modules, paths, the current result) and the checker's carried tables listed under `begin_demand`, the type table and the specialization registry. A carried table owns every string it keys by (`function_registry.f` `names`, the interner's `names`, the nominal registry's `owned_fqns`), copied in with `copy_string` at insertion, because a re-parse replaces the source that first spelled the key while the entry stays. Temp memory serves one run and is owned by an arena of that run, which slices are frozen into: `Checker.temp` holds query results and other scratch and is released at the end of every `check_all`, lowering's arena lives for one `lower_*` call, and the comptime evaluator's for one condition or template expansion. Nothing that outlives the run may point into it. Each `--recheck` round and each language-server message also binds `context.temp_allocator` to an arena of its own (`server.f::run` resets it after the message is handled). `begin_demand` is the point session state enters a run: each carried table moves into storage the new demand allocates (`fresh_table`, `carried_copy` for the registries), so nothing carried is older than the run. What a re-check replaces - the sources and modules a re-parse retired, and the previous result - is released when that re-check ends (`analyze.f::check_project`), so `flang check -R n -t` reports no block born in one re-check that is still live after the next. Diagnostics are a run's output, not session state: `AnalyzedProject.diagnostics` holds what the run emitted (its parse tier, which a run after one that reported any re-parses whole, then the check's), and `diag_slots` names the carried pass and module behind each stretch of it (`flang_core/src/diagnostic.f::DiagSlot`). A pass the run carried emits nothing, and the checker keeps only its error count (`Checker.carried_errors`, which bound reporting and the W1003 gate read). Keeping the last output of each slot is the re-checking caller's: the language server per open project, and `--recheck` across its rounds (`DiagTable`). A run that skips the check because the parse tier has errors reports every checker slot empty. Diagnostic text is allocated from `context.allocator` where the diagnostic is made, and never inside a rebind of it to a region: a diagnostic can outlive its run, kept by a re-checking caller. A region-backed pass collects what it would report and makes the diagnostics outside the rebind (the projector), or keeps its region out of `context.allocator` altogether (the template parser, whose nodes, lexer and parser live in the expansion's arena).

**The type table outlives one check.** A carried body's `Ty` handles index the interner, so the table is one per project, not per check: `check_all` ships it inside the `TypeCheckResult` as before, and the next demand adopts it back out of that result (`result.f::take_interner` into `checker.f::adopt_interner`), appends, and ships it again. The table only grows, which is what keeps an earlier snapshot's handles valid; `result_diff` accordingly renders both sides of a comparison through the right-hand result's table. The table keeps its own copy of every record field name (`interner.f` `names`), since an equal record interned later reuses the node after the source that first spelled the name is gone.

**When carried bodies re-resolve.** A carried body is valid only while the name set it resolved against holds still, so `check_all` falls back to resolving every body from source - exactly a cold check - when a demand adds a declared or generated name, removes one (a retirement nothing reclaimed), or changes a type alias. Alias change is detected by comparing canonical spellings of the retiring modules' alias bodies across re-collection (`render_alias_body`); a body with no canonical spelling counts as changed. Skipped modules still mint their type parameters' fresh variables and span nodes (`burn_type_param_vars`), so the engine's variable stream and the result's span table match a cold check's.

**When carried signatures re-run.** The signature pass follows the same carry rule per module: a module the demand did not re-parse skips it whenever the nominal carry holds AND the module's cached pass recorded nothing beyond node types, spans and resolved literals - a call or operator in a default value, a lambda, an anonymous literal or an interpolation makes the module re-run its pass every demand (`ModuleSigCache.cacheable`). A skipping module emits no diagnostics (the pass's last output stays with the caller, its error count with the checker), replays its spans and node types, and burns the variables the pass would have minted (`Engine::burn_var` - counter only, the carried table already holds the nodes), which is what keeps an unannotated constant's carried variable naming the slot the constants pass then binds. Because those handles are absolute ids, the cache is anchored to its position in the variable stream (`ModuleSigCache.vars_at_start`): an upstream edit that changes an earlier module's signature-tier variable count shifts every later position, and the affected modules re-run once to re-anchor. A module that re-runs has its registry entries retired first (`function_registry.f::retire_module`) so its declarations reclaim their slots and ids in place - overload order is part of resolution - and retirements left unclaimed are removed declarations, purged after the pass with their id-keyed side tables. The constants pass (phase 2.5) stays eager: at ~0.1% of a check, re-running every initializer is what keeps calls, generic picks and anonymous literals in initializers cold-identical without a cache of their own.

**When carried bodies replay.** Phase 3 runs one module SLOT at a time - the module's bodies, then the settlement of what they parked: anonymous literals, member accesses on receivers that were still open (a lambda parameter only the callee's instantiation pins - `pending_members`, retried after the drain), fn-name values, the specialization drain, the parked calls (a method call on a bare-var receiver is parked rather than committed against the parameter's shape; its placeholder is unified with the resolved type), a second drain, the literal sweep - and slots end sealed (unresolved parked work is abandoned, never handed to the next slot). Settlement per slot is sound because bodies never share inference variables; module constants, the one cross-body channel, are pinned by phase 2.5. The slot order is demand order, so every encounter-ordered assignment - specialization ids, closure environments, synthesized nodes - is decided per module, which is what lets a kept module REPLAY its slot from `ModuleBodyCache`: the capture window's facts (keys captured live, values harvested from the finished tables - the raw recordings cite engine bindings that die with their demand), the window's carried error count, counter burns, then a live re-run of the logged picks in cold process order and of the parked calls - at the ids and in the order a cold check assigns, re-pinning the burned variables the way the cold drain did. Slots replay only when the nominal carry holds, the signature tier's outputs are fingerprint-identical (schemes at reclaim, constants, default-value source text, nominal definitions), no module constant's variable is still open after phase 2.5, and the module's stream anchors (vars/synth/lambda at slot start) match; a slot whose window would emit a literal diagnostic or whose drain reported an uninferable pick re-runs every demand. A slot's synthesized code and names (`synth_arena`, `synth_strings`) move into its `ModuleBodyCache` when the slot ends, so a replay re-records desugars that live exactly as long as the cache;

**The specialization registry outlives one check.** The registry travels the way the type table does: `check_all` ships it inside the result, and the next demand adopts it back (`result.f::take_specs` into `checker.f::adopt_specs`). A pick that lands on a carried entry - by its final key, or by call site through the hint lists (`ModuleBodyCache.spec_sites` for a slot's top-level picks, the previous incarnation's dep list for an in-place re-instantiation's nested picks) - REUSES it without re-checking the template body, provided the pick's instantiated signature is concrete at process time and a probe (`checker.f::spec_probe`) validates the entry and, transitively, everything its frame's drain resolved: not stale (template module re-parsed), still replayable (no diagnostic, no parked call, no flagged literal, a concrete final signature), and stream anchors matching at every position the replay would reach - the cached closure symbols bake counter values. Reuse burns the frame's own counter mints, re-registers its closure environments from cached facts, and touches its deps; anything that cannot be reused re-instantiates IN PLACE at the id it holds (`replace_at`), so the ids other modules' caches bake stay valid. Eviction is mark-and-sweep: every resolution stamps the registry's demand generation and `sweep` evicts what the demand never touched - a touched entry's deps are touched with it, so only whole undemanded subgraphs go. A global invalidation resets the registry whole; numbering restarts at zero, exactly a cold check.

`check_all`'s `recollect` list says which modules gather their names from source again; `reanalyze` sets it for exactly the modules it re-parsed. Those modules' declarations are retired from the registry first, each id remembered against its FQN, and a declaration that comes back is re-registered at the id it had, so a re-check hands out the ids a check from cold would. A declaration the edit removed leaves a hole; one the edit added mints a fresh id past every existing one rather than in its module's place. Numbering it where a cold check would puts it ahead of every declaration below it in the file and renumbers all of them, which is the one thing an id-keyed table cannot survive, so appending is the wanted behaviour and not an approximation of cold. What it costs is the oracle: an incremental result and a cold one over the same edited source agree on every declaration but not on the id sequence, so Gate A's by-value comparison only holds over unchanged text.

**Run everything:** `dotnet test.cs` runs the lit-style harness and `dotnet test-all.cs` runs `flang test` in each project. Both compile through `dist/<rid>/flang`, or `$FLANG` when set — which is how a stage-2 compiler is scored before a promote.
