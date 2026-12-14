// herd keeps long-running commands alive. It starts every app a herd.toml describes, writes each
// app's output to its own log, and restarts an app that exits under the app's restart policy.
//
//     herd daemon [config]    supervise the apps in config (default herd.toml), in the foreground
//
// Each output line also goes to stdout as `name | line`, the names aligned and, on a terminal, each
// in a color of its own. Each app also logs to `<name>.log` in herd's state directory
// (`$XDG_STATE_HOME/herd`), one line per output line with the UTC time in front. Ctrl-C, a `kill`
// or a closed terminal stops every app, then herd: each app is asked to stop, and killed if it is
// still running once its grace period ends; a second request kills every app at once. Exits 1 when
// the config cannot be read, 2 on bad usage.

import std.channel
import std.encoding.toml
import std.encoding.value
import std.env
import std.io.dir
import std.io.file
import std.io.fs
import std.io.stream
import std.io.writer
import std.path
import std.signal
import std.string_builder
import std.task
import std.terminal
import std.test
import std.time.clock
import std.time.instant

import herd.config
import herd.supervisor

pub fn main() i32 {
    let argv = get_args()
    defer argv.deinit()
    if argv.len < 2 or argv[1] != "daemon" or argv.len > 3 {
        println("usage: herd daemon [config]")
        return 2
    }
    return daemon(if argv.len == 3 { argv[2] } else { "herd.toml" })
}

// Supervises every app in the config at `path` until each has stopped for good, or until herd is
// asked to stop.
fn daemon(path: String) i32 {
    const text = read_config(path) ?? return 1
    defer text.deinit()
    let doc = parse_toml(text.view()) match {
        Ok(d) => move d
        Err(e) => {
            println($"herd: {path}: {e}")
            return 1
        }
    }
    defer doc.deinit()
    let apps = parse_apps(&doc) match {
        Ok(a) => move a
        Err(msg) => {
            println($"herd: {path}: {msg.view()}")
            msg.deinit()
            return 1
        }
    }
    defer apps.deinit()
    const logs = app_dir(UserDir.State, "herd") match {
        Ok(d) => move d
        Err(_) => {
            println("herd: cannot create its state directory")
            return 1
        }
    }
    defer logs.deinit()
    const output = if is_tty(STDOUT_FD) { Output.Colored } else { Output.Plain }
    let labels = labels_of(&apps, output)
    defer labels.deinit()
    const stopping = channel()
    defer stopping.deinit()
    const stopped = concurrent {
        const supervising = scope.spawn { supervise_all(&apps, &labels, logs.as_view(), &stopping) }
        const asked = next_stop_request(&supervising)
        if asked.is_some() {
            stopping.close()
            if next_stop_request(&supervising).is_some() {
                println("herd: asked again, killing every app now")
                supervising.cancel()
            }
        }
        let _supervised = supervising.await()
        asked
    }
    stopped match {
        Some(s) => println($"herd: {stop_reason(s)}, stopped every app")
        None => {}
    }
    return 0
}

// Supervises every app until each has stopped for good, or until `stopping` closes and each has
// stopped.
fn supervise_all(apps: &List(App), labels: &List(OwnedString), logs: String, stopping: &Channel(())) {
    concurrent {
        for i in 0..apps.len {
            const app = &apps[i]
            const label = labels[i].view()
            scope.launch { run_logged(app, label, logs, stopping) }
        }
    }
}

// Waits for a request to stop: Ctrl-C, a `kill`, or the terminal going away. Returns the signal
// that asked, or null when `supervising` finishes first.
fn next_stop_request(supervising: &Task(())) Signal? {
    return select {
        on(supervising) { null }
        for v in [Signal.Interrupt, Signal.Terminate, Signal.Hangup] {
            on(wait_signal(v)) { Some(v) }
        }
    }
}

fn stop_reason(s: Signal) String {
    return s match {
        Interrupt => "interrupted"
        Terminate => "terminated"
        Hangup => "hung up"
    }
}

type Output = enum {
    Plain
    Colored
}

// Each app's console label: its name padded to the longest name, then a bar.
fn labels_of(apps: &List(App), output: Output) List(OwnedString) {
    let width = 0usize
    for &app in apps {
        width = if app.name.len > width { app.name.len } else { width }
    }
    let labels = list(apps.len)
    for i in 0..apps.len {
        labels.push(label(apps[i].name, width, color_for(i), output))
    }
    return labels
}

fn label(name: String, width: usize, color: Color, output: Output) OwnedString {
    let sb = string_builder(width + 16)
    defer sb.deinit()
    if output == Output.Colored {
        set_bright_fg(sb.writer(), color)
    }
    sb.append(name)
    if output == Output.Colored {
        reset(sb.writer())
    }
    for _pad in name.len..width {
        sb.append_byte(' ')
    }
    sb.append(" |")
    return sb.to_string()
}

fn color_for(index: usize) Color {
    return (index % 6) match {
        0 => Color.Cyan
        1 => Color.Yellow
        2 => Color.Green
        3 => Color.Magenta
        4 => Color.Blue
        _ => Color.Red
    }
}

fn read_config(path: String) OwnedString? {
    let f = open(path, FileMode.Read, Encoding.Utf8) match {
        Ok(f) => move f
        Err(_) => {
            println($"herd: cannot open {path}")
            return null
        }
    }
    defer f.close()
    return f.read_all(1 << 20, context.allocator).await() match {
        Ok(t) => Some(move t)
        Err(_) => {
            println($"herd: cannot read {path}")
            null
        }
    }
}

fn run_logged(app: &App, label: String, logs: String, stopping: &Channel(())) {
    const path = $"{logs}/{app.name}.log"
    defer path.deinit()
    let log = open(path, FileMode.Append) match {
        Ok(f) => move f
        Err(_) => {
            println($"herd: cannot open {path.view()}")
            return
        }
    }
    supervise(app, default_backoff(), stopping) { line =>
        println($"{label} {line}")
        write_log_line(&log, line)
    }
    let _closed = log.close()
}

// Appends `line` to `log` with the current UTC time in front. A failed write drops the line.
fn write_log_line(log: &FileStream, line: String) {
    const stamped = $"{now()} {line}\n"
    let _written = log.write_all(stamped.view().as_raw_bytes()).await()
    stamped.deinit()
}

// =============================================================================
// Tests
// =============================================================================

test "labels pad every name to the longest, and color each on a terminal" {
    let doc = parse_toml("[app.web]\ncmd = \"a\"\n[app.worker]\ncmd = \"b\"\n").unwrap()
    defer doc.deinit()
    let apps = parse_apps(&doc).unwrap()
    defer apps.deinit()
    let plain = labels_of(&apps, Output.Plain)
    defer plain.deinit()
    assert_true(plain[0].view() == "web    |", "the short name is padded")
    assert_true(plain[1].view() == "worker |", "the longest name is not")
    let colored = labels_of(&apps, Output.Colored)
    defer colored.deinit()
    assert_true(colored[0].view() == "\u001b[96mweb\u001b[0m    |", "the first app is bright cyan")
    assert_true(colored[1].view() == "\u001b[93mworker\u001b[0m |", "the second is bright yellow")
}

test "log lines are appended, each with a timestamp in front" {
    const tmp = temp_dir().unwrap()
    defer tmp.deinit()
    const path = $"{tmp.as_view()}/herd-log-test.log"
    defer path.deinit()
    let _gone = file(path.view()).remove()
    for line in ["first", "second"] {
        let log = open(path, FileMode.Append).unwrap()
        write_log_line(&log, line)
        let _closed = log.close()
    }
    let f = open(path, FileMode.Read, Encoding.Utf8).unwrap()
    const text = f.read_all(4096, context.allocator).await().unwrap()
    defer text.deinit()
    f.close()
    let _removed = file(path.view()).remove()
    const lines = text.view().split("\n")
    defer lines.deinit()
    assert_eq(lines.len, 3, "two lines and the empty rest")
    assert_true(lines[0].starts_with("20") and lines[0].ends_with("Z first"), "the first line")
    assert_true(lines[1].ends_with("Z second"), "the second line")
}
