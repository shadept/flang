// echo sends every TCP client back what it sends, on 127.0.0.1:3000, at most 1024 clients at once.
// Ctrl-C stops accepting, closes every open connection, and exits once each has closed.

import std.io.stream
import std.io.types
import std.net
import std.process
import std.signal
import std.task
import std.test
import std.time.duration

pub fn main() i32 {
    let listener = listen_tcp(parse_socket_addr("127.0.0.1:3000").unwrap()).unwrap()
    defer listener.close()
    serve_until_interrupted(&listener)
    return 0
}

// Echoes every connection `listener` accepts until Ctrl-C, riding out failed accepts, then cancels
// the connections still open and returns once each has closed.
fn serve_until_interrupted(listener: &TcpListener) {
    concurrent(max_concurrency = 1024) {
        loop {
            const accepted: Result(TcpStream, IoError)? = select {
                on(listener.accept()) { r => Some(move r) }
                on(wait_signal(Signal.Interrupt)) { _ => null }
            }
            const result = accepted ?? break
            result match {
                Ok(c) => scope.launch(c) { c => serve(c) }
                Err(_) => {
                    // A full descriptor table stays full until a client leaves, and the listener
                    // keeps reporting ready meanwhile.
                    println("echo: could not accept a connection, retrying shortly")
                    let _slept = sleep(milliseconds(100)).await()
                }
            }
        }
        scope.cancel()
    }
}

fn serve(conn: move TcpStream) {
    defer conn.close()
    let buf = [0u8; 4096]
    loop {
        const n = conn.read(buf).await() match {
            Ok(0) => break
            Ok(n) => n
            Err(_) => break
        }
        if conn.write_all(buf[0..n]).await().is_err() {
            break
        }
    }
}

// =============================================================================
// Tests
// =============================================================================

// Reads until `buf` is full or the stream ends, and returns how many bytes came.
fn read_full(conn: &TcpStream, buf: u8[]) usize {
    let got = 0usize
    while got < buf.len {
        const n = conn.read(buf[got..buf.len]).await().unwrap()
        if n == 0 {
            break
        }
        got = got + n
    }
    return got
}

test "echo answers each client, and Ctrl-C closes the connections still open" {
    let listener = listen_tcp(parse_socket_addr("127.0.0.1:0").unwrap()).unwrap()
    defer listener.close()
    const addr = listener.local_addr()
    concurrent {
        const server = scope.spawn { serve_until_interrupted(&listener) }
        let conn = connect_tcp(addr).await().unwrap()
        defer conn.close()
        conn.write_all("ping".as_raw_bytes()).await().unwrap()
        let buf = [0u8; 4]
        assert_eq(read_full(&conn, buf), 4, "the whole reply came")
        assert_true(buf[0] == 'p' and buf[3] == 'g', "the reply is what was sent")
        let cmd = command("/bin/sh")
        defer cmd.deinit()
        cmd.arg("-c").arg("kill -INT $PPID")
        let interrupt = cmd.spawn().unwrap()
        defer interrupt.deinit()
        assert_eq(interrupt.await().unwrap(), 0, "the interrupt was sent")
        server.await().unwrap()
        assert_eq(read_full(&conn, buf), 0, "the server closed the open connection")
    }
}
