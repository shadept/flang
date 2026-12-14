/* std.process — child process and pipe shim.
 *
 * ProcessError discriminants MUST match `ProcessError` in process.f:
 *   0 = NotFound
 *   1 = PermissionDenied
 *   2 = IOError
 *   3 = InvalidArgument
 *   (4 = Cancelled is reported by FLang only)
 *
 * Stdio modes (process.f's `Stdio` enum):
 *   0 = Inherit, 1 = Null, 2 = Pipe.
 *
 * spawn / wait / kill return 0 on success, 1 on error (code in *out_err).
 * try_wait returns 0 once the child has exited, -1 while it runs, 1 on error.
 * exit_fd returns a descriptor that becomes readable when the child exits
 * (a pidfd on Linux, a kqueue watching the pid on macOS), or -1 where there
 * is none; the caller closes it.
 *
 * POSIX only:
 * signal sends a signal to a pid and returns 0, or the error.
 * table fills `out` with every process and its parent, up to `cap` of them,
 * and returns how many there are, which may exceed `cap`.
 *
 * On POSIX the parent's pipe ends are non-blocking, and every pipe end is
 * closed on exec, so a child never inherits a sibling's pipe.
 */

/* glibc declares execvpe only under _GNU_SOURCE, and the define must
 * precede every libc include. Harmless on other libcs. */
#define _GNU_SOURCE

#include <stddef.h>
#include <stdint.h>
#include <string.h>
#include <stdlib.h>
#include <errno.h>

#define PROC_NOT_FOUND          0
#define PROC_PERMISSION_DENIED  1
#define PROC_IO_ERROR           2
#define PROC_INVALID_ARGUMENT   3

#define STDIO_INHERIT 0
#define STDIO_NULL    1
#define STDIO_PIPE    2

// NOT `R_OK` / `R_ERR`: POSIX <unistd.h> defines `R_OK` as 4 (the
// read-permission bit for `access()`), and it is included below by the
// platform branch. The system macro won, so every successful spawn returned
// 4, the caller read a non-zero status, and reported failure on a process
// that had in fact started.
#define PROC_R_OK  0
#define PROC_R_ERR 1
#define PROC_R_RUNNING (-1)

static int32_t proc_err_from_errno(int e) {
    switch (e) {
        case ENOENT: return PROC_NOT_FOUND;
        case EACCES:
        case EPERM:  return PROC_PERMISSION_DENIED;
        case EINVAL: return PROC_INVALID_ARGUMENT;
        default:     return PROC_IO_ERROR;
    }
}

/* `core.foreign.FString`: `len` bytes at `ptr`, not NUL-terminated. */
typedef struct {
    const char* ptr;
    size_t len;
} flang_fstring;

static void free_texts(char** v) {
    if (!v) return;
    for (size_t i = 0; v[i]; i++) free(v[i]);
    free(v);
}

/* A NUL-terminated copy of `s`, or NULL with *out_err set. A NUL inside the text has no C spelling,
 * so it is an invalid argument, never a silent truncation. */
static char* dup_text(flang_fstring s, int32_t* out_err) {
    if (s.len > 0 && memchr(s.ptr, '\0', s.len)) { *out_err = PROC_INVALID_ARGUMENT; return NULL; }
    char* out = (char*)malloc(s.len + 1);
    if (!out) { *out_err = PROC_IO_ERROR; return NULL; }
    if (s.len > 0) memcpy(out, s.ptr, s.len);
    out[s.len] = '\0';
    return out;
}

/* A NULL-terminated char** of copies of `texts`, or NULL with *out_err set. Release with free_texts. */
static char** materialize_texts(const flang_fstring* texts, size_t n, int32_t* out_err) {
    char** out = (char**)calloc(n + 1, sizeof(char*));
    if (!out) { *out_err = PROC_IO_ERROR; return NULL; }
    for (size_t i = 0; i < n; i++) {
        out[i] = dup_text(texts[i], out_err);
        if (!out[i]) { free_texts(out); return NULL; }
    }
    return out;
}

/* Copies of everything spawn hands the OS, made before any process exists. 0 on success; on failure
 * *out_err is set and nothing is left to free. */
static int materialize_spawn(
    const flang_fstring* argv, size_t argc,
    const flang_fstring* envp, size_t envc,
    flang_fstring cwd, int32_t has_cwd,
    char*** argv_z, char*** envp_z, char** cwd_z,
    int32_t* out_err
) {
    *argv_z = materialize_texts(argv, argc, out_err);
    *envp_z = *argv_z ? materialize_texts(envp, envc, out_err) : NULL;
    *cwd_z = NULL;
    int ok = *argv_z && *envp_z;
    if (ok && has_cwd) {
        *cwd_z = dup_text(cwd, out_err);
        ok = *cwd_z != NULL;
    }
    if (ok) return 0;
    free_texts(*argv_z);
    free_texts(*envp_z);
    *argv_z = NULL;
    *envp_z = NULL;
    return -1;
}

#ifdef _WIN32

#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <io.h>
#include <fcntl.h>
/* The C name is deprecated in the MSVC CRT, which only ships the underscored one. */
#define strdup _strdup

extern char** environ;

static int32_t proc_err_from_win32(DWORD e) {
    switch (e) {
        case ERROR_FILE_NOT_FOUND:
        case ERROR_PATH_NOT_FOUND:
            return PROC_NOT_FOUND;
        case ERROR_ACCESS_DENIED:
            return PROC_PERMISSION_DENIED;
        case ERROR_INVALID_PARAMETER:
            return PROC_INVALID_ARGUMENT;
        default:
            return PROC_IO_ERROR;
    }
}

/* Append a CreateProcess-quoted form of `arg` to `out`. Follows the parsing
 * rules used by MSVCRT and most CRTs: backslashes only need doubling when
 * they immediately precede a quote. */
static int append_quoted(char** out, size_t* out_len, size_t* out_cap, const char* arg) {
    size_t need = strlen(arg) * 2 + 3;
    if (*out_len + need + 1 > *out_cap) {
        size_t cap = (*out_cap == 0) ? 64 : *out_cap * 2;
        while (cap < *out_len + need + 1) cap *= 2;
        char* p = (char*)realloc(*out, cap);
        if (!p) return -1;
        *out = p; *out_cap = cap;
    }
    char* dst = *out + *out_len;
    int needs_quotes = (*arg == '\0') || strpbrk(arg, " \t\n\v\"") != NULL;
    if (needs_quotes) *dst++ = '"';

    size_t backslashes = 0;
    for (const char* s = arg; *s; s++) {
        if (*s == '\\') {
            backslashes++;
        } else if (*s == '"') {
            for (size_t i = 0; i < 2 * backslashes + 1; i++) *dst++ = '\\';
            *dst++ = '"';
            backslashes = 0;
        } else {
            for (size_t i = 0; i < backslashes; i++) *dst++ = '\\';
            backslashes = 0;
            *dst++ = *s;
        }
    }
    if (needs_quotes) {
        for (size_t i = 0; i < 2 * backslashes; i++) *dst++ = '\\';
        *dst++ = '"';
    } else {
        for (size_t i = 0; i < backslashes; i++) *dst++ = '\\';
    }
    *out_len = dst - *out;
    (*out)[*out_len] = '\0';
    return 0;
}

static char* build_command_line(char** argv) {
    char* out = NULL;
    size_t len = 0, cap = 0;
    for (size_t i = 0; argv[i]; i++) {
        if (i > 0) {
            if (len + 2 > cap) {
                cap = cap == 0 ? 64 : cap * 2;
                out = (char*)realloc(out, cap);
                if (!out) return NULL;
            }
            out[len++] = ' ';
            out[len] = '\0';
        }
        if (append_quoted(&out, &len, &cap, argv[i]) != 0) {
            free(out);
            return NULL;
        }
    }
    return out ? out : strdup("");
}

/* Build an env block: "K1=V1\0K2=V2\0\0" */
static char* build_env_block(char** envp, size_t envc, size_t* out_len) {
    if (envc == 0) {
        /* CreateProcess requires "\0\0" for an empty env block. */
        char* b = (char*)malloc(2);
        if (!b) return NULL;
        b[0] = '\0'; b[1] = '\0';
        *out_len = 2;
        return b;
    }
    size_t total = 1; /* trailing NUL */
    for (size_t i = 0; i < envc; i++) total += strlen(envp[i]) + 1;
    char* b = (char*)malloc(total);
    if (!b) return NULL;
    size_t pos = 0;
    for (size_t i = 0; i < envc; i++) {
        size_t n = strlen(envp[i]);
        memcpy(b + pos, envp[i], n);
        b[pos + n] = '\0';
        pos += n + 1;
    }
    b[pos] = '\0';
    *out_len = pos + 1;
    return b;
}

static int make_pipe_pair(HANDLE* read_h, HANDLE* write_h, int read_inheritable, int write_inheritable) {
    SECURITY_ATTRIBUTES sa = {0};
    sa.nLength = sizeof(sa);
    sa.bInheritHandle = TRUE;
    if (!CreatePipe(read_h, write_h, &sa, 0)) return -1;
    /* Only the end the child should inherit stays inheritable. */
    SetHandleInformation(read_inheritable ? *write_h : *read_h, HANDLE_FLAG_INHERIT, 0);
    return 0;
}

int __flang_proc_spawn(
    const flang_fstring* argv, size_t argc,
    const flang_fstring* envp, size_t envc,
    flang_fstring cwd, int32_t has_cwd,
    int32_t stdin_mode, int32_t stdout_mode, int32_t stderr_mode,
    uintptr_t* out_handle,
    int32_t* out_stdin_fd, int32_t* out_stdout_fd, int32_t* out_stderr_fd,
    int32_t* out_err
) {
    *out_handle = 0;
    *out_stdin_fd = -1; *out_stdout_fd = -1; *out_stderr_fd = -1;
    if (argc == 0) { *out_err = PROC_INVALID_ARGUMENT; return PROC_R_ERR; }

    char** argv_z;
    char** envp_z;
    char* cwd_z;
    if (materialize_spawn(argv, argc, envp, envc, cwd, has_cwd, &argv_z, &envp_z, &cwd_z, out_err) != 0) {
        return PROC_R_ERR;
    }

    /* argv[0] is the program; Windows pulls it from the command line. */
    char* cmdline = build_command_line(argv_z);
    size_t env_len = 0;
    char* env_block = build_env_block(envp_z, envc, &env_len);
    if (!cmdline || !env_block) {
        free_texts(argv_z); free_texts(envp_z); free(cwd_z); free(cmdline); free(env_block);
        *out_err = PROC_IO_ERROR; return PROC_R_ERR;
    }

    HANDLE child_stdin_r = NULL, child_stdin_w = NULL;
    HANDLE child_stdout_r = NULL, child_stdout_w = NULL;
    HANDLE child_stderr_r = NULL, child_stderr_w = NULL;
    /* Track each NUL handle separately. CreateProcess inherits but does not
     * take ownership — the parent must close all three on success and on
     * failure. Sharing a single tracking variable used to leak the stdout
     * and stderr NUL handles when their modes were STDIO_NULL. */
    HANDLE null_in_h = INVALID_HANDLE_VALUE;
    HANDLE null_out_h = INVALID_HANDLE_VALUE;
    HANDLE null_err_h = INVALID_HANDLE_VALUE;

    HANDLE in_h = INVALID_HANDLE_VALUE;
    HANDLE out_h = INVALID_HANDLE_VALUE;
    HANDLE err_h = INVALID_HANDLE_VALUE;

    SECURITY_ATTRIBUTES sa_inherit = {0};
    sa_inherit.nLength = sizeof(sa_inherit);
    sa_inherit.bInheritHandle = TRUE;

    int rc = PROC_R_OK;

    switch (stdin_mode) {
        case STDIO_INHERIT: in_h = GetStdHandle(STD_INPUT_HANDLE); break;
        case STDIO_NULL:
            null_in_h = CreateFileA("NUL", GENERIC_READ, FILE_SHARE_READ, &sa_inherit, OPEN_EXISTING, 0, NULL);
            in_h = null_in_h;
            break;
        case STDIO_PIPE:
            if (make_pipe_pair(&child_stdin_r, &child_stdin_w, 1, 0) != 0) goto fail_pipe;
            in_h = child_stdin_r;
            break;
    }
    switch (stdout_mode) {
        case STDIO_INHERIT: out_h = GetStdHandle(STD_OUTPUT_HANDLE); break;
        case STDIO_NULL:
            null_out_h = CreateFileA("NUL", GENERIC_WRITE, FILE_SHARE_WRITE, &sa_inherit, OPEN_EXISTING, 0, NULL);
            out_h = null_out_h;
            break;
        case STDIO_PIPE:
            if (make_pipe_pair(&child_stdout_r, &child_stdout_w, 0, 1) != 0) goto fail_pipe;
            out_h = child_stdout_w;
            break;
    }
    switch (stderr_mode) {
        case STDIO_INHERIT: err_h = GetStdHandle(STD_ERROR_HANDLE); break;
        case STDIO_NULL:
            null_err_h = CreateFileA("NUL", GENERIC_WRITE, FILE_SHARE_WRITE, &sa_inherit, OPEN_EXISTING, 0, NULL);
            err_h = null_err_h;
            break;
        case STDIO_PIPE:
            if (make_pipe_pair(&child_stderr_r, &child_stderr_w, 0, 1) != 0) goto fail_pipe;
            err_h = child_stderr_w;
            break;
    }

    STARTUPINFOA si = {0};
    si.cb = sizeof(si);
    si.dwFlags = STARTF_USESTDHANDLES;
    si.hStdInput = in_h;
    si.hStdOutput = out_h;
    si.hStdError = err_h;

    PROCESS_INFORMATION pi = {0};
    BOOL ok = CreateProcessA(
        NULL,                    /* lpApplicationName — let argv[0] do the work via search */
        cmdline,
        NULL, NULL,
        TRUE,
        0,
        env_block,
        cwd_z,
        &si,
        &pi
    );
    if (!ok) {
        *out_err = proc_err_from_win32(GetLastError());
        rc = PROC_R_ERR;
        goto cleanup;
    }

    CloseHandle(pi.hThread);
    *out_handle = (uintptr_t)pi.hProcess;

    /* Convert our pipe ends to CRT fds for read/write reuse. */
    if (stdin_mode == STDIO_PIPE) {
        *out_stdin_fd = _open_osfhandle((intptr_t)child_stdin_w, 0);
        child_stdin_w = NULL;
    }
    if (stdout_mode == STDIO_PIPE) {
        *out_stdout_fd = _open_osfhandle((intptr_t)child_stdout_r, _O_RDONLY);
        child_stdout_r = NULL;
    }
    if (stderr_mode == STDIO_PIPE) {
        *out_stderr_fd = _open_osfhandle((intptr_t)child_stderr_r, _O_RDONLY);
        child_stderr_r = NULL;
    }

cleanup:
    /* Close the child-side ends of any pipes we created. */
    if (child_stdin_r) CloseHandle(child_stdin_r);
    if (child_stdout_w) CloseHandle(child_stdout_w);
    if (child_stderr_w) CloseHandle(child_stderr_w);
    /* Close other ends that were left over (only on failure paths). */
    if (child_stdin_w && rc != PROC_R_OK) CloseHandle(child_stdin_w);
    if (child_stdout_r && rc != PROC_R_OK) CloseHandle(child_stdout_r);
    if (child_stderr_r && rc != PROC_R_OK) CloseHandle(child_stderr_r);
    if (null_in_h != INVALID_HANDLE_VALUE) CloseHandle(null_in_h);
    if (null_out_h != INVALID_HANDLE_VALUE) CloseHandle(null_out_h);
    if (null_err_h != INVALID_HANDLE_VALUE) CloseHandle(null_err_h);
    free_texts(argv_z); free_texts(envp_z); free(cwd_z); free(cmdline); free(env_block);
    return rc;

fail_pipe:
    *out_err = PROC_IO_ERROR;
    rc = PROC_R_ERR;
    goto cleanup;
}

int __flang_proc_wait(uintptr_t handle, int32_t* out_exit, int32_t* out_err) {
    HANDLE h = (HANDLE)handle;
    DWORD r = WaitForSingleObject(h, INFINITE);
    if (r != WAIT_OBJECT_0) {
        *out_err = proc_err_from_win32(GetLastError());
        return PROC_R_ERR;
    }
    DWORD code = 0;
    if (!GetExitCodeProcess(h, &code)) {
        *out_err = proc_err_from_win32(GetLastError());
        return PROC_R_ERR;
    }
    *out_exit = (int32_t)code;
    return PROC_R_OK;
}

int __flang_proc_kill(uintptr_t handle, int32_t* out_err) {
    if (!TerminateProcess((HANDLE)handle, 1)) {
        *out_err = proc_err_from_win32(GetLastError());
        return PROC_R_ERR;
    }
    return PROC_R_OK;
}

void __flang_proc_release(uintptr_t handle) {
    CloseHandle((HANDLE)handle);
}

int __flang_proc_try_wait(uintptr_t handle, int32_t* out_exit, int32_t* out_err) {
    HANDLE h = (HANDLE)handle;
    DWORD r = WaitForSingleObject(h, 0);
    if (r == WAIT_TIMEOUT) return PROC_R_RUNNING;
    if (r != WAIT_OBJECT_0) {
        *out_err = proc_err_from_win32(GetLastError());
        return PROC_R_ERR;
    }
    DWORD code = 0;
    if (!GetExitCodeProcess(h, &code)) {
        *out_err = proc_err_from_win32(GetLastError());
        return PROC_R_ERR;
    }
    *out_exit = (int32_t)code;
    return PROC_R_OK;
}

int32_t __flang_proc_exit_fd(uintptr_t handle) {
    (void)handle;
    return -1;
}

void __flang_proc_close_fd(int32_t fd) {
    if (fd >= 0) _close(fd);
}

size_t __flang_proc_env_count(void) {
    size_t n = 0;
    if (!environ) return 0;
    while (environ[n]) n++;
    return n;
}

const char* __flang_proc_env_at(size_t i) {
    if (!environ) return NULL;
    for (size_t k = 0; k <= i; k++) {
        if (!environ[k]) return NULL;
        if (k == i) return environ[k];
    }
    return NULL;
}

#else  /* POSIX */

#include <unistd.h>
#include <fcntl.h>
#include <sys/wait.h>
#include <sys/types.h>
#include <signal.h>
#include <spawn.h>

extern char** environ;

/* dup2 clears close-on-exec on the copy; a pipe end already at its target
 * keeps the flag, so clear it by hand. */
static int dup_to_fd(int src, int target) {
    if (src == target) return fcntl(src, F_SETFD, 0);
    if (dup2(src, target) < 0) return -1;
    close(src);
    return 0;
}

/* Marks both ends close-on-exec and the parent's end non-blocking. */
static int open_pipe(int fds[2], int parent_end) {
    if (pipe(fds) < 0) return -1;
    if (fcntl(fds[0], F_SETFD, FD_CLOEXEC) < 0 || fcntl(fds[1], F_SETFD, FD_CLOEXEC) < 0) return -1;
    int flags = fcntl(fds[parent_end], F_GETFL);
    if (flags < 0 || fcntl(fds[parent_end], F_SETFL, flags | O_NONBLOCK) < 0) return -1;
    return 0;
}

/* A program run from here starts with every signal at its default action and
 * none blocked: exec keeps ignored dispositions and the blocked mask, and the
 * parent may have changed both by waiting on signals. */
static void reset_signals(void) {
    struct sigaction dfl = {0};
    dfl.sa_handler = SIG_DFL;
    for (int s = 1; s < NSIG; s++) sigaction(s, &dfl, 0);
    sigset_t none;
    sigemptyset(&none);
    sigprocmask(SIG_SETMASK, &none, 0);
}

/* Reports why the child cannot run the program, then ends it. The parent
 * reads the errno from the status pipe, whose write end exec closes. */
static void child_failed(int status_fd) {
    int e = errno;
    ssize_t _w = write(status_fd, &e, sizeof e);
    (void)_w;
    _exit(127);
}

/* Waits until the child has exec'd or reported why it could not: the errno,
 * or 0 once exec closed the pipe. */
static int read_child_status(int status_fd) {
    int e = 0;
    for (;;) {
        ssize_t n = read(status_fd, &e, sizeof e);
        if (n < 0 && errno == EINTR) continue;
        return n == (ssize_t)sizeof e ? e : 0;
    }
}

static int32_t exit_code_of(int status) {
    if (WIFEXITED(status)) return WEXITSTATUS(status);
    if (WIFSIGNALED(status)) return 128 + WTERMSIG(status);
    return -1;
}

int __flang_proc_spawn(
    const flang_fstring* argv, size_t argc,
    const flang_fstring* envp, size_t envc,
    flang_fstring cwd, int32_t has_cwd,
    int32_t stdin_mode, int32_t stdout_mode, int32_t stderr_mode,
    uintptr_t* out_handle,
    int32_t* out_stdin_fd, int32_t* out_stdout_fd, int32_t* out_stderr_fd,
    int32_t* out_err
) {
    *out_handle = 0;
    *out_stdin_fd = -1; *out_stdout_fd = -1; *out_stderr_fd = -1;
    if (argc == 0) { *out_err = PROC_INVALID_ARGUMENT; return PROC_R_ERR; }

    char** argv_z;
    char** envp_z;
    char* cwd_z;
    if (materialize_spawn(argv, argc, envp, envc, cwd, has_cwd, &argv_z, &envp_z, &cwd_z, out_err) != 0) {
        return PROC_R_ERR;
    }

    int stdin_pipe[2] = {-1, -1};
    int stdout_pipe[2] = {-1, -1};
    int stderr_pipe[2] = {-1, -1};
    int status_pipe[2] = {-1, -1};

    if (pipe(status_pipe) < 0
        || fcntl(status_pipe[0], F_SETFD, FD_CLOEXEC) < 0
        || fcntl(status_pipe[1], F_SETFD, FD_CLOEXEC) < 0) goto fail_pipe;
    if (stdin_mode == STDIO_PIPE && open_pipe(stdin_pipe, 1) < 0) goto fail_pipe;
    if (stdout_mode == STDIO_PIPE && open_pipe(stdout_pipe, 0) < 0) goto fail_pipe;
    if (stderr_mode == STDIO_PIPE && open_pipe(stderr_pipe, 0) < 0) goto fail_pipe;

    pid_t pid = fork();
    if (pid < 0) {
        *out_err = proc_err_from_errno(errno);
        goto fail_close_all;
    }

    if (pid == 0) {
        /* Child */
        close(status_pipe[0]);
        reset_signals();
        if (cwd_z && chdir(cwd_z) != 0) child_failed(status_pipe[1]);

        int devnull = -1;
        if (stdin_mode == STDIO_NULL || stdout_mode == STDIO_NULL || stderr_mode == STDIO_NULL) {
            devnull = open("/dev/null", O_RDWR);
            if (devnull < 0) child_failed(status_pipe[1]);
        }

        switch (stdin_mode) {
            case STDIO_PIPE:
                close(stdin_pipe[1]);
                if (dup_to_fd(stdin_pipe[0], 0) < 0) child_failed(status_pipe[1]);
                break;
            case STDIO_NULL:
                if (dup2(devnull, 0) < 0) child_failed(status_pipe[1]);
                break;
        }
        switch (stdout_mode) {
            case STDIO_PIPE:
                close(stdout_pipe[0]);
                if (dup_to_fd(stdout_pipe[1], 1) < 0) child_failed(status_pipe[1]);
                break;
            case STDIO_NULL:
                if (dup2(devnull, 1) < 0) child_failed(status_pipe[1]);
                break;
        }
        switch (stderr_mode) {
            case STDIO_PIPE:
                close(stderr_pipe[0]);
                if (dup_to_fd(stderr_pipe[1], 2) < 0) child_failed(status_pipe[1]);
                break;
            case STDIO_NULL:
                if (dup2(devnull, 2) < 0) child_failed(status_pipe[1]);
                break;
        }
        if (devnull >= 0) close(devnull);

        /* execvpe is a glibc extension. On macOS / BSD we point `environ` at
         * our envp before calling execvp — safe because we are in the
         * post-fork child and nothing else in this process will read environ
         * before the exec. */
#if defined(__linux__) && defined(__GLIBC__)
        execvpe(argv_z[0], argv_z, envp_z);
#else
        environ = envp_z;
        execvp(argv_z[0], argv_z);
#endif
        child_failed(status_pipe[1]);
    }

    /* Parent */
    close(status_pipe[1]); status_pipe[1] = -1;
    int exec_errno = read_child_status(status_pipe[0]);
    close(status_pipe[0]); status_pipe[0] = -1;
    if (exec_errno != 0) {
        while (waitpid(pid, NULL, 0) < 0 && errno == EINTR) {}
        *out_err = proc_err_from_errno(exec_errno);
        goto fail_close_all;
    }
    if (stdin_mode == STDIO_PIPE) {
        close(stdin_pipe[0]); stdin_pipe[0] = -1;
        *out_stdin_fd = stdin_pipe[1]; stdin_pipe[1] = -1;
    }
    if (stdout_mode == STDIO_PIPE) {
        close(stdout_pipe[1]); stdout_pipe[1] = -1;
        *out_stdout_fd = stdout_pipe[0]; stdout_pipe[0] = -1;
    }
    if (stderr_mode == STDIO_PIPE) {
        close(stderr_pipe[1]); stderr_pipe[1] = -1;
        *out_stderr_fd = stderr_pipe[0]; stderr_pipe[0] = -1;
    }
    *out_handle = (uintptr_t)pid;
    free_texts(argv_z); free_texts(envp_z); free(cwd_z);
    return PROC_R_OK;

fail_pipe:
    *out_err = PROC_IO_ERROR;
fail_close_all:
    if (stdin_pipe[0] >= 0) close(stdin_pipe[0]);
    if (stdin_pipe[1] >= 0) close(stdin_pipe[1]);
    if (stdout_pipe[0] >= 0) close(stdout_pipe[0]);
    if (stdout_pipe[1] >= 0) close(stdout_pipe[1]);
    if (stderr_pipe[0] >= 0) close(stderr_pipe[0]);
    if (stderr_pipe[1] >= 0) close(stderr_pipe[1]);
    if (status_pipe[0] >= 0) close(status_pipe[0]);
    if (status_pipe[1] >= 0) close(status_pipe[1]);
    free_texts(argv_z); free_texts(envp_z); free(cwd_z);
    return PROC_R_ERR;
}

int __flang_proc_wait(uintptr_t handle, int32_t* out_exit, int32_t* out_err) {
    pid_t pid = (pid_t)handle;
    int status = 0;
    for (;;) {
        pid_t r = waitpid(pid, &status, 0);
        if (r == pid) break;
        if (r < 0 && errno == EINTR) continue;
        if (r < 0) {
            *out_err = proc_err_from_errno(errno);
            return PROC_R_ERR;
        }
    }
    *out_exit = exit_code_of(status);
    return PROC_R_OK;
}

int __flang_proc_try_wait(uintptr_t handle, int32_t* out_exit, int32_t* out_err) {
    pid_t pid = (pid_t)handle;
    int status = 0;
    for (;;) {
        pid_t r = waitpid(pid, &status, WNOHANG);
        if (r == 0) return PROC_R_RUNNING;
        if (r == pid) break;
        if (r < 0 && errno == EINTR) continue;
        *out_err = proc_err_from_errno(errno);
        return PROC_R_ERR;
    }
    *out_exit = exit_code_of(status);
    return PROC_R_OK;
}

#if defined(__linux__)
#include <sys/syscall.h>

int32_t __flang_proc_exit_fd(uintptr_t handle) {
#ifdef SYS_pidfd_open
    long fd = syscall(SYS_pidfd_open, (pid_t)handle, 0);
    return fd < 0 ? -1 : (int32_t)fd;
#else
    (void)handle;
    return -1;
#endif
}

#elif defined(__APPLE__) || defined(__FreeBSD__) || defined(__NetBSD__) || defined(__OpenBSD__)
#include <sys/event.h>

/* A child that is already a zombie cannot be watched (ESRCH): the caller
 * then reaps it with a blocking wait, which returns at once. */
int32_t __flang_proc_exit_fd(uintptr_t handle) {
    int kq = kqueue();
    if (kq < 0) return -1;
    fcntl(kq, F_SETFD, FD_CLOEXEC);
    struct kevent ev;
    EV_SET(&ev, (pid_t)handle, EVFILT_PROC, EV_ADD | EV_ONESHOT, NOTE_EXIT, 0, 0);
    if (kevent(kq, &ev, 1, 0, 0, 0) < 0) {
        close(kq);
        return -1;
    }
    return kq;
}

#else

int32_t __flang_proc_exit_fd(uintptr_t handle) {
    (void)handle;
    return -1;
}

#endif

int32_t __flang_proc_signal(int32_t pid, int32_t signo) {
    return kill((pid_t)pid, signo) == 0 ? 0 : proc_err_from_errno(errno);
}

typedef struct {
    int32_t pid;
    int32_t parent;
} proc_entry;

#if defined(__linux__)
#include <dirent.h>
#include <stdio.h>

int32_t __flang_proc_table(proc_entry* out, int32_t cap) {
    DIR* d = opendir("/proc");
    if (!d) return 0;
    int32_t n = 0;
    struct dirent* e;
    while ((e = readdir(d)) != NULL) {
        char* end;
        long pid = strtol(e->d_name, &end, 10);
        if (*end != 0 || pid <= 0) continue;
        char path[64];
        snprintf(path, sizeof path, "/proc/%ld/stat", pid);
        int fd = open(path, O_RDONLY | O_CLOEXEC);
        if (fd < 0) continue;
        char buf[256];
        ssize_t len = read(fd, buf, sizeof buf - 1);
        close(fd);
        if (len <= 0) continue;
        buf[len] = 0;
        /* "pid (comm) state ppid ...": comm may hold spaces and parentheses,
         * so the fields resume after the last ')'. */
        char* p = strrchr(buf, ')');
        int parent;
        if (!p || sscanf(p + 1, " %*c %d", &parent) != 1) continue;
        if (n < cap) {
            out[n].pid = (int32_t)pid;
            out[n].parent = parent;
        }
        n++;
    }
    closedir(d);
    return n;
}

#elif defined(__APPLE__)
#include <libproc.h>

int32_t __flang_proc_table(proc_entry* out, int32_t cap) {
    int need = proc_listpids(PROC_ALL_PIDS, 0, NULL, 0) / (int)sizeof(pid_t);
    if (need > cap) return need;
    pid_t* pids = malloc((size_t)cap * sizeof(pid_t));
    if (!pids) return 0;
    int got = proc_listpids(PROC_ALL_PIDS, 0, pids, cap * (int)sizeof(pid_t)) / (int)sizeof(pid_t);
    int32_t n = 0;
    for (int i = 0; i < got; i++) {
        struct proc_bsdinfo info;
        if (pids[i] <= 0) continue;
        if (proc_pidinfo(pids[i], PROC_PIDTBSDINFO, 0, &info, sizeof info) != sizeof info) continue;
        out[n].pid = pids[i];
        out[n].parent = (int32_t)info.pbi_ppid;
        n++;
    }
    free(pids);
    return n;
}

#else

int32_t __flang_proc_table(proc_entry* out, int32_t cap) {
    (void)out;
    (void)cap;
    return 0;
}

#endif

void __flang_proc_release(uintptr_t handle) {
    (void)handle;
    /* Nothing to free on POSIX — wait() reaps the zombie. */
}

void __flang_proc_close_fd(int32_t fd) {
    if (fd >= 0) close(fd);
}

size_t __flang_proc_env_count(void) {
    size_t n = 0;
    if (!environ) return 0;
    while (environ[n]) n++;
    return n;
}

const char* __flang_proc_env_at(size_t i) {
    if (!environ) return NULL;
    for (size_t k = 0; k <= i; k++) {
        if (!environ[k]) return NULL;
        if (k == i) return environ[k];
    }
    return NULL;
}

#endif
