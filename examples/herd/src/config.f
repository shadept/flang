// The apps a herd.toml describes: one `[app.<name>]` table each.
//
//     [app.web]
//     cmd = "npm run dev"      # run through /bin/sh -c; required
//     cwd = "web"              # working directory; defaults to herd's own
//     restart = "on-failure"   # always, on-failure (the default) or never
//     env = { PORT = "3000" }  # added to herd's own environment
//     grace_period = 30        # seconds a stopping app gets before it is killed; 30 by default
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
    return Ok(App {
        name = name,
        cmd = cmd,
        cwd = cwd,
        restart = restart,
        env = env,
        grace_period = grace,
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
}
