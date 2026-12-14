// herd's control channel: a Unix socket in herd's state directory. A client sends one request, a
// line, then ends its side; the daemon answers with text and closes the connection. An answer that
// starts with `error: ` reports a request that failed.

import std.channel
import std.io.file
import std.io.stream
import std.io.types
import std.net
import std.string_builder
import std.task
import std.time.duration

pub type Request = struct {
    conn: UnixStream
    line: OwnedString
}

pub fn deinit(self: move Request) {
    self.conn.close()
    self.line.deinit()
}

// Listens on the control socket at `path`, taking over a socket file left by a herd that has gone.
// Returns null, once it has said why, when another herd answers there or no socket can be made.
pub fn claim_socket(path: String) UnixListener? {
    listen_unix(path) match {
        Ok(l) => return Some(move l)
        Err(IoError.AddrInUse) => {}
        Err(_) => {
            println($"herd: cannot listen on {path}")
            return null
        }
    }
    connect_unix(path).await() match {
        Ok(c) => {
            c.close()
            println("herd: another herd is already running")
            return null
        }
        Err(IoError.ConnectionRefused) => {}
        Err(_) => {
            println($"herd: cannot listen on {path}")
            return null
        }
    }
    let _gone = file(path).remove()
    return listen_unix(path) match {
        Ok(l) => Some(move l)
        Err(_) => {
            println($"herd: cannot listen on {path}")
            null
        }
    }
}

// Passes each request a client sends on `listener` to `requests`, until the scope is cancelled.
pub fn accept_requests(listener: &UnixListener, requests: &Channel(Request)) {
    concurrent(max_concurrency = 16) {
        loop {
            listener.accept().await() match {
                Ok(c) => scope.launch(c) { c => read_request(c, requests) }
                Err(IoError.Cancelled) => break
                Err(_) => {
                    let _slept = sleep(milliseconds(100)).await()
                }
            }
        }
    }
}

// Reads the one request a client sends, and passes it on with the connection to answer it on. A
// client that sends nothing for a few seconds is dropped.
fn read_request(conn: move UnixStream, requests: &Channel(Request)) {
    let body = text(conn, Encoding.Utf8)
    const read = with_timeout(seconds(5)) { body.read_all(1024, context.allocator).await() }
    const sent = read match {
        Some(Ok(t)) => move t
        _ => {
            body.close()
            return
        }
    }
    const line = from_view(sent.view().trim())
    sent.deinit()
    requests.send(Request { conn = body.into_inner(), line = move line }).await() match {
        Ok(_) => {}
        Err(e) => e.deinit()
    }
}

// Sends `line` to the herd listening at `path` and prints its answer. Returns 1 when no herd
// answers or the answer is an error, else 0.
pub fn send_request(path: String, line: String) i32 {
    let conn = connect_unix(path).await() match {
        Ok(c) => move c
        Err(IoError.NotFound) => return no_daemon()
        Err(IoError.ConnectionRefused) => return no_daemon()
        Err(_) => {
            println("herd: cannot reach the running herd")
            return 1
        }
    }
    const request = $"{line}\n"
    defer request.deinit()
    const sent = conn.write_all(request.view().as_raw_bytes()).await().is_ok()
        and conn.shutdown_write().is_ok()
    let reply = text(conn, Encoding.Utf8)
    defer reply.close()
    const answer = if sent { reply.read_all(1 << 20, context.allocator).await().ok() } else { null }
    const got = answer ?? {
        println("herd: the running herd did not answer")
        return 1
    }
    defer got.deinit()
    print(got.view())
    return if got.view().starts_with("error: ") { 1 } else { 0 }
}

fn no_daemon() i32 {
    println("herd: no herd is running")
    return 1
}
