// frontend - the compiler's terminal-side helpers: read a source file and render diagnostics over
// `flang_core.Diagnostic`. The analysis pipeline itself is `flang_driver`; this is just the CLI's
// I/O and rendering edge.

import std.allocator
import std.collections.dict
import std.collections.list
import std.env
import std.io.file
import std.io.stream
import std.io.types
import std.option
import std.result
import std.string
import std.terminal

import flang_core.diagnostic
import flang_core.line_index
import flang_core.render

const MAX_SOURCE_BYTES: usize = 1 << 30

// Read a source file whole. Sources are UTF-8: a file that is not fails with `InvalidText`.
pub fn read_source(path: String) Result(OwnedString, IoError) {
    let src = open(path, FileMode.Read, Encoding.Utf8)?
    defer src.close()
    return src.read_all(MAX_SOURCE_BYTES, context.allocator).await()
}

// ── diagnostic rendering (terminal) ────────────────────────────────────

// Whether escape sequences reach the destination. `auto` asks the destination: a terminal gets
// them, a redirected stream does not, and `NO_COLOR` or a dumb `TERM` opt out either way.
pub type ColorChoice = enum {
    Auto
    Always
    Never
}

pub fn color_choice(name: String) ColorChoice? {
    if name == "auto" {
        return Some(ColorChoice.Auto)
    }
    if name == "always" {
        return Some(ColorChoice.Always)
    }
    if name == "never" {
        return Some(ColorChoice.Never)
    }
    return null
}

// Resolve the choice against the environment, once per run. Turns on the Windows console's escape
// handling when the answer is yes; without it the console prints the sequences literally.
pub fn resolve_style(choice: ColorChoice) RenderStyle {
    const on = choice match {
        Always => true
        Never => false
        Auto => auto_color()
    }
    if on {
        enable_ansi()
    }
    return render_style(on)
}

fn auto_color() bool {
    if env("NO_COLOR").is_some() {
        return false
    }
    const term = env("TERM")
    if term.is_some() and term.unwrap() == "dumb" {
        return false
    }
    return is_tty(STDERR_FD)
}

// Render diagnostics across a multi-module project, selecting each one's source and path by its
// span's file id. Spanless diagnostics fall back to the first source. Each file's line index is
// built once and reused.
pub fn render_project_diagnostics(
    diags: &List(Diagnostic),
    paths: &List(OwnedString),
    sources: &List(OwnedString),
    style: &RenderStyle,
) {
    let indexes: Dict(usize, LineIndex) = dict()
    defer indexes.deinit()

    for &d in diags {
        const fid = d.span.file_id
        let which: usize = 0
        if fid >= 0i32 and (fid as usize) < sources.len {
            which = fid as usize
        } else if sources.len == 0 {
            continue
        }
        const source = sources[which].view()
        if !indexes.contains(which) {
            indexes.set(which, line_index(source))
        }
        const idx = indexes.get_ref(which).unwrap()
        const text = render_diagnostic(paths[which].view(), source, idx, d, style)
        defer text.deinit()
        write_err(text.view())
    }
}

// Render the diagnostics of one file whose spans all point into `source`.
pub fn render_file_diagnostics(
    diags: &List(Diagnostic),
    path: String,
    source: String,
    style: &RenderStyle,
) {
    let idx = line_index(source)
    defer idx.deinit()
    for &d in diags {
        const text = render_diagnostic(path, source, &idx, d, style)
        defer text.deinit()
        write_err(text.view())
    }
}

// Diagnostics go to stderr, build progress to stdout, so either can be redirected alone.
fn write_err(text: String) {
    const _r = stderr.write_all(text.as_raw_bytes()).await()
}
