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

// Runs `app` until its restart policy lets it stay down, until `stopping` closes, which stops it
// within its grace period, or until the calling scope is cancelled, which kills it. `emit` gets
// each line the app prints, and a `herd: ` line for each start, exit and restart.
pub fn supervise(app: &App, backoff: Backoff, stopping: &Channel(()), emit: fn(String)) {
    let delay = backoff.first
    loop {
        const up = stopwatch()
        const code = run_once(app, stopping, emit) ?? return
        if !restarts(app.restart, code) {
            emit_event(emit, $"exited with code {code}, staying down")
            return
        }
        if up.elapsed() >= backoff.stable {
            delay = backoff.first
        }
        emit_event(
            emit,
            $"exited with code {code}, restarting in {delay.total_milliseconds() as i64}ms",
        )
        const stop = select {
            on(sleep(delay)) { r => r.is_err() }
            on(stopping.recv()) { _ => true }
        }
        if stop {
            return
        }
        delay = shorter(delay.mul(2), backoff.max)
    }
}

// Runs the app once and returns its exit code: 127 when it could not start, null when it was
// stopped or the scope was cancelled first.
fn run_once(app: &App, stopping: &Channel(()), emit: fn(String)) i32? {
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
            return Some(127)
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
        const code = select {
            on(&child) { r => r.ok() }
            on(stopping.recv()) { _ => null }
        }
        if code.is_none() and !context.job.is_cancelled() {
            stop(&child, app.grace_period, emit)
            if !context.job.is_cancelled() {
                stop_reading(&output, emit)
            }
        }
        let _output = output.await()
        code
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
        supervise(&apps[0], backoff, &stopping) { line =>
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
    let never = run_app("[app.once]\ncmd = \"exit 3\"\nrestart = \"never\"\n", quick(), seconds(5))
    defer never.deinit()
    assert_eq(never.starts.len, 1, "never: started once")
    assert_true(has_line(&never, "herd: exited with code 3, staying down"), "never: stays down")
    let clean = run_app("[app.done]\ncmd = \"exit 0\"\n", quick(), seconds(5))
    defer clean.deinit()
    assert_eq(clean.starts.len, 1, "on-failure: started once")
    assert_true(
        has_line(&clean, "herd: exited with code 0, staying down"),
        "on-failure: stays down",
    )
}

test "an app's stdout, stderr and env reach the lines" {
    const toml = "[app.talk]\ncmd = \"echo out; echo err >&2; echo $GREETING\"\nrestart = \"never\"\nenv = { GREETING = \"hi\" }\n"
    let run = run_app(toml, quick(), seconds(5))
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
    const _finished = with_timeout(milliseconds(200)) {
        supervise(&apps[0], quick(), &stopping) { _ => {} }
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
