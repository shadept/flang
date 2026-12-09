// flang_analysis - the front half of the pipeline as a library: source text in, a checked
// `AnalyzedUnit` out (AST + type-check result + combined parse and check diagnostics). This is the
// single analysis entry point shared by every front-end exe - `flang build`, `flang test`, and the
// LSP - each of which is a thin `main` over `analyze`. Lowering and the build itself live one layer
// up, in `flang_driver`.
//
// The library owns the pipeline but not its edges: file reading and diagnostic *rendering* are the
// caller's concern (the LSP reads buffers and emits protocol diagnostics; the CLI reads files and
// prints to a terminal).
//
// Ownership: an `AnalyzedUnit` owns its `source`. The projected AST stores string views into the
// source buffer (flang_parser/projector.f), so the source must outlive the `Module`. Tokens and the
// CST are dropped inside `analyze` once the AST exists.

import std.allocator
import std.collections.dict
import std.collections.list
import std.collections.set
import std.io.file
import std.io.stream
import std.option
import std.result
import std.string
import std.string_builder
import std.test
import std.time

import flang_core.diagnostic
import flang_core.span
import flang_parser.ast
import flang_parser.comptime
import flang_parser.cst
import flang_parser.lexer
import flang_parser.parser
import flang_parser.projector
import flang_typer.checker
import flang_typer.nominal_registry
import flang_typer.result
import flang_typer.template_expand

import flang_analysis.demand
import flang_analysis.project
import flang_analysis.resolver
import flang_analysis.unused

// A fully analysed compilation unit. `checked` is false when the source failed to parse - `result`
// is then an empty placeholder.
pub type AnalyzedUnit = struct {
    source: OwnedString
    module: Module
    result: TypeCheckResult
    checked: bool
    diagnostics: List(Diagnostic)
}

// Analyse source text: lex → parse → project → type-check. Consumes
// `source` (the unit owns it). `path` labels the module for FQN construction and diagnostics; it
// need not name a real file.
pub fn analyze(source: move OwnedString, path: String) AnalyzedUnit {
    let diagnostics: List(Diagnostic) = list(0)
    const src = source.view()

    let lx = lexer(src)
    defer lx.deinit()
    let tokens = lx.tokenize()
    let p = parser(tokens, src)
    p.set_file_id(0i32)
    const cst = p.tree.node_at(p.parse_module())
    let module = project_module(cst, 0i32, Some(&diagnostics))

    // Decl-level #if resolves once, before anything walks the decls: only the active branch's
    // declarations survive into collection.
    const cctx = host_ctx()
    flatten_module_decls(&module, &cctx, &diagnostics)

    // The AST views `source`, not the token structs - tokens and the parser are dead once the
    // Module exists. Drain parse diagnostics first so they survive `p.deinit()`.
    drain_diagnostics(&diagnostics, &p.diagnostics)
    p.deinit()

    // A file that didn't parse is not type-checked.
    let checked = count_errors(diagnostics.as_slice()) == 0
    let result = empty_result()
    if checked {
        let modules: List(Module) = list(1)
        modules.push(module)
        let paths: List(String) = list(1)
        paths.push(path)

        let srcs: List(OwnedString) = list(1)
        srcs.push(from_view(src))
        let fps: List(OwnedString) = list(1)
        fps.push(from_view(path))
        let chk = checker()
        let gens = template_state()

        install(&result, check_all(&chk, &modules, &paths, &srcs, &fps, &gens))
        drain_diagnostics(&diagnostics, &chk.diagnostics)

        // ponytail: single-unit analysis leaks the generated chunk modules (their decls were
        // appended to `module`); AnalyzedUnit has no slot.
        gens.forget()
        chk.deinit()
        srcs.deinit()
        fps.deinit()

        // The module goes back to the binding that returns it: the list held it while the check
        // ran.
        module = modules.pop().unwrap()
        modules.deinit()
        paths.deinit()
    }

    const kept = filter_allowed(&diagnostics, &module)
    install(&diagnostics, kept)

    return .{
        source = move source,
        module = move module,
        result = move result,
        checked = checked,
        diagnostics = move diagnostics,
    }
}

// ── `#allow(CODE, …)` ──────────────────────────────────────────────────

// Drop the diagnostics a declaration asked to be spared. A code named by `#allow` on a declaration
// is silent for every diagnostic whose span falls within it, whichever phase raised it, because the
// filter runs over the assembled list. Allowance is declaration-level only.
//
// Returns the survivors in order and leaves `diags` empty, its backing buffer released.
pub fn filter_allowed(diags: &List(Diagnostic), module: &Module) List(Diagnostic) {
    let kept: List(Diagnostic) = list(diags.len)
    for d in diags.drain() {
        if is_allowed(&d, module) {
            d.deinit()
            continue
        }
        kept.push(d)
    }
    return kept
}

// The project-wide form, in place: a diagnostic is matched against the declarations of the module
// its span's file id selects, and `slots` keep covering the survivors of the runs they covered.
fn drop_allowed(diags: &List(Diagnostic), slots: &List(DiagSlot), modules: &List(Module)) {
    let kept: List(Diagnostic) = list(diags.len)
    let cursor = SlotCursor { starts = 0, ends = 0 }
    let k = 0usize
    for d in diags.drain() {
        remap_slots(slots, &cursor, k, kept.len)
        k = k + 1
        if allowed_in_any(&d, modules) {
            d.deinit()
            continue
        }
        kept.push(d)
    }
    remap_slots(slots, &cursor, k, kept.len)
    install(diags, kept)
}

fn allowed_in_any(d: &Diagnostic, modules: &List(Module)) bool {
    for &m in modules {
        if is_allowed(d, m) {
            return true
        }
    }
    return false
}

// The next slot whose start, and the next whose end, is still an old index.
type SlotCursor = struct {
    starts: usize
    ends: usize
}

// Move every slot bound at old index `k` to new index `at`. The slots are ordered and disjoint, so
// their starts and their ends each rise, and a bound is visited exactly once.
fn remap_slots(slots: &List(DiagSlot), c: &SlotCursor, k: usize, at: usize) {
    while c.starts < slots.len and slots[c.starts].start == k {
        const s = slots[c.starts]
        slots[c.starts] = DiagSlot { file_id = s.file_id, pass = s.pass, start = at, end = s.end }
        c.starts = c.starts + 1
    }
    while c.ends < slots.len and slots[c.ends].end == k {
        const s = slots[c.ends]
        slots[c.ends] = DiagSlot { file_id = s.file_id, pass = s.pass, start = s.start, end = at }
        c.ends = c.ends + 1
    }
}

fn is_allowed(d: &Diagnostic, module: &Module) bool {
    for &decl in module.decls {
        const sp = decl_span(decl)
        if sp.is_none() {
            continue
        }
        const span = sp.unwrap()
        if span.file_id != d.span.file_id {
            continue
        }
        if d.span.start < span.start or d.span.start >= span.start + span.length {
            continue
        }
        if names_code(decl, d.code) {
            return true
        }
    }
    return false
}

fn decl_span(decl: &Decl) SourceSpan? {
    return decl.* match {
        Function(f) => Some(f.span)
        Type(t) => Some(t.span)
        Test(t) => Some(t.span)
        _ => null
    }
}

fn names_code(decl: &Decl, code: String) bool {
    return decl.* match {
        Function(f) => directives_allow(f.directives, code)
        Type(t) => directives_allow(t.directives, code)
        Test(t) => directives_allow(t.directives, code)
        _ => false
    }
}

fn directives_allow(ds: DeclAttribute[], code: String) bool {
    for &d in ds {
        const hit = d.* match {
            Allow(codes) => contains_code(codes, code)
            _ => false
        }
        if hit {
            return true
        }
    }
    return false
}

fn contains_code(codes: String[], code: String) bool {
    for i in 0..codes.len {
        if codes[i] == code {
            return true
        }
    }
    return false
}

pub fn deinit(self: move AnalyzedUnit) {
    self.diagnostics.deinit()
    self.result.deinit()
    self.module.deinit()
    self.source.deinit()
}

// Error-severity diagnostics only - warnings and hints don't fail a build.
pub fn error_count(self: &AnalyzedUnit) usize {
    return count_errors(self.diagnostics.as_slice())
}

// Move every diagnostic from `src` into `dst`, leaving `src` empty.
fn drain_diagnostics(dst: &List(Diagnostic), src: &List(Diagnostic)) {
    for d in src.drain() {
        dst.push(d)
    }
}

// ─────────────────────────────────────────────────────────────────────
// Multi-module project analysis
//
// `analyze_project` discovers the full module set by following imports from the entry sources (plus
// the auto-imported core prelude), resolving each against `ctx`, then type-checks every module
// together via one `check_all`. Each module's source is owned by the returned unit; the AST views
// into it (flang_parser/projector.f), so the sources outlive the modules.
// ─────────────────────────────────────────────────────────────────────

// A type-checked multi-module project. Parallel lists are keyed by file id (a module's index):
// `sources[i]` / `file_paths[i]` back `modules[i]`, whose registered FQN is `fqns[i]`.
pub type AnalyzedProject = struct {
    sources: List(OwnedString)
    fqns: List(OwnedString)
    file_paths: List(OwnedString)
    modules: List(Module)
    // Per module: was it one of the project's own files, as opposed to the stdlib or a dependency.
    // Kept because a re-check has to rebuild the checker with the same project boundary the first
    // one used.
    project_origin: List(bool)
    // Per module: whether this demand checked its bodies (RFC-022 §6 lazy demand). Empty when the
    // demand was total - every consumer may then treat every module as demanded. Lowering skips the
    // modules this leaves out: their bodies have no node types to lower, and nothing demanded can
    // reach them (identifier and operator resolution are import-scoped).
    demanded: List(bool)
    // Sources and ASTs that a re-parse replaced. The previous result holds views into them, so they
    // are released at the end of the check that replaces that result.
    retired_sources: List(OwnedString)
    retired_modules: List(Module)
    result: TypeCheckResult
    checked: bool
    // Whether the last run's parse tier reported anything. The next run then re-parses every
    // module, so each run's parse tier is complete.
    parse_failed: bool
    // This run's output: its parse tier (a module's own parse errors, plus the load failures that
    // have no module), then the check's. A pass the run carried has no output here.
    diagnostics: List(Diagnostic)
    // The carried-pass slots over `diagnostics`. A caller that re-checks keeps the last output of
    // each slot.
    diag_slots: List(DiagSlot)
    // The checker every demand on this project runs through. It outlives one check so the declared
    // type names can: `begin_demand` keeps them and drops the rest, and `check_project` collects
    // only the modules that were re-parsed.
    checker: Checker
    // Template expansion output: the chunk modules whose decls were appended into `modules` (kept
    // alive here) and the per-origin generated text (`--emit-generated`). `sources`/`file_paths`
    // also hold one padded entry per chunk, after the real files.
    generated: TemplateOutput

    // Wall time of the front half, for `--timings`. `parse_ns` covers the import-graph walk (read +
    // lex + parse); `check_ns` covers template expansion, resolution and inference.
    parse_ns: u64
    check_ns: u64
}

// `overrides` supplies a buffer to use in place of the file on disk, for every path it names - an
// editor's unsaved text. `flang build` passes none. See `read_source` for the key convention.
pub fn analyze_project(
    ctx: &ResolveCtx,
    entries: &List(OwnedString),
    overrides: &Dict(String, String)? = null,
) AnalyzedProject {
    let parse_diags: List(Diagnostic) = list(0)
    let sources: List(OwnedString) = list(0)
    let fqns: List(OwnedString) = list(0)
    let file_paths: List(OwnedString) = list(0)
    let modules: List(Module) = list(0)
    const parse_start = monotonic_ns()

    // BFS over the import graph, deduplicated by canonical file identity (`canon_path`) - the same
    // file reached under two spellings (relative vs absolute, `./`, drive-letter case) is one
    // module. The queue keeps each path as first spelled; the canonical form is only the identity.
    let queue: List(OwnedString) = list(0)
    let seen: Set(OwnedString) = set()
    for i in 0..entries.len {
        enqueue_copy(&queue, &seen, entries[i].view())
    }
    // Everything enqueued from here on is stdlib, a dependency or a transitive import - never a
    // project file. `[imports].global` applies to project files only, so the boundary has to be
    // recorded before the seeds run.
    let project_count = queue.len
    let project_origin: List(bool) = list(0)
    seed_globals(ctx, &queue, &seen, &parse_diags)
    seed_prelude(ctx, &queue, &seen)
    seed_stdlib(ctx, &queue, &seen)

    // Import edges as they resolve. `edge_to` holds paths, not indices: the target module may not
    // be parsed yet when the edge is seen.
    let edge_from = list(0)
    defer edge_from.deinit()
    let edge_to = list(0)
    defer edge_to.deinit()

    let qi: usize = 0
    while qi < queue.len {
        let path = queue[qi].view()
        let is_project = qi < project_count
        qi = qi + 1
        let src = read_source(path, overrides) match {
            Some(s) => move s
            None => {
                const msg = $"cannot read source `{path}`"
                parse_diags.push(error("E0001", msg, none_span()))
                continue
            }
        }
        let fid = modules.len as i32
        let module = parse_to_module(src.view(), fid, &ctx.comptime, &parse_diags)
        let fqn = module_fqn(ctx, path)
        enqueue_imports(
            ctx,
            &module,
            modules.len,
            &queue,
            &seen,
            &edge_from,
            &edge_to,
            &parse_diags,
        )
        sources.push(src)
        file_paths.push(from_view(path))
        fqns.push(fqn)
        modules.push(module)
        project_origin.push(is_project)
    }

    queue.deinit()
    seen.deinit()
    const parse_ns = elapsed_ns(parse_start)

    let unit = AnalyzedProject {
        sources = move sources,
        fqns = move fqns,
        file_paths = move file_paths,
        modules = move modules,
        project_origin = move project_origin,
        demanded = list(0),
        retired_sources = list(0),
        retired_modules = list(0),
        result = empty_result(),
        checked = false,
        parse_failed = false,
        diagnostics = move parse_diags,
        diag_slots = list(0),
        checker = checker(),
        generated = empty_template_output(),
        parse_ns = parse_ns,
        check_ns = 0,
    }
    const check_start = monotonic_ns()
    check_project(&unit, ctx, &edge_from, &edge_to, null)
    unit.check_ns = elapsed_ns(check_start)
    return unit
}

// Run the checker over the module set `self` already holds and install the result.
// `edge_from`/`edge_to` are the import graph, used to order the walk.
//
// Safe to call more than once on the same unit: expansion leaves one padded `sources`/`file_paths`
// entry per generated chunk, and those are trimmed off first so a second run starts from the state
// the first one saw. `diagnostics` holds this run's parse tier on entry.
fn check_project(
    self: &AnalyzedProject,
    ctx: &ResolveCtx,
    edge_from: &List(usize),
    edge_to: &List(OwnedString),
    recollect: &List(bool)?,
) {
    // Expansion appends one source per generated chunk. Those buffers are retired, since a result
    // from a previous check holds string views into them; the matching `file_paths` entries are
    // freed, because `TypeCheckResult` keeps its own copies of paths.
    while self.sources.len > self.modules.len {
        self.retired_sources.push(self.sources.pop().unwrap())
    }
    trim_owned(&self.file_paths, self.modules.len)

    self.parse_failed = self.diagnostics.len > 0
    self.checked = count_errors(self.diagnostics.as_slice()) == 0
    if !self.checked {
        report_unchecked(self)
        return
    }
    defer install(&self.retired_sources, list(0))
    defer install(&self.retired_modules, list(0))

    let path_views = self.fqns.map { it.view() }
    defer path_views.deinit()
    let edges = index_edges(&self.file_paths, edge_from, edge_to)
    defer edges.deinit()
    let order = demand_order(path_views.len, &path_views, &edges)
    defer order.deinit()

    // Lazy demand: which modules' bodies this demand checks. Total (an empty mask) unless the
    // context asks for laziness - the LSP and the analysis tests want every body.
    const demanded = if ctx.lazy_bodies {
        demand_mask(&path_views, &self.project_origin, &ctx.global_imports, &edges)
    } else {
        list(0)
    }
    install(&self.demanded, demanded)
    let dm: &List(bool)? = null
    if self.demanded.len > 0 {
        dm = Some(&self.demanded)
    }

    let chk = &self.checker
    chk.begin_demand()
    // The type table is one per project: adopt it out of the previous result so the carried nominal
    // bodies' handles stay resolvable. What is left of that result is released when this check
    // ends. Its table sizes presize the demand's fresh tables, since a re-demand rewrites nearly
    // every entry.
    chk.adopt_interner(take_interner(&self.result))
    // The specialization registry carries the same way (RFC-022 5e): entries the demand can
    // validate are reused instead of re-checked, the rest re-instantiate at the ids they hold.
    chk.adopt_specs(take_specs(&self.result))
    const sizes = table_caps(&self.result)
    chk.presize_results(&sizes)
    let retired = replace(&self.result, empty_result())
    defer retired.deinit()
    let gens = template_state()
    chk.set_comptime_ctx(ctx.comptime)
    // Set once per context, not per demand: a carried body slot (RFC-022 5d) replays what the
    // demand that captured it checked, so flipping this between demands on one unit would leave the
    // reused slots disagreeing with the fresh ones.
    chk.set_check_tests(ctx.check_tests)
    chk.set_project_globals(&ctx.global_imports, &self.project_origin)
    install(
        &self.result,
        check_all(
            chk,
            &self.modules,
            &path_views,
            &self.sources,
            &self.file_paths,
            &gens,
            Some(&order),
            recollect,
            dm,
        ),
    )
    take_check_output(&self.diagnostics, &self.diag_slots, chk)
    install(&self.generated, gens.take_output())
    gens.deinit()

    // W1003 unused functions, over the resolution edges the check just recorded. Opt-in per
    // context. `tests_checked` mirrors the demand: when test bodies were checked their calls are in
    // the edges and need no allowance, and when they were not, every non-`pub` function of a
    // test-bearing module is rooted conservatively. Only on a clean check: with errors present the
    // tables are partial and reachability would be noise on top of the real problem.
    const errors = count_errors(self.diagnostics.as_slice()) + chk.carried_errors
    if ctx.warn_unused and self.project_origin.len > 0 and errors == 0 {
        let w = unused_functions(
            &self.result,
            &self.modules,
            &path_views,
            &self.sources,
            &self.project_origin,
            ctx.lib_kind,
            ctx.check_tests,
        )
        drain_diagnostics(&self.diagnostics, &w)
        w.deinit()
        let wi = unused_imports(
            &self.result,
            &self.modules,
            &path_views,
            &self.sources,
            &self.project_origin,
            ctx.check_tests,
        )
        drain_diagnostics(&self.diagnostics, &wi)
        wi.deinit()
    }

    // Last, so a code is silenced whichever phase raised it, the unused warnings included.
    drop_allowed(&self.diagnostics, &self.diag_slots, &self.modules)
}

// A run that skips the check reports every checker pass of every module empty: nothing the check
// said holds over sources that no longer parse. The next run re-parses everything, so it runs every
// pass again.
fn report_unchecked(self: &AnalyzedProject) {
    const at = self.diagnostics.len
    for i in 0..self.modules.len {
        for pass in [DiagPass.Collect, DiagPass.Resolve, DiagPass.Signatures, DiagPass.Bodies] {
            self.diag_slots.push(DiagSlot { file_id = i as i32, pass = pass, start = at, end = at })
        }
    }
}

// Move the checker's output after `diags`, its slots shifted to match.
fn take_check_output(diags: &List(Diagnostic), slots: &List(DiagSlot), chk: &Checker) {
    const at = diags.len
    for &s in chk.diag_slots {
        slots.push(DiagSlot {
            file_id = s.file_id,
            pass = s.pass,
            start = at + s.start,
            end = at + s.end,
        })
    }
    chk.diag_slots.clear()
    drain_diagnostics(diags, &chk.diagnostics)
}

// The demand set for a lazy check (RFC-022 §6): the project's own modules, the auto-imported
// prelude, the `[imports].global` modules, and everything transitively imported from any of them. A
// module outside the set can contribute nothing to a demanded body - identifiers, operators and
// constants resolve only through imports - so its bodies are never checked.
fn demand_mask(
    fqns: &List(String),
    project_origin: &List(bool),
    globals: &List(OwnedString),
    edges: &List(ImportEdge),
) List(bool) {
    let mask = filled_list(fqns.len, false)
    let work: List(usize) = list(fqns.len)
    defer work.deinit()
    for i in 0..fqns.len {
        if !demand_root(fqns[i], i, project_origin, globals) {
            continue
        }
        mask[i] = true
        work.push(i)
    }

    let adj: List(List(usize)) = list(fqns.len)
    defer adj.deinit()
    for _i in 0..fqns.len {
        adj.push(list(0))
    }
    for &e in edges {
        if e.from < fqns.len and e.to < fqns.len {
            let row = &adj[e.from]
            row.push(e.to)
        }
    }

    let head: usize = 0
    while head < work.len {
        const m = work[head]
        head = head + 1
        for t in adj[m] {
            if !mask[t] {
                mask[t] = true
                work.push(t)
            }
        }
    }
    return mask
}

fn demand_root(fqn: String, i: usize, project_origin: &List(bool), globals: &List(OwnedString)) bool {
    if i < project_origin.len and project_origin[i] {
        return true
    }
    if fqn == "core.prelude" {
        return true
    }
    for &g in globals {
        if fqn == g.view() {
            return true
        }
    }
    return false
}

// Drop trailing entries until `xs` holds `n`, freeing each one.
fn trim_owned(xs: &List(OwnedString), n: usize) {
    xs.truncate(n)
}

// Check the project again, re-parsing only what is stale and reusing every other module's AST.
//
// A module is stale when the caller names it in `dirty`, or when template expansion appended
// generated declarations to it - those declarations live in the AST, so reusing one would stack a
// second copy on the next expansion. If the parse tier reported anything at all, everything is
// stale: its diagnostics are one flat list, so the ones belonging to modules that are still good
// cannot be told apart from the rest and all must be reproduced.
//
// The module SET is assumed unchanged - same files, same imports. Editing a module's imports is
// what would break that, and re-running `analyze_project` is the answer until the loader itself
// becomes incremental.
pub fn reanalyze(
    self: &AnalyzedProject,
    ctx: &ResolveCtx,
    dirty: &Set(String),
    overrides: &Dict(String, String)? = null,
) {
    const reparse_all = self.parse_failed
    install(&self.diagnostics, list(0))
    install(&self.diag_slots, list(0))
    let stale: Set(String) = set()
    defer stale.deinit()
    for &e in self.generated.emitted {
        stale.add(e.origin_path)
    }

    const parse_start = monotonic_ns()
    // Per module: was it re-parsed. A reused AST is the same declarations the checker already has
    // names for, so only the re-parsed ones are collected again. A module whose read failed keeps
    // the AST it had, and is left out for the same reason.
    let recollect = filled_list(self.modules.len, false)
    let srcs = &self.sources
    let mods = &self.modules
    for i in 0..self.modules.len {
        const path = self.file_paths[i].view()
        if !reparse_all and !dirty.contains(path) and !stale.contains(path) {
            continue
        }
        // Exchanged in place: the slot keeps a valid source at every point, and the old one leaves
        // as a value this owns.
        let incoming = read_source(path, overrides) match {
            Some(s) => move s
            None => {
                const msg = $"cannot read source `{path}`"
                self.diagnostics.push(error("E0001", msg, none_span()))
                continue
            }
        }
        swap(&srcs[i], &incoming)
        self.retired_sources.push(incoming)
        // The module is exchanged the same way: the retired one leaves as a value this owns.
        let incoming_module = parse_to_module(
            srcs[i].view(),
            i as i32,
            &ctx.comptime,
            &self.diagnostics,
        )
        swap(&mods[i], &incoming_module)
        self.retired_modules.push(incoming_module)
        recollect[i] = true
    }
    self.parse_ns = elapsed_ns(parse_start)

    // ponytail: re-walks the whole import graph, one `resolve_import` per import. Cache the edges
    // on the unit if a profile shows it.
    let edge_from = list(0)
    defer edge_from.deinit()
    let edge_to = list(0)
    defer edge_to.deinit()
    collect_edges(ctx, &self.modules, &edge_from, &edge_to)

    install(&self.generated, empty_template_output())

    const check_start = monotonic_ns()
    check_project(self, ctx, &edge_from, &edge_to, Some(&recollect))
    self.check_ns = elapsed_ns(check_start)
    recollect.deinit()
}

// Resolve every module's imports into `from -> to` edges. The BFS records these for free on a first
// analysis; a re-check has to ask again.
fn collect_edges(
    ctx: &ResolveCtx,
    modules: &List(Module),
    edge_from: &List(usize),
    edge_to: &List(OwnedString),
) {
    for i in 0..modules.len {
        for &d in modules[i].decls {
            d match {
                Import(id) => {
                    resolve_import(ctx, id.path) match {
                        Some(p) => {
                            edge_from.push(i)
                            edge_to.push(p)
                        }
                        None => {}
                    }
                }
                _ => {}
            }
        }
    }
}

// The multi-module analogue of `analyze` for in-memory sources: the given sources ARE the module
// set - no import discovery, no file IO. `fqns[i]` is both `srcs[i]`'s module FQN and its
// diagnostic label. Test support: lowering suites use it to place well-known modules (core.option,
// core.string) next to the module under test. Consumes `srcs`.
pub fn analyze_source_set(srcs: move List(OwnedString), fqns: &List(String)) AnalyzedProject {
    let parse_diags: List(Diagnostic) = list(0)
    let owned_fqns: List(OwnedString) = list(fqns.len)
    let file_paths: List(OwnedString) = list(fqns.len)
    let modules: List(Module) = list(srcs.len)
    const host = host_ctx()
    for i in 0..srcs.len {
        modules.push(parse_to_module(srcs[i].view(), i as i32, &host, &parse_diags))
        owned_fqns.push(from_view(fqns[i]))
        file_paths.push(from_view(fqns[i]))
    }

    let diagnostics = move parse_diags
    let slots: List(DiagSlot) = list(0)
    const parse_failed = diagnostics.len > 0
    let checked = count_errors(diagnostics.as_slice()) == 0
    let result = empty_result()
    let generated = empty_template_output()
    // The checker rides on the returned unit like `analyze_project`'s does - consumers (the LSP)
    // read its registries and type-parameter names.
    let chk = checker()
    if checked {
        let gens = template_state()
        install(&result, check_all(&chk, &modules, fqns, &srcs, &file_paths, &gens))
        take_check_output(&diagnostics, &slots, &chk)
        install(&generated, gens.take_output())
        gens.deinit()
    }

    let no_origin: List(bool) = list(0)
    return AnalyzedProject {
        sources = move srcs,
        fqns = move owned_fqns,
        file_paths = move file_paths,
        modules = move modules,
        project_origin = move no_origin,
        demanded = list(0),
        retired_sources = list(0),
        retired_modules = list(0),
        result = move result,
        checked = checked,
        parse_failed = parse_failed,
        diagnostics = move diagnostics,
        diag_slots = move slots,
        checker = move chk,
        generated = move generated,
        parse_ns = 0,
        check_ns = 0,
    }
}

pub fn deinit(self: move AnalyzedProject) {
    self.retired_modules.deinit()
    self.retired_sources.deinit()
    self.demanded.deinit()
    self.project_origin.deinit()
    self.diagnostics.deinit()
    self.diag_slots.deinit()
    self.checker.deinit()
    self.generated.deinit()
    self.modules.deinit()
    self.fqns.deinit()
    self.file_paths.deinit()
    self.sources.deinit()
    self.result.deinit()
}

// Write each origin's generated text to `<origin>.generated.f` (`--emit-generated`). Debug output
// only - nothing ever reads it back
// (RFC-021 §4). Returns how many files were written.
pub fn write_generated(self: &AnalyzedProject) usize {
    let written: usize = 0
    for &e in self.generated.emitted {
        const path = generated_path(e.origin_path)
        defer path.deinit()
        let f = open(path.view(), FileMode.Write) match {
            Ok(v) => move v
            Err(_) => continue
        }
        const w = f.write_all(e.text.as_view().as_raw_bytes()).await()
        const _c = f.close()
        if w.is_ok() {
            written = written + 1
        }
    }
    return written
}

// Error-severity diagnostics in this run's output.
pub fn project_error_count(self: &AnalyzedProject) usize {
    return count_errors(self.diagnostics.as_slice())
}

fn parse_to_module(src: String, file_id: i32, target: &ComptimeCtx, diags: &List(Diagnostic)) Module {
    let lx = lexer(src)
    defer lx.deinit()
    let tokens = lx.tokenize()
    let p = parser(tokens, src)
    p.set_file_id(file_id)
    let cst = p.tree.node_at(p.parse_module())
    let module = project_module(cst, file_id, Some(diags))
    flatten_module_decls(&module, target, diags)
    drain_diagnostics(diags, &p.diagnostics)
    p.deinit()
    return module
}

// Queue every module `m` imports, recording `from -> imported` so the checker can be given a
// dependency-respecting visit order. `enqueue_owned` consumes the resolved path, so the edge keeps
// its own copy.
fn enqueue_imports(
    ctx: &ResolveCtx,
    m: &Module,
    from: usize,
    queue: &List(OwnedString),
    seen: &Set(OwnedString),
    edge_from: &List(usize),
    edge_to: &List(OwnedString),
    diags: &List(Diagnostic),
) {
    for &d in m.decls {
        d.* match {
            Import(id) => {
                let r = resolve_import(ctx, id.path)
                r match {
                    Some(p) => {
                        edge_from.push(from)
                        edge_to.push(from_view(p.view()))
                        enqueue_owned(queue, seen, p)
                    }
                    None => push_unresolved(diags, &id)
                }
            }
            _ => {}
        }
    }
}

// `flang.toml`'s `[imports].global`. Loading the module is only half the job - `build_visibility`
// is what actually puts it in each project file's scope; this side just guarantees it is in the
// module set to be found.
fn seed_globals(
    ctx: &ResolveCtx,
    queue: &List(OwnedString),
    seen: &Set(OwnedString),
    diags: &List(Diagnostic),
) {
    for &g in ctx.global_imports {
        let segs = split(g.view(), '.')
        let r = resolve_import(ctx, segs.as_slice())
        segs.deinit()
        r match {
            Some(p) => enqueue_owned(queue, seen, p)
            None => {
                const msg = $"unresolved global import `{g.view()}` from flang.toml [imports].global"
                diags.push(error("E0001", msg, none_span()))
            }
        }
    }
}

fn seed_prelude(ctx: &ResolveCtx, queue: &List(OwnedString), seen: &Set(OwnedString)) {
    let segs: List(String) = list(2)
    segs.push("core")
    segs.push("prelude")
    let r = resolve_import(ctx, segs.as_slice())
    segs.deinit()
    r match {
        Some(p) => enqueue_owned(queue, seen, p)
        None => {}
    }
}

// The reference compiler compiles every program against the whole stdlib regardless of imports, and
// lenient type resolution in the checker relies on every stdlib nominal being registered - so the
// BFS seeds the full stdlib tree.
//
// A stdlib file whose dotted name the project or a dependency provides itself is NOT seeded: the
// project rule outranks the include rule in `resolve_import`, so those modules load from the
// project and the stdlib's copy would be a duplicate. This is what makes the stdlib's own `std`
// project analyzable against any `--stdlib-path`, including a different stdlib checkout. ponytail:
// typechecks all of std on every build; prune to the import closure once stdlib type visibility
// turns strict.
fn seed_stdlib(ctx: &ResolveCtx, queue: &List(OwnedString), seen: &Set(OwnedString)) {
    if ctx.stdlib_root.view().len == 0 {
        return
    }
    let pattern = $"{ctx.stdlib_root.view()}/**/*.f"
    let found = glob_sources(pattern.view())
    pattern.deinit()
    for i in 0..found.len {
        let norm = normalize_sep(found[i].view())
        if shadowed_by_project(ctx, norm.view()) {
            norm.deinit()
            continue
        }
        enqueue_owned(queue, seen, norm)
    }
    found.deinit()
}

// Whether the project or a dependency provides its own module for this stdlib file's dotted name -
// resolution would never pick the stdlib copy, so the loader must not either.
fn shadowed_by_project(ctx: &ResolveCtx, stdlib_file: String) bool {
    const rel = module_rel(stdlib_file, ctx.stdlib_root.view())
    if rel.is_none() {
        return false
    }
    let segs = split(rel.unwrap(), '/')
    defer segs.deinit()
    const p = resolve_import(ctx, segs.as_slice()) ?? return false
    const shadowed = p.view() != stdlib_file
    p.deinit()
    return shadowed
}

// `<root>/std/io/file.f` -> `std/io/file`, or null when the path is not under the root.
fn module_rel(path: String, root: String) String? {
    if root.len == 0 or !starts_with(path, root) or path.len <= root.len {
        return null
    }
    if path[root.len] != '/' {
        return null
    }
    const rel = path[(root.len + 1)..path.len]
    if !ends_with(rel, ".f") {
        return null
    }
    return Some(rel[0..(rel.len - 2)])
}

// The text to compile for `path`: a supplied buffer when one stands in for that file, the file on
// disk otherwise. Keys are the forward-slash paths the resolver produces (`resolver.normalize_sep`)
// - a caller that spells a key any other way misses silently and gets the stale file.
//
// The returned buffer is a copy: the AST views into whichever source the project owns, and an
// override's storage belongs to the caller.
fn read_source(path: String, overrides: &Dict(String, String)?) OwnedString? {
    if overrides.is_some() {
        let hit = overrides.unwrap().get(path)
        if hit.is_some() {
            return Some(from_view(hit.unwrap()))
        }
    }
    return read_text(path)
}

// Turn the path-keyed import edges into module-index pairs, matching by canonical identity - an
// import can resolve to a spelling other than the one the module loaded under. An edge naming a
// path that never became a module (an unreadable file) is dropped. Feeds both the visit order and
// the lazy demand mask.
fn index_edges(
    file_paths: &List(OwnedString),
    edge_from: &List(usize),
    edge_to: &List(OwnedString),
) List(ImportEdge) {
    let index_of: Dict(OwnedString, usize) = dict()
    defer index_of.deinit()
    for i in 0..file_paths.len {
        const key = canon_path(file_paths[i].view())
        index_of.set(key.view(), i)
        key.deinit()
    }
    let edges = list(edge_from.len)
    for i in 0..edge_from.len {
        const key = canon_path(edge_to[i].view())
        const to = index_of.get(key.view())
        key.deinit()
        if to.is_none() {
            continue
        }
        edges.push(ImportEdge { from = edge_from[i], to = to.unwrap() })
    }
    return edges
}

fn enqueue_copy(queue: &List(OwnedString), seen: &Set(OwnedString), path: String) {
    if !mark_seen(seen, path) {
        return
    }
    queue.push(from_view(path))
}

fn enqueue_owned(queue: &List(OwnedString), seen: &Set(OwnedString), owned: move OwnedString) {
    if !mark_seen(seen, owned.view()) {
        owned.deinit()
        return
    }
    queue.push(owned)
}

// Record `path`'s canonical identity; false when that file was already enqueued under any spelling.
fn mark_seen(seen: &Set(OwnedString), path: String) bool {
    const key = canon_path(path)
    defer key.deinit()
    if seen.contains(key.view()) {
        return false
    }
    seen.add(key.view())
    return true
}

fn push_unresolved(diags: &List(Diagnostic), id: &ImportDecl) {
    let dotted = dot_join(id.path)
    const msg = $"unresolved import `{dotted.view()}`"
    dotted.deinit()
    diags.push(error("E0001", msg, id.span))
}

// Tests

test "an override stands in for a file that is not on disk" {
    let ov: Dict(String, String) = dict()
    defer ov.deinit()
    ov.set("no/such/file.f", "fn main() i32 { return 0 }\n")
    let got = read_source("no/such/file.f", Some(&ov))
    assert_true(got.is_some(), "the override supplied the text")
    let text = got.unwrap()
    defer text.deinit()
    assert_true(text.view() == "fn main() i32 { return 0 }\n", "and it is the buffer verbatim")
}

// A one-module project built from `source`, with `test {}` body checking as `tests` asks. An empty
// stdlib root leaves the prelude unresolved and `seed_stdlib` a no-op, so the module set is exactly
// the override.
fn tested_unit(source: String, tests: bool) AnalyzedProject {
    let proj = parse_project(
        "[project]
name = \"p\"
kind = \"exe\"
source = \"src/**/*.f\"
",
    ).unwrap()
    defer proj.deinit()
    let ctx = resolve_ctx(&proj, "")
    defer ctx.deinit()
    ctx.set_check_tests(tests)
    let entries: List(OwnedString) = list(1)
    defer entries.deinit()
    entries.push(from_view("src/main.f"))
    let ov: Dict(String, String) = dict()
    defer ov.deinit()
    ov.set("src/main.f", source)
    return analyze_project(&ctx, &entries, Some(&ov))
}

test "a test block's body is checked only when the demand asks for it" {
    // The block's body is a type error; whether it is reported is the whole question.
    const src = "fn main() i32 { return 0 }
test \"t\" { let x: i32 = main }
"

    let off = tested_unit(src, false)
    defer off.deinit()
    assert_eq(project_error_count(&off), 0 as usize, "a build never looks inside a test block")

    let on = tested_unit(src, true)
    defer on.deinit()
    assert_true(project_error_count(&on) > 0, "and `flang test` does")
}

test "a test block's calls are recorded as resolution edges" {
    // `helper` is reachable only from the test block, so it is the demand that decides whether the
    // call is in the recorded edges at all.
    const src = "fn helper() i32 { return 1 }
fn main() i32 { return 0 }
test \"t\" { let _v = helper() }
"

    let on = tested_unit(src, true)
    defer on.deinit()
    assert_eq(project_error_count(&on), 0 as usize, "the block checks clean")
    assert_true(on.checked, "and the project is checked")
}

test "one file reached under two spellings loads once" {
    let proj = parse_project(
        "[project]\nname = \"p\"\nkind = \"exe\"\nsource = \"src/**/*.f\"\n",
    ).unwrap()
    defer proj.deinit()
    let ctx = resolve_ctx(&proj, "")
    defer ctx.deinit()
    let entries: List(OwnedString) = list(2)
    defer entries.deinit()
    entries.push(from_view("src/main.f"))
    entries.push(from_view("./src/main.f"))
    let ov: Dict(String, String) = dict()
    defer ov.deinit()
    ov.set("src/main.f", "fn main() i32 { return 0 }\n")

    let unit = analyze_project(&ctx, &entries, Some(&ov))
    defer unit.deinit()
    assert_eq(unit.modules.len, 1 as usize, "the spellings dedup to one module")
    assert_eq(unit.diagnostics.len, 0 as usize, "and nothing is declared twice")
}

test "an edit adds, removes and leaves declarations alone" {
    // A declaration the edit does not touch answers to the id it already had, across an insertion
    // above it, a removal beside it, and a use of the removed name.
    let proj = parse_project(
        "[project]\nname = \"p\"\nkind = \"exe\"\nsource = \"src/**/*.f\"\n",
    ).unwrap()
    defer proj.deinit()
    let ctx = resolve_ctx(&proj, "")
    defer ctx.deinit()
    let entries: List(OwnedString) = list(1)
    defer entries.deinit()
    entries.push(from_view("src/main.f"))
    let ov: Dict(String, String) = dict()
    defer ov.deinit()
    const with_ab = "type A = struct { x: i32 }\ntype B = struct { y: i32 }\nfn main() i32 { return 0 }\n"
    ov.set("src/main.f", with_ab)

    let unit = analyze_project(&ctx, &entries, Some(&ov))
    defer unit.deinit()
    assert_eq(unit.diagnostics.len, 0 as usize, "two structs and a main type-check")
    const a0 = unit.result.nominals.lookup_fqn("p.main.A").unwrap()
    const b0 = unit.result.nominals.lookup_fqn("p.main.B").unwrap()

    let dirty: Set(String) = set()
    defer dirty.deinit()
    dirty.add("src/main.f")

    // Insert a declaration between the two existing ones.
    ov.set(
        "src/main.f",
        "type A = struct { x: i32 }\ntype C = struct { z: i32 }\ntype B = struct { y: i32 }\nfn main() i32 { return 0 }\n",
    )
    reanalyze(&unit, &ctx, &dirty, Some(&ov))
    assert_eq(unit.diagnostics.len, 0 as usize, "the added struct type-checks")
    const noms1 = &unit.result.nominals
    assert_eq(
        noms1.lookup_fqn("p.main.A").unwrap(),
        a0,
        "the declaration above the insertion keeps its id",
    )
    assert_eq(noms1.lookup_fqn("p.main.B").unwrap(), b0, "and so does the one below it")
    const c1 = noms1.lookup_fqn("p.main.C")
    assert_true(c1.is_some(), "the added declaration is registered")
    assert_true(c1.unwrap() != a0 and c1.unwrap() != b0, "under an id of its own")

    // Remove one, keeping the other two.
    ov.set(
        "src/main.f",
        "type A = struct { x: i32 }\ntype C = struct { z: i32 }\nfn main() i32 { return 0 }\n",
    )
    reanalyze(&unit, &ctx, &dirty, Some(&ov))
    assert_eq(unit.diagnostics.len, 0 as usize, "removing an unused struct type-checks")
    const noms2 = &unit.result.nominals
    assert_true(noms2.lookup_fqn("p.main.B").is_none(), "the removed declaration stops resolving")
    assert_eq(noms2.lookup_fqn("p.main.A").unwrap(), a0, "the survivors keep the ids they had")
    assert_eq(
        noms2.lookup_fqn("p.main.C").unwrap(),
        c1.unwrap(),
        "including the one added a demand ago",
    )

    // And a use of the removed declaration is an error, not a stale hit.
    ov.set("src/main.f", "type A = struct { x: i32 }\nfn main() B { return 0 }\n")
    reanalyze(&unit, &ctx, &dirty, Some(&ov))
    assert_true(unit.diagnostics.len > 0, "naming a removed type is reported")
}

test "the demand mask is the project's import closure plus prelude and globals" {
    // 0 = the project file, 1 = its import, 2 = 1's import, 3 = an unimported stdlib module that
    // itself imports 1, 4 = the auto-imported prelude, 5 = a [imports].global module.
    let fqns: List(String) = list(6)
    defer fqns.deinit()
    fqns.push("p.main")
    fqns.push("std.a")
    fqns.push("std.b")
    fqns.push("std.c")
    fqns.push("core.prelude")
    fqns.push("std.g")
    let origin: List(bool) = list(6)
    defer origin.deinit()
    origin.push(true)
    for _i in 0usize..5usize {
        origin.push(false)
    }
    let globals: List(OwnedString) = list(1)
    defer globals.deinit()
    globals.push(from_view("std.g"))
    let edges: List(ImportEdge) = list(3)
    defer edges.deinit()
    edges.push(ImportEdge { from = 0, to = 1 })
    edges.push(ImportEdge { from = 1, to = 2 })
    edges.push(ImportEdge { from = 3, to = 1 })

    let mask = demand_mask(&fqns, &origin, &globals, &edges)
    defer mask.deinit()
    assert_true(mask[0], "the project file is a root")
    assert_true(mask[1], "its import is demanded")
    assert_true(mask[2], "transitively")
    assert_true(!mask[3], "importing a demanded module does not make the importer demanded")
    assert_true(mask[4], "the prelude is auto-imported everywhere")
    assert_true(mask[5], "a global import is in every project file's scope")
}

test "a path no override names falls through to the file on disk" {
    let ov: Dict(String, String) = dict()
    defer ov.deinit()
    ov.set("other.f", "fn other() i32 { return 1 }\n")
    const missing = read_source("no/such/file.f", Some(&ov))
    defer missing.deinit()
    assert_true(missing.is_none(), "an unnamed path reads from disk, and misses")
    const no_map = read_source("no/such/file.f", null)
    defer no_map.deinit()
    assert_true(no_map.is_none(), "so does no override map at all")
}

// `x += 1` in the sources below: the parser takes `x +`, then stops at the `=` (offset 46).
const COMPOUND_ASSIGN_SRC: String = "pub fn main() i32 {\n    let x: i32 = 1\n    x += 1\n    return x\n}\n"

test "a parse error in a single unit points at its token" {
    let unit = analyze(from_view(COMPOUND_ASSIGN_SRC), "pe.f")
    defer unit.deinit()
    assert_true(!unit.checked, "the unit did not parse")
    assert_eq(unit.diagnostics.len, 1 as usize, "one parse error")
    const d = &unit.diagnostics[0]
    assert_true(d.code == "E1001", "an unexpected token")
    assert_eq(d.span.file_id, 0i32, "the span names the file")
    assert_eq(d.span.start, 46 as usize, "and the offending `=`")
}

test "a parse error in a project module names the module's file" {
    let unit = tested_unit(COMPOUND_ASSIGN_SRC, false)
    defer unit.deinit()
    assert_eq(unit.diagnostics.len, 1 as usize, "one parse error")
    const d = &unit.diagnostics[0]
    assert_true(d.code == "E1001", "an unexpected token")
    assert_eq(d.span.file_id, 0i32, "the span names the only module")
    assert_eq(d.span.start, 46 as usize, "and the offending `=`")
}
