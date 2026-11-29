"""Install, update and launch this launcher’s private AppImage library."""

import contextlib
import errno
import fcntl
import hashlib
import json
import os
import re
import select
import shutil
import signal
import stat
import subprocess
import tempfile
import time
from collections.abc import Callable, Iterator, Sequence
from dataclasses import dataclass, replace
from pathlib import Path
from threading import Event, local
from typing import TypeVar

from appglider import APP_ICON
from appglider.core.catalog import (
    MANUAL_ID,
    OWN_REPO_NOTE,
    App,
    custom_app,
    default_description,
    default_id,
    is_own_repo,
    load_apps,
    load_build_preferences,
    load_release_preferences,
    load_update_holds,
    manual_app,
    valid_build_variant,
    valid_file_name,
)
from appglider.core.catalogfile import CatalogEntry, entry_for
from appglider.core.storage import atomic_bytes, atomic_json
from appglider.github.assets import Release
from appglider.github.download import Progress, download
from appglider.github.http import RepositoryMoved, file_stamp
from appglider.github.icons import MAX_ICON_BYTES, normalise_icon
from appglider.github.versions import VERSION, check_cancel, release_version, version_key
from appglider.install.appimage import FREE_SPACE_MARGIN as FREE_SPACE_MARGIN  # re-exported
from appglider.install.appimage import check_appimage, clean_environment
from appglider.install.desktopentry import read_identity
from appglider.install.hooks import InstallCommands, run_after, run_before
from appglider.install.launch_options import LaunchOptions, load_launch_options, options_json
from appglider.install.place import name_from_file, place_appimage
from appglider.install.shortcuts import DEFAULT_DATA_DIRS, ShortcutsMixin

MAX_LOG_BYTES = 5 * 1024 * 1024
STALE_STAGE_SECONDS = 24 * 60 * 60
# Version folders made by an old bug carry two "+" signs; they are still owned, never created.
LEGACY_FOLDER = r"[0-9]+(?:\.[0-9]+){1,3}(?:-[A-Za-z0-9.-]+)?(?:\+[A-Za-z0-9.-]+){2}"
LOCK_WAIT_SECONDS = 3.0
MAX_APPS = 100
# How long a force-closed app may take to close by itself before it is killed.
FORCE_CLOSE_GRACE = 2.0

_T = TypeVar("_T")


def _ignore_progress(message: str, received: int, total: int) -> None:
    pass


def _is_stale_file(path: Path, now: float) -> bool:
    try:
        info = path.lstat()
    except OSError:
        return False
    return stat.S_ISREG(info.st_mode) and now - info.st_mtime > STALE_STAGE_SECONDS


def _is_stage_name(name: str) -> bool:
    return name.startswith((".download-", ".uninstall-")) or (
        name.startswith(".appglider-") and name.endswith(".part")
    )


def _valid_version_folder(name: str) -> bool:
    return bool(re.fullmatch(VERSION, name) or re.fullmatch(LEGACY_FOLDER, name))


# What a file's identity, size and change time were when it was hashed. Hashing runs outside
# the library lock (a large AppImage takes longer than other changes wait for it), so the
# result is trusted under the lock only while the stamp still matches.
_Stamp = tuple[int, int, int]


def _stamp(info: os.stat_result) -> _Stamp:
    return info.st_ino, info.st_size, info.st_mtime_ns


def _hash_file(path: Path) -> tuple[_Stamp, str]:
    with path.open("rb") as handle:
        before = _stamp(os.fstat(handle.fileno()))
        digest = hashlib.file_digest(handle, "sha256").hexdigest()
        if _stamp(os.fstat(handle.fileno())) != before:
            raise OSError(f"{path.name} changed while it was read.")
    return before, digest


def _current_stamp(path: Path) -> _Stamp | None:
    try:
        return _stamp(path.stat())
    except OSError:
        return None


# The library locks this thread holds, so a nested `_lock()` fails clearly.
_HELD_LOCKS = local()


@dataclass(frozen=True)
class Orphan:
    """A library entry for an application this catalog does not currently know."""

    app_id: str
    path: str
    version: str


@dataclass(frozen=True)
class ImportPlan:
    new: tuple[CatalogEntry, ...]
    existing: tuple[CatalogEntry, ...]


@dataclass(frozen=True)
class Installed:
    path: Path
    version: str | None
    managed: bool = False
    previous: Path | None = None
    prerelease: bool = False
    previous_prerelease: bool = False
    # The kept copy's version when its folder name does not say (a manual app's); "" = unknown.
    previous_version: str | None = None
    retired: tuple[Path, ...] = ()


@dataclass(frozen=True)
class PreviousCopy:
    path: Path
    version: str
    prerelease: bool
    size: int


def previous_copy(installed: Installed | None) -> PreviousCopy | None:
    """Describe the kept previous copy, or None when there is none or it is not a file."""
    if installed is None or installed.previous is None:
        return None
    try:
        info = installed.previous.stat()
    except OSError:
        return None
    if not stat.S_ISREG(info.st_mode):
        return None
    version = installed.previous_version
    return PreviousCopy(
        installed.previous,
        installed.previous.parent.name if version is None else version,
        installed.previous_prerelease,
        info.st_size,
    )


def _kept_previous(
    old: Installed | None, destination: Path, *, manual: bool = False
) -> tuple[Path | None, bool, str | None]:
    """The previous copy to record after activating `destination` over `old`."""
    if old is None:
        return None, False, None
    if old.path.is_file() and old.path != destination:
        return old.path, old.prerelease, (old.version or "") if manual else None
    if old.previous is not None and old.previous != destination:
        return old.previous, old.previous_prerelease, old.previous_version
    return None, False, None


@dataclass(frozen=True)
class _InstallPlan:
    root: Path
    old: Installed | None
    destination: Path
    exists: bool
    made_root: bool
    stamp: _Stamp | None = None  # of `destination` when it existed and was verified


# Folders next to an AppImage that its runtime uses as home and settings (portable mode).
PORTABLE_SUFFIXES = (".home", ".config")
NIXOS_MARKER = Path("/etc/NIXOS")
BINFMT_DIR = Path("/proc/sys/fs/binfmt_misc")
NIXOS_APPIMAGE_HELP = (
    "NixOS cannot start AppImages until AppImage support is turned on. Add "
    "programs.appimage.enable = true; and programs.appimage.binfmt = true; to your NixOS "
    "configuration, run sudo nixos-rebuild switch, then try again."
)


def appimages_registered() -> bool | None:
    """Whether the kernel hands AppImages to a runner; None when that cannot be read."""
    try:
        if BINFMT_DIR.joinpath("status").read_text().strip() != "enabled":
            return False
        entries = list(BINFMT_DIR.iterdir())
    except OSError:
        return None
    for entry in entries:
        if entry.name in ("register", "status"):
            continue
        try:
            lines = entry.read_text().splitlines()
        except OSError:
            continue
        # Type 2 AppImages are recognised by the bytes "AI\x02" (hex 414902).
        if lines[:1] == ["enabled"] and any(
            line.startswith("magic ") and "414902" in line for line in lines
        ):
            return True
    return False


def appimagelauncher_folder() -> Path | None:
    """AppImageLauncher's applications folder when it is installed, else None.

    It is installed if its programs are on PATH or its binfmt handler is registered. The
    folder is `destination` in its settings file, `~/Applications` by default.
    """
    found = any(shutil.which(name) for name in ("AppImageLauncher", "appimagelauncherd"))
    if not found:
        with contextlib.suppress(OSError):
            for entry in BINFMT_DIR.iterdir():
                with contextlib.suppress(OSError, UnicodeDecodeError):
                    if "appimagelauncher" in entry.read_text().lower():
                        found = True
                        break
    if not found:
        return None
    home = Path.home()
    config = Path(os.environ.get("XDG_CONFIG_HOME") or home / ".config") / "appimagelauncher.cfg"
    with contextlib.suppress(OSError, UnicodeDecodeError):
        for line in config.read_text().splitlines():
            key, _, value = line.partition("=")
            if key.strip() == "destination" and value.strip():
                return Path(value.strip()).expanduser()
    return home / "Applications"


def nixos_cannot_start() -> bool:
    """NixOS stops generic Linux programs, which AppImages carry, unless they run through
    its AppImage support (binfmt) or nix-ld."""
    return (
        NIXOS_MARKER.exists() and not os.environ.get("NIX_LD") and appimages_registered() is False
    )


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


class AppRunning(ValueError):
    """An action needs the app closed; the window can offer to force close it."""

    def __init__(self, app_id: str, message: str) -> None:
        super().__init__(message)
        self.app_id = app_id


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


class Library(ShortcutsMixin):
    def __init__(
        self,
        data_dir: Path,
        apps_dir: Path,
        desktop_dir: Path | None = None,
        autostart_dir: Path | None = None,
    ) -> None:
        self.data_dir = data_dir
        self.apps_dir = apps_dir
        home = Path.home()
        xdg_data = Path(os.environ.get("XDG_DATA_HOME", str(home / ".local/share")))
        self.desktop_dir = desktop_dir if desktop_dir is not None else xdg_data / "applications"
        data_dirs = os.environ.get("XDG_DATA_DIRS") or DEFAULT_DATA_DIRS
        self.system_data_dirs = tuple(
            Path(item) / "applications" for item in data_dirs.split(":") if item
        )
        xdg_config = Path(os.environ.get("XDG_CONFIG_HOME") or home / ".config")
        self.autostart_dir = (
            autostart_dir if autostart_dir is not None else xdg_config / "autostart"
        )
        self.commands = InstallCommands()  # the user's before/after-install commands
        self.processes: dict[str, subprocess.Popen[bytes]] = {}
        # (app name, old repository, new repository) for each move not yet shown.
        self.moves: list[tuple[str, str, str]] = []
        self._catalog: tuple[tuple[tuple[int, int, int] | None, ...], tuple[App, ...]] | None = None

    @property
    def apps(self) -> tuple[App, ...]:
        paths = (
            self.data_dir / "repositories.json",
            self.data_dir / "release-preferences.json",
            self.data_dir / "build-preferences.json",
            self.data_dir / "update-holds.json",
        )
        stamps = tuple(file_stamp(path) for path in paths)
        if self._catalog is not None and self._catalog[0] == stamps:
            return self._catalog[1]
        # Failures raise before anything is stored, so a corrupt file is reported every time.
        apps = load_apps(*paths)
        self._catalog = (stamps, apps)
        return apps

    def _save_build_variant(self, app_id: str, variant: str) -> None:
        if not valid_build_variant(variant):
            raise ValueError("Invalid AppImage build preference.")
        path = self.data_dir / "build-preferences.json"
        preferences = load_build_preferences(path)
        if variant:
            preferences[app_id] = variant
        else:
            preferences.pop(app_id, None)
        if preferences or path.exists():
            atomic_json(path, preferences)

    def set_build_variant(self, app_id: str, variant: str) -> None:
        with self._lock():
            if app_id not in {app.id for app in self.apps}:
                raise ValueError("This application is not in the catalog.")
            self._save_build_variant(app_id, variant)

    def _save_release_preference(self, app_id: str, include: bool) -> None:
        if type(include) is not bool:
            raise ValueError("Invalid release preference.")
        path = self.data_dir / "release-preferences.json"
        preferences = load_release_preferences(path)
        if include:
            preferences[app_id] = True
        else:
            preferences.pop(app_id, None)
        if preferences or path.exists():
            atomic_json(path, preferences)

    def set_release_preference(self, app_id: str, include: bool) -> None:
        with self._lock():
            if app_id not in {app.id for app in self.apps}:
                raise ValueError("This application is not in the catalog.")
            self._save_release_preference(app_id, include)

    def _save_update_hold(self, app_id: str, held: bool) -> None:
        if type(held) is not bool:
            raise ValueError("Invalid update hold.")
        path = self.data_dir / "update-holds.json"
        holds = load_update_holds(path)
        if held:
            holds[app_id] = True
        else:
            holds.pop(app_id, None)
        if holds or path.exists():
            atomic_json(path, holds)

    def set_update_hold(self, app_id: str, held: bool) -> None:
        with self._lock():
            if app_id not in {app.id for app in self.apps}:
                raise ValueError("This application is not in the catalog.")
            record = self.records().get(app_id)
            if held and (record is None or not record.managed):
                raise ValueError("Only applications installed by AppGlider can be held.")
            self._save_update_hold(app_id, held)

    def launch_options(self, app_id: str) -> LaunchOptions:
        return load_launch_options(self.data_dir / "launch-options.json").get(
            app_id, LaunchOptions()
        )

    def _save_launch_options(self, app_id: str, options: LaunchOptions) -> None:
        path = self.data_dir / "launch-options.json"
        saved = load_launch_options(path)
        if options:
            saved[app_id] = options
        else:
            saved.pop(app_id, None)
        if saved or path.exists():
            atomic_json(path, options_json(saved))

    def set_launch_options(
        self, app_id: str, options: LaunchOptions, refresh_database: bool = True
    ) -> None:
        """Save the options and, when the app has a menu entry of ours, rewrite it to match.

        The desktop database refresh runs a program; the Qt thread passes False and runs
        `update_desktop_database` elsewhere.
        """
        with self._lock():
            app = next((app for app in self.apps if app.id == app_id), None)
            if app is None:
                raise ValueError("This application is not in the catalog.")
            self._save_launch_options(app_id, options)
            installed = self.records().get(app_id)
            shortcut = self.desktop_dir / f"appglider-{app_id}.desktop"
            if (
                installed is not None
                and installed.managed
                and installed.path.is_file()
                and self._owned_shortcut(shortcut)
            ):
                try:
                    self._owned(app, installed.path)
                    self._shortcut(app, installed.path)
                except (OSError, ValueError) as error:
                    raise ValueError(
                        f"The options were saved, but the menu shortcut could not be updated: "
                        f"{error}"
                    ) from error
        if refresh_database:
            self.update_desktop_database()

    def icon_path(self, app: App) -> Path:
        path = self.data_dir / "icons" / f"{app.id}.png"
        if not path.parent.is_symlink() and not path.is_symlink():
            try:
                if path.stat().st_size <= MAX_ICON_BYTES:
                    with path.open("rb") as source:
                        if source.read(8) == b"\x89PNG\r\n\x1a\n":
                            return path
            except OSError:
                pass
        return app.icon

    def set_icon(self, app: App, data: bytes | None) -> None:
        png = normalise_icon(data if data is not None else APP_ICON.read_bytes())
        with self._lock():
            if app not in self.apps:
                raise ValueError("This repository is not in the library.")
            directory = self.data_dir / "icons"
            if directory.is_symlink():
                raise ValueError("The icon folder is a symbolic link; it was left untouched.")
            atomic_bytes(directory / f"{app.id}.png", png)

    def add_repository(self, app: App) -> None:
        if app != custom_app(
            app.repo, app.name, app.include_prereleases, app.build_variant, app.description
        ):
            raise ValueError("Invalid custom repository details.")
        if is_own_repo(app.repo):
            raise ValueError(OWN_REPO_NOTE)
        with self._lock():
            apps = self.apps
            # A moved repository keeps the id its old address gives, so compare ids too.
            if any(
                (not known.manual and known.repo.casefold() == app.repo.casefold())
                or known.id == app.id
                for known in apps
            ):
                raise ValueError("This repository is already in the catalog.")
            self.records()
            self._save_release_preference(app.id, app.include_prereleases)
            self._save_build_variant(app.id, app.build_variant)
            self._save_update_hold(app.id, app.hold_updates)
            self._save_repositories((*apps, app))

    def plan_import(self, entries: Sequence[CatalogEntry]) -> ImportPlan:
        """Say which catalog entries would be added and which are already in the library."""
        apps = self.apps
        known = {app.repo.casefold() for app in apps if not app.manual}
        # A moved repository keeps the id of its old address; that address is not new either.
        ids = {app.id for app in apps}
        new: list[CatalogEntry] = []
        existing: list[CatalogEntry] = []
        for entry in entries:
            app_id = custom_app(entry.repo).id
            if is_own_repo(entry.repo) or entry.repo.casefold() in known or app_id in ids:
                existing.append(entry)
            else:
                known.add(entry.repo.casefold())
                ids.add(app_id)
                new.append(entry)
        return ImportPlan(tuple(new), tuple(existing))

    def import_catalog(self, entries: Sequence[CatalogEntry]) -> ImportPlan:
        """Add the entries that are not in the library yet; existing apps are left unchanged."""
        with self._lock():
            apps = self.apps
            plan = self.plan_import(entries)
            if len(apps) + len(plan.new) > MAX_APPS:
                raise ValueError(
                    f"The library supports up to {MAX_APPS} repositories; "
                    f"this import would make {len(apps) + len(plan.new)}."
                )
            added = tuple(
                custom_app(
                    entry.repo, entry.name, not entry.stable_only, entry.build, entry.description
                )
                for entry in plan.new
            )
            if added:
                self.records()
                for app in added:
                    self._save_release_preference(app.id, app.include_prereleases)
                    self._save_build_variant(app.id, app.build_variant)
                    self._save_update_hold(app.id, app.hold_updates)
                self._save_repositories((*apps, *added))
            return plan

    def export_entries(self) -> tuple[CatalogEntry, ...]:
        # An app added from a file has no repository, and its file cannot travel in a catalog.
        return tuple(entry_for(app) for app in self.apps if not app.manual)

    def remove_repository(self, app_id: str) -> None:
        with self._lock():
            apps = self.apps
            if app_id not in {app.id for app in apps}:
                raise ValueError("This repository is not in the library.")
            records = self.records()
            stale = records.get(app_id)
            if stale is not None and stale.managed and stale.path.is_file():
                raise ValueError(
                    "Uninstall this application's managed copy before removing its repository."
                )
            if stale is not None:
                # The file was moved or deleted outside AppGlider, so the app already shows
                # as not installed and there is nothing to uninstall: forget the record.
                self._forget(app_id, records)
            self._save_repositories(tuple(app for app in apps if app.id != app_id))
            # An orphan preference is harmless: adding this repository resets it.
            with contextlib.suppress(OSError):
                self._save_release_preference(app_id, False)
            with contextlib.suppress(OSError):
                self._save_build_variant(app_id, "")
            with contextlib.suppress(OSError):
                self._save_update_hold(app_id, False)
            with contextlib.suppress(OSError, ValueError):
                self._save_launch_options(app_id, LaunchOptions())
            with contextlib.suppress(OSError):
                icon = self.data_dir / "icons" / f"{app_id}.png"
                if not icon.parent.is_symlink():
                    icon.unlink(missing_ok=True)

    def forget_missing(self, app_id: str) -> None:
        """Stop tracking an installation whose AppImage is gone; no file is deleted."""
        with self._lock():
            records = self.records()
            if app_id not in self.missing(records):
                raise ValueError("Only an installation whose file is missing can be forgotten.")
            stale = records[app_id]
            self._forget(app_id, records)
            app = next((known for known in self.apps if known.id == app_id), None)
            if app is not None and app.manual:
                self._discard_manual_files(app, stale)

    def _discard_manual_files(self, app: App, stale: Installed) -> None:
        """Remove what is left of an app added from a file, once nothing points at it.

        Such an app has no repository to install it again from, so its roll-back copy and
        folder would otherwise stay on disk unreachable. Only paths AppGlider owns go.
        """
        for path in dict.fromkeys(
            p for p in (stale.path, stale.previous, *stale.retired) if p is not None
        ):
            try:
                root = self._owned(app, path)
            except ValueError:
                continue
            with contextlib.suppress(OSError, ValueError):
                self._remove_file(app, path)
            with contextlib.suppress(OSError):
                path.parent.rmdir()
            self._remove_empty_root(root)

    def _forget(self, app_id: str, records: dict[str, Installed]) -> None:
        # Called with the lock held. Only the record and AppGlider's own files about it go.
        stale = records.pop(app_id)
        self._save(records)
        with contextlib.suppress(OSError):
            (self.data_dir / "desktop" / f"{app_id}.json").unlink(missing_ok=True)
        shortcut = self.desktop_dir / f"appglider-{app_id}.desktop"
        with contextlib.suppress(OSError):
            if self._owned_shortcut(shortcut):
                shortcut.unlink()
        if not stale.path.exists():
            self._remove_dangling_shortcuts([stale.path])

    def move_repository(self, app_id: str, repo: str) -> App:
        """Point an app at the address its repository moved to, keeping its id.

        The install, preferences, icon and menu entries are all tied to the id, so they stay;
        the ownership marker of its install folder is rewritten for the new address.
        """
        with self._lock():
            apps = self.apps
            current = next((app for app in apps if app.id == app_id), None)
            if current is None or current.manual:
                raise ValueError("This repository is not in the library.")
            moved = custom_app(
                repo,
                current.name,
                current.include_prereleases,
                current.build_variant,
                ""
                if current.description == default_description(current.repo)
                else current.description,
                app_id=current.id,
            )
            moved = replace(moved, hold_updates=current.hold_updates)
            if moved.repo == current.repo:
                return current
            if any(not app.manual and app.repo.casefold() == moved.repo.casefold() for app in apps):
                raise ValueError(
                    f"{current.repo} moved to {moved.repo} on GitHub, which is already in "
                    "your library. Remove one of them."
                )
            roots = {self.apps_dir.resolve() / app_id}
            installed = self.records().get(app_id)
            if installed is not None and installed.managed:
                roots.add(installed.path.parent.parent)
            for root in roots:
                if not root.is_symlink() and self._has_marker(root, current):
                    atomic_bytes(root / ".appglider", self._marker(moved).encode())
            self._save_repositories(tuple(moved if app.id == app_id else app for app in apps))
            self.moves.append((current.name, current.repo, moved.repo))
            return moved

    def following_moves(self, app: App, run: Callable[[App], _T]) -> _T:
        """Run `run(app)`; if GitHub says the repository moved, record it and run once more."""
        try:
            return run(app)
        except RepositoryMoved as moved:
            return run(self.move_repository(app.id, moved.new))

    def _save_repositories(self, apps: tuple[App, ...]) -> None:
        if len(apps) > MAX_APPS:
            raise ValueError(f"The library supports up to {MAX_APPS} repositories.")
        atomic_json(
            self.data_dir / "repositories.json", [self._repository_entry(app) for app in apps]
        )

    @staticmethod
    def _repository_entry(app: App) -> dict[str, str]:
        if app.manual:
            return {"id": app.id, "name": app.name, "file": app.file}
        return (
            {"repo": app.repo, "name": app.name}
            | ({} if app.id == default_id(app) else {"id": app.id})
            | (
                {}
                if app.description == default_description(app.repo)
                else {"description": app.description}
            )
        )

    def _entries(self) -> dict[str, object]:
        path = self.data_dir / "library.json"
        if not path.exists():
            return {}
        try:
            if path.stat().st_size > 1024 * 1024:
                raise ValueError("The library file is too large.")
            data = json.loads(path.read_text())
            if not isinstance(data, dict):
                raise ValueError("Invalid library records.")
        except (OSError, ValueError) as error:
            raise ValueError(f"Cannot read {path}. The file was preserved: {error}") from error
        return data

    def _orphan_entries(self) -> dict[str, dict[str, object]]:
        known_ids = {app.id for app in self.apps}
        return {
            app_id: item
            for app_id, item in self._entries().items()
            if app_id not in known_ids and isinstance(item, dict)
        }

    def orphans(self) -> list[Orphan]:
        return [
            Orphan(app_id, str(item.get("path", ""))[:512], str(item.get("version") or "")[:128])
            for app_id, item in self._orphan_entries().items()
        ]

    def discard_orphans(self, app_ids: set[str]) -> None:
        """Forget the listed unrecognised entries; their files on disk are never touched."""
        with self._lock():
            self._save(self.records(), drop=app_ids)

    def records(self) -> dict[str, Installed]:
        path = self.data_dir / "library.json"
        data = self._entries()
        try:
            known_ids = {app.id for app in self.apps}
            result = {}
            for app_id, item in data.items():
                if not isinstance(item, dict):
                    raise ValueError("Invalid library entry.")
                if app_id not in known_ids:
                    continue  # kept in the file by _save until the user discards it
                location, version = item.get("path"), item.get("version")
                previous, managed = item.get("previous"), item.get("managed")
                prerelease = item.get("prerelease", False)
                previous_prerelease = item.get("previous_prerelease", False)
                previous_version = item.get("previous_version")
                retired = item.get("retired", [])
                if (
                    not isinstance(location, str)
                    or not Path(location).is_absolute()
                    or type(managed) is not bool
                    or type(prerelease) is not bool
                    or type(previous_prerelease) is not bool
                    or not (
                        previous_version is None
                        or (isinstance(previous_version, str) and len(previous_version) <= 128)
                    )
                    or (
                        version is not None
                        and (
                            not isinstance(version, str)
                            or len(version) > 128
                            or not re.fullmatch(VERSION, version)
                        )
                    )
                    or (
                        previous is not None
                        and (not isinstance(previous, str) or not Path(previous).is_absolute())
                    )
                    or not (
                        isinstance(retired, list)
                        and len(retired) <= 32
                        and all(isinstance(p, str) and Path(p).is_absolute() for p in retired)
                    )
                ):
                    raise ValueError("Invalid installation record.")
                result[app_id] = Installed(
                    Path(location),
                    version,
                    managed,
                    Path(previous) if previous is not None else None,
                    prerelease,
                    previous_prerelease,
                    previous_version,
                    tuple(Path(p) for p in retired),
                )
            return result
        except (OSError, ValueError) as error:
            raise ValueError(f"Cannot read {path}. The file was preserved: {error}") from error

    def reap_processes(self) -> None:
        """Forget launched applications that have exited so they do not linger as zombies."""
        self.processes = {key: proc for key, proc in self.processes.items() if proc.poll() is None}

    def _save(self, records: dict[str, Installed], drop: set[str] | None = None) -> None:
        saved: dict[str, object] = {
            app_id: item
            for app_id, item in self._orphan_entries().items()
            if app_id not in (drop or ())
        }
        for app_id, item in records.items():
            saved[app_id] = (
                {
                    "path": str(item.path),
                    "version": item.version,
                    "managed": item.managed,
                    "previous": str(item.previous) if item.previous else None,
                    "prerelease": item.prerelease,
                    "previous_prerelease": item.previous_prerelease,
                }
                | (
                    {}
                    if item.previous_version is None
                    else {"previous_version": item.previous_version}
                )
                | ({} if not item.retired else {"retired": [str(p) for p in item.retired]})
            )
        atomic_json(self.data_dir / "library.json", saved)

    @contextlib.contextmanager
    def _lock(self, timeout: float = LOCK_WAIT_SECONDS) -> Iterator[None]:
        # flock on a new open file conflicts with this process too, so a nested call would
        # wait and then blame another launcher; refuse it at once instead.
        path = self.data_dir / "library.lock"
        held: set[Path] = _HELD_LOCKS.__dict__.setdefault("paths", set())
        if path in held:
            raise RuntimeError("The library lock is already held by this thread.")
        self.data_dir.mkdir(parents=True, exist_ok=True)
        with path.open("a") as lock:
            deadline = time.monotonic() + timeout
            while True:
                try:
                    fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    break
                except BlockingIOError as error:
                    if time.monotonic() >= deadline:
                        raise ValueError(
                            "Another launcher is changing this library. Try again shortly."
                        ) from error
                    time.sleep(0.05)
            held.add(path)
            try:
                yield
            finally:
                held.discard(path)
                fcntl.flock(lock, fcntl.LOCK_UN)

    def scan(self) -> dict[str, Installed]:
        return {
            key: value
            for key, value in self.records().items()
            if value.managed and value.path.is_file()
        }

    def missing(self, records: dict[str, Installed] | None = None) -> dict[str, Installed]:
        """Installations AppGlider made whose AppImage was since moved or deleted."""
        return {
            key: value
            for key, value in (self.records() if records is None else records).items()
            if value.managed and not value.path.is_file()
        }

    def launch(self, app: App, installed: Installed) -> Path:
        if not installed.managed:
            raise ValueError("Only apps installed by AppGlider can be launched here.")
        self._owned(app, installed.path)
        check_appimage(installed.path)
        if not os.access(installed.path, os.X_OK):
            raise ValueError("Make this AppImage executable in file properties, then try again.")
        if nixos_cannot_start():
            raise ValueError(NIXOS_APPIMAGE_HELP)
        options = self.launch_options(app.id)
        environment = {**clean_environment(), **dict(options.environment)}
        log = self.data_dir / "logs" / f"{app.id}.log"
        log.parent.mkdir(parents=True, exist_ok=True)
        self.reap_processes()
        if self.processes.get(app.id) is not None:
            raise ValueError(f"{app.name} is already running from this launcher.")
        with contextlib.suppress(OSError):
            if log.stat().st_size > MAX_LOG_BYTES:
                os.replace(log, log.with_name(log.name + ".1"))
        with log.open("ab") as output:
            process = subprocess.Popen(
                [str(installed.path), *options.arguments],
                cwd=installed.path.parent,
                env=environment,
                stdin=subprocess.DEVNULL,
                stdout=output,
                stderr=subprocess.STDOUT,
                start_new_session=True,
            )
        self.processes[app.id] = process
        return log

    def _app_folder(self, app: App) -> Path | None:
        """The app's own folder, only when AppGlider made it."""
        root = self.apps_dir / app.id
        if root.is_symlink() or not root.is_dir() or not self._has_marker(root, app):
            return None
        return root

    def app_running(self, app: App) -> bool:
        """Whether any AppImage AppGlider installed for this app is running, however started."""
        root = self._app_folder(app)
        return root is not None and bool(app_processes(root))

    def force_close(self, app: App, grace: float = FORCE_CLOSE_GRACE) -> bool:
        """Close every process of the app, killing what has not closed after ``grace`` seconds.

        Returns True when nothing of the app is left running.
        """
        root = self._app_folder(app)
        if root is None:
            raise ValueError("Only apps installed by AppGlider can be closed here.")
        closed = force_close(root, grace)
        self.reap_processes()
        return closed

    def _marker(self, app: App) -> str:
        return f"AppGlider\n{app.id}\n{app.repo}\n"

    def _has_marker(self, root: Path, app: App) -> bool:
        try:
            return (root / ".appglider").read_text() == self._marker(app)
        except (OSError, UnicodeDecodeError):
            return False

    def _owned(self, app: App, path: Path) -> Path:
        root = path.parent.parent
        if (
            root.name != app.id
            or root.is_symlink()
            or path.parent.is_symlink()
            or path.is_symlink()
            or not _valid_version_folder(path.parent.name)
            or path.suffix.lower() != ".appimage"
            or not self._has_marker(root, app)
        ):
            raise ValueError("This path is not owned by AppGlider; it was left untouched.")
        return root

    def _clear_stale_stages(self, root: Path) -> None:
        # Interrupted downloads leave hidden staging files; only old regular files qualify.
        now = time.time()
        with contextlib.suppress(OSError):
            for stage in root.glob(".download-*"):
                if _is_stale_file(stage, now):
                    stage.unlink()

    def _owned_roots(self, app: App, record: Installed | None) -> list[Path]:
        roots: list[Path] = []
        candidates = [self.apps_dir / app.id, self.apps_dir.resolve() / app.id]
        if record is not None and record.managed:
            for ref in (record.path, record.previous, *record.retired):
                if ref is not None:
                    candidates.append(ref.parent.parent)
        for root in candidates:
            if (
                root not in roots
                and root.name == app.id
                and not root.is_symlink()
                and root.is_dir()
                and self._has_marker(root, app)
            ):
                roots.append(root)
        return roots

    def _sweep_app_root(self, app: App, root: Path, record: Installed | None, now: float) -> int:
        cleaned = 0
        with contextlib.suppress(OSError):
            for entry in list(root.iterdir()):
                if entry.name.startswith(".download-") or (
                    entry.name.startswith(".appglider-") and entry.name.endswith(".part")
                ):
                    if _is_stale_file(entry, now):
                        with contextlib.suppress(OSError):
                            entry.unlink()
                            cleaned += 1
                elif (
                    not entry.is_symlink() and entry.is_dir() and _valid_version_folder(entry.name)
                ):
                    cleaned += self._sweep_version_folder(app, entry, record, now)
        if record is None and (cleaned or _is_stale_file(root / ".appglider", now)):
            self._remove_empty_root(root)
        return cleaned

    def _sweep_version_folder(
        self, app: App, folder: Path, record: Installed | None, now: float
    ) -> int:
        cleaned = 0
        for stage in list(folder.glob(".appglider-*.part")):
            if _is_stale_file(stage, now):
                with contextlib.suppress(OSError):
                    stage.unlink()
                    cleaned += 1
        for stage in sorted(folder.glob(".uninstall-*")):
            if not _is_stale_file(stage, now):
                continue
            target = (
                next(
                    (
                        path
                        for path in (record.path, record.previous)
                        if path is not None and path.parent == folder and not os.path.lexists(path)
                    ),
                    None,
                )
                if record is not None and record.managed
                else None
            )
            with contextlib.suppress(OSError, ValueError):
                if target is not None and stage.lstat().st_size > 0:
                    self._owned(app, target)
                    stage.rename(target)
                else:
                    stage.unlink()
                cleaned += 1
        with contextlib.suppress(OSError):
            if cleaned or now - folder.lstat().st_mtime > STALE_STAGE_SECONDS:
                folder.rmdir()
        return cleaned

    def _sweep_abandoned_manual_root(self, root: Path, now: float) -> int:
        marker = root / ".appglider"
        try:
            if not _is_stale_file(marker, now):
                return 0
            if marker.read_text() != f"AppGlider\n{root.name}\n\n":
                return 0
            stages: list[Path] = []
            folders: list[Path] = []
            for entry in root.iterdir():
                if entry.name == ".appglider":
                    continue
                if _is_stage_name(entry.name) and _is_stale_file(entry, now):
                    stages.append(entry)
                elif (
                    not entry.is_symlink() and entry.is_dir() and _valid_version_folder(entry.name)
                ):
                    children = list(entry.iterdir())
                    if not children:
                        if now - entry.lstat().st_mtime <= STALE_STAGE_SECONDS:
                            return 0
                        folders.append(entry)
                    elif all(
                        _is_stage_name(child.name) and _is_stale_file(child, now)
                        for child in children
                    ):
                        stages.extend(children)
                        folders.append(entry)
                    else:
                        return 0
                else:
                    return 0
            for stage in stages:
                stage.unlink()
            for folder in folders:
                folder.rmdir()
            marker.unlink()
            root.rmdir()
            return max(1, len(stages))
        except (OSError, UnicodeDecodeError):
            return 0

    def cleanup_stale(self, cancel: Event | None = None) -> int:
        """Sweep stale crash leftovers in owned folders and next to the running AppImage.

        Run it in a background worker at startup; returns how many leftovers were handled.
        """
        if cancel is not None and cancel.is_set():
            return 0
        now = time.time()
        cleaned = 0
        with contextlib.suppress(OSError, ValueError):
            with self._lock():
                apps = self.apps
                records = self.records()
                entries = self._entries()
                known_ids = {app.id for app in apps}
                for app in apps:
                    if cancel is not None and cancel.is_set():
                        return cleaned
                    record = records.get(app.id)
                    if record is not None and record.managed and record.retired:
                        before = len(record.retired)
                        record = self._retire_files(app, record, record.retired, records)
                        cleaned += before - len(record.retired)
                    for root in self._owned_roots(app, record):
                        cleaned += self._sweep_app_root(app, root, record, now)
                for apps_dir in dict.fromkeys((self.apps_dir, self.apps_dir.resolve())):
                    if apps_dir.is_symlink() or not apps_dir.is_dir():
                        continue
                    for root in sorted(apps_dir.iterdir()):
                        if cancel is not None and cancel.is_set():
                            return cleaned
                        if (
                            MANUAL_ID.fullmatch(root.name)
                            and root.name not in known_ids
                            and root.name not in entries
                            and not root.is_symlink()
                            and root.is_dir()
                        ):
                            cleaned += self._sweep_abandoned_manual_root(root, now)
        from appglider.install import self_update

        image = self_update.running_image()
        if image is not None and not image.parent.is_symlink() and image.parent.is_dir():
            with contextlib.suppress(OSError):
                for stage in sorted(image.parent.glob(".AppGlider-update-*")):
                    if cancel is not None and cancel.is_set():
                        break
                    if stage != image and _is_stale_file(stage, now):
                        with contextlib.suppress(OSError):
                            stage.unlink()
                            cleaned += 1
        return cleaned

    @staticmethod
    def _portable_moves(source: Path, target: Path) -> list[tuple[Path, Path]]:
        """The AppImage portable-mode folders next to `source` and where they would go.

        The AppImage runtime uses `<file>.home` and `<file>.config` next to the file as the
        app's home and settings folders. Each version has its own folder, so these follow the
        active version, as settings in ~/.config are shared by every version. A folder that
        already exists at the target is never overwritten; both are then left as they are.
        """
        moves = []
        for suffix in PORTABLE_SUFFIXES:
            folder = source.with_name(source.name + suffix)
            moved = target.with_name(target.name + suffix)
            if (
                folder != moved
                and folder.is_dir()
                and not folder.is_symlink()
                and not os.path.lexists(moved)
            ):
                moves.append((folder, moved))
        return moves

    def _require_closed(self, app: App, source: Path, target: Path, purpose: str) -> None:
        if self._portable_moves(source, target) and running(source):
            raise AppRunning(
                app.id, f"Close {app.name} first: its portable data moves to {purpose}."
            )

    def _carry_portable(
        self, app: App, source: Path, target: Path, purpose: str
    ) -> list[tuple[Path, Path]]:
        """Move the portable-mode folders; returns the moves so a failed next step can undo them."""
        self._require_closed(app, source, target, purpose)
        done: list[tuple[Path, Path]] = []
        try:
            for folder, moved in self._portable_moves(source, target):
                folder.rename(moved)
                done.append((folder, moved))
        except OSError:
            self._undo_moves(done)
            raise
        return done

    @staticmethod
    def _undo_moves(moves: list[tuple[Path, Path]]) -> None:
        for old, new in reversed(moves):
            with contextlib.suppress(OSError):
                new.rename(old)

    def _remove_file(self, app: App, path: Path) -> None:
        self._owned(app, path)
        if running(path):
            raise AppRunning(
                app.id, f"{app.name} is running. Close it before removing this version."
            )
        path.unlink(missing_ok=True)
        with contextlib.suppress(OSError):
            path.parent.rmdir()

    def _retire_files(
        self,
        app: App,
        installed: Installed,
        candidates: Sequence[Path],
        records: dict[str, Installed] | None = None,
    ) -> Installed:
        """Delete superseded copies when closed; keep any still-running ones tracked."""
        remaining: list[Path] = []
        for path in dict.fromkeys(candidates):
            if path in (installed.path, installed.previous):
                continue
            try:
                self._owned(app, path)
            except ValueError:
                continue
            try:
                self._remove_file(app, path)
            except (OSError, ValueError):
                if path.is_file():
                    remaining.append(path)
        kept = tuple(remaining)
        if kept != installed.retired:
            installed = replace(installed, retired=kept)
            with contextlib.suppress(OSError, ValueError):
                current = self.records() if records is None else records
                current[app.id] = installed
                self._save(current)
        return installed

    def _install_checks(
        self, app: App, release: Release
    ) -> tuple[dict[str, Installed], Installed | None]:
        # Settings may change during a download, so use the catalog's current preferences.
        current = next((a for a in self.apps if a.id == app.id and a.repo == app.repo), None)
        if current is None or current.manual:
            raise ValueError("Add this app to your library before installing it.")
        if release.prerelease and not current.include_prereleases:
            raise ValueError("Set Release channel to Preview before installing a preview.")
        if (
            not re.fullmatch(VERSION, release.version)
            or Path(release.name).name != release.name
            or Path(release.name).suffix.lower() != ".appimage"  # what _owned requires later
        ):
            raise ValueError("The release has an unsafe filename or version.")
        records = self.records()
        old = records.get(app.id)
        if old and not old.managed:
            # Ignore legacy links; a successful install replaces only their registry entry.
            old = None
        if old and version_key(release.version) < version_key(old.version):
            raise ValueError(
                "The selected release is older than the installed version; it was kept."
            )
        return records, old

    def _prepare_install(self, app: App, release: Release) -> _InstallPlan:
        _, old = self._install_checks(app, release)
        root = self._owned(app, old.path) if old else self.apps_dir.resolve() / app.id
        if root.is_symlink():
            raise ValueError("The installation folder is a symbolic link.")
        made_root = not root.exists()
        if made_root:
            root.mkdir(parents=True)
            (root / ".appglider").write_text(self._marker(app))
        elif not self._has_marker(root, app):
            raise ValueError("The installation folder belongs to another application.")
        try:
            self._clear_stale_stages(root)
            version_dir = root / release.version
            if version_dir.is_symlink():
                raise ValueError("The installation folder is a symbolic link.")
            destination = version_dir / release.name
            if destination.is_symlink():
                raise ValueError("The installed file is a symbolic link.")
            exists = destination.exists()
        except BaseException:
            if made_root:
                self._remove_empty_root(root)
            raise
        return _InstallPlan(root, old, destination, exists, made_root)

    def _verify_existing(self, release: Release, destination: Path) -> _Stamp:
        """Check a file already at `destination` is this release; runs outside the lock."""
        stamp, digest = _hash_file(destination)
        if digest != release.sha256 or stamp[1] != release.size:
            raise ValueError("The existing version has a different checksum; it was kept.")
        check_appimage(destination)
        return stamp

    def _remove_empty_root(self, root: Path) -> None:
        # Drop the ownership marker and folder only when nothing else is left inside.
        with contextlib.suppress(OSError):
            marker = root / ".appglider"
            if [entry.name for entry in root.iterdir()] == [marker.name]:
                marker.unlink()
                root.rmdir()

    def install(
        self,
        app: App,
        release: Release,
        cancel: Event,
        progress: Progress,
        warnings: list[str] | None = None,
    ) -> Installed:
        """Download, verify and activate a release.

        A warning about the after-install command is appended to `warnings`, when given.
        """
        # The download runs outside the library lock so other changes are not blocked by it.
        with self._lock():
            plan = self._prepare_install(app, release)
        if plan.exists:
            plan = replace(plan, stamp=self._verify_existing(release, plan.destination))
        if plan.old and plan.exists and plan.old.path == plan.destination:
            check_cancel(cancel)
            return plan.old
        if plan.old:
            # Asked again on activation; checked now so a running app is not downloaded for.
            self._require_closed(app, plan.old.path, plan.destination, "the new version")
        stage: Path | None = None
        try:
            if not plan.exists:
                # Named and made executable like the final file, so the before-install
                # command sees the same kind of file as for an app added from a file.
                fd, temporary = tempfile.mkstemp(
                    prefix=".download-", suffix=".AppImage", dir=plan.root
                )
                os.close(fd)
                stage = Path(temporary)
                if shutil.disk_usage(plan.root).free < release.size + FREE_SPACE_MARGIN:
                    raise ValueError("There is not enough free disk space for this download.")
                download(release, stage, cancel, progress, version_installed=bool(plan.old))
                check_appimage(stage)
                stage.chmod(0o755)
            run_before(
                self.commands,
                app,
                stage if stage is not None else plan.destination,
                release.version,
                (plan.old.version if plan.old else "") or "",
                cancel,
                progress,
                "Your current version was kept." if plan.old else f"{app.name} was not installed.",
            )
            check_cancel(cancel)
            # Reading the menu metadata runs the AppImage's own runtime, so it happens here,
            # on the verified file, rather than while the library lock is held.
            # It is only saved once the install is active, so a failed one leaves the
            # details of the version that stays.
            metadata = self.read_desktop_metadata(
                app, stage if stage is not None else plan.destination, plan.destination
            )
            with self._lock():
                installed = self._activate_install(app, release, plan, stage)
                self.save_desktop_metadata(app, metadata)
                old = plan.old
                if old:
                    installed = self._retire_files(
                        app,
                        installed,
                        (*old.retired, *([old.previous] if old.previous else ())),
                    )
                try:
                    self._shortcut(app, installed.path)
                except OSError as error:
                    raise ValueError(
                        f"{app.name} was installed, but its shortcut could not be saved: {error}"
                    ) from error
            self.update_desktop_database()
        except BaseException:
            if stage is not None:
                stage.unlink(missing_ok=True)  # so a folder made for this install can go
            if plan.made_root and not plan.exists:
                self._remove_empty_root(plan.root)
            raise
        finally:
            if stage is not None:
                stage.unlink(missing_ok=True)
        warning = run_after(
            self.commands,
            app,
            installed.path,
            release.version,
            (plan.old.version if plan.old else "") or "",
            cancel,
            progress,
        )
        if warning and warnings is not None:
            warnings.append(warning)
        return installed

    def _activate_install(
        self, app: App, release: Release, plan: _InstallPlan, stage: Path | None
    ) -> Installed:
        records, old = self._install_checks(app, release)
        if old != plan.old:
            raise ValueError(
                f"The library changed while {app.name} was downloading. Try the update again."
            )
        destination = plan.destination
        version_dir = destination.parent
        if version_dir.is_symlink() or destination.is_symlink():
            raise ValueError("The installation folder is a symbolic link.")
        kept = old is not None and old.path.is_file()
        previous, previous_prerelease, previous_version = _kept_previous(old, destination)
        made_dir = not version_dir.exists()
        created = False
        moved: list[tuple[Path, Path]] = []
        try:
            version_dir.mkdir(exist_ok=True)
            if destination.exists():
                # Hashed before the lock was taken; only a cheap re-check happens here.
                if not plan.exists:
                    raise ValueError(
                        f"The library changed while {app.name} was downloading. "
                        "Try the update again."
                    )
                if _current_stamp(destination) != plan.stamp:
                    raise ValueError("The existing version changed; it was kept.")
                check_appimage(destination)
            elif stage is not None:
                os.replace(stage, destination)
                created = True
            else:
                raise ValueError("The downloaded file is missing. Try the update again.")
            if old and kept and old.path == destination:
                return old
            installed = Installed(
                destination,
                release.version,
                True,
                previous,
                release.prerelease,
                previous_prerelease,
                previous_version,
            )
            records[app.id] = installed
            if old:
                moved = self._carry_portable(app, old.path, destination, "the new version")
            self._save(records)
        except BaseException:
            self._undo_moves(moved)
            if created:
                with contextlib.suppress(OSError):
                    destination.unlink(missing_ok=True)
            if made_dir:
                with contextlib.suppress(OSError):
                    version_dir.rmdir()
            raise
        return installed

    def rollback(self, app: App) -> None:
        metadata = None
        with contextlib.suppress(OSError, ValueError):
            kept = self.records().get(app.id)
            if kept and kept.managed and kept.previous:
                self._owned(app, kept.previous)
                check_appimage(kept.previous)
                metadata = self.read_desktop_metadata(app, kept.previous, kept.previous)
        with self._lock():
            records = self.records()
            old = records.get(app.id)
            if not old or not old.managed or not old.previous:
                raise ValueError("There is no previous managed version to restore.")
            self._owned(app, old.path)
            self._owned(app, old.previous)
            check_appimage(old.previous)
            restored = old.previous.parent.name
            if old.previous_version is not None:
                restored = old.previous_version
            retired = tuple(p for p in old.retired if p not in (old.previous, old.path))
            installed = Installed(
                old.previous,
                restored or None,
                True,
                old.path,
                old.previous_prerelease,
                old.prerelease,
                (old.version or "") if app.manual else None,
                retired,
            )
            records[app.id] = installed
            moved = self._carry_portable(app, old.path, old.previous, "the restored version")
            apps = self.apps
            try:
                if app.manual and old.previous.name != app.file:
                    # The header names the file in use, so it follows the restored one.
                    self._save_repositories(
                        tuple(
                            replace(known, file=old.previous.name) if known.id == app.id else known
                            for known in apps
                        )
                    )
                self._save(records)
            except BaseException:
                self._undo_moves(moved)
                self._save_repositories(apps)
                raise
            self._retire_files(app, installed, retired, records)
            self.save_desktop_metadata(app, metadata)
            self._shortcut(app, old.previous)
        self.update_desktop_database()

    def remove(self, app: App) -> str:
        """Uninstall an app's files; returns a note to show when its portable data was kept."""
        with self._lock():
            records = self.records()
            old = records.get(app.id)
            if not old or not old.managed:
                raise ValueError("Only applications installed by this launcher can be removed.")
            paths = list(
                dict.fromkeys(p for p in (old.path, old.previous, *old.retired) if p is not None)
            )
            root = self._owned(app, old.path)
            for path in paths:
                self._owned(app, path)
                if running(path):
                    raise AppRunning(app.id, f"Close {app.name} before removing it.")
                if path.exists() and not path.is_file():
                    raise ValueError(f"The AppImage path is not a regular file: {path}")
            # Keep both binaries recoverable until the library change has been saved.
            staged: list[tuple[Path, Path]] = []
            try:
                for path in paths:
                    if not path.exists():
                        continue
                    fd, temporary = tempfile.mkstemp(prefix=".uninstall-", dir=path.parent)
                    os.close(fd)
                    stage = Path(temporary)
                    try:
                        path.rename(stage)
                    except OSError:
                        stage.unlink()
                        raise
                    staged.append((path, stage))
                del records[app.id]
                self._save(records)
            except OSError as error:
                recovery = []
                for path, stage in reversed(staged):
                    try:
                        stage.rename(path)
                    except OSError:
                        recovery.append(f"{stage} → {path}")
                if recovery:
                    raise OSError(
                        f"Uninstall failed ({error}). Restore these preserved AppImages manually: "
                        + "; ".join(recovery)
                    ) from error
                raise
            errors = []
            for path, stage in staged:
                try:
                    stage.unlink()
                except OSError as error:
                    errors.append(f"{stage}: {error}")
                with contextlib.suppress(OSError):
                    path.parent.rmdir()
            self._remove_empty_root(root)
            try:
                self._save_update_hold(app.id, False)
            except (OSError, ValueError) as error:
                errors.append(str(error))
            with contextlib.suppress(OSError):
                self._metadata_path(app).unlink(missing_ok=True)
            shortcut = self.desktop_dir / f"appglider-{app.id}.desktop"
            try:
                if (
                    not shortcut.is_symlink()
                    and shortcut.is_file()
                    and "X-AppGlider=true" in shortcut.read_text().splitlines()
                ):
                    shortcut.unlink()
            except OSError as error:
                errors.append(f"{shortcut}: {error}")
            errors.extend(self._remove_dangling_shortcuts(paths))
            if errors:
                raise OSError(
                    f"{app.name} was uninstalled, but cleanup failed: " + "; ".join(errors)
                )
            # The app's own home and settings folders are user data, so they stay.
            kept = dict.fromkeys(
                str(path.parent)
                for path in paths
                for suffix in PORTABLE_SUFFIXES
                if (folder := path.with_name(path.name + suffix)).is_dir()
                and not folder.is_symlink()
            )
            return f"Its portable data was kept in {', '.join(kept)}." if kept else ""

    # Apps added from a file on this computer (no repository)

    @staticmethod
    def _source_digest(source: Path) -> str:
        if source.is_symlink() or not source.is_file():
            raise ValueError(f"{source.name} is not a plain file.")
        with source.open("rb") as handle:
            return hashlib.file_digest(handle, "sha256").hexdigest()

    @staticmethod
    def _manual_version(version: str) -> str:
        if version and not re.fullmatch(VERSION, version):
            raise ValueError("The version is not one AppGlider can read.")
        return version

    @staticmethod
    def _hash_installed(records: dict[str, Installed], size: int) -> dict[Path, tuple[_Stamp, str]]:
        """Digests of the managed files of this size; runs outside the lock."""
        hashed: dict[Path, tuple[_Stamp, str]] = {}
        for record in records.values():
            path = record.path
            with contextlib.suppress(OSError):
                if record.managed and path not in hashed and path.stat().st_size == size:
                    hashed[path] = _hash_file(path)
        return hashed

    @staticmethod
    def _hashed_digest(path: Path, size: int, hashed: dict[Path, tuple[_Stamp, str]]) -> str | None:
        """The digest of `path` from `hashed`, under the lock; None when its size differs."""
        stamp = _current_stamp(path)
        if stamp is None or stamp[1] != size:
            return None
        known = hashed.get(path)
        if known is None or known[0] != stamp:
            raise ValueError("The library changed while the file was checked. Try again.")
        return known[1]

    def _same_file(
        self, digest: str, size: int, hashed: dict[Path, tuple[_Stamp, str]]
    ) -> tuple[str, Path] | None:
        """The app whose installed file has these exact contents, if any."""
        names = {app.id: app.name for app in self.apps}
        for app_id, record in self.records().items():
            if record.managed and self._hashed_digest(record.path, size, hashed) == digest:
                return names.get(app_id, app_id), record.path
        return None

    @staticmethod
    def _manual_folder(root: Path, version: str, digest: str) -> Path:
        """Where a file of this version goes under the app's folder; never an existing one."""
        name = version or "0.0"
        if not version or os.path.lexists(root / name):
            # A version allows only one "+"; after it the digest follows a dot.
            name = f"{name}{'.' if '+' in name else '+'}{digest[:8]}"
        folder = root / name
        if os.path.lexists(folder):
            raise ValueError("A copy of this file is already kept for this app.")
        return folder

    def add_file(
        self,
        app: App,
        source: Path,
        version: str,
        icon: bytes | None,
        cancel: Event | None = None,
        identify: bool = False,
        progress: Progress | None = None,
        warnings: list[str] | None = None,
    ) -> str:
        """Copy an AppImage from this computer into the library as a new app.

        The copy is made in `<apps>/<id>/<version>/` under AppGlider's marker, so it is owned
        like any install; the original is never changed. Returns a warning to show, or "".
        With `identify`, the name (when it is still the one from the file name), version and
        icon are read from the placed copy, which runs its runtime. `cancel` stops the copy.
        The before-install command runs on the placed copy and can stop the add; a warning
        about the after-install command is appended to `warnings`, when given.
        """
        if app != manual_app(app.name, app.file, app_id=app.id) or source.name != app.file:
            raise ValueError("Invalid file details.")
        version = self._manual_version(version)
        png = normalise_icon(icon) if icon is not None else None
        digest = self._source_digest(source)
        size = source.stat().st_size
        hashed = self._hash_installed(self.records(), size)
        with self._lock():
            if len(self.apps) >= MAX_APPS:
                raise ValueError(f"The library supports up to {MAX_APPS} apps.")
            if any(known.id == app.id for known in self.apps):
                raise ValueError("This app is already in the library.")
            same = self._same_file(digest, size, hashed)
            if same is not None:
                raise ValueError(f"{source.name} is already in the library as {same[0]}.")
            root = self.apps_dir.resolve() / app.id
            if os.path.lexists(root):
                raise ValueError("The installation folder already exists.")
            root.mkdir(parents=True)
            (root / ".appglider").write_text(self._marker(app))
        folder = root
        committed = False
        try:
            folder = self._manual_folder(root, version, digest)
            placed = place_appimage(source, folder, cancel)
            if identify:
                app, version, png = self._identified(app, source, placed, version, png, cancel)
            metadata = self.read_desktop_metadata(app, placed, placed)
            run_before(
                self.commands,
                app,
                placed,
                version,
                "",
                cancel or Event(),
                progress or _ignore_progress,
                f"{app.name} was not added.",
            )
            warning = ""
            with self._lock():
                apps = self.apps
                if any(known.id == app.id for known in apps):
                    raise ValueError("This app is already in the library.")
                records = self.records()
                self._save_repositories((*apps, app))
                records[app.id] = Installed(placed, version or None, True)
                try:
                    self._save(records)
                except BaseException:
                    self._save_repositories(apps)
                    raise
                committed = True  # from here the app is in the library; nothing is undone
                if png is not None:
                    try:
                        self._write_icon(app, png)
                    except (OSError, ValueError) as error:
                        warning = f" Icon could not be saved: {error}"
                try:
                    self.save_desktop_metadata(app, metadata)
                except (OSError, ValueError) as error:
                    warning += f" Its menu details could not be saved: {error}"
                try:
                    self._shortcut(app, placed)
                except (OSError, ValueError) as error:
                    warning += f" Its menu shortcut could not be saved: {error}"
            with contextlib.suppress(OSError, subprocess.SubprocessError):
                self.update_desktop_database()
            hook_warning = run_after(
                self.commands,
                app,
                placed,
                version,
                "",
                cancel or Event(),
                progress or _ignore_progress,
            )
            if hook_warning and warnings is not None:
                warnings.append(hook_warning)
        except BaseException:
            if committed:
                raise
            if folder != root:
                with contextlib.suppress(OSError):
                    (folder / source.name).unlink(missing_ok=True)
                    folder.rmdir()
            self._remove_empty_root(root)
            raise
        return warning

    def _identified(
        self,
        app: App,
        source: Path,
        placed: Path,
        version: str,
        png: bytes | None,
        cancel: Event | None,
    ) -> tuple[App, str, bytes | None]:
        """Name, version and icon read from the placed copy; what it lacks stays as given."""
        identity = read_identity(placed, clean_environment())
        if cancel is not None:
            check_cancel(cancel)
        if identity.name and app.name == name_from_file(source.name):
            with contextlib.suppress(ValueError):
                app = manual_app(identity.name, app.file, app_id=app.id)
        found = release_version(identity.version)
        if found and re.fullmatch(VERSION, found):
            version = found
        if png is None and identity.icon:
            with contextlib.suppress(ValueError):
                png = normalise_icon(identity.icon)
        return app, version, png

    def _write_icon(self, app: App, png: bytes) -> None:
        directory = self.data_dir / "icons"
        if directory.is_symlink():
            raise ValueError("The icon folder is a symbolic link; it was left untouched.")
        atomic_bytes(directory / f"{app.id}.png", png)

    def replace_file(
        self,
        app: App,
        source: Path,
        version: str,
        cancel: Event | None = None,
        identify: bool = False,
        progress: Progress | None = None,
        warnings: list[str] | None = None,
    ) -> None:
        """Make a newer AppImage from this computer the active file, keeping the old one.

        The old file becomes the roll-back copy (the one before it is removed), exactly as
        after an update, and portable-mode folders follow the active file. With `identify`, the
        version is read from the placed copy (which runs its runtime); `cancel` stops the copy.
        The before-install command runs on the placed copy and can stop the replacement; a
        warning about the after-install command is appended to `warnings`, when given.
        """
        version = self._manual_version(version)
        if not valid_file_name(source.name):
            raise ValueError("Choose a file whose name ends in .AppImage.")
        digest = self._source_digest(source)
        size = source.stat().st_size
        hashed = self._hash_installed(
            {key: value for key, value in self.records().items() if key == app.id}, size
        )
        with self._lock():
            current = next((known for known in self.apps if known.id == app.id), None)
            if current is None or not current.manual:
                raise ValueError("Only an app added from a file can be replaced by a file.")
            old = self.records().get(app.id)
            if old is None or not old.managed:
                raise ValueError(f"{current.name} is not installed.")
            root = self._owned(current, old.path)
            if self._hashed_digest(old.path, size, hashed) == digest:
                raise ValueError("This is the file already in use.")
            folder = self._manual_folder(root, version, digest)
        self._require_closed(current, old.path, folder / source.name, "the new file")
        activated = False
        # Only what this call made is undone: another replace may have taken the same folder.
        made_folder = not os.path.lexists(folder)
        placed: Path | None = None
        try:
            placed = place_appimage(source, folder, cancel)
            if identify:
                version = self._identified(current, source, placed, version, None, cancel)[1]
            metadata = self.read_desktop_metadata(current, placed, placed)
            run_before(
                self.commands,
                current,
                placed,
                version,
                old.version or "",
                cancel or Event(),
                progress or _ignore_progress,
                "Your current version was kept.",
            )
            with self._lock():
                records = self.records()
                if records.get(app.id) != old:
                    raise ValueError(
                        f"The library changed while {current.name} was copied. Try again."
                    )
                previous, previous_prerelease, previous_version = _kept_previous(
                    old, placed, manual=True
                )
                moved = self._carry_portable(current, old.path, placed, "the new file")
                installed = Installed(
                    placed,
                    version or None,
                    True,
                    previous,
                    False,
                    previous_prerelease,
                    previous_version,
                )
                records[app.id] = installed
                apps = self.apps
                try:
                    if source.name != current.file:  # the header names the file in use
                        self._save_repositories(
                            tuple(
                                replace(known, file=source.name) if known.id == app.id else known
                                for known in apps
                            )
                        )
                    self._save(records)
                except BaseException:
                    self._undo_moves(moved)
                    self._save_repositories(apps)
                    raise
                activated = True
                self.save_desktop_metadata(current, metadata)
                self._retire_files(
                    current,
                    installed,
                    (*old.retired, *([old.previous] if old.previous else ())),
                    records,
                )
                try:
                    self._shortcut(current, placed)
                except OSError as error:
                    raise ValueError(
                        f"{current.name} was replaced, but its shortcut could not be saved: {error}"
                    ) from error
            self.update_desktop_database()
            hook_warning = run_after(
                self.commands,
                current,
                placed,
                version,
                old.version or "",
                cancel or Event(),
                progress or _ignore_progress,
            )
            if hook_warning and warnings is not None:
                warnings.append(hook_warning)
        except BaseException:
            if not activated:
                with contextlib.suppress(OSError):
                    if placed is not None:
                        placed.unlink(missing_ok=True)
                    if made_folder:
                        folder.rmdir()
            raise

    def remove_file_app(self, app: App) -> str:
        """Uninstall an app added from a file and drop it: with no repository, nothing is left.

        Returns the note from `remove`.
        """
        try:
            note = self.remove(app)
        except OSError:
            with contextlib.suppress(ValueError):
                self.remove_repository(app.id)
            raise
        self.remove_repository(app.id)
        return note
