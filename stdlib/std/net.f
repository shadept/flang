// std.net - TCP over IPv4 and IPv6, without DNS.
//
// `listen_tcp` binds and listens at once. `accept` and `connect_tcp` return operations: `.await()`
// performs one, and each is also a `select` arm. A `TcpStream` is a `ReadStream` and a
// `WriteStream` (std.io.stream), so every stream operation works on it:
//
//     let listener = listen_tcp(parse_socket_addr("127.0.0.1:3000")?)?
//     let conn = listener.accept().await()?
//     conn.write_all(reply).await()?
//
// A write to a stream whose peer has gone fails with `BrokenPipe` instead of ending the process. On
// Windows every call fails with `IoError.Other`: networking is not yet supported there.

import std.allocator
import std.collections.list
import std.conv
import std.io.internal.stream
import std.io.stream
import std.io.types
import std.option
import std.result
import std.runtime.reactor
import std.string
import std.task
import std.test
import std.time.duration

pub type Ipv4Addr = struct {
    octets: [u8; 4]
}

pub type Ipv6Addr = struct {
    octets: [u8; 16]
}

pub type SocketAddr = enum {
    V4(Ipv4Addr, u16)
    V6(Ipv6Addr, u16)
}

// A socket listening for connections. Close it with `close`.
pub type TcpListener = struct {
    owned __fd: i32
}

// A connected TCP socket. Close it with `close`.
pub type TcpStream = struct {
    owned __fd: i32
}

// An `accept` not yet performed; `.await()` performs it.
pub type AcceptOp = struct {
    __listener: &TcpListener
}

// A `connect_tcp` not yet performed; `.await()` performs it.
pub type ConnectOp = struct {
    __addr: SocketAddr
}

#foreign fn __flang_net_listen(family: i32, bytes: &u8, port: u16, backlog: i32, out_fd: &i32) i32
#foreign fn __flang_net_accept(fd: i32, out_fd: &i32) i32
#foreign fn __flang_net_connect(family: i32, bytes: &u8, port: u16, out_fd: &i32) i32
#foreign fn __flang_net_connect_error(fd: i32) i32
#foreign fn __flang_net_send(fd: i32, buf: &u8, len: usize, out_n: &usize) i32
#foreign fn __flang_net_shutdown_write(fd: i32) i32
#foreign fn __flang_net_local_addr(fd: i32, out_family: &i32, out_bytes: &u8, out_port: &u16) i32

const PENDING: i32 = -1

// =============================================================================
// Addresses
// =============================================================================

// Parses `a.b.c.d:port` or `[ipv6]:port`. Fails with `InvalidAddress` on anything else, a host name
// included.
pub fn parse_socket_addr(s: String) Result(SocketAddr, IoError) {
    const addr = parse_addr(s) ?? return Err(IoError.InvalidAddress)
    return Ok(addr)
}

fn parse_addr(s: String) SocketAddr? {
    if s.len > 0 and s[0] == '[' {
        const close = s.find(']') ?? return null
        if close + 1 >= s.len or s[close + 1] != ':' {
            return null
        }
        const ip = parse_ipv6(s[1..close]) ?? return null
        const port = parse_decimal(s[close + 2..s.len], 65535) ?? return null
        return Some(SocketAddr.V6(ip, port as u16))
    }
    const parts = s.split(':')
    defer parts.deinit()
    if parts.len != 2 {
        return null
    }
    const ip = parse_ipv4(parts[0]) ?? return null
    const port = parse_decimal(parts[1], 65535) ?? return null
    return Some(SocketAddr.V4(ip, port as u16))
}

fn parse_ipv4(s: String) Ipv4Addr? {
    const parts = s.split('.')
    defer parts.deinit()
    if parts.len != 4 {
        return null
    }
    let ip = Ipv4Addr { octets = [0u8; 4] }
    for i in 0..4 {
        ip.octets[i] = (parse_decimal(parts[i], 255) ?? return null) as u8
    }
    return Some(ip)
}

// Eight groups of up to four hex digits, or fewer with one `::` standing for the zero groups left
// out. The dotted form of a trailing IPv4 address is not accepted.
fn parse_ipv6(s: String) Ipv6Addr? {
    let groups = list(8)
    defer groups.deinit()
    const gap = s.find("::")
    gap match {
        Some(at) => {
            const head = parse_groups(s[0..at], &groups) ?? return null
            let tail = list(8)
            defer tail.deinit()
            parse_groups(s[at + 2..s.len], &tail) ?? return null
            if head + tail.len > 7 {
                return null
            }
            for _zero in 0..(8 - head - tail.len) {
                groups.push(0)
            }
            for g in tail {
                groups.push(g)
            }
        }
        None => {
            parse_groups(s, &groups) ?? return null
            if groups.len != 8 {
                return null
            }
        }
    }
    let ip = Ipv6Addr { octets = [0u8; 16] }
    for i in 0..8 {
        ip.octets[2 * i] = (groups[i] >> 8) as u8
        ip.octets[2 * i + 1] = (groups[i] & 0xFF) as u8
    }
    return Some(ip)
}

// Appends the `:`-separated hex groups of `s` to `out`, and returns how many there were. An empty
// `s` has none.
fn parse_groups(s: String, out: &List(u16)) usize? {
    if s.len == 0 {
        return Some(0)
    }
    const parts = s.split(':')
    defer parts.deinit()
    for part in parts {
        if part.len > 4 {
            return null
        }
        const p = parse_u64(part.as_raw_bytes(), 16).ok() ?? return null
        if p.1 != part.len {
            return null
        }
        out.push(p.0 as u16)
    }
    return Some(parts.len)
}

// The decimal number that is the whole of `s`, if it is at most `max`.
fn parse_decimal(s: String, max: u64) u64? {
    const p = parse_u64(s.as_raw_bytes()).ok() ?? return null
    if p.1 != s.len or p.0 > max {
        return null
    }
    return Some(p.0)
}

// An address as the C layer takes it: a family of 4 or 6, the address bytes in network order, and
// the port.
type RawAddr = struct {
    family: i32
    bytes: [u8; 16]
    port: u16
}

fn raw(addr: SocketAddr) RawAddr {
    let r = RawAddr { family = 4, bytes = [0u8; 16], port = 0 }
    addr match {
        V4(ip, port) => {
            for i in 0..4 {
                r.bytes[i] = ip.octets[i]
            }
            r.port = port
        }
        V6(ip, port) => {
            r.family = 6
            r.bytes = ip.octets
            r.port = port
        }
    }
    return r
}

fn from_raw(r: &RawAddr) SocketAddr {
    if r.family == 4 {
        const ip = Ipv4Addr { octets = [r.bytes[0], r.bytes[1], r.bytes[2], r.bytes[3]] }
        return SocketAddr.V4(ip, r.port)
    }
    return SocketAddr.V6(Ipv6Addr { octets = r.bytes }, r.port)
}

// =============================================================================
// Listening
// =============================================================================

// Binds a socket to `addr` and listens on it, queueing up to `backlog` connections not yet
// accepted. Port 0 picks a free port; `local_addr` says which.
pub fn listen_tcp(addr: SocketAddr, backlog: i32 = 128) Result(TcpListener, IoError) {
    let r = raw(addr)
    let fd: i32 = -1
    const e = __flang_net_listen(r.family, r.bytes[0..16].ptr, r.port, backlog, &fd)
    if e != 0 {
        return Err(io_error_from_errno(e))
    }
    return Ok(TcpListener { __fd = fd })
}

// The address the listener is bound to.
pub fn local_addr(self: &TcpListener) SocketAddr {
    let r = RawAddr { family = 0, bytes = [0u8; 16], port = 0 }
    const e = __flang_net_local_addr(self.__fd, &r.family, r.bytes[0..16].ptr, &r.port)
    if e != 0 {
        panic("local_addr: the OS cannot say where the listener is bound")
    }
    return from_raw(&r)
}

pub fn close(self: move TcpListener) {
    os_close(self.__fd)
    leak(self)
}

// Returns an operation that takes the next connection. Its `.await()` waits until one arrives.
pub fn accept(self: &TcpListener) AcceptOp {
    return .{ __listener = self }
}

// Performs the accept. See `accept`.
pub fn await(self: move AcceptOp) Result(TcpStream, IoError) {
    const fd = self.__listener.__fd
    if context.job.is_cancelled() {
        return Err(IoError.Cancelled)
    }
    loop {
        try_accept(fd)? match {
            Some(s) => return Ok(move s)
            None => {}
        }
        if readable(fd).await().is_err() {
            return Err(IoError.Cancelled)
        }
    }
}

// Registers a select arm that takes the next connection. Its handler takes what `.await()` on the
// operation would return. A connection taken by an arm that loses is closed.
pub fn op_call(self: &Selector($R), op: move AcceptOp, handler: move $F)
where F: #scoped fn(move Result(TcpStream, IoError)) R {
    if self.__won() {
        release(handler)
        return
    }
    if context.job.is_cancelled() {
        self.__decide(handler(Err(IoError.Cancelled)))
        return
    }
    const fd = op.__listener.__fd
    const ready: Result(TcpStream, IoError)? = try_accept(fd) match {
        Ok(Some(s)) => Some(Ok(move s))
        Ok(None) => null
        Err(e) => Some(Err(e))
    }
    ready match {
        Some(r) => {
            self.__decide(handler(r))
            return
        }
        None => {}
    }
    const ops = ArmOps {
        done = { p: &u8 => (p as &AcceptArm(R, F)).attempt() },
        cancels = true,
        withdraw = { p: &u8 => (p as &AcceptArm(R, F)).withdraw() },
        finish = { p: &u8, cancelled: bool => (p as &AcceptArm(R, F)).finish(cancelled) },
    }
    const arm = self.__wait(size_of(AcceptArm(R, F)), align_of(AcceptArm(R, F)), ops)
    const a = arm.__record as &AcceptArm(R, F)
    arm.__fill(AcceptArm(R, F) {
        listener = fd,
        wait = fd_wait(fd, Interest.Read),
        result = null,
        handler = move handler,
        out = self.__result,
    })
    a.wait.__arm()
}

// AcceptArm is a select's arm waiting for a connection.
type AcceptArm(R, F: fn(move Result(TcpStream, IoError)) R) = struct {
    listener: i32
    wait: FdWait
    // What the completed accept returned.
    result: Result(TcpStream, IoError)?
    handler: F
    out: &Option(R)
}

// Once the listener has reported ready, accepts, and returns whether the accept completed. One that
// would still wait arms the wait again.
fn attempt(self: &AcceptArm($R, $F)) bool {
    if !self.wait.__fired() {
        return false
    }
    try_accept(self.listener) match {
        Ok(None) => {
            self.wait.__arm()
            return false
        }
        Ok(Some(s)) => leak(replace(&self.result, Some(Ok(move s))))
        Err(e) => leak(replace(&self.result, Some(Err(e))))
    }
    return true
}

fn withdraw(self: &AcceptArm($R, $F)) {
    self.wait.__disarm()
    replace(&self.result, null) match {
        Some(Ok(s)) => s.close()
        Some(Err(_)) => {}
        None => {}
    }
}

fn finish(self: &AcceptArm($R, $F), cancelled: bool) {
    if cancelled {
        self.withdraw()
        leak(replace(self.out, Some(self.handler(Err(IoError.Cancelled)))))
        return
    }
    self.wait.__disarm()
    const outcome = replace(&self.result, null).unwrap()
    leak(replace(self.out, Some(self.handler(outcome))))
}

fn try_accept(fd: i32) Result(TcpStream?, IoError) {
    let conn: i32 = -1
    const e = __flang_net_accept(fd, &conn)
    if e == PENDING {
        return Ok(null)
    }
    if e != 0 {
        return Err(io_error_from_errno(e))
    }
    return Ok(Some(TcpStream { __fd = conn }))
}

// =============================================================================
// Connecting
// =============================================================================

// Returns an operation that connects to `addr`. Its `.await()` waits until the connection is made
// or refused.
pub fn connect_tcp(addr: SocketAddr) ConnectOp {
    return .{ __addr = addr }
}

// Performs the connect. See `connect_tcp`.
pub fn await(self: move ConnectOp) Result(TcpStream, IoError) {
    if context.job.is_cancelled() {
        return Err(IoError.Cancelled)
    }
    const fd = start_connect(self.__addr)?
    if writable(fd).await().is_err() {
        os_close(fd)
        return Err(IoError.Cancelled)
    }
    return connected(fd)
}

// Registers a select arm that connects to the operation's address. Its handler takes what
// `.await()` on the operation would return. An arm that loses abandons its connect.
pub fn op_call(self: &Selector($R), op: move ConnectOp, handler: move $F)
where F: #scoped fn(move Result(TcpStream, IoError)) R {
    if self.__won() {
        release(handler)
        return
    }
    if context.job.is_cancelled() {
        self.__decide(handler(Err(IoError.Cancelled)))
        return
    }
    const fd = start_connect(op.__addr) match {
        Ok(fd) => fd
        Err(e) => {
            self.__decide(handler(Err(e)))
            return
        }
    }
    const ops = ArmOps {
        done = { p: &u8 => (p as &ConnectArm(R, F)).wait.__fired() },
        cancels = true,
        withdraw = { p: &u8 => (p as &ConnectArm(R, F)).withdraw() },
        finish = { p: &u8, cancelled: bool => (p as &ConnectArm(R, F)).finish(cancelled) },
    }
    const arm = self.__wait(size_of(ConnectArm(R, F)), align_of(ConnectArm(R, F)), ops)
    const a = arm.__record as &ConnectArm(R, F)
    arm.__fill(ConnectArm(R, F) {
        wait = fd_wait(fd, Interest.Write),
        handler = move handler,
        out = self.__result,
    })
    a.wait.__arm()
}

// ConnectArm is a select's arm waiting for a connect to finish. It owns the socket until the arm
// wins.
type ConnectArm(R, F: fn(move Result(TcpStream, IoError)) R) = struct {
    wait: FdWait
    handler: F
    out: &Option(R)
}

fn withdraw(self: &ConnectArm($R, $F)) {
    self.wait.__disarm()
    os_close(self.wait.__fd)
}

fn finish(self: &ConnectArm($R, $F), cancelled: bool) {
    if cancelled {
        self.withdraw()
        leak(replace(self.out, Some(self.handler(Err(IoError.Cancelled)))))
        return
    }
    self.wait.__disarm()
    const outcome = connected(self.wait.__fd)
    leak(replace(self.out, Some(self.handler(outcome))))
}

// Starts connecting a new socket to `addr`, and returns the socket.
fn start_connect(addr: SocketAddr) Result(i32, IoError) {
    let r = raw(addr)
    let fd: i32 = -1
    const e = __flang_net_connect(r.family, r.bytes[0..16].ptr, r.port, &fd)
    if e != 0 {
        return Err(io_error_from_errno(e))
    }
    return Ok(fd)
}

// The stream that `fd` became once its connect finished, or why the connect failed, in which case
// `fd` is closed.
fn connected(fd: i32) Result(TcpStream, IoError) {
    const e = __flang_net_connect_error(fd)
    if e != 0 {
        os_close(fd)
        return Err(io_error_from_errno(e))
    }
    return Ok(TcpStream { __fd = fd })
}

// =============================================================================
// Streams
// =============================================================================

pub fn try_read(self: &TcpStream, buf: u8[]) Result(usize?, IoError) {
    return os_try_read(self.__fd, buf)
}

pub fn try_write(self: &TcpStream, data: u8[]) Result(usize?, IoError) {
    let n: usize = 0
    const e = __flang_net_send(self.__fd, data.ptr, data.len, &n)
    if e == PENDING {
        return Ok(null)
    }
    if e != 0 {
        return Err(io_error_from_errno(e))
    }
    return Ok(Some(n))
}

pub fn fd(self: &TcpStream) i32 {
    return self.__fd
}

// Tells the peer no more bytes are coming: its reads reach the end once it has read what was sent.
// Reading from this side still works.
pub fn shutdown_write(self: &TcpStream) Result((), IoError) {
    const e = __flang_net_shutdown_write(self.__fd)
    if e != 0 {
        return Err(io_error_from_errno(e))
    }
    return Ok(())
}

pub fn close(self: move TcpStream) {
    os_close(self.__fd)
    leak(self)
}

// Releasing a stream closes it.
pub fn deinit(self: move TcpStream) {
    self.close()
}

// =============================================================================
// Tests
// =============================================================================

fn __net_test_listener() TcpListener {
    return listen_tcp(parse_socket_addr("127.0.0.1:0").unwrap()).unwrap()
}

fn __net_test_v6(addr: SocketAddr) [u8; 16] {
    return addr match {
        V6(ip, _) => ip.octets
        V4(_, _) => panic("not IPv6")
    }
}

test "addresses parse in both families, and anything else is refused" {
    const v4 = parse_socket_addr("127.0.0.1:8080").unwrap()
    assert_true(v4 match { V4(ip, port) => ip.octets[0] == 127 and ip.octets[3] == 1
            and port == 8080, V6(_, _) => false }, "IPv4")
    const v6 = parse_socket_addr("[2001:db8::ff00:42:8329]:1").unwrap()
    assert_true(v6 match { V6(ip, port) => port == 1, V4(_, _) => false }, "IPv6")
    const o = __net_test_v6(v6)
    assert_true(o[0] == 0x20 and o[1] == 0x01 and o[2] == 0x0d and o[3] == 0xb8, "the head groups")
    assert_true(o[4] == 0 and o[9] == 0, "the gap is zeros")
    assert_true(o[10] == 0xff and o[13] == 0x42 and o[14] == 0x83
        and o[15] == 0x29, "the tail groups")
    const any = __net_test_v6(parse_socket_addr("[::]:80").unwrap())
    assert_true(any[0] == 0 and any[15] == 0, "all zeros")
    for bad in [
        "localhost:80",
        "1.2.3:80",
        "1.2.3.4",
        "1.2.3.256:80",
        "1.2.3.4:70000",
        "[::1]",
        "[1::2::3]:80",
        "[12345::]:80",
        "",
    ] {
        assert_true(parse_socket_addr(bad).is_err(), bad)
    }
}

test "a connection carries bytes both ways, and shutdown_write ends the peer's reads" {
    let listener = __net_test_listener()
    defer listener.close()
    const addr = listener.local_addr()
    concurrent {
        scope.launch {
            let conn = listener.accept().await().unwrap()
            let buf = [0u8; 64]
            loop {
                const n = conn.read(buf).await().unwrap()
                if n == 0 {
                    break
                }
                conn.write_all(buf[0..n]).await().unwrap()
            }
            conn.close()
        }
        let conn = connect_tcp(addr).await().unwrap()
        conn.write_all("hello".as_raw_bytes()).await().unwrap()
        conn.shutdown_write().unwrap()
        let reply = text(conn, Encoding.Utf8)
        const got = reply.read_all(64, context.allocator).await().unwrap()
        assert_true(got.view() == "hello", "the bytes came back")
        got.deinit()
        reply.close()
    }
}

test "accept and connect_tcp are select arms" {
    let listener = __net_test_listener()
    defer listener.close()
    const addr = listener.local_addr()
    concurrent {
        const idle: i32 = select {
            on(listener.accept()) { r =>
                r match {
                    Ok(c) => c.close()
                    Err(_) => {}
                }
                1
            }
            on(sleep(milliseconds(20))) { 2 }
        }
        assert_eq(idle, 2, "with no client the sleep wins")
        scope.launch {
            const linked = select {
                on(connect_tcp(addr)) { r => r }
                on(sleep(seconds(5))) { Err(IoError.Cancelled) }
            }
            linked.unwrap().close()
        }
        const took: i32 = select {
            on(listener.accept()) { r =>
                r match {
                    Ok(c) => c.close()
                    Err(_) => {}
                }
                1
            }
            on(sleep(seconds(5))) { 2 }
        }
        assert_eq(took, 1, "a client's connect wins")
    }
}

test "connecting where nothing listens is refused" {
    let listener = __net_test_listener()
    const addr = listener.local_addr()
    listener.close()
    const refused = connect_tcp(addr).await() match {
        Ok(c) => {
            c.close()
            false
        }
        Err(IoError.ConnectionRefused) => true
        Err(_) => false
    }
    assert_true(refused, "refused")
}

test "writing to a peer that has gone fails instead of ending the process" {
    let listener = __net_test_listener()
    defer listener.close()
    let client = connect_tcp(listener.local_addr()).await().unwrap()
    defer client.close()
    listener.accept().await().unwrap().close()
    let failed = false
    for _try in 0..200usize {
        client.write_all("x".as_raw_bytes()).await() match {
            Ok(_) => {}
            Err(IoError.BrokenPipe) => failed = true
            Err(IoError.ConnectionReset) => failed = true
            Err(_) => break
        }
        if failed {
            break
        }
        let _slept = sleep(milliseconds(1)).await()
    }
    assert_true(failed, "the write failed with a broken pipe or a reset")
}
