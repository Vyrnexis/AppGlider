"""Find and force close the processes started from an app's AppImages."""

import contextlib
import errno
import os
import select
import signal
import time
from pathlib import Path


def running(path: Path) -> bool:
    # The exe link already holds the kernel's resolved path, so read it rather than
    # resolving it: resolve() walks every part of the path and made this take seconds.
    target = os.fsencode(path.resolve())
    uid = os.getuid()
    for process in Path("/proc").iterdir():
        if not process.name.isdigit():
            continue
        try:
            if process.stat().st_uid != uid:
                continue
            with contextlib.suppress(OSError):
                if os.fsencode(os.readlink(process / "exe")) == target:
                    return True
            with (process / "environ").open("rb") as source:
                environment = source.read(1024 * 1024).split(b"\0")
            if b"APPIMAGE=" + target in environment:
                return True
        except OSError:
            continue
    return False


def _started_from(process: Path, prefixes: tuple[bytes, ...]) -> bool:
    """Whether a process is an AppImage in one of these folders, or was started by one."""
    with contextlib.suppress(OSError):
        if os.fsencode(os.readlink(process / "exe")).startswith(prefixes):
            return True
    try:
        with (process / "environ").open("rb") as source:
            environment = source.read(1024 * 1024).split(b"\0")
    except OSError:
        return False
    return any(
        entry.startswith(b"APPIMAGE=") and entry[len(b"APPIMAGE=") :].startswith(prefixes)
        for entry in environment
    )


def _folder_prefixes(root: Path) -> tuple[bytes, ...]:
    return tuple({os.fsencode(root) + b"/", os.fsencode(root.resolve()) + b"/"})


def app_processes(root: Path) -> list[int]:
    """This user's processes started from an AppImage in an app's folder, never AppGlider."""
    prefixes = _folder_prefixes(root)
    own, uid = os.getpid(), os.getuid()
    found = []
    for process in Path("/proc").iterdir():
        if not process.name.isdigit() or int(process.name) == own:
            continue
        try:
            if process.stat().st_uid != uid:
                continue
        except OSError:
            continue
        if _started_from(process, prefixes):
            found.append(int(process.name))
    return found


# Linux system call numbers, the same on x86_64 and aarch64 (and every other architecture).
SYS_PIDFD_SEND_SIGNAL = 424
SYS_PIDFD_OPEN = 434
NO_HANDLE = -1  # the kernel cannot hold processes (before Linux 5.3)
# The portable Python in the AppImage is built without these, so the system calls are used.
PYTHON_PIDFD = hasattr(os, "pidfd_open") and hasattr(signal, "pidfd_send_signal")


def _syscall(number: int, *arguments: object) -> int:
    """A Linux system call through the C library, raising OSError as Python does."""
    import ctypes

    libc = ctypes.CDLL(None, use_errno=True)
    result = int(libc.syscall(number, *arguments))
    if result == -1:
        error = ctypes.get_errno()
        raise OSError(error, os.strerror(error))
    return result


def pidfd_open(pid: int) -> int:
    """A handle on one process. The Python AppGlider bundles lacks os.pidfd_open."""
    if PYTHON_PIDFD:
        return os.pidfd_open(pid)
    return _syscall(SYS_PIDFD_OPEN, pid, 0)


def pidfd_send_signal(handle: int, sig: int) -> None:
    if PYTHON_PIDFD:
        signal.pidfd_send_signal(handle, sig)
    else:
        _syscall(SYS_PIDFD_SEND_SIGNAL, handle, int(sig), None, 0)


def process_handles_work() -> bool:
    """Whether this system can hold processes for Force close (reported by the smoke test)."""
    try:
        handle = pidfd_open(os.getpid())
    except OSError:
        return False
    try:
        pidfd_send_signal(handle, 0)
        return True
    except OSError:
        return False
    finally:
        os.close(handle)


def _stop(root: Path, handles: dict[int, int], sig: signal.Signals) -> None:
    """Send a signal to every process of the app, holding each one so a reused number is safe."""
    prefixes = _folder_prefixes(root)
    for pid in app_processes(root):
        if pid in handles:
            continue
        try:
            handle = pidfd_open(pid)
        except OSError as error:
            if error.errno != errno.ENOSYS:
                continue  # gone already
            handle = NO_HANDLE
        # Checked again once held: the number may have passed to another program meanwhile.
        if _started_from(Path(f"/proc/{pid}"), prefixes):
            handles[pid] = handle
        elif handle != NO_HANDLE:
            os.close(handle)
    for pid, handle in handles.items():
        with contextlib.suppress(OSError):
            if handle != NO_HANDLE:
                pidfd_send_signal(handle, sig)
            elif _started_from(Path(f"/proc/{pid}"), prefixes):
                os.kill(pid, sig)  # without handles, checked again just before


def _wait_for_exit(root: Path, handles: dict[int, int], seconds: float) -> None:
    """Wait until every held process has exited, or the time is up."""
    poller = select.poll()
    waiting = {handle for handle in handles.values() if handle != NO_HANDLE}
    for handle in waiting:
        poller.register(handle, select.POLLIN)
    unheld = [pid for pid, handle in handles.items() if handle == NO_HANDLE]
    prefixes = _folder_prefixes(root)
    deadline = time.monotonic() + seconds
    while waiting or unheld:
        left = deadline - time.monotonic()
        if left <= 0:
            return
        for handle, _ in poller.poll(min(int(left * 1000) + 1, 50)):
            waiting.discard(handle)
            poller.unregister(handle)
        unheld = [pid for pid in unheld if _started_from(Path(f"/proc/{pid}"), prefixes)]


def force_close(root: Path, grace: float) -> bool:
    """Ask the app's processes to close, then kill what is left; True when none remain."""
    handles: dict[int, int] = {}
    try:
        _stop(root, handles, signal.SIGTERM)
        _wait_for_exit(root, handles, grace)
        _stop(root, handles, signal.SIGKILL)
        _wait_for_exit(root, handles, 1.0)
    finally:
        for handle in handles.values():
            if handle != NO_HANDLE:
                os.close(handle)
    return not app_processes(root)
