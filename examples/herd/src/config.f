// The apps a herd.toml describes: one `[app.<name>]` table each.
//
//     [app.web]
//     cmd = "npm run dev"      # run through /bin/sh -c; required
//     cwd = "web"              # working directory; defaults to herd's own
//     restart = "on-failure"   # always, on-failure (the default) or never
//     env = { PORT = "3000" }  # added to herd's own environment
//     grace_period = 30        # seconds a stopping app gets before it is killed; 30 by default
//     max_restarts = 10        # restarts in a row, each soon after a start, before herd gives up
//
// An App borrows its strings from the parsed document, which must outlive it.

import std.collections.ordered_dict
import std.encoding.toml
import std.encoding.value
import std.test
import std.time.duration

pub type Restart = enum {
    Always
    OnFailure
    Never
}

pub type App = struct {
    name: String
    cmd: String
    cwd: String?
    restart: Restart
    env: &Value?
    grace_period: Duration
    max_restarts: usize
}

// The apps of a parsed herd.toml, in document order, or a message saying what is wrong with it.
pub fn parse_apps(doc: &Value) Result(List(App), OwnedString) {
    const no_apps = "herd.toml has no [app.<name>] table"
    const table = (doc.get("app") ?? return Err(from_view(no_apps))).as_map() ?? {
        return Err(from_view(no_apps))
    }
    let apps: List(App) = list(table.len())
    for entry in table.iter() {
        const app = parse_app(entry.key.view(), &entry.value) match {
            Ok(a) => a
            Err(msg) => {
                apps.deinit()
                return Err(msg)
            }
        }
        apps.push(app)
    }
    return Ok(apps)
}

fn parse_app(name: String, t: &Value) Result(App, OwnedString) {
    if !t.is_map() {
        return Err($"app.{name}: not a table")
    }
    const cmd = string_at(t, "cmd") ?? return Err($"app.{name}: cmd must be a string")
    const cwd = t.get("cwd") match {
        Some(v) => Some(v.as_string() ?? return Err($"app.{name}: cwd must be a string"))
        None => null
    }
    const restart = t.get("restart") match {
        Some(v) => parse_restart(v.as_string() ?? "") ?? {
            return Err($"app.{name}: restart must be always, on-failure or never")
        }
        None => Restart.OnFailure
    }
    const env = t.get("env")
    if !env_is_valid(env) {
        return Err($"app.{name}: env must be a table of strings")
    }
    const grace = t.get("grace_period") match {
        Some(v) => parse_grace(v) ?? {
            return Err($"app.{name}: grace_period must be a whole number of seconds")
        }
        None => seconds(30)
    }
    const max_restarts = t.get("max_restarts") match {
        Some(v) => parse_count(v) ?? {
            return Err($"app.{name}: max_restarts must be a whole number, 0 or more")
        }
        None => 10
    }
    return Ok(App {
        name = name,
        cmd = cmd,
        cwd = cwd,
        restart = restart,
        env = env,
        grace_period = grace,
        max_restarts = max_restarts,
    })
}

fn string_at(t: &Value, key: String) String? {
    return (t.get(key) ?? return null).as_string()
}

fn parse_restart(s: String) Restart? {
    return s match {
        "always" => Some(Restart.Always)
        "on-failure" => Some(Restart.OnFailure)
        "never" => Some(Restart.Never)
        _ => null
    }
}

fn parse_grace(v: &Value) Duration? {
    const n = v.as_i64() ?? return null
    return if n >= 0 { Some(seconds(n)) } else { null }
}

fn parse_count(v: &Value) usize? {
    const n = v.as_i64() ?? return null
    return if n >= 0 { Some(n as usize) } else { null }
}

// Whether `a` and `b` would run the same way: everything but the name matches.
pub fn same_run(a: &App, b: &App) bool {
    const same_cwd = a.cwd match {
        Some(x) => b.cwd match {
            Some(y) => x == y
            None => false
        }
        None => b.cwd.is_none()
    }
    return a.cmd == b.cmd and same_cwd and a.restart == b.restart and same_env(a.env, b.env)
        and a.grace_period == b.grace_period and a.max_restarts == b.max_restarts
}

fn same_env(a: &Value?, b: &Value?) bool {
    const x = a ?? return b.is_none()
    const y = b ?? return false
    if x.as_map().unwrap().len() != y.as_map().unwrap().len() {
        return false
    }
    for v in x.as_map().unwrap().iter() {
        const other = y.get(v.key.view()) ?? return false
        if other.as_string().unwrap() != v.value.as_string().unwrap() {
            return false
        }
    }
    return true
}

fn env_is_valid(env: &Value?) bool {
    const t = env ?? return true
    const vars = t.as_map() ?? return false
    for v in vars.iter() {
        if !v.value.is_string() {
            return false
        }
    }
    return true
}

// =============================================================================
// Tests
// =============================================================================

test "apps come out in document order, with defaults filled in" {
    const text = "[app.web]\ncmd = \"serve\"\ncwd = \"site\"\nenv = { PORT = \"3000\" }\n[app.jobs]\ncmd = \"work\"\nrestart = \"never\"\ngrace_period = 5\n"
    let doc = parse_toml(text).unwrap()
    defer doc.deinit()
    let apps = parse_apps(&doc).unwrap()
    defer apps.deinit()
    assert_eq(apps.len, 2, "two apps")
    assert_true(apps[0].name == "web" and apps[0].cmd == "serve", "the first app")
    assert_true(apps[0].cwd.unwrap() == "site", "its cwd")
    assert_true(apps[0].restart == Restart.OnFailure, "restart defaults to on-failure")
    assert_true(apps[0].grace_period == seconds(30), "the grace period defaults to 30 seconds")
    assert_true(apps[1].name == "jobs" and apps[1].restart == Restart.Never, "the second app")
    assert_true(apps[1].grace_period == seconds(5), "its grace period")
    assert_true(apps[1].cwd.is_none() and apps[1].env.is_none(), "cwd and env are optional")
    assert_eq(apps[0].max_restarts, 10, "max_restarts defaults to 10")
}

test "two apps run the same way when everything but their names matches" {
    const text = "[app.a]\ncmd = \"x\"\nenv = { K = \"1\" }\n[app.b]\ncmd = \"x\"\nenv = { K = \"1\" }\n[app.c]\ncmd = \"x\"\nenv = { K = \"2\" }\n[app.d]\ncmd = \"x\"\nenv = { K = \"1\" }\nmax_restarts = 3\n"
    let doc = parse_toml(text).unwrap()
    defer doc.deinit()
    let apps = parse_apps(&doc).unwrap()
    defer apps.deinit()
    assert_true(same_run(&apps[0], &apps[1]), "only the names differ")
    assert_true(!same_run(&apps[0], &apps[2]), "an env value differs")
    assert_true(!same_run(&apps[0], &apps[3]), "max_restarts differs")
}

fn refusal(text: String) OwnedString {
    let doc = parse_toml(text).unwrap()
    defer doc.deinit()
    return parse_apps(&doc) match {
        Ok(apps) => {
            apps.deinit()
            from_view("accepted")
        }
        Err(msg) => msg
    }
}

fn assert_refused(text: String, want: String) {
    const msg = refusal(text)
    defer msg.deinit()
    assert_true(msg.view() == want, want)
}

test "a malformed app is refused, with the app and the field in the message" {
    assert_refused("[other]\nx = 1\n", "herd.toml has no [app.<name>] table")
    assert_refused("[app.web]\ncwd = \"x\"\n", "app.web: cmd must be a string")
    assert_refused(
        "[app.web]\ncmd = \"x\"\nrestart = \"sometimes\"\n",
        "app.web: restart must be always, on-failure or never",
    )
    assert_refused(
        "[app.web]\ncmd = \"x\"\nenv = { PORT = 3000 }\n",
        "app.web: env must be a table of strings",
    )
    assert_refused(
        "[app.web]\ncmd = \"x\"\ngrace_period = -1\n",
        "app.web: grace_period must be a whole number of seconds",
    )
    assert_refused(
        "[app.web]\ncmd = \"x\"\nmax_restarts = -1\n",
        "app.web: max_restarts must be a whole number, 0 or more",
    )
}
