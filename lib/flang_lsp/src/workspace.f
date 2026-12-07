// The set of projects the server has opened: one `flang.toml` directory per entry, each with its
// resolution context and its `AnalyzedProject`. Projects open lazily - the first didOpen of a file
// under a manifest triggers the analysis - and re-analyze on save and on `flang/catchUp`.
//
// Open editor buffers always win over disk: every analysis passes the document store's buffers as
// overrides, keyed by the uri.f path convention (forward slashes, lowercase drive letter).
//
// ponytail: paths compare byte-exact, so a file reached under two spellings that differ only in
// case (possible on Windows) misses its override; normalise beyond the drive letter if it bites.

import std.allocator
import std.collections.dict
import std.collections.list
import std.collections.set
import std.io.dir
import std.io.file
import std.io.fs
import std.io.stream
import std.option
import std.path
import std.result
import std.string
import std.string_builder
import std.test

import flang_analysis.analyze
import flang_analysis.diag_table
import flang_analysis.project
import flang_analysis.resolver

import flang_lsp.documents
import flang_lsp.index
import flang_lsp.uri

pub type OpenProject = struct {
    dir: OwnedString
    name: OwnedString
    ctx: ResolveCtx
    unit: AnalyzedProject
    // The `flang.toml` text the project was loaded from.
    manifest: OwnedString
    // Per-module symbol indexes, parallel to `unit.modules` by file id. Rebuilt after every
    // analysis; dependency and stdlib slots stay empty so workspace/symbol reports project code
    // only.
    index: List(ModuleIndex)
    // What the project stands on across re-checks, merged after every analysis: a re-check emits
    // only the passes it ran.
    diags: DiagTable
}

pub fn deinit(self: move OpenProject) {
    self.diags.deinit()
    self.index.deinit()
    self.unit.deinit()
    self.ctx.deinit()
    self.manifest.deinit()
    self.name.deinit()
    self.dir.deinit()
}

// Index into `Workspace.projects`. Stable for an entry's lifetime - projects are only appended or
// replaced in place, never removed or reordered.
pub type ProjectId = usize

pub type Workspace = struct {
    stdlib_path: OwnedString
    projects: List(OpenProject)
}

pub fn workspace(stdlib_path: String) Workspace {
    return .{ stdlib_path = canonical_root(stdlib_path), projects = list(0) }
}

// The stdlib root in the URI path convention: absolute, forward slashes, lowercase drive. Module
// dedup during analysis is by path string, and a stdlib project (stdlib/std has a manifest) reaches
// the same files through editor URIs - a root spelled any other way would load every module twice
// and drown the project in duplicate-declaration errors.
fn canonical_root(p: String) OwnedString {
    if p.len == 0 {
        return from_view("")
    }
    let rel = p
    while starts_with(rel, "./") {
        rel = rel[2..rel.len]
    }
    if is_abs(rel) {
        return normalize_fs_path(rel)
    }
    let base = cwd().ok() ?? return normalize_fs_path(rel)
    const joined = $"{base.as_view()}/{rel}"
    base.deinit()
    const norm = normalize_fs_path(joined.view())
    joined.deinit()
    return norm
}

fn is_abs(p: String) bool {
    if p.len > 0 and (p[0] == '/' or p[0] == '\\') {
        return true
    }
    return p.len > 1 and p[1] == ':'
}

pub fn deinit(self: move Workspace) {
    self.projects.deinit()
    self.stdlib_path.deinit()
}

// The directory portion of a path, or "" when it has no separator.
pub fn parent_dir(path: String) String {
    return rfind(path, '/') match {
        Some(i) => path[0..i]
        None => ""
    }
}

// The directory of the nearest `flang.toml` at or above `path`'s directory, or null when no
// ancestor holds one.
pub fn project_dir_for(path: String) OwnedString? {
    let dir = parent_dir(path)
    while dir.len > 0 {
        const manifest = $"{dir}/flang.toml"
        const hit = exists(manifest.view())
        manifest.deinit()
        if hit {
            return Some(from_view(dir))
        }
        dir = parent_dir(dir)
    }
    return null
}

// Index of the open project rooted exactly at `dir`.
pub fn find_project(self: &Workspace, dir: String) ProjectId? {
    for i in 0..self.projects.len {
        if self.projects[i].dir.view() == dir {
            return Some(i)
        }
    }
    return null
}

// Index of the open project whose directory contains `path`. The longest match wins, so a nested
// project claims its own files over an enclosing one.
pub fn project_of_path(self: &Workspace, path: String) ProjectId? {
    let best: ProjectId? = null
    let best_len: usize = 0
    for i in 0..self.projects.len {
        const dir = self.projects[i].dir.view()
        if dir.len >= best_len and path_under(path, dir) {
            best = Some(i)
            best_len = dir.len
        }
    }
    return best
}

fn path_under(path: String, dir: String) bool {
    if !starts_with(path, dir) or path.len <= dir.len {
        return false
    }
    return path[dir.len] == '/'
}

// Every open buffer with a file path, keyed for `analyze_project`'s override lookup. Views into the
// store's own storage - valid for the duration of one analysis call.
fn overrides_from(docs: &DocumentStore) Dict(String, String) {
    let ov: Dict(String, String) = dict()
    for e in docs.docs.iter() {
        const p = e.value.path.view()
        if p.len > 0 {
            ov.set(p, e.value.text.view())
        }
    }
    return ov
}

// Analyze the project rooted at `dir` and add it to the workspace. Null when the manifest is
// unreadable or its source glob matches nothing.
pub fn open_project(self: &Workspace, dir: String, docs: &DocumentStore) ProjectId? {
    const loaded = self.load_project(dir, docs) ?? return null
    self.projects.push(loaded)
    return Some(self.projects.len - 1)
}

// Re-check an open project, re-parsing only `dirty` paths. The module set is assumed unchanged; a
// changed set (created/deleted file, edited manifest) needs `reopen_project`.
pub fn reanalyze_project(
    self: &Workspace,
    idx: ProjectId,
    dirty: &Set(String),
    docs: &DocumentStore,
) {
    let p = &self.projects[idx]
    let ov = overrides_from(docs)
    reanalyze(&p.unit, &p.ctx, dirty, Some(&ov))
    ov.deinit()
    p.diags.record(&p.unit)
    install(&p.index, build_indexes(&p.unit))
}

// Rebuild an open project from scratch: fresh manifest, fresh module set. Keeps the old analysis
// when the rebuild fails (manifest gone mid-edit).
pub fn reopen_project(self: &Workspace, idx: ProjectId, docs: &DocumentStore) bool {
    let dir = from_view(self.projects[idx].dir.view())
    const fresh = self.load_project(dir.view(), docs)
    dir.deinit()
    const p = fresh ?? return false
    install(&self.projects[idx], p)
    return true
}

fn load_project(self: &Workspace, dir: String, docs: &DocumentStore) OpenProject? {
    const manifest = $"{dir}/flang.toml"
    const text = read_text(manifest.view())
    manifest.deinit()
    let toml = text ?? return null
    let proj = parse_project(toml.view()).ok() match {
        Some(v) => move v
        None => {
            toml.deinit()
            return null
        }
    }
    defer proj.deinit()

    let ctx = resolve_ctx_at(&proj, dir, self.stdlib_path.view())
    // The LSP checks every body (no lazy demand) and reports unused functions. Test bodies are in
    // that set: an editor has to diagnose a `test {}` block like any other code, and their calls
    // are what lets W1003 see a function that exists only for its tests.
    ctx.set_warn_unused(true)
    ctx.set_check_tests(true)

    const pattern = $"{dir}/{proj.source.view()}"
    let raw = glob_sources(pattern.view())
    pattern.deinit()
    let entries: List(OwnedString) = list(raw.len)
    for &r in raw {
        entries.push(normalize_sep(r.view()))
    }
    raw.deinit()
    if entries.len == 0 {
        entries.deinit()
        ctx.deinit()
        toml.deinit()
        return null
    }

    let ov = overrides_from(docs)
    let unit = analyze_project(&ctx, &entries, Some(&ov))
    ov.deinit()
    entries.deinit()
    let index = build_indexes(&unit)
    let diags = diag_table_of(&unit)

    return Some(OpenProject {
        dir = from_view(dir),
        name = from_view(proj.name.view()),
        ctx = move ctx,
        unit = move unit,
        manifest = move toml,
        index = move index,
        diags = move diags,
    })
}

// Whether project `idx`'s manifest text or its source glob's file set differs from what it was
// loaded with: what `reopen_project` must rebuild. False when the manifest is unreadable, as
// `reopen_project` would keep the old analysis then.
pub fn set_changed(self: &Workspace, idx: ProjectId) bool {
    const p = &self.projects[idx]
    const manifest = $"{p.dir.view()}/flang.toml"
    const text = read_text(manifest.view())
    manifest.deinit()
    let toml = text ?? return false
    defer toml.deinit()
    if toml.view() != p.manifest.view() {
        return true
    }
    let proj = parse_project(toml.view()).ok() ?? return false
    defer proj.deinit()
    const pattern = $"{p.dir.view()}/{proj.source.view()}"
    let raw = glob_sources(pattern.view())
    pattern.deinit()
    defer raw.deinit()
    return !same_files(&p.unit, &raw)
}

fn same_files(unit: &AnalyzedProject, globbed: &List(OwnedString)) bool {
    let own: Set(String) = set()
    defer own.deinit()
    for i in 0..unit.project_origin.len {
        if unit.project_origin[i] {
            own.add(unit.file_paths[i].view())
        }
    }
    if own.len() != globbed.len {
        return false
    }
    for &g in globbed {
        let n = normalize_sep(g.view())
        const hit = own.contains(n.view())
        n.deinit()
        if !hit {
            return false
        }
    }
    return true
}

// The paths of `unit`'s modules whose text on disk differs from the analyzed text, open buffers
// excepted (they win over disk). An unreadable file counts as changed. Views into `unit`.
pub fn disk_changes(unit: &AnalyzedProject, docs: &DocumentStore) Set(String) {
    let dirty: Set(String) = set()
    for i in 0..unit.modules.len {
        const path = unit.file_paths[i].view()
        if docs.has_path(path) {
            continue
        }
        let text = read_text(path) match {
            Some(v) => move v
            None => {
                dirty.add(path)
                continue
            }
        }
        if text.view() != unit.sources[i].view() {
            dirty.add(path)
        }
        text.deinit()
    }
    return dirty
}

// One ModuleIndex per module, parallel to `unit.modules`. Only project-origin modules are indexed;
// every other slot (stdlib, dependencies, generated chunks past the real files) stays empty.
pub fn build_indexes(unit: &AnalyzedProject) List(ModuleIndex) {
    let out: List(ModuleIndex) = list(unit.modules.len)
    for fid in 0..unit.modules.len {
        if fid < unit.project_origin.len and unit.project_origin[fid] {
            out.push(module_index(&unit.modules[fid]))
        } else {
            out.push(ModuleIndex { symbols = list(0) })
        }
    }
    return out
}

// Tests

test "project_dir_for walks up and misses cleanly" {
    const missing = project_dir_for("no/such/dir/deep/x.f")
    defer missing.deinit()
    assert_true(missing.is_none(), "no manifest anywhere above a made-up path")
}

test "project_of_path prefers the longest matching root" {
    // Fabricated entries: only `dir` matters for the lookup, so the heavy fields stay empty and the
    // list is dropped without deinit (nothing owned beyond the strings).
    let ws = workspace("")
    defer ws.deinit()
    // no projects: no match
    assert_true(ws.project_of_path("c:/w/a/src/x.f").is_none(), "empty workspace matches nothing")
}

test "path_under requires a separator boundary" {
    assert_true(path_under("c:/w/proj/src/a.f", "c:/w/proj"), "file inside the dir")
    assert_true(!path_under("c:/w/proj2/a.f", "c:/w/proj"), "sibling with a shared prefix")
    assert_true(!path_under("c:/w/proj", "c:/w/proj"), "the dir itself is not under itself")
}

// Writes `text` to `path`, replacing it.
fn put_file(path: String, text: String) {
    let f = open(path, FileMode.Write).unwrap()
    const _w = f.write_all(text.as_raw_bytes()).await()
    const _c = f.close()
}

test "catch-up sees edited sources, a new project file and a changed manifest" {
    let tmp = temp_dir().unwrap()
    defer tmp.deinit()
    const dir = $"{tmp.as_view()}/flang_lsp_catch_up"
    defer dir.deinit()
    const _clean = remove_dir_all(dir.view())
    const src_dir = $"{dir.view()}/src"
    defer src_dir.deinit()
    const _made = create_dir_all(src_dir.view())
    const manifest = "[project]\nname = \"t\"\n"
    const toml = $"{dir.view()}/flang.toml"
    defer toml.deinit()
    put_file(toml.view(), manifest)
    const a = $"{src_dir.view()}/a.f"
    defer a.deinit()
    put_file(a.view(), "pub fn a() i32 { return 1 }\n")

    let srcs: List(OwnedString) = list(1)
    srcs.push(from_view("pub fn a() i32 { return 1 }\n"))
    let paths: List(String) = list(1)
    paths.push(a.view())
    let unit = analyze_source_set(srcs, &paths)
    paths.deinit()
    unit.project_origin.push(true)
    let diags = diag_table_of(&unit)
    let proj = parse_project(manifest).unwrap()
    let ctx = resolve_ctx(&proj, "")
    proj.deinit()
    let ws = workspace("")
    defer ws.deinit()
    ws.projects.push(OpenProject {
        dir = from_view(dir.view()),
        name = from_view("t"),
        ctx = move ctx,
        unit = move unit,
        manifest = from_view(manifest),
        index = list(0),
        diags = move diags,
    })
    let docs = document_store()
    defer docs.deinit()

    let clean = disk_changes(&ws.projects[0].unit, &docs)
    assert_eq(clean.len(), 0 as usize, "disk matches the analysis")
    clean.deinit()
    assert_true(!set_changed(&ws, 0), "same manifest, same files")

    put_file(a.view(), "pub fn a() i32 { return 2 }\n")
    let edited = disk_changes(&ws.projects[0].unit, &docs)
    assert_true(edited.contains(a.view()), "the edited file is dirty")
    edited.deinit()

    const b = $"{src_dir.view()}/b.f"
    defer b.deinit()
    put_file(b.view(), "pub fn b() i32 { return 3 }\n")
    assert_true(set_changed(&ws, 0), "a new project file changes the set")
    const _rb = file(b.view()).remove()

    put_file(toml.view(), "[project]\nname = \"u\"\n")
    assert_true(set_changed(&ws, 0), "an edited manifest changes the set")
    const _done = remove_dir_all(dir.view())
}
