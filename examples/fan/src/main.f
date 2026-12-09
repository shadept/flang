// fan runs shell commands side by side, at most J at a time, each under a timeout.
//
//     fan [-j jobs] [-t seconds] [-f] command...
//
// Each command runs as `/bin/sh -c command`, and each line it prints comes out prefixed with the
// command's position: `[2] ...`. A command still running at the timeout is killed and fails with
// 124; one that cannot start fails with 127. With -f (fail fast), the first failure cancels every
// command still running. Exits 0 when every command succeeded, 1 otherwise, and 2 on bad usage.

import std.conv
import std.env
import std.io.print
import std.io.stream
import std.process
import std.task
import std.test
import std.time.clock
import std.time.duration

type Options = struct {
    jobs: usize
    timeout: Duration
    fail_fast: bool
    commands: List(String)
}

pub fn deinit(self: move Options) {
    self.commands.deinit()
}

pub fn main() i32 {
    let argv = get_args()
    defer argv.deinit()
    let opts = parse_options(argv[1..]) ?? {
        println("usage: fan [-j jobs] [-t seconds] [-f] command...")
        return 2
    }
    defer opts.deinit()
    return fan(&opts) { line => println(line) }
}

// Runs every command and returns the exit status: 0 when all succeeded, 1 otherwise. `emit` gets
// each output line, prefixed, and a line for each failure.
fn fan(opts: &Options, emit: fn(String)) i32 {
    let failed = 0usize
    concurrent(max_concurrency = opts.jobs) {
        for i in 0..opts.commands.len {
            const line = opts.commands[i]
            scope.launch {
                const code = run_one(i + 1, line, opts.timeout, emit)
                if code != 0 {
                    failed = failed + 1
                    report_failure(i + 1, code, emit)
                    if opts.fail_fast {
                        scope.cancel()
                    }
                }
            }
        }
    }
    return if failed == 0 { 0 } else { 1 }
}

// Runs one command to its end or its timeout, and returns its exit code: 124 when it timed out or
// was cancelled, 127 when it could not start. Releasing the child kills one still running.
fn run_one(index: usize, line: String, timeout: Duration, emit: fn(String)) i32 {
    let cmd = command("/bin/sh")
    defer cmd.deinit()
    cmd.arg("-c").arg(line).inherit_env().stdout_mode(Stdio.Pipe)
    let child = cmd.spawn() ?? return 127
    defer child.deinit()
    const code = with_timeout(timeout) { pump(index, &child, emit) }
    return code match {
        Some(Ok(c)) => c
        _ => 124
    }
}

// Passes the child's output to `emit` line by line, then waits for it to exit.
fn pump(index: usize, child: &Child, emit: fn(String)) Result(i32, ProcessError) {
    let out = text(child.stdout().unwrap(), Encoding.Utf8)
    loop {
        const line = out.read_line(64 * 1024, context.allocator).await() match {
            Ok(Some(l)) => move l
            _ => break
        }
        const prefixed = $"[{index}] {line.view()}"
        emit(prefixed.view())
        prefixed.deinit()
        line.deinit()
    }
    out.close()
    return child.await()
}

fn report_failure(index: usize, code: i32, emit: fn(String)) {
    const why = if code == 124 { "timed out or was cancelled" } else { "failed" }
    const msg = $"[{index}] {why} (exit {code})"
    emit(msg.view())
    msg.deinit()
}

// The options and commands in `args`, or null when they are not a valid command line.
fn parse_options(args: String[]) Options? {
    let jobs = 4u64
    let timeout_s = 60u64
    let fail_fast = false
    let bad = false
    let commands: List(String) = list(args.len)
    for r in getopts("j:t:f", args) {
        r match {
            OptArg('j', v) => {
                jobs = positive(v) ?? {
                    bad = true
                    0
                }
            }
            OptArg('t', v) => {
                timeout_s = positive(v) ?? {
                    bad = true
                    0
                }
            }
            Opt('f') => {
                fail_fast = true
            }
            NonOpt(s) => commands.push(s)
            _ => {
                bad = true
            }
        }
    }
    if bad or commands.len == 0 {
        commands.deinit()
        return null
    }
    return Some(Options {
        jobs = jobs as usize,
        timeout = seconds(timeout_s as i64),
        fail_fast = fail_fast,
        commands = move commands,
    })
}

// The whole of `s` as a number above zero, or null.
fn positive(s: String) u64? {
    const parsed = parse_u64(s.as_raw_bytes()) ?? return null
    if parsed.1 != s.len or parsed.0 == 0 {
        return null
    }
    return Some(parsed.0)
}

// =============================================================================
// Tests
// =============================================================================

fn run_fan(args: String[], lines: &List(OwnedString)) i32 {
    let opts = parse_options(args).unwrap()
    defer opts.deinit()
    return fan(&opts) { line => lines.push(from_view(line)) }
}

fn has_line(lines: &List(OwnedString), want: String) bool {
    for &l in lines {
        if l.view() == want {
            return true
        }
    }
    return false
}

test "every command runs, and its lines come out prefixed" {
    let lines: List(OwnedString) = list(4)
    defer lines.deinit()
    const status = run_fan(["echo one", "echo two; echo three"], &lines)
    assert_eq(status, 0, "every command succeeded")
    assert_true(has_line(&lines, "[1] one"), "the first command's line")
    assert_true(has_line(&lines, "[2] two"), "the second command's first line")
    assert_true(has_line(&lines, "[2] three"), "the second command's second line")
}

test "at most J commands run at a time" {
    let lines: List(OwnedString) = list(4)
    defer lines.deinit()
    const start = monotonic_ns()
    const status = run_fan(["-j", "2", "sleep 0.3", "sleep 0.3", "sleep 0.3", "sleep 0.3"], &lines)
    const elapsed = monotonic_ns() - start
    assert_eq(status, 0, "every command succeeded")
    assert_true(elapsed >= 600_000_000u64, "two rounds of two")
    assert_true(elapsed < 1_100_000_000u64, "the commands of a round ran side by side")
}

test "a command past the timeout is killed and fails with 124" {
    let lines: List(OwnedString) = list(4)
    defer lines.deinit()
    const start = monotonic_ns()
    const status = run_fan(["-t", "1", "echo started; exec sleep 10", "echo quick"], &lines)
    assert_eq(status, 1, "a command failed")
    assert_true(has_line(&lines, "[1] started"), "its output before the timeout came through")
    assert_true(has_line(&lines, "[1] timed out or was cancelled (exit 124)"), "the timeout")
    assert_true(has_line(&lines, "[2] quick"), "the other command ran")
    assert_true(monotonic_ns() - start < 5_000_000_000u64, "it stopped at the timeout")
}

test "with -f the first failure cancels the commands still running" {
    let lines: List(OwnedString) = list(4)
    defer lines.deinit()
    const start = monotonic_ns()
    const status = run_fan(["-f", "exec sleep 10", "exit 3"], &lines)
    assert_eq(status, 1, "a command failed")
    assert_true(has_line(&lines, "[2] failed (exit 3)"), "the failure")
    assert_true(has_line(&lines, "[1] timed out or was cancelled (exit 124)"), "the cancelled one")
    assert_true(monotonic_ns() - start < 5_000_000_000u64, "it stopped at the failure")
}

fn refused(args: String[]) bool {
    const opts = parse_options(args)
    const r = opts.is_none()
    opts.deinit()
    return r
}

test "bad usage is refused" {
    assert_true(refused([]), "no command")
    assert_true(refused(["-j", "0", "true"]), "zero jobs")
    assert_true(refused(["-t", "soon", "true"]), "a timeout that is not a number")
    assert_true(!refused(["-j", "2", "-t", "5", "-f", "true"]), "a valid command line")
}
