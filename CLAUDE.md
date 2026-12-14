# FLang

Compiler engineer assistant for FLang — a compiled language targeting C99, compiled by a self-hosted compiler written in FLang.

## Build & Test

- **Build:** `dotnet run build.cs` (builds with `dist/<rid>/flang`, else the `boot/<rid>` seed; a clean clone cold-starts from the seed, see `boot/README.md`)
- **Run tests:** `dotnet test.cs [filter]` (language-feature harness; compiles each test by subprocessing `dist/<rid>/flang`, or `$FLANG`)
- **Run colocated `test {}` blocks:** `dotnet test-all.cs`, or `flang test [path] [--name <substr>]` from a project directory
- **Stdlib copy:** the build deploys `stdlib/` to `dist/<rid>/stdlib`, which `flang` reads without `--stdlib-path` (`test-all`, ad-hoc builds; the harness passes the repo path). After a stdlib edit, run `dotnet run build.cs` before those
- **CLI shape:** `flang <command> [options] [args]` - the command comes first and options are parsed against it (`flang build -r`, not `flang -r build`)
- **Type-check only:** `flang check` (includes `test {}` bodies; `flang build --check` does not)
- **Run compiler:** `dist/<rid>/flang.exe`
- **Format:** `dist/<rid>/flang.exe fmt` from a project directory (`--check` writes nothing, exits 1 on drift). Style and `[fmt]` knobs: see `docs/architecture.md` §Formatter.
- **After tests pass, run `flang fmt` before finishing** on every project you touched (`compiler/`, each `lib/*`, `tools/*`; for `stdlib/` pass the changed `.f` files as arguments - it has no manifest). A task is not done with formatting drift.

## Documentation

You own and maintain these docs. They are the source of truth for the project. When code changes affect language semantics, compiler behavior, or known issues, update the relevant doc in the same pass — never defer.

- `docs/spec.md` — language semantics, type system, value model, memory model, planned features
- `docs/syntax.md` — syntax reference and FLang-vs-Rust disambiguation
- `docs/architecture.md` — compiler pipeline, AST design, IR, optimization passes, LSP, testing strategy
- `docs/error-codes.md` — error code registry (add entries when creating new error codes)
- `docs/known-issues.md` — limitations by design, plus the older bug backlog. New bugs go to Linear, not here; an old entry moves to Linear when you start on it (rules at the top of the file)
- `docs/self-host.md` — self-host feature coverage matrix and milestone roadmap (update in the same commit as any lowering-coverage change)
- `docs/tickets/` — RFCs: the design text, kept in git. YAML frontmatter (`type`, `created`, `linear`, optional `requires`/`supersedes`/`superseded-by`/`relates`), free-form body; index and the steps for moving an RFC in `docs/tickets/README.md`. All state (draft, accepted, implemented, dropped, which phase is next) is in Linear, never in the file. Implement only RFCs whose decide issue is Done or whose `linear:` names a project; an open decide issue is a draft and needs the owner's approval first.

## Work tracking

All FLang work is tracked in Linear, team Shade (`SH`), label `flang`. Linear is the source of truth for what is open and who acts next; the repo is the source of truth for designs and specs. See `docs/agents/issue-tracker.md`.

- Before starting, find the Linear issue for the task (or create one) and move it to In Progress. Work on the checked-out branch, never a per-issue branch; put the id in each commit message (`(SH-12)`). If no Linear tools are available in your session, say so once and carry on; don't invent ids.
- When choosing work yourself, pick up only issues labeled `agent-ready` or assigned to you. Never start an issue that is blocked by an open one.
- If you need an answer from the owner, add `needs-info`, remove `agent-ready`, and ask in an issue comment.
- New bugs and follow-up work become new Linear issues, not TODO comments or new `docs/known-issues.md` entries.
- Never write progress or status into an RFC file. Update the Linear issue or project instead.

## Rules

- **FLang first; C only for the one capability.** Code is FLang. Drop to C only for a capability FLang cannot express or deliberately refuses (assembly, `setjmp`, calling under a raw context link), and move only that capability: the structure around it stays FLang. A companion `.c` holds the minimum.
- **The compiler is built on the stdlib.** Where general-purpose functionality is needed (parsing a format, a data structure, an OS facility), it lives in `stdlib/` and the compiler and `lib/*` use it. A private copy in `lib/*` or `compiler/` is a candidate to move into the stdlib.
- **Seed rule.** Compiler (`compiler/`), `lib/*`, and `stdlib/` sources may only use language features the committed seed in `boot/` supports. New feature order: implement, harness-test, promote (`dotnet run promote.cs`), then use. Never edit `boot/` by hand; promote is the only writer, and each promote is its own commit tagged `seed/<YYYYMMDD>` — one tag per date, moved when a second promote lands the same day. See `docs/architecture.md` §Bootstrap Seed.

- `docs/spec.md` is authoritative. If a request conflicts with it, flag the conflict — don't silently deviate.
- `docs/architecture.md` constraints are non-negotiable without explicit approval.
- Language feature tests go in `tests/harness/` using lit-style `.f` files. Stdlib tests are colocated in the `.f` source file using `test "name" { ... }` blocks.
- `test {}` bodies are checked only when the demand asks for it (`flang test`, `flang check`, the LSP). A plain `flang build` does not look inside them, so a test-only type error will not fail a build - run `flang check` before calling a change done.
- **Match, not `if`/`else if` chains.** A chain testing one value against constants (bytes, enum variants, kinds) is a `match`; an arm that needs a statement takes a block or calls a helper.
- **Default to inference.** Omit any type annotation the checker can work out, in FLang code and in the stdlib alike. A free type variable in a return position is a working feature, not a gap: `let l = list(3)` followed by `l.push(3i32)` resolves to `List(i32)`, and an unsuffixed literal pushed first resolves the same way. Annotate only where inference has no source to draw from. The same goes for literal suffixes: write `1`, not `1i32`, wherever a parameter, operand, field or annotation already fixes the type; suffix a literal only when nothing does.
- **Library layout.** `flang.toml [project].name` is the import namespace; files under `src/` sit directly in it. `lib/flang_parser/src/ast.f` is `import flang_parser.ast`. Never nest a `src/<name>/` folder.
- **The stdlib has no prelude.** Only `core.prelude` reaches a stdlib module, so each one imports everything it uses, including what syntax needs: a module that writes `$"..."` imports `std.string_builder`.
- **Allocator parameter goes last.** A stdlib function that takes an allocator takes it as its final parameter, after everything else (`push(self, value, allocator)`, `list(capacity, allocator)`, `map(self, f, allocator)`). `self` stays first as always. Managed containers default it (`allocator: &Allocator? = null`, null meaning the global allocator); the unmanaged flavours require it, still last.
- **No pass-through allocators in `compiler/` and `lib/*`.** Allocation flows through `context.allocator`; a caller wanting another allocator rebinds it (`context(allocator = &a) { ... }`). Take an allocator parameter only where a stdlib API requires one (unmanaged containers).
- **A type declares its parameters' bounds.** A struct or enum that holds a function, stream or other bounded value states the bound in its own parameter list (`type Arm(R, F: fn(move Result(T, E)) R)`, RFC-036), with each parameter before any bound that mentions it. Functions taking the type then need no `where` repeating it. Never leave the type unbounded and restate the bound on every function that uses it.
- **Harness tests rely on inference too.** Write a test like any FLang code: no annotation or literal suffix that inference supplies. Only a test that must not go through inference keeps its annotations: one whose subject is the explicit type itself (casts, coercions, widening and narrowing, literal typing, overload choice by exact type, layout), where an inferred type would change what it checks. A test whose subject is inference leaves every type to be worked out.

## Anti-Patterns to Avoid

- **Blind implementation:** Never write code based on assumptions about what exists. Always verify first.
- **Pattern guessing:** Don't assume a codebase follows common patterns. Read actual code to confirm.
- **Inventing APIs:** Never call methods/classes that might not exist. Search for them first.
- **Copying from memory:** Don't reproduce code from similar projects. This project has its own patterns.

## Core Priorities

- **Performance first.** Keep compile times in check, avoid unnecessary allocations in hot paths, and watch for accidental O(n²) behavior in compiler passes and generated C.
- **Reliability first.** Keep behavior predictable under malformed input and edge cases. Handle error paths explicitly; never leave the compiler in an ambiguous state or emit silently-wrong C.
- If a tradeoff is required, choose correctness and robustness over short-term convenience.

## Maintainability

Long term maintainability is a core priority. If you add new functionality, first check if there is shared logic that can be extracted to a separate module. Duplicate logic across multiple files is a code smell and should be avoided. Don't be afraid to change existing code. Don't take shortcuts by just adding local logic to solve a problem.

## Agent skills

### Issue tracker

Linear, team Shade (`SH`), label `flang`. See `docs/agents/issue-tracker.md`.

### Triage labels

The canonical roles map to Linear statuses and the labels `needs-info` and `agent-ready`. See `docs/agents/triage-labels.md`.

### Domain docs

Single-context: one `CONTEXT.md` and `docs/adr/` at the repo root. See `docs/agents/domain.md`.
