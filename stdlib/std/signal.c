/* std.signal - one descriptor per waited-on signal, readable while an arrival
 * is pending.
 *
 * Linux: the signal is blocked and read through a signalfd. macOS: the signal
 * is ignored and recorded by a kqueue of its own holding EVFILT_SIGNAL, which
 * records arrivals of an ignored signal too. Either way the kernel keeps one
 * pending arrival until it is consumed.
 *
 * Return conventions:
 *   __flang_signal_wait    : takes the signal from its default action, and
 *                            returns its descriptor, or -errno
 *   __flang_signal_consume : consumes the pending arrival, if any
 *
 * Windows has no signals here yet: opening reports ENOSYS.
 */

#include <stdint.h>
#include <errno.h>

#if defined(_WIN32)

int32_t __flang_signal_wait(int32_t signo) {
    (void)signo;
    return -ENOSYS;
}

void __flang_signal_consume(int32_t fd) {
    (void)fd;
}

#else

#include <signal.h>
#include <unistd.h>
#include <fcntl.h>

#if defined(__linux__)

#include <sys/signalfd.h>

/* Blocks the signal in the calling thread only: a thread started before the
 * signal is opened still takes the default action. */
int32_t __flang_signal_wait(int32_t signo) {
    sigset_t set;
    sigemptyset(&set);
    sigaddset(&set, signo);
    if (sigprocmask(SIG_BLOCK, &set, 0) != 0) return -errno;
    int fd = signalfd(-1, &set, SFD_NONBLOCK | SFD_CLOEXEC);
    return fd < 0 ? -errno : fd;
}

void __flang_signal_consume(int32_t fd) {
    struct signalfd_siginfo info;
    /* A signal can be pending for the process and for the calling thread at
     * once, one arrival each, so read until the descriptor is empty. */
    while (read(fd, &info, sizeof info) > 0) {
    }
}

#else

#include <sys/types.h>
#include <sys/event.h>
#include <sys/time.h>

int32_t __flang_signal_wait(int32_t signo) {
    int fd = kqueue();
    if (fd < 0) return -errno;
    fcntl(fd, F_SETFD, FD_CLOEXEC);
    struct kevent ev;
    EV_SET(&ev, signo, EVFILT_SIGNAL, EV_ADD | EV_CLEAR, 0, 0, 0);
    if (kevent(fd, &ev, 1, 0, 0, 0) < 0 || signal(signo, SIG_IGN) == SIG_ERR) {
        int err = errno;
        close(fd);
        return -err;
    }
    return fd;
}

void __flang_signal_consume(int32_t fd) {
    struct kevent ev;
    struct timespec zero = {0, 0};
    /* The queue holds one event for its signal, and retrieving it once
     * resets it. */
    kevent(fd, 0, 0, &ev, 1, &zero);
}

#endif
#endif
