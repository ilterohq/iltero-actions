#!/usr/bin/env python3
"""Run an infrastructure-as-code (IaC) tool with limited access to the job's other processes, then stop every process it left running.

Usage: run_guarded.py COUNT NAME... COMMAND ARG...

COUNT is the number of environment variable names that follow. The command gets only those variables. The remaining
arguments are the command. The command runs in its own session. Every process that the command, a plugin or any
process they start leaves running is handed to this process, which stops each one when the command exits.

The command and everything it starts run under Landlock, a security feature of the Linux kernel, to limit their access
to the memory, environment variables and open files of the job's other processes. They also run with no_new_privs, so a
program such as sudo cannot raise their privileges. When the runner does not support Landlock, the helper stops before
it starts the command.

Exits with the command's exit code, or 128 plus the signal number when a signal stopped it. Exits with 127 when the
command could not start, and with 1 when a process left running could not be stopped.
"""

from __future__ import annotations

import ctypes
import errno
import os
import signal
import struct
import sys
import time
from pathlib import Path
from typing import NoReturn

# The Linux prctl option that hands this process every process its descendants leave running.
PR_SET_CHILD_SUBREAPER = 36
# The Linux prctl option that stops a process, and all it starts, from gaining privileges.
PR_SET_NO_NEW_PRIVS = 38
# The Linux prctl options that read and remove a capability, one of the parts root's power is divided into, from those
# a new program can get.
PR_CAPBSET_READ = 23
PR_CAPBSET_DROP = 24
# CAP_SYS_ADMIN and CAP_PERFMON, which the command does not get, also when it runs as root.
DROPPED_CAPABILITIES = (21, 38)
# Landlock's system calls. Their numbers are the same on x86-64 and ARM64.
SYS_LANDLOCK_CREATE_RULESET = 444
SYS_LANDLOCK_ADD_RULE = 445
SYS_LANDLOCK_RESTRICT_SELF = 446
LANDLOCK_CREATE_RULESET_VERSION = 1
LANDLOCK_RULE_PATH_BENEATH = 1
# The first Landlock version that can allow moving and linking files between folders. Earlier ones always forbid it.
LANDLOCK_MIN_VERSION = 2
# Landlock's names for creating a block device, and for moving or linking a file to another folder.
LANDLOCK_ACCESS_FS_MAKE_BLOCK = 1 << 11
LANDLOCK_ACCESS_FS_REFER = 1 << 13
# The exit code a shell gives a command it could not start.
COMMAND_NOT_STARTED_CODE = 127
# Signals passed on to the command, so a cancelled job lets it stop cleanly.
FORWARDED_SIGNALS = {signal.SIGINT, signal.SIGTERM}
# Signals Python ignores at startup. The command and the programs it starts get the system's defaults back.
SIGNALS_PYTHON_IGNORES = (signal.SIGPIPE, signal.SIGXFSZ)
# How long the helper keeps stopping processes left running before it gives up and fails the step.
STOP_DEADLINE_SECONDS = 30
# The pause between two rounds of stopping processes left running.
STOP_ROUND_PAUSE_SECONDS = 0.05


# The messages start with "Error:", not with GitHub's error command: the actions show this helper's output with workflow
# commands turned off.
def fail(message: str) -> NoReturn:
    print(f"Error: {message}", file=sys.stderr)
    sys.exit(1)


def receive_left_behind() -> None:
    """Have the kernel hand this process every process its descendants leave running."""
    if not sys.platform.startswith("linux"):
        fail("The infrastructure-as-code (IaC) tool runs only on a Linux runner.")
    libc = ctypes.CDLL(None, use_errno=True)
    if libc.prctl(PR_SET_CHILD_SUBREAPER, 1, 0, 0, 0) != 0:
        fail(f"The action could not prepare to stop the processes the infrastructure-as-code (IaC) tool leaves running: {os.strerror(ctypes.get_errno())}.")


def raise_last_error() -> NoReturn:
    """Raise the error of the last call to the C library."""
    raise OSError(ctypes.get_errno(), os.strerror(ctypes.get_errno()))


def system_call(number: int, *arguments: object) -> int:
    """Make a Linux system call and return its result. Raises OSError when it fails."""
    libc = ctypes.CDLL(None, use_errno=True)
    libc.syscall.restype = ctypes.c_long
    result = libc.syscall(ctypes.c_long(number), *arguments)
    if result < 0:
        raise_last_error()
    return result


def separation_rules() -> int:
    """Return the Landlock rules to start the command under, as an open file descriptor.

    Landlock limits the access of a process under any rules to the processes that are not under them. It needs at least one
    file rule, so these name two kinds of access and allow both everywhere: the command reads and writes files as
    before. Landlock also refuses mounting file systems.
    """
    try:
        version = system_call(SYS_LANDLOCK_CREATE_RULESET, None, ctypes.c_size_t(0), ctypes.c_uint32(LANDLOCK_CREATE_RULESET_VERSION))
    except OSError:
        version = 0
    if version < LANDLOCK_MIN_VERSION:
        fail(
            "This runner cannot limit the infrastructure-as-code (IaC) tool's access to the job's other processes. "
            "Use a runner with Linux 5.19 or later and Landlock, a security feature of the Linux kernel, turned on."
        )
    access = LANDLOCK_ACCESS_FS_MAKE_BLOCK | LANDLOCK_ACCESS_FS_REFER
    try:
        handled = struct.pack("=Q", access)
        rules = system_call(SYS_LANDLOCK_CREATE_RULESET, handled, ctypes.c_size_t(len(handled)), ctypes.c_uint32(0))
        root = os.open("/", os.O_PATH | os.O_CLOEXEC)
        allowed = struct.pack("=Qi", access, root)
        system_call(SYS_LANDLOCK_ADD_RULE, ctypes.c_int(rules), ctypes.c_int(LANDLOCK_RULE_PATH_BENEATH), allowed, ctypes.c_uint32(0))
        os.close(root)
    except OSError as error:
        fail(f"The action could not set up Landlock, a security feature of the Linux kernel, for the infrastructure-as-code (IaC) tool: {error.strerror}.")
    return rules


def inheritable_capabilities() -> int:
    """Return the capabilities this process passes on to a new program, one bit for each."""
    status = Path("/proc/self/status").read_text()
    return int(status.split("CapInh:", 1)[1].split()[0], 16)


def separate(rules: int) -> None:
    """Put this process, and all it starts, under RULES for good. Raises OSError when it cannot."""
    libc = ctypes.CDLL(None, use_errno=True)
    for capability in DROPPED_CAPABILITIES:
        # Only root can drop a capability. For any other user, no_new_privs below keeps programs from gaining one.
        available = libc.prctl(PR_CAPBSET_READ, capability, 0, 0, 0) == 1
        if available and libc.prctl(PR_CAPBSET_DROP, capability, 0, 0, 0) != 0 and os.geteuid() == 0:
            raise_last_error()
    if any(inheritable_capabilities() >> capability & 1 for capability in DROPPED_CAPABILITIES):
        raise OSError(errno.EPERM, "the job gives its programs the Linux capability CAP_SYS_ADMIN or CAP_PERFMON. Run the job without it")
    if libc.prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) != 0:
        raise_last_error()
    system_call(SYS_LANDLOCK_RESTRICT_SELF, ctypes.c_int(rules), ctypes.c_uint32(0))


def start(command: list[str], environment: dict[str, str], rules: int) -> int:
    """Start COMMAND in its own session, under RULES, and return its process ID. Called with the forwarded signals blocked."""
    pid = os.fork()
    if pid != 0:
        return pid
    try:
        for number in (*FORWARDED_SIGNALS, *SIGNALS_PYTHON_IGNORES):
            signal.signal(number, signal.SIG_DFL)
        signal.pthread_sigmask(signal.SIG_UNBLOCK, FORWARDED_SIGNALS)
        os.setsid()
        try:
            separate(rules)
        except OSError as error:
            print(f"Error: The infrastructure-as-code (IaC) tool did not start, because the action could not limit its access to the job's other processes: {error.strerror}.", file=sys.stderr)
            os._exit(COMMAND_NOT_STARTED_CODE)
        os.execve(command[0], command, environment)
    except OSError as error:
        print(f"Error: The infrastructure-as-code (IaC) tool could not start: {error.strerror}.", file=sys.stderr)
    except BaseException:  # noqa: BLE001 - the forked child must never return into the parent's code.
        print("Error: The infrastructure-as-code (IaC) tool could not start.", file=sys.stderr)
    os._exit(COMMAND_NOT_STARTED_CODE)


def children() -> list[int]:
    """Return the process IDs of this process's children."""
    found: list[int] = []
    for task in Path("/proc/self/task").iterdir():
        try:
            found.extend(int(pid) for pid in (task / "children").read_text().split())
        except OSError:
            continue
    return found


def stop_left_behind() -> bool:
    """Stop every process left running, until none is left or the deadline passes. Return True when none is left."""
    deadline = time.monotonic() + STOP_DEADLINE_SECONDS
    while time.monotonic() < deadline:
        for pid in children():
            try:
                os.kill(pid, signal.SIGKILL)
            except OSError:
                pass
        try:
            while os.waitpid(-1, os.WNOHANG)[0] != 0:
                pass
        except ChildProcessError:
            return True
        time.sleep(STOP_ROUND_PAUSE_SECONDS)
    return False


def main() -> None:
    count = int(sys.argv[1])
    names, command = sys.argv[2 : 2 + count], sys.argv[2 + count :]
    if not command:
        fail("run_guarded.py needs a command after the variable names.")
    environment = {name: os.environ[name] for name in names if name in os.environ}
    receive_left_behind()
    rules = separation_rules()
    signal.pthread_sigmask(signal.SIG_BLOCK, FORWARDED_SIGNALS)
    pid = start(command, environment, rules)
    os.close(rules)

    def forward(number: int, _frame: object) -> None:
        try:
            os.kill(pid, number)
        except OSError:
            pass

    for number in FORWARDED_SIGNALS:
        signal.signal(number, forward)
    signal.pthread_sigmask(signal.SIG_UNBLOCK, FORWARDED_SIGNALS)
    # Waits without reaping, so the command's process ID cannot be reused before its group is stopped. Every other
    # process left running is a child of this one by the time the command's own children are stopped.
    os.waitid(os.P_PID, pid, os.WEXITED | os.WNOWAIT)
    for number in FORWARDED_SIGNALS:
        signal.signal(number, signal.SIG_IGN)
    try:
        os.killpg(pid, signal.SIGKILL)
    except OSError:
        pass
    _, status = os.waitpid(pid, 0)
    if not stop_left_behind():
        fail(
            "The infrastructure-as-code (IaC) tool ended, but the action could not stop some processes it left running within "
            f"{STOP_DEADLINE_SECONDS} seconds. The action counts the command as failed."
        )
    code = os.waitstatus_to_exitcode(status)
    sys.exit(code if code >= 0 else 128 - code)


if __name__ == "__main__":
    main()
