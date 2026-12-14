// std.io.internal.stream - the descriptor syscalls under byte streams.
//
// One read or write that never waits, a wait for readiness, and pipe creation. Reads, writes and
// pipes report `IoError`: the OS error number is sorted into a tag inside stream.c, the one place
// that knows each platform's numbers. A readiness wait cannot fail: a failure counts as ready, and
// the read or write that follows reports it.
//
// Nothing here is meant for application code: `std.io.stream` is the supported surface.

import std.io.types
import std.result

#foreign fn __flang_io_read(fd: i32, buf: &u8, len: usize, out_n: &usize) i32
#foreign fn __flang_io_write(fd: i32, buf: &u8, len: usize, out_n: &usize) i32
#foreign fn __flang_io_poll(fd: i32, writable: i32, timeout_ms: i32) i32
#foreign fn __flang_io_pipe(out_read: &i32, out_write: &i32) i32
#foreign fn __flang_io_close(fd: i32)
#foreign fn __flang_io_error_kind(errno: i32) i32
#foreign fn __flang_io_fs_errno(fs_error: i32) i32

// Reads once into `buf`: the count, 0 at the end, or null when nothing has arrived on a
// non-blocking descriptor.
pub fn os_try_read(fd: i32, buf: u8[]) Result(usize?, IoError) {
    let n: usize = 0
    return transfer(__flang_io_read(fd, buf.ptr, buf.len, &n), n)
}

// Writes once from `data`: the count taken, or null when a non-blocking descriptor has no room.
pub fn os_try_write(fd: i32, data: u8[]) Result(usize?, IoError) {
    let n: usize = 0
    return transfer(__flang_io_write(fd, data.ptr, data.len, &n), n)
}

// Blocks until a read of `fd` would not wait: data has arrived, the stream ended, or it failed.
pub fn os_wait_readable(fd: i32) {
    const _ready = __flang_io_poll(fd, 0, -1)
}

// Blocks until a write to `fd` would not wait: there is room, or it failed.
pub fn os_wait_writable(fd: i32) {
    const _ready = __flang_io_poll(fd, 1, -1)
}

// Whether a read of `fd` would not wait now.
pub fn os_readable_now(fd: i32) bool {
    return __flang_io_poll(fd, 0, 0) != 0
}

// Whether a write to `fd` would not wait now.
pub fn os_writable_now(fd: i32) bool {
    return __flang_io_poll(fd, 1, 0) != 0
}

// A pipe as its read and write descriptors, both non-blocking and closed on exec.
pub fn os_pipe() Result((i32, i32), IoError) {
    let r: i32 = -1
    let w: i32 = -1
    status(__flang_io_pipe(&r, &w))?
    return Ok((r, w))
}

pub fn os_close(fd: i32) {
    __flang_io_close(fd)
}

// The `IoError` for a failure the filesystem layer reported. A failure `IoError` has no tag for
// keeps an error number standing for it.
pub fn io_error_from_fs(e: FsError) IoError {
    return e match {
        NotFound => IoError.NotFound
        PermissionDenied => IoError.PermissionDenied
        NameTooLong => IoError.NameTooLong
        InvalidArgument => IoError.InvalidArgument
        AlreadyExists => IoError.AlreadyExists
        _ => IoError.Other(__flang_io_fs_errno(e as i32))
    }
}

fn transfer(rc: i32, n: usize) Result(usize?, IoError) {
    if rc == -1 {
        return Ok(null)
    }
    if rc != 0 {
        return Err(io_error_from_errno(rc))
    }
    return Ok(Some(n))
}

fn status(rc: i32) Result((), IoError) {
    if rc != 0 {
        return Err(io_error_from_errno(rc))
    }
    return Ok(())
}

// The `IoError` an OS error number stands for.
pub fn io_error_from_errno(errno: i32) IoError {
    return __flang_io_error_kind(errno) match {
        1 => IoError.NotFound
        2 => IoError.PermissionDenied
        3 => IoError.AlreadyExists
        4 => IoError.NameTooLong
        5 => IoError.AddrInUse
        6 => IoError.AddrNotAvailable
        8 => IoError.ConnectionRefused
        9 => IoError.ConnectionReset
        10 => IoError.BrokenPipe
        11 => IoError.InvalidArgument
        _ => IoError.Other(errno)
    }
}
