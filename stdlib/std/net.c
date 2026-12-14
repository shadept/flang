/* std.net - TCP socket syscalls.
 *
 * An address crosses as a family (4 or 6), its 4 or 16 bytes in network
 * order, and a port in host order. Every socket is non-blocking and closed
 * on exec, and none raises SIGPIPE: a write to a closed peer fails with
 * EPIPE.
 *
 * A Unix socket path crosses as its bytes and length, not NUL-terminated.
 *
 * Return conventions: 0 = OK, -1 = would block (accept, send), else errno.
 * connect returns 0 once the connect has started, with *out_fd set: the
 * socket turns writable when it finishes, and connect_error then returns
 * the errno it ended with, or 0.
 * local_addr fills its outputs and returns 0, or errno.
 */

#include <stddef.h>
#include <stdint.h>
#include <string.h>
#include <errno.h>

#define NET_PENDING (-1)

#ifdef _WIN32

int32_t __flang_net_listen(int32_t family, const uint8_t* bytes, uint16_t port, int32_t backlog, int32_t* out_fd) {
    (void)family; (void)bytes; (void)port; (void)backlog; (void)out_fd;
    return ENOSYS;
}
int32_t __flang_net_accept(int32_t fd, int32_t* out_fd) {
    (void)fd; (void)out_fd;
    return ENOSYS;
}
int32_t __flang_net_connect(int32_t family, const uint8_t* bytes, uint16_t port, int32_t* out_fd) {
    (void)family; (void)bytes; (void)port; (void)out_fd;
    return ENOSYS;
}
int32_t __flang_net_connect_error(int32_t fd) {
    (void)fd;
    return ENOSYS;
}
int32_t __flang_net_listen_unix(const uint8_t* path, size_t len, int32_t backlog, int32_t* out_fd) {
    (void)path; (void)len; (void)backlog; (void)out_fd;
    return ENOSYS;
}
int32_t __flang_net_connect_unix(const uint8_t* path, size_t len, int32_t* out_fd) {
    (void)path; (void)len; (void)out_fd;
    return ENOSYS;
}
int32_t __flang_net_send(int32_t fd, const uint8_t* buf, size_t len, size_t* out_n) {
    (void)fd; (void)buf; (void)len; (void)out_n;
    return ENOSYS;
}
int32_t __flang_net_shutdown_write(int32_t fd) {
    (void)fd;
    return ENOSYS;
}
int32_t __flang_net_local_addr(int32_t fd, int32_t* out_family, uint8_t* out_bytes, uint16_t* out_port) {
    (void)fd; (void)out_family; (void)out_bytes; (void)out_port;
    return ENOSYS;
}

#else

#include <fcntl.h>
#include <unistd.h>
#include <netinet/in.h>
#include <sys/socket.h>
#include <sys/un.h>

#ifndef MSG_NOSIGNAL
#define MSG_NOSIGNAL 0
#endif

static socklen_t to_sockaddr(int32_t family, const uint8_t* bytes, uint16_t port, struct sockaddr_storage* out) {
    memset(out, 0, sizeof *out);
    if (family == 4) {
        struct sockaddr_in* a = (struct sockaddr_in*)out;
        a->sin_family = AF_INET;
        a->sin_port = htons(port);
        memcpy(&a->sin_addr, bytes, 4);
        return sizeof *a;
    }
    struct sockaddr_in6* a = (struct sockaddr_in6*)out;
    a->sin6_family = AF_INET6;
    a->sin6_port = htons(port);
    memcpy(&a->sin6_addr, bytes, 16);
    return sizeof *a;
}

/* Non-blocking, closed on exec, and on systems without MSG_NOSIGNAL kept
 * from raising SIGPIPE by its own option. */
static int prepare(int fd) {
    int fl = fcntl(fd, F_GETFL);
    if (fl < 0 || fcntl(fd, F_SETFL, fl | O_NONBLOCK) < 0) return -1;
    if (fcntl(fd, F_SETFD, FD_CLOEXEC) < 0) return -1;
#ifdef SO_NOSIGPIPE
    int on = 1;
    if (setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, sizeof on) < 0) return -1;
#endif
    return 0;
}

static int new_socket(int domain) {
    int fd = socket(domain, SOCK_STREAM, 0);
    if (fd < 0) return -1;
    if (prepare(fd) != 0) {
        int e = errno;
        close(fd);
        errno = e;
        return -1;
    }
    return fd;
}

static int32_t bind_and_listen(int fd, const struct sockaddr* sa, socklen_t len, int32_t backlog, int32_t* out_fd) {
    if (bind(fd, sa, len) < 0 || listen(fd, backlog) < 0) {
        int e = errno;
        close(fd);
        return e;
    }
    *out_fd = fd;
    return 0;
}

int32_t __flang_net_listen(int32_t family, const uint8_t* bytes, uint16_t port, int32_t backlog, int32_t* out_fd) {
    struct sockaddr_storage sa;
    socklen_t len = to_sockaddr(family, bytes, port, &sa);
    int fd = new_socket(family == 4 ? AF_INET : AF_INET6);
    if (fd < 0) return errno;
    int on = 1;
    if (setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, sizeof on) < 0) {
        int e = errno;
        close(fd);
        return e;
    }
    return bind_and_listen(fd, (struct sockaddr*)&sa, len, backlog, out_fd);
}

/* A path that does not fit, or that holds a NUL, cannot name a socket. */
static int32_t to_sockaddr_un(const uint8_t* path, size_t len, struct sockaddr_un* out) {
    memset(out, 0, sizeof *out);
    if (len >= sizeof out->sun_path) return ENAMETOOLONG;
    if (memchr(path, 0, len) != NULL) return EINVAL;
    out->sun_family = AF_UNIX;
    memcpy(out->sun_path, path, len);
    return 0;
}

int32_t __flang_net_listen_unix(const uint8_t* path, size_t len, int32_t backlog, int32_t* out_fd) {
    struct sockaddr_un sa;
    int32_t e = to_sockaddr_un(path, len, &sa);
    if (e != 0) return e;
    int fd = new_socket(AF_UNIX);
    if (fd < 0) return errno;
    return bind_and_listen(fd, (struct sockaddr*)&sa, sizeof sa, backlog, out_fd);
}

int32_t __flang_net_connect_unix(const uint8_t* path, size_t len, int32_t* out_fd) {
    struct sockaddr_un sa;
    int32_t e = to_sockaddr_un(path, len, &sa);
    if (e != 0) return e;
    int fd = new_socket(AF_UNIX);
    if (fd < 0) return errno;
    if (connect(fd, (struct sockaddr*)&sa, sizeof sa) == 0 || errno == EINPROGRESS || errno == EINTR) {
        *out_fd = fd;
        return 0;
    }
    e = errno;
    close(fd);
    return e;
}

/* A connection the peer reset before it was taken is skipped, as if none
 * had arrived. */
int32_t __flang_net_accept(int32_t fd, int32_t* out_fd) {
    for (;;) {
        int c = accept(fd, NULL, NULL);
        if (c >= 0) {
            if (prepare(c) != 0) {
                int e = errno;
                close(c);
                return e;
            }
            *out_fd = c;
            return 0;
        }
        if (errno == EINTR) continue;
        if (errno == EAGAIN || errno == EWOULDBLOCK || errno == ECONNABORTED) return NET_PENDING;
        return errno;
    }
}

int32_t __flang_net_connect(int32_t family, const uint8_t* bytes, uint16_t port, int32_t* out_fd) {
    struct sockaddr_storage sa;
    socklen_t len = to_sockaddr(family, bytes, port, &sa);
    int fd = new_socket(family == 4 ? AF_INET : AF_INET6);
    if (fd < 0) return errno;
    if (connect(fd, (struct sockaddr*)&sa, len) == 0 || errno == EINPROGRESS || errno == EINTR) {
        *out_fd = fd;
        return 0;
    }
    int e = errno;
    close(fd);
    return e;
}

int32_t __flang_net_connect_error(int32_t fd) {
    int err = 0;
    socklen_t len = sizeof err;
    if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &len) < 0) return errno;
    return err;
}

int32_t __flang_net_send(int32_t fd, const uint8_t* buf, size_t len, size_t* out_n) {
    for (;;) {
        ssize_t n = send(fd, buf, len, MSG_NOSIGNAL);
        if (n >= 0) {
            *out_n = (size_t)n;
            return 0;
        }
        if (errno == EINTR) continue;
        if (errno == EAGAIN || errno == EWOULDBLOCK) return NET_PENDING;
        return errno;
    }
}

int32_t __flang_net_shutdown_write(int32_t fd) {
    return shutdown(fd, SHUT_WR) == 0 ? 0 : errno;
}

int32_t __flang_net_local_addr(int32_t fd, int32_t* out_family, uint8_t* out_bytes, uint16_t* out_port) {
    struct sockaddr_storage sa;
    socklen_t len = sizeof sa;
    if (getsockname(fd, (struct sockaddr*)&sa, &len) < 0) return errno;
    if (sa.ss_family == AF_INET) {
        struct sockaddr_in* a = (struct sockaddr_in*)&sa;
        *out_family = 4;
        memcpy(out_bytes, &a->sin_addr, 4);
        *out_port = ntohs(a->sin_port);
        return 0;
    }
    struct sockaddr_in6* a = (struct sockaddr_in6*)&sa;
    *out_family = 6;
    memcpy(out_bytes, &a->sin6_addr, 16);
    *out_port = ntohs(a->sin6_port);
    return 0;
}

#endif
