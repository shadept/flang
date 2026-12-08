/* std.io.internal.stream - the syscalls under byte streams.
 *
 * Read, write, wait and pipe on file descriptors. Every call that fails
 * returns the raw errno; `__flang_io_error_kind` sorts an errno into an
 * IoError tag, because errno values differ per platform.
 *
 * IoError tag assignments MUST match the `IoError` enum order in
 * std/io/types.f:
 *   0 = Cancelled           8 = ConnectionRefused
 *   1 = NotFound            9 = ConnectionReset
 *   2 = PermissionDenied   10 = BrokenPipe
 *   3 = AlreadyExists      11 = InvalidArgument
 *   4 = NameTooLong        12 = InvalidText
 *   5 = AddrInUse          13 = TooLarge
 *   6 = AddrNotAvailable   14 = UnexpectedEnd
 *   7 = InvalidAddress     15 = Other(errno)
 *
 * `__flang_io_fs_errno` gives an errno standing for an FsError tag that
 * IoError has no tag for (see std/io/types.f for the FsError order).
 *
 * Return conventions:
 *   __flang_io_read, __flang_io_write : 0 = OK (count in *out_n),
 *                                       -1 = would block, else errno
 *   __flang_io_pipe                   : 0 = OK, else errno
 *   __flang_io_poll                   : 1 = ready or the poll failed,
 *                                       0 = timed out (timeout_ms, -1 = none)
 *
 * On Windows descriptors are blocking: reads and writes never report
 * "would block", and a poll reports ready at once.
 */

#include <stddef.h>
#include <stdint.h>
#include <errno.h>

#define IO_WOULD_BLOCK (-1)

int32_t __flang_io_error_kind(int32_t e) {
    switch (e) {
        case ENOENT:        return 1;
        case EACCES:
        case EPERM:         return 2;
        case EEXIST:        return 3;
#ifdef ENAMETOOLONG
        case ENAMETOOLONG:  return 4;
#endif
#ifdef EADDRINUSE
        case EADDRINUSE:    return 5;
#endif
#ifdef EADDRNOTAVAIL
        case EADDRNOTAVAIL: return 6;
#endif
#ifdef ECONNREFUSED
        case ECONNREFUSED:  return 8;
#endif
#ifdef ECONNRESET
        case ECONNRESET:    return 9;
#endif
        case EPIPE:         return 10;
        case EINVAL:        return 11;
        default:            return 15;
    }
}

int32_t __flang_io_fs_errno(int32_t fs_error) {
    switch (fs_error) {
#ifdef ENOTDIR
        case 2:  return ENOTDIR;
#endif
#ifdef ENOSYS
        case 4:  return ENOSYS;
#endif
#ifdef ENOTEMPTY
        case 8:  return ENOTEMPTY;
#endif
        default: return EIO;
    }
}

#ifdef _WIN32

#include <io.h>
#include <fcntl.h>

int32_t __flang_io_read(int32_t fd, uint8_t* buf, size_t len, size_t* out_n) {
    unsigned int want = len > 0x7fffffff ? 0x7fffffff : (unsigned int)len;
    int n = _read(fd, buf, want);
    if (n < 0) return errno ? errno : EIO;
    *out_n = (size_t)n;
    return 0;
}

int32_t __flang_io_write(int32_t fd, const uint8_t* buf, size_t len, size_t* out_n) {
    unsigned int want = len > 0x7fffffff ? 0x7fffffff : (unsigned int)len;
    int n = _write(fd, buf, want);
    if (n < 0) return errno ? errno : EIO;
    *out_n = (size_t)n;
    return 0;
}

int32_t __flang_io_poll(int32_t fd, int32_t writable, int32_t timeout_ms) {
    (void)fd;
    (void)writable;
    (void)timeout_ms;
    return 1;
}

int32_t __flang_io_pipe(int32_t* out_read, int32_t* out_write) {
    int fds[2];
    if (_pipe(fds, 65536, _O_BINARY | _O_NOINHERIT) != 0) return errno ? errno : EIO;
    *out_read = fds[0];
    *out_write = fds[1];
    return 0;
}

void __flang_io_close(int32_t fd) {
    _close(fd);
}

#else

#include <fcntl.h>
#include <poll.h>
#include <unistd.h>

static int would_block(int e) {
    return e == EAGAIN || e == EWOULDBLOCK;
}

int32_t __flang_io_read(int32_t fd, uint8_t* buf, size_t len, size_t* out_n) {
    for (;;) {
        ssize_t n = read(fd, buf, len);
        if (n >= 0) {
            *out_n = (size_t)n;
            return 0;
        }
        if (errno == EINTR) continue;
        if (would_block(errno)) return IO_WOULD_BLOCK;
        return errno ? errno : EIO;
    }
}

int32_t __flang_io_write(int32_t fd, const uint8_t* buf, size_t len, size_t* out_n) {
    for (;;) {
        ssize_t n = write(fd, buf, len);
        if (n >= 0) {
            *out_n = (size_t)n;
            return 0;
        }
        if (errno == EINTR) continue;
        if (would_block(errno)) return IO_WOULD_BLOCK;
        return errno ? errno : EIO;
    }
}

/* Readiness includes hang-up and error: the next read or write then
 * reports the end or the error itself. A failed poll counts as ready for
 * the same reason. */
int32_t __flang_io_poll(int32_t fd, int32_t writable, int32_t timeout_ms) {
    struct pollfd p;
    p.fd = fd;
    p.events = writable ? POLLOUT : POLLIN;
    p.revents = 0;
    for (;;) {
        int n = poll(&p, 1, timeout_ms);
        if (n > 0) return 1;
        if (n == 0) return 0;
        if (errno == EINTR) continue;
        return 1;
    }
}

static int set_nonblock_cloexec(int fd) {
    int fl = fcntl(fd, F_GETFL);
    if (fl < 0 || fcntl(fd, F_SETFL, fl | O_NONBLOCK) < 0) return -1;
    int fd_fl = fcntl(fd, F_GETFD);
    if (fd_fl < 0 || fcntl(fd, F_SETFD, fd_fl | FD_CLOEXEC) < 0) return -1;
    return 0;
}

int32_t __flang_io_pipe(int32_t* out_read, int32_t* out_write) {
    int fds[2];
    if (pipe(fds) != 0) return errno ? errno : EIO;
    if (set_nonblock_cloexec(fds[0]) != 0 || set_nonblock_cloexec(fds[1]) != 0) {
        int e = errno ? errno : EIO;
        close(fds[0]);
        close(fds[1]);
        return e;
    }
    *out_read = fds[0];
    *out_write = fds[1];
    return 0;
}

void __flang_io_close(int32_t fd) {
    close(fd);
}

#endif
