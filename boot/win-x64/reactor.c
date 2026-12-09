/* std.runtime.reactor - the readiness syscalls under the reactor.
 *
 * kqueue on macOS and the BSDs, epoll on Linux. Interest is one-shot: a
 * descriptor reports once per arming, then stays quiet until armed again.
 *
 * Interest masks: bit 0 = readable, bit 1 = writable. Arming sets the
 * descriptor's interest to exactly the mask given; on epoll that replaces
 * the previous interest, on kqueue it adds a filter per bit.
 *
 * Return conventions:
 *   __flang_reactor_create : the reactor descriptor, or -errno
 *   __flang_reactor_arm    : 0 = OK, else errno
 *   __flang_reactor_wait   : events written (>= 0, 0 when interrupted),
 *                            or -errno
 *   __flang_reactor_sleep  : blocks the thread for the whole interval
 *
 * Windows has no reactor: every wait there blocks, and these report ENOSYS.
 */

#include <stdint.h>
#include <errno.h>

#if defined(_WIN32)

#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <windows.h>

void __flang_reactor_sleep(int64_t ns) {
    Sleep((DWORD)((ns + 999999) / 1000000));
}

int32_t __flang_reactor_create(void) {
    return -ENOSYS;
}

int32_t __flang_reactor_arm(int32_t rfd, int32_t fd, int32_t mask) {
    (void)rfd; (void)fd; (void)mask;
    return ENOSYS;
}

int32_t __flang_reactor_wait(int32_t rfd, int64_t timeout_ns, int32_t* fds, int32_t* masks, int32_t cap) {
    (void)rfd; (void)timeout_ns; (void)fds; (void)masks; (void)cap;
    return -ENOSYS;
}

#else

#include <time.h>

void __flang_reactor_sleep(int64_t ns) {
    struct timespec ts;
    struct timespec left;
    ts.tv_sec = (time_t)(ns / 1000000000);
    ts.tv_nsec = (long)(ns % 1000000000);
    while (nanosleep(&ts, &left) != 0 && errno == EINTR) {
        ts = left;
    }
}

#endif

#if defined(_WIN32)
#elif defined(__linux__)

#include <sys/epoll.h>

int32_t __flang_reactor_create(void) {
    int fd = epoll_create1(EPOLL_CLOEXEC);
    return fd < 0 ? -(errno ? errno : EIO) : fd;
}

int32_t __flang_reactor_arm(int32_t rfd, int32_t fd, int32_t mask) {
    struct epoll_event ev;
    ev.events = EPOLLONESHOT | ((mask & 1) ? EPOLLIN : 0) | ((mask & 2) ? EPOLLOUT : 0);
    ev.data.u64 = 0;
    ev.data.fd = fd;
    if (epoll_ctl(rfd, EPOLL_CTL_MOD, fd, &ev) == 0) return 0;
    if (errno != ENOENT) return errno ? errno : EIO;
    if (epoll_ctl(rfd, EPOLL_CTL_ADD, fd, &ev) == 0) return 0;
    return errno ? errno : EIO;
}

/* epoll counts milliseconds: round up, so a deadline under a millisecond
 * away sleeps instead of spinning. */
int32_t __flang_reactor_wait(int32_t rfd, int64_t timeout_ns, int32_t* fds, int32_t* masks, int32_t cap) {
    struct epoll_event evs[64];
    int max = cap < 64 ? cap : 64;
    int ms = timeout_ns < 0 ? -1 : (int)((timeout_ns + 999999) / 1000000);
    int n = epoll_wait(rfd, evs, max, ms);
    if (n < 0) return errno == EINTR ? 0 : -(errno ? errno : EIO);
    for (int i = 0; i < n; i++) {
        uint32_t e = evs[i].events;
        fds[i] = evs[i].data.fd;
        masks[i] = (e & (EPOLLERR | EPOLLHUP)) ? 3 : ((e & EPOLLIN) ? 1 : 0) | ((e & EPOLLOUT) ? 2 : 0);
    }
    return n;
}

#else

#include <sys/types.h>
#include <sys/event.h>
#include <sys/time.h>
#include <fcntl.h>
#include <unistd.h>

int32_t __flang_reactor_create(void) {
    int fd = kqueue();
    if (fd < 0) return -(errno ? errno : EIO);
    fcntl(fd, F_SETFD, FD_CLOEXEC);
    return fd;
}

int32_t __flang_reactor_arm(int32_t rfd, int32_t fd, int32_t mask) {
    struct kevent ch[2];
    int n = 0;
    if (mask & 1) {
        EV_SET(&ch[n], fd, EVFILT_READ, EV_ADD | EV_ONESHOT, 0, 0, 0);
        n++;
    }
    if (mask & 2) {
        EV_SET(&ch[n], fd, EVFILT_WRITE, EV_ADD | EV_ONESHOT, 0, 0, 0);
        n++;
    }
    if (n == 0) return 0;
    if (kevent(rfd, ch, n, 0, 0, 0) < 0) return errno ? errno : EIO;
    return 0;
}

int32_t __flang_reactor_wait(int32_t rfd, int64_t timeout_ns, int32_t* fds, int32_t* masks, int32_t cap) {
    struct kevent evs[64];
    int max = cap < 64 ? cap : 64;
    struct timespec ts;
    struct timespec* tp = 0;
    if (timeout_ns >= 0) {
        ts.tv_sec = (time_t)(timeout_ns / 1000000000);
        ts.tv_nsec = (long)(timeout_ns % 1000000000);
        tp = &ts;
    }
    int n = kevent(rfd, 0, 0, evs, max, tp);
    if (n < 0) return errno == EINTR ? 0 : -(errno ? errno : EIO);
    for (int i = 0; i < n; i++) {
        fds[i] = (int32_t)evs[i].ident;
        if (evs[i].flags & EV_ERROR) {
            masks[i] = 3;
        } else {
            masks[i] = evs[i].filter == EVFILT_READ ? 1 : (evs[i].filter == EVFILT_WRITE ? 2 : 0);
        }
    }
    return n;
}

#endif
