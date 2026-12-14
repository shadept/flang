// Keeps one app running: starts it, passes on its output, and restarts it under its policy.

import std.channel
import std.collections.ordered_dict
import std.encoding.toml
import std.encoding.value
import std.io.stream
import std.io.types
import std.process
import std.task
import std.test
import std.time.duration
import std.time.stopwatch

import herd.config

// How long to wait before each restart. The wait starts at `first` and doubles up to `max`; an app
// that stayed up for at least `stable` starts over from `first`.
pub type Backoff = struct {
    first: Duration
    max: Duration
    stable: Duration
}

pub fn default_backoff() Backoff {
    return Backoff { first = seconds(1), max = seconds(60), stable = seconds(30) }
}

// A request to one app's supervisor.
pub type Command = enum {
    Start
    Stop
    Restart
    // The app left the config: stop it and end its supervision.
    Remove
}

pub type State = enum {
    Running
    // Waiting out the delay before a restart.
    Restarting
    // Stopped by a command.
    Stopped
    // Exited, and its restart policy keeps it down.
    Exited(i32)
    // Exited soon after starting too many times in a row.
    Crashed
}

// One app in the running daemon: the app, the label its lines go out under, the channel its
// supervisor takes commands from, and how the app is doing.
pub type Slot = struct {
    app: App
    label: OwnedString
    control: Channel(Command)
    state: State
    restarts: usize
}

pub fn slot(app: App, label: move OwnedString) Slot {
    return Slot {
        app = app,
        label = move label,
        control = channel(8),
        state = State.Running,
        restarts = 0,
    }
}

// Gives the slot new settings for its app, and restarts the app with them.
pub fn reconfigure(self: &Slot, app: App) {
    self.app = app
    let _sent = self.control.try_send(Command.Restart)
}

pub fn deinit(self: move Slot) {
    self.label.deinit()
    self.control.deinit()
}

// Runs the slot's app under its restart policy and the commands its control channel brings. The
// policy or a stop command can leave the app down; a start or restart command runs it again.
// Returns once the app is removed or `stopping` closes, which stop it within its grace period, or
// once the calling scope is cancelled, which kills it. `emit` gets each line the app prints, and a
// `herd: ` line for each start, exit, restart and command.
pub fn supervise(slot: &Slot, backoff: Backoff, stopping: &Channel(()), emit: fn(String)) {
    let delay = backoff.first
    let quick_exits = 0usize
    loop {
        slot.state = State.Running
        const up = stopwatch()
        let pause: Duration? = null
        run_once(&slot.app, &slot.control, stopping, emit) match {
            Stopping => return
            Asked(Remove) => return
            Asked(Stop) => {
                slot.state = State.Stopped
                emit_event(emit, "stopped")
            }
            Asked(_) => {
                emit_event(emit, "restarting")
                delay = backoff.first
                quick_exits = 0
                slot.restarts = slot.restarts + 1
                continue
            }
            Exited(code) => {
                if up.elapsed() >= backoff.stable {
                    delay = backoff.first
                    quick_exits = 0
                } else {
                    quick_exits = quick_exits + 1
                }
                pause = after_exit(slot, code, quick_exits, delay, emit)
            }
        }
        wait_to_run(slot, pause, stopping, emit) match {
            Timer => delay = shorter(delay.mul(2), backoff.max)
            Asked => {
                delay = backoff.first
                quick_exits = 0
            }
            End => return
        }
        slot.restarts = slot.restarts + 1
    }
}

// How a run of the app ended.
type Ended = enum {
    Exited(i32)
    Asked(Command)
    // `stopping` closed, or the scope was cancelled.
    Stopping
}

// Why an app that was down runs again, or that it never will.
type Wake = enum {
    Timer
    Asked
    End
}

// Sets the slot's state once its app exited with `code`, after `quick_exits` exits in a row soon
// after a start, and returns how long to wait before running it again, or null when it stays down
// until a command.
fn after_exit(
    slot: &Slot,
    code: i32,
    quick_exits: usize,
    delay: Duration,
    emit: fn(String),
) Duration? {
    if !restarts(slot.app.restart, code) {
        slot.state = State.Exited(code)
        emit_event(emit, $"exited with code {code}, staying down")
        return null
    }
    if quick_exits > slot.app.max_restarts {
        slot.state = State.Crashed
        emit_event(
            emit,
            $"exited with code {code}, giving up after {quick_exits} exits in a row soon after starting",
        )
        return null
    }
    slot.state = State.Restarting
    emit_event(
        emit,
        $"exited with code {code}, restarting in {delay.total_milliseconds() as i64}ms",
    )
    return Some(delay)
}

// Waits while the app is down: until `pause` passes, if there is one, or a start or restart command
// comes. A stop command drops the pending restart.
fn wait_to_run(slot: &Slot, pause: Duration?, stopping: &Channel(()), emit: fn(String)) Wake {
    let timer = pause
    loop {
        const asked: Command? = select {
            on(slot.control.recv()) { r => Some(r.ok() ?? Command.Remove) }
            on(stopping.recv()) { _ => Some(Command.Remove) }
            timer match {
                Some(d) => on(sleep(d)) { r => if r.is_ok() {
                    null
                } else {
                    Some(Command.Remove)
                } }
                None => {}
            }
        }
        const c = asked ?? return Wake.Timer
        c match {
            Remove => return Wake.End
            Stop => {
                slot.state = State.Stopped
                emit_event(emit, "stopped")
                timer = null
            }
            _ => {
                emit_event(emit, "starting")
                return Wake.Asked
            }
        }
    }
}

// Runs the app once, until it exits, a command other than start comes, or `stopping` closes. An app
// that could not start exits with code 127.
fn run_once(app: &App, control: &Channel(Command), stopping: &Channel(()), emit: fn(String)) Ended {
    let cmd = command("/bin/sh")
    defer cmd.deinit()
    cmd.arg("-c").arg(app.cmd).inherit_env().stdout_mode(Stdio.Pipe).stderr_mode(Stdio.Pipe)
    cmd.cwd(app.cwd ?? ".")
    app.env match {
        Some(vars) => {
            for v in vars.as_map().unwrap().iter() {
                cmd.env(v.key.view(), v.value.as_string().unwrap())
            }
        }
        None => {}
    }
    let child = cmd.spawn() match {
        Ok(c) => move c
        Err(_) => {
            emit_event(emit, "could not start")
            return Ended.Exited(127)
        }
    }
    defer child.deinit()
    emit_event(emit, "started")
    return concurrent {
        const output = scope.spawn {
            concurrent {
                scope.launch { pump(child.stdout().unwrap(), emit) }
                scope.launch { pump(child.stderr().unwrap(), emit) }
            }
        }
        const ended = next_end(&child, control, stopping)
        const exited = ended match {
            Exited(_) => true
            _ => false
        }
        if !exited and !context.job.is_cancelled() {
            stop(&child, app.grace_period, emit)
            if !context.job.is_cancelled() {
                stop_reading(&output, emit)
            }
        }
        let _output = output.await()
        ended
    }
}

// Waits for the child to exit, a command that ends this run, or `stopping` to close. A start
// command does not end a run.
fn next_end(child: &Child, control: &Channel(Command), stopping: &Channel(())) Ended {
    loop {
        const ended = select {
            on(child) { r =>
                r.ok() match {
                    Some(code) => Ended.Exited(code)
                    None => Ended.Stopping
                }
            }
            on(control.recv()) { r =>
                r.ok() match {
                    Some(c) => Ended.Asked(c)
                    None => Ended.Stopping
                }
            }
            on(stopping.recv()) { _ => Ended.Stopping }
        }
        ended match {
            Asked(Start) => {}
            _ => return ended
        }
    }
}

// Gives a stopped app's output a second to end, then stops reading it: a process that left the
// app's unit may hold it open for as long as it runs.
fn stop_reading(output: &Task(()), emit: fn(String)) {
    const ended = select {
        on(output) { true }
        on(sleep(seconds(1))) { _ => false }
    }
    if !ended {
        emit_event(emit, "its output stayed open after it stopped, no longer reading it")
        output.cancel()
    }
}

// Asks `child`'s unit to stop, waits up to `grace` for the child to exit, then kills whatever is
// left.
fn stop(child: &Child, grace: Duration, emit: fn(String)) {
    let _asked = child.terminate()
    const exited = with_timeout(grace) { child.await() }
    if exited.is_none() {
        emit_event(emit, "did not stop within its grace period, killing it")
    }
    let _killed = child.kill()
}

// Passes each line of `s` to `emit` until the stream ends or the scope is cancelled.
fn pump(s: move $S, emit: fn(String)) where S: ReadStream {
    let lines = text(s, Encoding.Utf8)
    defer lines.close()
    loop {
        const line = lines.read_line(64 * 1024, context.allocator).await() match {
            Ok(Some(l)) => move l
            _ => break
        }
        emit(line.view())
        line.deinit()
    }
}

fn restarts(policy: Restart, code: i32) bool {
    return policy match {
        Always => true
        OnFailure => code != 0
        Never => false
    }
}

fn shorter(a: Duration, b: Duration) Duration {
    return if a < b { a } else { b }
}

fn emit_event(emit: fn(String), msg: move OwnedString) {
    const line = $"herd: {msg.view()}"
    emit(line.view())
    line.deinit()
    msg.deinit()
}

fn emit_event(emit: fn(String), msg: String) {
    emit_event(emit, from_view(msg))
}

// =============================================================================
// Tests
// =============================================================================

// The lines `supervise` emits for the one app in `toml`, and when each `herd: started` came,
// measured from the call.
type Run = struct {
    lines: List(OwnedString)
    starts: List(Duration)
}

fn deinit(self: move Run) {
    self.lines.deinit()
    self.starts.deinit()
}

fn run_app(toml: String, backoff: Backoff, limit: Duration) Run {
    let doc = parse_toml(toml).unwrap()
    defer doc.deinit()
    let apps = parse_apps(&doc).unwrap()
    defer apps.deinit()
    let app = slot(apps[0], from_view("test"))
    defer app.deinit()
    let run = Run { lines = list(8), starts = list(8) }
    const clock = stopwatch()
    const stopping = channel()
    defer stopping.deinit()
    concurrent {
        const timer = scope.spawn {
            if sleep(limit).await().is_ok() {
                stopping.close()
            }
        }
        supervise(&app, backoff, &stopping) { line =>
            if line == "herd: started" {
                run.starts.push(clock.elapsed())
            }
            run.lines.push(from_view(line))
        }
        timer.cancel()
        let _timer = timer.await()
    }
    return run
}

fn has_line(run: &Run, want: String) bool {
    for &l in run.lines {
        if l.view() == want {
            return true
        }
    }
    return false
}

fn quick() Backoff {
    return Backoff { first = milliseconds(50), max = milliseconds(200), stable = seconds(10) }
}

test "an app that keeps crashing restarts with growing delays, up to the cap" {
    let run = run_app("[app.crash]\ncmd = \"exit 1\"\n", quick(), milliseconds(900))
    defer run.deinit()
    assert_true(run.starts.len >= 5, "it was started again and again")
    const s = &run.starts
    assert_true(s[1] - s[0] >= milliseconds(50), "the first wait is the first delay")
    assert_true(s[2] - s[1] >= milliseconds(100), "the second wait doubles")
    assert_true(s[3] - s[2] >= milliseconds(200), "the third wait reaches the cap")
    assert_true(s[4] - s[3] < milliseconds(300), "the fourth wait stays at the cap")
    assert_true(
        has_line(&run, "herd: exited with code 1, restarting in 100ms"),
        "the event gives the wait",
    )
}

test "an app that stayed up starts its backoff over" {
    const backoff = Backoff {
        first = milliseconds(50),
        max = seconds(10),
        stable = milliseconds(100),
    }
    let run = run_app("[app.slow]\ncmd = \"sleep 0.15; exit 1\"\n", backoff, milliseconds(700))
    defer run.deinit()
    assert_true(run.starts.len >= 3, "it was restarted")
    assert_true(
        !has_line(&run, "herd: exited with code 1, restarting in 100ms"),
        "the wait never doubled",
    )
}

test "restart = never leaves an app down, and on-failure a clean exit" {
    let never = run_app(
        "[app.once]\ncmd = \"exit 3\"\nrestart = \"never\"\n",
        quick(),
        milliseconds(300),
    )
    defer never.deinit()
    assert_eq(never.starts.len, 1, "never: started once")
    assert_true(has_line(&never, "herd: exited with code 3, staying down"), "never: stays down")
    let clean = run_app("[app.done]\ncmd = \"exit 0\"\n", quick(), milliseconds(300))
    defer clean.deinit()
    assert_eq(clean.starts.len, 1, "on-failure: started once")
    assert_true(
        has_line(&clean, "herd: exited with code 0, staying down"),
        "on-failure: stays down",
    )
}

test "an app's stdout, stderr and env reach the lines" {
    const toml = "[app.talk]\ncmd = \"echo out; echo err >&2; echo $GREETING\"\nrestart = \"never\"\nenv = { GREETING = \"hi\" }\n"
    let run = run_app(toml, quick(), milliseconds(300))
    defer run.deinit()
    assert_true(has_line(&run, "out"), "stdout")
    assert_true(has_line(&run, "err"), "stderr")
    assert_true(has_line(&run, "hi"), "the env var")
}

test "a stop request ends the app it is running" {
    const clock = stopwatch()
    let run = run_app("[app.stuck]\ncmd = \"exec sleep 10\"\n", quick(), milliseconds(200))
    defer run.deinit()
    assert_eq(run.starts.len, 1, "started once")
    assert_true(clock.elapsed() < seconds(2), "it stopped at the request")
}

test "a stopped app's output is no longer read once a process that left it holds it open" {
    const toml = "[app.leaky]\ncmd = \"(sleep 3 &); echo up; exec sleep 30\"\n"
    const clock = stopwatch()
    let run = run_app(toml, quick(), milliseconds(300))
    defer run.deinit()
    assert_true(
        has_line(&run, "herd: its output stayed open after it stopped, no longer reading it"),
        "the reading was cut off",
    )
    assert_true(clock.elapsed() < seconds(2), "a second after the stop, not when the holder exits")
}

test "cancelling supervision kills an app at once, without its grace period" {
    let doc = parse_toml("[app.stubborn]\ncmd = \"trap '' TERM; sleep 30 & wait\"\n").unwrap()
    defer doc.deinit()
    let apps = parse_apps(&doc).unwrap()
    defer apps.deinit()
    const stopping = channel()
    defer stopping.deinit()
    const clock = stopwatch()
    let app = slot(apps[0], from_view("test"))
    defer app.deinit()
    const _finished = with_timeout(milliseconds(200)) {
        supervise(&app, quick(), &stopping) { _ => {} }
    }
    assert_true(clock.elapsed() < seconds(2), "it was killed at the cancel")
}

test "a cancelled app is asked to stop, and its last words still reach the lines" {
    const toml = "[app.polite]\ncmd = \"trap 'echo bye; exit 0' TERM; echo up; sleep 30 & wait\"\n"
    const clock = stopwatch()
    let run = run_app(toml, quick(), milliseconds(300))
    defer run.deinit()
    assert_true(has_line(&run, "up"), "it ran")
    assert_true(has_line(&run, "bye"), "it heard the request and its answer was passed on")
    assert_true(clock.elapsed() < seconds(5), "it stopped without waiting out its grace period")
}

test "an app that ignores the request to stop is killed after its grace period" {
    const toml = "[app.stubborn]\ncmd = \"trap '' TERM; echo up; sleep 30 & wait\"\ngrace_period = 1\n"
    const clock = stopwatch()
    let run = run_app(toml, quick(), milliseconds(300))
    defer run.deinit()
    assert_true(has_line(&run, "herd: did not stop within its grace period, killing it"), "killed")
    assert_true(clock.elapsed() >= milliseconds(1300), "after the grace period")
    assert_true(clock.elapsed() < seconds(5), "and not much later")
}

test "an app that keeps exiting soon after it starts is given up on" {
    const toml = "[app.crash]\ncmd = \"exit 1\"\nmax_restarts = 2\n"
    let run = run_app(toml, quick(), milliseconds(900))
    defer run.deinit()
    assert_eq(run.starts.len, 3, "the first start and two restarts")
    assert_true(
        has_line(
            &run,
            "herd: exited with code 1, giving up after 3 exits in a row soon after starting",
        ),
        "herd gave up",
    )
}

fn __herd_test_state(s: &Slot) String {
    return s.state match {
        Running => "running"
        Restarting => "restarting"
        Stopped => "stopped"
        Exited(_) => "exited"
        Crashed => "crashed"
    }
}

test "commands stop a running app, start it again and restart it" {
    let doc = parse_toml("[app.web]\ncmd = \"exec sleep 30\"\n").unwrap()
    defer doc.deinit()
    let apps = parse_apps(&doc).unwrap()
    defer apps.deinit()
    let app = slot(apps[0], from_view("test"))
    defer app.deinit()
    let events: List(OwnedString) = list(8)
    defer events.deinit()
    const stopping = channel()
    defer stopping.deinit()
    concurrent {
        scope.launch {
            supervise(&app, quick(), &stopping) { line =>
                if line.starts_with("herd: ") {
                    events.push(from_view(line))
                }
            }
        }
        for c in [Command.Stop, Command.Start, Command.Restart] {
            let _slept = sleep(milliseconds(150)).await()
            app.control.send(c).await().unwrap()
            let _settled = sleep(milliseconds(150)).await()
            const want = if c == Command.Stop { "stopped" } else { "running" }
            assert_true(__herd_test_state(&app) == want, want)
        }
        stopping.close()
    }
    const want = ["started", "stopped", "starting", "started", "restarting", "started"]
    assert_eq(events.len, want.len, "one event per step")
    for i in 0..want.len {
        assert_true(events[i].view().ends_with(want[i]), want[i])
    }
    assert_eq(app.restarts, 2, "a start after a stop and a restart each count")
}
