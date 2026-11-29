"""Apps added from a file on this computer, which have no repository (`ManualFilesMixin`)."""

from __future__ import annotations

import contextlib
import hashlib
import os
import re
import subprocess
from collections.abc import Sequence
from pathlib import Path
from threading import Event
from typing import TYPE_CHECKING

from appglider.core.catalog import App, manual_app, valid_file_name
from appglider.github.download import Progress
from appglider.github.icons import normalise_icon
from appglider.github.versions import VERSION, check_cancel, release_version
from appglider.install.appimage import clean_environment
from appglider.install.desktopentry import read_identity
from appglider.install.hooks import InstallCommands, run_after, run_before
from appglider.install.place import name_from_file, place_appimage
from appglider.install.records import (
    MAX_APPS,
    Installed,
    Stamp,
    current_stamp,
    hash_file,
    kept_previous,
)
from appglider.install.shortcuts import ShortcutsMixin


def _ignore_progress(message: str, received: int, total: int) -> None:
    pass


class ManualFilesMixin(ShortcutsMixin):
    """Adding, replacing and removing apps that came from a file, as part of `Library`.

    The members below belong to `Library`; they are declared here so the mixin type-checks on
    its own. The stubs exist only for the type checker and never replace `Library`'s own.
    """

    apps_dir: Path
    commands: InstallCommands

    if TYPE_CHECKING:

        def _marker(self, app: App) -> str: ...

        def _write_icon(self, app: App, png: bytes) -> None: ...

        def _save_repositories(self, apps: tuple[App, ...]) -> None: ...

        def _save(self, records: dict[str, Installed], drop: set[str] | None = None) -> None: ...

        def _require_closed(self, app: App, source: Path, target: Path, purpose: str) -> None: ...

        def _commit_active(
            self,
            app: App,
            records: dict[str, Installed],
            installed: Installed,
            source: Path | None,
            purpose: str,
        ) -> None: ...

        def _remove_file(self, app: App, path: Path) -> None: ...

        def _retire_files(
            self,
            app: App,
            installed: Installed,
            candidates: Sequence[Path],
            records: dict[str, Installed] | None = None,
        ) -> Installed: ...

        def _remove_empty_root(self, root: Path) -> None: ...

        def remove(self, app: App) -> str: ...

        def remove_repository(self, app_id: str) -> None: ...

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
    def _hash_installed(records: dict[str, Installed], size: int) -> dict[Path, tuple[Stamp, str]]:
        """Digests of the managed files of this size; runs outside the lock."""
        hashed: dict[Path, tuple[Stamp, str]] = {}
        for record in records.values():
            path = record.path
            with contextlib.suppress(OSError):
                if record.managed and path not in hashed and path.stat().st_size == size:
                    hashed[path] = hash_file(path)
        return hashed

    @staticmethod
    def _hashed_digest(path: Path, size: int, hashed: dict[Path, tuple[Stamp, str]]) -> str | None:
        """The digest of `path` from `hashed`, under the lock; None when its size differs."""
        stamp = current_stamp(path)
        if stamp is None or stamp[1] != size:
            return None
        known = hashed.get(path)
        if known is None or known[0] != stamp:
            raise ValueError("The library changed while the file was checked. Try again.")
        return known[1]

    def _same_file(
        self, digest: str, size: int, hashed: dict[Path, tuple[Stamp, str]]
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
                previous, previous_prerelease, previous_version = kept_previous(
                    old, placed, manual=True
                )
                installed = Installed(
                    placed,
                    version or None,
                    True,
                    previous,
                    False,
                    previous_prerelease,
                    previous_version,
                )
                self._commit_active(current, records, installed, old.path, "the new file")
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
