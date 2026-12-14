// herd keeps long-running commands alive. It starts every app a herd.toml describes, writes each
// app's output to its own log, and restarts an app that exits under the app's restart policy.
//
//     herd daemon [config]           supervise the apps in config (default herd.toml), in the
//                                    foreground
//     herd status                    list each app the running herd supervises, and its state
//     herd start|stop|restart <app>  start, stop or restart one app in the running herd
//     herd reload                    re-read the running herd's config: start the apps it adds,
//                                    stop the ones it drops, restart the ones it changes
//
// Each output line also goes to stdout as `name | line`, the names aligned and, on a terminal, each
// in a color of its own. Each app also logs to `<name>.log` in herd's state directory
// (`$XDG_STATE_HOME/herd`), one line per output line with the UTC time in front. The daemon takes
// requests on a socket in the same directory, and keeps running while every app is down. Ctrl-C, a
// `kill` or a closed terminal stops every app, then herd: each app is asked to stop, and killed if
// it is still running once its grace period ends; a second request kills every app at once. Exits 1
// when the config cannot be read, another herd is running, or a request fails, and 2 on bad usage.

import std.channel
import std.collections.list
import std.encoding.toml
import std.encoding.value
import std.env
import std.io.dir
import std.io.file
import std.io.fs
import std.io.stream
import std.io.writer
import std.net
import std.path
import std.rc
import std.signal
import std.string_builder
import std.task
import std.terminal
import std.test
import std.time.clock
import std.time.instant

import herd.config
import herd.control
import herd.supervisor

const USAGE = "usage: herd daemon [config] | status | start <app> | stop <app> | restart <app> | reload"

pub fn main() i32 {
    let argv = get_args()
    defer argv.deinit()
    const verb = if argv.len >= 2 { argv[1] } else { "" }
    verb match {
        "daemon" => {
            if argv.len <= 3 {
                return daemon(if argv.len == 3 { argv[2] } else { "herd.toml" })
            }
        }
        "status" => {
            if argv.len == 2 {
                return request(verb)
            }
        }
        "reload" => {
            if argv.len == 2 {
                return request(verb)
            }
        }
        "start" => {
            if argv.len == 3 {
                return request($"{verb} {argv[2]}")
            }
        }
        "stop" => {
            if argv.len == 3 {
                return request($"{verb} {argv[2]}")
            }
        }
        "restart" => {
            if argv.len == 3 {
                return request($"{verb} {argv[2]}")
            }
        }
        _ => {}
    }
    println(USAGE)
    return 2
}

fn request(line: move OwnedString) i32 {
    defer line.deinit()
    return request(line.view())
}

// Sends `line` to the running herd and prints its answer.
fn request(line: String) i32 {
    const dir = state_dir() ?? return 1
    defer dir.deinit()
    const sock = socket_path(dir.as_view())
    defer sock.deinit()
    return send_request(sock.view(), line)
}

fn state_dir() Path? {
    return app_dir(UserDir.State, "herd") match {
        Ok(d) => Some(move d)
        Err(_) => {
            println("herd: cannot create its state directory")
            null
        }
    }
}

fn socket_path(dir: String) OwnedString {
    return $"{dir}/herd.sock"
}

// The running daemon: the config it reads, every document read from it, which the apps borrow from,
// and a slot for each app it supervises, in config order.
type Herd = struct {
    config: String
    docs: List(Value)
    slots: List(Rc(Slot))
    output: Output
}

fn deinit(self: move Herd) {
    self.slots.deinit()
    self.docs.deinit()
}

// Supervises every app in the config at `path`, taking requests on the control socket, until herd
// is asked to stop.
fn daemon(path: String) i32 {
    let herd = Herd {
        config = path,
        docs = list(1),
        slots = list(8),
        output = if is_tty(STDOUT_FD) { Output.Colored } else { Output.Plain },
    }
    defer herd.deinit()
    let apps = load_apps(path, &herd.docs) match {
        Ok(a) => move a
        Err(msg) => {
            println($"herd: {msg.view()}")
            msg.deinit()
            return 1
        }
    }
    defer apps.deinit()
    const dir = state_dir() ?? return 1
    defer dir.deinit()
    const sock = socket_path(dir.as_view())
    defer sock.deinit()
    let listener = claim_socket(sock.view()) ?? return 1
    let labels = labels_of(&apps, herd.output)
    defer labels.deinit()
    for i in 0..apps.len {
        herd.slots.push(rc(slot(apps[i], replace(&labels[i], from_view("")))))
    }
    const stopping = channel()
    defer stopping.deinit()
    const launches = channel(16)
    defer launches.deinit()
    const requests = channel(16)
    defer requests.deinit()
    const stopped = concurrent {
        const supervising = scope.spawn { supervise_slots(&launches, dir.as_view(), &stopping) }
        const server = scope.spawn { accept_requests(&listener, &requests) }
        for &s in herd.slots {
            launch(&launches, s)
        }
        const asked = answer_until_stopped(&herd, &requests, &launches)
        stopping.close()
        launches.close()
        server.cancel()
        if next_stop_request(&supervising).is_some() {
            println("herd: asked again, killing every app now")
            supervising.cancel()
        }
        let _supervised = supervising.await()
        let _served = server.await()
        asked
    }
    println($"herd: {stop_reason(stopped)}, stopped every app")
    listener.close()
    let _removed = file(sock.view()).remove()
    return 0
}

// Reads and parses the config at `path`, keeps its document in `docs`, and returns its apps, which
// borrow from that document, or a message saying what is wrong.
fn load_apps(path: String, docs: &List(Value)) Result(List(App), OwnedString) {
    const text = read_config(path) ?? return Err($"cannot read {path}")
    defer text.deinit()
    const doc = parse_toml(text.view()) match {
        Ok(d) => move d
        Err(e) => return Err($"{path}: {e}")
    }
    docs.push(doc)
    return parse_apps(docs.last_ref().unwrap()) match {
        Ok(apps) => Ok(apps)
        Err(msg) => {
            const full = $"{path}: {msg.view()}"
            msg.deinit()
            Err(full)
        }
    }
}

fn launch(launches: &Channel(Rc(Slot)), s: &Rc(Slot)) {
    launches.send(s.retain()).await() match {
        Ok(_) => {}
        Err(e) => e.deinit()
    }
}

// Supervises each slot `launches` brings, until it closes and every supervision has ended.
fn supervise_slots(launches: &Channel(Rc(Slot)), logs: String, stopping: &Channel(())) {
    concurrent {
        loop {
            const s = launches.recv().await() match {
                Ok(s) => move s
                Err(_) => break
            }
            scope.launch(s) { s =>
                run_logged(s.op_deref(), logs, stopping)
                s.deinit()
            }
        }
    }
}

// Answers each request until a signal asks herd to stop, and returns that signal.
fn answer_until_stopped(
    herd: &Herd,
    requests: &Channel(Request),
    launches: &Channel(Rc(Slot)),
) Signal {
    loop {
        const event = select {
            on(requests.recv()) { r =>
                r match {
                    Ok(q) => Event.Asked(move q)
                    Err(_) => Event.Nothing
                }
            }
            for v in [Signal.Interrupt, Signal.Terminate, Signal.Hangup] {
                on(wait_signal(v)) { Event.Stop(v) }
            }
        }
        event match {
            Asked(q) => answer(herd, launches, q)
            Stop(s) => return s
            Nothing => {}
        }
    }
}

type Event = enum {
    Asked(Request)
    Stop(Signal)
    Nothing
}

fn answer(herd: &Herd, launches: &Channel(Rc(Slot)), q: move Request) {
    const answer = respond(herd, launches, q.line.view())
    let _written = q.conn.write_all(answer.view().as_raw_bytes()).await()
    answer.deinit()
    q.deinit()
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

// The answer to one request line.
fn respond(herd: &Herd, launches: &Channel(Rc(Slot)), line: String) OwnedString {
    const words = line.split(' ')
    defer words.deinit()
    if words.len == 1 {
        words[0] match {
            "status" => return status_of(herd)
            "reload" => return reload(herd, launches)
            _ => {}
        }
    }
    if words.len == 2 {
        const c = command_named(words[0]) ?? return $"error: unknown request: {line}\n"
        return send_command(herd, words[1], c, words[0])
    }
    return $"error: unknown request: {line}\n"
}

fn command_named(verb: String) Command? {
    return verb match {
        "start" => Some(Command.Start)
        "stop" => Some(Command.Stop)
        "restart" => Some(Command.Restart)
        _ => null
    }
}

fn send_command(herd: &Herd, name: String, c: Command, verb: String) OwnedString {
    for &s in herd.slots {
        if s.app.name == name {
            return s.control.try_send(c) match {
                Ok(_) => $"{verb} {name}: sent\n"
                Err(e) => {
                    e.deinit()
                    $"error: {name} has too many requests waiting, try again\n"
                }
            }
        }
    }
    return $"error: no app named {name}\n"
}

// One line per app: its name, its state and how many times it was restarted.
fn status_of(herd: &Herd) OwnedString {
    let width = 0usize
    for &s in herd.slots {
        width = if s.app.name.len > width { s.app.name.len } else { width }
    }
    let sb = string_builder(64)
    defer sb.deinit()
    for &s in herd.slots {
        sb.append(s.app.name)
        for _pad in s.app.name.len..width + 2 {
            sb.append_byte(' ')
        }
        const state = state_text(s.state)
        sb.append(state.view())
        state.deinit()
        sb.append($"  restarts {s.restarts}\n")
    }
    return sb.to_string()
}

fn state_text(state: State) OwnedString {
    return state match {
        Running => from_view("running   ")
        Restarting => from_view("restarting")
        Stopped => from_view("stopped   ")
        Exited(code) => $"exited {code}"
        Crashed => from_view("crashed   ")
    }
}

// Reads the config again and brings the running apps in line with it: an app it adds starts, an app
// it drops stops, and an app it changes restarts with its new settings. Apps keep their place in
// config order.
fn reload(herd: &Herd, launches: &Channel(Rc(Slot))) OwnedString {
    let apps = load_apps(herd.config, &herd.docs) match {
        Ok(a) => move a
        Err(msg) => {
            const answer = $"error: {msg.view()}\n"
            msg.deinit()
            return answer
        }
    }
    defer apps.deinit()
    let labels = labels_of(&apps, herd.output)
    defer labels.deinit()
    let changes = string_builder(64)
    defer changes.deinit()
    let next = list(apps.len)
    for i in 0..apps.len {
        const app = apps[i]
        const at = herd.slots.find_index { it.app.name == app.name }
        at match {
            Some(k) => {
                const s = herd.slots.remove_at(k).unwrap()
                if !same_run(&s.app, &app) {
                    s.op_deref().reconfigure(app)
                    changes.append($"restarted {app.name}\n")
                }
                next.push(s)
            }
            None => {
                const s = rc(slot(app, replace(&labels[i], from_view(""))))
                launch(launches, &s)
                changes.append($"started {app.name}\n")
                next.push(s)
            }
        }
    }
    const dropped = replace(&herd.slots, next)
    for &s in dropped {
        let _sent = s.control.try_send(Command.Remove)
        changes.append($"stopped {s.app.name}\n")
    }
    dropped.deinit()
    if changes.len == 0 {
        return from_view("nothing changed\n")
    }
    return changes.to_string()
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

fn run_logged(slot: &Slot, logs: String, stopping: &Channel(())) {
    const path = $"{logs}/{slot.app.name}.log"
    defer path.deinit()
    let log = open(path, FileMode.Append) match {
        Ok(f) => move f
        Err(_) => {
            println($"herd: cannot open {path.view()}")
            return
        }
    }
    const label = slot.label.view()
    supervise(slot, default_backoff(), stopping) { line =>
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

// A config file in the temp directory holding `text`.
fn __herd_test_config(name: String, text: String) OwnedString {
    const tmp = temp_dir().unwrap()
    defer tmp.deinit()
    const path = $"{tmp.as_view()}/{name}"
    __herd_test_write(path.view(), text)
    return path
}

fn __herd_test_write(path: String, text: String) {
    let f = open(path, FileMode.Write).unwrap()
    f.write_all(text.as_raw_bytes()).await().unwrap()
    let _closed = f.close()
}

fn __herd_test_herd(path: String) Herd {
    let herd = Herd { config = path, docs = list(2), slots = list(4), output = Output.Plain }
    let apps = load_apps(path, &herd.docs).unwrap()
    defer apps.deinit()
    for app in apps {
        herd.slots.push(rc(slot(app, from_view(app.name))))
    }
    return herd
}

test "status lists each app, its state and its restarts" {
    const path = __herd_test_config(
        "herd-status-test.toml",
        "[app.web]\ncmd = \"a\"\n[app.worker]\ncmd = \"b\"\n",
    )
    defer path.deinit()
    let herd = __herd_test_herd(path.view())
    defer herd.deinit()
    const status = status_of(&herd)
    defer status.deinit()
    assert_true(
        status.view() == "web     running     restarts 0\nworker  running     restarts 0\n",
        "aligned names, states and counts",
    )
    let _removed = file(path.view()).remove()
}

test "reload starts added apps, restarts changed ones and stops dropped ones" {
    const path = __herd_test_config(
        "herd-reload-test.toml",
        "[app.a]\ncmd = \"x\"\n[app.b]\ncmd = \"y\"\n[app.c]\ncmd = \"z\"\n",
    )
    defer path.deinit()
    let herd = __herd_test_herd(path.view())
    defer herd.deinit()
    const kept = herd.slots[2].retain()
    defer kept.deinit()
    const changed = herd.slots[1].retain()
    defer changed.deinit()
    const dropped = herd.slots[0].retain()
    defer dropped.deinit()
    __herd_test_write(
        path.view(),
        "[app.b]\ncmd = \"y2\"\n[app.c]\ncmd = \"z\"\n[app.d]\ncmd = \"w\"\n",
    )
    const launches = channel(4)
    defer launches.deinit()
    const answer = reload(&herd, &launches)
    defer answer.deinit()
    assert_true(
        answer.view() == "restarted b\nstarted d\nstopped a\n",
        "the changes, in config order",
    )
    assert_eq(herd.slots.len, 3, "b, c and d")
    assert_true(herd.slots[0].app.name == "b"
        and herd.slots[0].app.cmd == "y2", "b has its new cmd")
    assert_true(herd.slots[2].app.name == "d", "d is last, as in the config")
    assert_true(changed.control.try_recv().unwrap() == Command.Restart, "b was told to restart")
    assert_true(dropped.control.try_recv().unwrap() == Command.Remove, "a was told to go")
    assert_true(kept.control.try_recv().is_err(), "c was left alone")
    const launched = launches.try_recv().unwrap()
    assert_true(launched.app.name == "d", "d was handed to supervision")
    launched.deinit()
    const again = reload(&herd, &launches)
    defer again.deinit()
    assert_true(again.view() == "nothing changed\n", "a second reload finds nothing to do")
    let _removed = file(path.view()).remove()
}

test "a request for an app herd does not have, or of an unknown kind, is an error" {
    const path = __herd_test_config("herd-request-test.toml", "[app.web]\ncmd = \"a\"\n")
    defer path.deinit()
    let herd = __herd_test_herd(path.view())
    defer herd.deinit()
    const launches = channel(4)
    defer launches.deinit()
    for line in ["stop nope", "frobnicate", "start"] {
        const answer = respond(&herd, &launches, line)
        assert_true(answer.view().starts_with("error: "), line)
        answer.deinit()
    }
    const sent = respond(&herd, &launches, "stop web")
    defer sent.deinit()
    assert_true(sent.view() == "stop web: sent\n", "a known app takes the command")
    let _removed = file(path.view()).remove()
}
