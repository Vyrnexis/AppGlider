"""Keep one AppGlider running per data directory and let a second launch wake it."""

import fcntl
import hashlib
import os
import socket
import stat
import struct
import tempfile
import time
from pathlib import Path
from typing import IO

from PySide6.QtCore import QObject, QSocketNotifier, Signal

CONNECT_TIMEOUT = 1.0
AFTER_UPDATE_WAIT = 15.0
AFTER_UPDATE_INTERVAL = 0.15
ACK = b"1"


class SingleInstance(QObject):
    activated = Signal()

    def __init__(self, directory: Path) -> None:
        super().__init__()
        self.directory = directory
        digest = hashlib.sha256(str(directory).encode()).hexdigest()[:16]
        runtime = os.environ.get("XDG_RUNTIME_DIR")
        # Without a runtime directory, a private folder in /tmp: a name other users could
        # guess and take first must never be used directly.
        folder = (
            Path(runtime) if runtime else Path(tempfile.gettempdir()) / f"appglider-{os.getuid()}"
        )
        self._private_dir = None if runtime else folder
        self.socket_path = folder / f"appglider-{digest}.sock"
        self._lock: IO[bytes] | None = None
        self.wake_failed = False  # another instance holds the lock but did not answer
        self._server: socket.socket | None = None
        self._notifier: QSocketNotifier | None = None

    def acquire(self, wake: bool = True) -> bool:
        """Return True when this process is the only instance and now owns the lock.

        When another instance holds it, that one is asked to show its window unless
        ``wake`` is False (a quiet autostart launch must not raise the window).
        """
        self.directory.mkdir(parents=True, exist_ok=True)
        lock = (self.directory / "appglider.lock").open("ab")
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            lock.close()
            if wake:
                self.wake_failed = not self._wake_existing()
            return False
        self._lock = lock
        self._listen()
        return True

    def acquire_after_update(self, wake: bool = True) -> bool:
        """Like ``acquire``, but first wait for the previous AppGlider to finish quitting.

        A restart after an update starts the new instance while the old one is still closing.
        The lock is tried quietly for a few seconds; if it never frees, behave as usual.
        """
        deadline = time.monotonic() + AFTER_UPDATE_WAIT
        while time.monotonic() < deadline:
            if self.acquire(wake=False):
                return True
            time.sleep(AFTER_UPDATE_INTERVAL)
        return self.acquire(wake=wake)

    def release(self) -> None:
        if self._notifier is not None:
            self._notifier.setEnabled(False)
            self._notifier = None
        if self._server is not None:
            self._server.close()
            self._server = None
            self.socket_path.unlink(missing_ok=True)
        if self._lock is not None:
            self._lock.close()
            self._lock = None

    def _folder_is_private(self) -> bool:
        """True unless the /tmp fallback folder is missing, shared or not this user's."""
        folder = self._private_dir
        if folder is None:
            return True  # XDG_RUNTIME_DIR is the user's own by definition
        try:
            folder.mkdir(mode=0o700, exist_ok=True)
            info = folder.lstat()
        except OSError:
            return False
        return (
            stat.S_ISDIR(info.st_mode)
            and info.st_uid == os.getuid()
            and not info.st_mode & (stat.S_IRWXG | stat.S_IRWXO)
        )

    def _listen(self) -> None:
        if not self._folder_is_private():
            return  # running without wake-up support is better than not running
        server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        try:
            self.socket_path.unlink(missing_ok=True)
            # The folder is private (XDG_RUNTIME_DIR or our own 0700 folder), so others cannot
            # reach the socket even before chmod. No umask change: it is process-wide.
            server.bind(str(self.socket_path))
            self.socket_path.chmod(0o600)
            server.listen(4)
            server.setblocking(False)
        except OSError:
            server.close()
            return  # running without wake-up support is better than not running
        self._server = server
        self._notifier = QSocketNotifier(server.fileno(), QSocketNotifier.Type.Read, self)
        self._notifier.activated.connect(self._accept)

    def _wake_existing(self) -> bool:
        """Ask the running instance to show its window; False when it could not be reached."""
        if not self._folder_is_private():
            return False
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as client:
            client.settimeout(CONNECT_TIMEOUT)
            try:
                client.connect(str(self.socket_path))
                # Only the running window's answer proves it is awake; a frozen one still
                # accepts connections into the kernel's queue.
                return client.recv(1) == ACK
            except OSError:
                return False

    def _accept(self) -> None:
        while self._server is not None:
            try:
                connection, _ = self._server.accept()
            except OSError:
                return
            with connection:
                if not same_user(connection):
                    continue
                connection.settimeout(CONNECT_TIMEOUT)
                try:
                    connection.sendall(ACK)
                except OSError:
                    pass
            self.activated.emit()


def same_user(connection: socket.socket) -> bool:
    """Whether the process at the other end runs as this user."""
    try:
        credentials = connection.getsockopt(
            socket.SOL_SOCKET, socket.SO_PEERCRED, struct.calcsize("iII")
        )
    except OSError:
        return False
    _pid, uid, _gid = struct.unpack("iII", credentials)
    return bool(uid == os.getuid())
