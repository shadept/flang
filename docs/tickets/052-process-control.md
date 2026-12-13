---
type: stdlib
created: 2026-12-13
linear: SH-168
requires: [RFC-049]
relates: [RFC-005]
---

# RFC-052: Process control: portable signals, subprocesses as units, and stats

## Summary

Three additions to `std.process` and the reactor, each with one meaning on every platform:

| Piece | What it is |
| --- | --- |
| `Signal` | Interrupt, Terminate and Hangup, mapped onto POSIX signals and Windows console events. `wait_signal(s)` (RFC-049) waits for one. |
| `PosixSignal` | The POSIX signals with no Windows meaning, declared only where they exist. Using one on Windows fails to compile. |
| A `Child` is a unit | `terminate`, `kill` and `stats` act on the subprocess and everything it started, never on one pid. |
| `stats` | Resident memory and CPU time of the whole unit. |

The rule behind the platform split: what has one meaning everywhere gets one portable API; what
exists on some platforms only is declared under `#if` on those platforms, so code that uses it on
another fails with an undefined name. There is no runtime "unsupported" outcome.

## Motivation

A process supervisor in the style of pm2 is the driving example: it starts long-running commands,
restarts them with backoff when they crash, stops them gracefully, reports their memory and CPU,
and shuts down cleanly when asked. Today the stdlib cannot write one:

- A program cannot react to Ctrl-C or SIGTERM: either ends it at once, with no deferred calls run.
- `Child.kill()` sends SIGKILL to one pid. A command run through `sh -c` leaves its real work
  running, and nothing can ask a child to stop before killing it.
- There is no way to read a child's memory or CPU.

Each of these differs by platform, and a program should not need to know how.

## 1. Signals

### 1.1 Portable signals

```flang
pub type Signal = enum { Interrupt, Terminate, Hangup }

pub fn wait_signal(s: Signal) SignalOp   // .await(): Result((), Cancelled); a select arm
```

| Signal | Meaning | POSIX | Windows |
| --- | --- | --- | --- |
| `Interrupt` | The user asked to stop, from the keyboard | SIGINT | CTRL_C_EVENT |
| `Terminate` | Another process asked this one to stop | SIGTERM | CTRL_BREAK_EVENT, CTRL_SHUTDOWN_EVENT |
| `Hangup` | The terminal or session went away | SIGHUP | CTRL_CLOSE_EVENT, CTRL_LOGOFF_EVENT |

CTRL_BREAK_EVENT maps to `Terminate`, not `Interrupt`, because it is what `terminate` (§2.2) sends
on Windows: a FLang child sees `Terminate` from its supervisor on every platform.

On Windows, after CTRL_CLOSE_EVENT the OS ends the process about five seconds later whatever it
does. A `Hangup` handler there has that long.

### 1.2 POSIX-only signals

```flang
#if platform.os != "windows" {
    pub type PosixSignal = enum { Quit, User1, User2, WindowChange }

    pub fn wait_signal(s: PosixSignal) SignalOp
}
```

SIGQUIT, SIGUSR1, SIGUSR2 and SIGWINCH. SIGCHLD is left out: process exit already has its own
operation (`child.await()`), and a second path to the same event would race it. A portable
terminal-resize event belongs in `std.terminal`, where Windows reports it as console input.

No Linux-only or macOS-only signal is worth having today; one would follow the same pattern under
`#if platform.os == "linux"`.

### 1.3 Semantics

- **Taking over.** The first `wait_signal` for a signal takes it over for the rest of the process: its
  default action (usually ending the process) no longer happens.
- **Delivery.** An arrival completes every wait parked on that signal. An arrival with no wait
  parked is kept, and completes the next wait. Arrivals between two waits count as one.
- **Children start clean.** A spawned child starts with every signal at its default disposition
  and none blocked, whatever the parent took over. POSIX inherits blocked masks and ignored
  dispositions across `exec`, so the child resets both between `fork` and `exec`.
- **Mechanism.** kqueue `EVFILT_SIGNAL` on macOS and `signalfd` on Linux, as RFC-049 §2 says, with
  the signal blocked from default delivery from the first wait. On Windows a console control
  handler records the event and wakes the waiter; with no Windows reactor yet (RFC-049, decision
  4), `.await()` there blocks the thread.

## 2. A subprocess is a unit

### 2.1 What the unit is

The unit is the child and every process it starts, transitively. Every operation on a `Child`
targets the unit. No API exposes whether the platform tracks it as a tree, a group or a job.

The exit status is the direct child's: `child.await()` completes when the child exits, as today.

### 2.2 Stopping

```flang
pub fn terminate(self: &Child) Result((), ProcessError)   // ask the unit to stop
pub fn kill(self: &Child) Result((), ProcessError)        // end the unit now (exists; widens to the unit)
```

- `terminate` asks every process of the unit to stop, and returns without waiting. A FLang child
  sees it as `Signal.Terminate`.
- `kill` ends every process of the unit. Releasing a `Child` that still runs kills the unit, as it
  kills the child today.
- Both do nothing once the child has exited.
- A graceful stop is `terminate`, then `with_timeout(grace) { child.await() }`, then `kill`. It
  stays in the caller until a second program needs it.

### 2.3 Mechanism

**Windows.** The child is created suspended, assigned to a new Job Object, then resumed, so nothing
it starts escapes the job. `kill` is `TerminateJobObject`. `terminate` sends CTRL_BREAK_EVENT to the
child's process group, so the child is created with `CREATE_NEW_PROCESS_GROUP`. That event reaches
console programs only; a GUI program ignores it and is killed when the caller's grace period ends.

**POSIX.** The child stays in its parent's process group, so a Ctrl-C at the terminal still reaches
the whole unit, as it does today. The unit is found by walking descendants by parent pid: `/proc` on
Linux, `proc_listpids` and `proc_pidinfo` on macOS.

- `terminate` takes a snapshot of the unit and sends SIGTERM to each member.
- `kill` stops every member with SIGSTOP, takes a fresh snapshot to catch processes forked
  meanwhile, repeats until no new member appears, then sends SIGKILL to all of them. A stopped
  process cannot fork, so the loop ends.

**POSIX ceilings.** A member that daemonizes (double fork, reparent to init) leaves the unit by
design and is not reached. Members that outlive the direct child are reparented the moment it
exits and are not reached by anything after that. Linux cgroups or a child subreaper would close
both gaps; they are Linux-only and out of scope.

## 3. Stats

```flang
pub type ProcessStats = struct {
    members: u32             // processes in the unit
    memory: u64              // resident bytes, summed over the unit
    cpu_time: Duration       // user plus system time, summed over the unit
    threads: u32             // threads, summed over the unit
    open_handles: u32?       // with StatExtra.OpenHandles, else null
    footprint: u64?          // with StatExtra.Footprint, else null
}

pub type StatExtra = enum { OpenHandles, Footprint }
#enum_set(StatExtra)

pub fn stats(self: &Child) Result(ProcessStats, ProcessError)
pub fn stats(self: &Child, extra: StatExtraSet) Result(ProcessStats, ProcessError)
```

```flang
const s = child.stats()?                                         // the always-filled fields
const s = child.stats(StatExtra.OpenHandles | StatExtra.Footprint)?
```

- **Cost decides what is asked for.** Every call walks the unit, and the always-filled fields come
  from the same per-member read the walk already makes, so they cost nothing more. A field that
  needs another read per member is a `StatExtra`, filled only when requested and null otherwise.
  A new costly field is a new `StatExtra` variant and a new optional field.
- `footprint` is the private memory resident in RAM, summed over the unit: what the unit alone
  holds. `memory` counts a page shared by several members once per member, so forked workers
  sharing code and copy-on-write heap report several times their real use there.
- `open_handles` counts open descriptors on POSIX (files, pipes and sockets alike) and kernel
  handles on Windows: the number a leak check watches, not a count of files.
- Every field covers the members alive at the call. When a member exits, its CPU time leaves the
  sum, so `cpu_time` can go down between two calls.
- CPU usage is the change in `cpu_time` over the elapsed wall time, computed by the caller. The OS
  reports cumulative time, not a percentage.
- Returns an error once the child has exited.

Sources:

| Platform | Members | Memory, CPU time, threads (one read per member) | Open handles (one more per member) | Footprint |
| --- | --- | --- | --- | --- |
| Linux | descendant walk over `/proc` | `/proc/<pid>/stat`: rss, utime plus stime, num_threads | entries of `/proc/<pid>/fd` | `/proc/<pid>/smaps_rollup` private clean plus private dirty; the kernel walks the page tables, slow on a large process |
| macOS | descendant walk over `proc_listpids` | `proc_pidinfo` task info: resident size, user plus system time, thread count | `proc_pidinfo` descriptor list | `proc_pid_rusage` physical footprint, one more call per member |
| Windows | the job's process list, with thread counts from one process snapshot | `GetProcessMemoryInfo` working set, `GetProcessTimes` | `GetProcessHandleCount` | private working set from the same process snapshot |

macOS reports task times in Mach time units, converted with `mach_timebase_info`.
macOS's physical footprint also counts the unit's compressed pages, which the other two platforms
leave out: on macOS a compressed page still belongs to the process, so it is part of what it holds.

On Windows the job's own accounting is not used: it includes members that have exited, which would
make the two platforms disagree.

On POSIX each call scans every process on the machine. That is fine at the rate a status display
polls; it is not meant for a hot loop.

Left out:

- **IO bytes.** No counter means the same thing everywhere: Linux and macOS count storage reads
  and writes, Windows counts every transfer, pipes and network included.
- **Peak memory.** The sum of each member's peak is not the unit's peak, and the OS keeps no
  peak for a tree.

## 4. Phases

1. **Signals on POSIX.** `Signal`, `PosixSignal`, `wait_signal` and the clean child start (§1).
   Lands on macOS and Linux with colocated tests: a child shell signals its parent, and a child
   confirms it starts with defaults.
2. **Units and stats on POSIX.** `terminate`, the widened `kill`, `stats` (§2, §3). Tests use
   `sh -c` commands that start grandchildren. `StatExtraSet` needs `#enum_set` (SH-178).
3. **Windows.** Console control events, Job Objects and Windows stats, with the same tests.
4. **The supervisor example**, after RFC-049 phase 3 provides its control channel.

## 5. Open questions

1. **Windows Ctrl-C.** `CREATE_NEW_PROCESS_GROUP` disables CTRL_C_EVENT in the child, so terminal
   Ctrl-C would not reach a supervised unit directly on Windows. Should a FLang program re-enable
   it at startup, or should the parent pass it on?
2. **Parent crash.** A Job Object with kill-on-close would end the unit when its parent dies
   abruptly; POSIX has no equivalent. This RFC leaves it off so both platforms behave the same.

## 6. Out of scope

- Sending signals to arbitrary pids or to the current process.
- Process stats for the current process or for processes the program did not spawn.
- Resource limits (CPU, memory caps) on a unit.
- Linux cgroups.
- An explicit process-group API (`child.group()`) for callers that want group semantics, such as
  reaching members that outlive the direct child. The unit stays in its parent's group here.
