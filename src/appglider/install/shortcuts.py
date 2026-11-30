"""Menu entries, the launcher shortcut, autostart and saved desktop metadata."""

import contextlib
import json
import os
import shlex
import shutil
import subprocess
from pathlib import Path
from threading import Event
from typing import TYPE_CHECKING

from appglider import APP_TASKBAR_ICON
from appglider.core.catalog import App
from appglider.core.storage import atomic_bytes, atomic_json
from appglider.install.appimage import NO_INTEGRATION, check_appimage, clean_environment
from appglider.install.desktopentry import (
    MAX_DESKTOP_BYTES,
    DesktopMetadata,
    Groups,
    extract_desktop_groups,
    metadata_from_groups,
    parse_groups,
    valid_groups,
)
from appglider.install.launch_options import LaunchOptions

if TYPE_CHECKING:
    from appglider.install.records import Installed

AUTOSTART_FLAG = "--tray"
# Raised when entries change, so refresh_shortcuts rewrites the older ones.
METADATA_MARKER = "X-AppGlider-Metadata=2"
DATABASE_SECONDS = 10
NAME_SUFFIX = " (AppGlider)"
DEFAULT_DATA_DIRS = "/usr/local/share:/usr/share"


def desktop_exec(arguments: list[str]) -> str:
    quoted = []
    for argument in arguments:
        if any(ord(c) < 32 or ord(c) == 127 for c in argument):
            raise ValueError("The shortcut command contains control characters.")
        escaped = argument.replace("\\", "\\\\\\\\").replace("%", "%%")
        for char in ('"', "`", "$"):
            escaped = escaped.replace(char, "\\\\" + char)
        quoted.append(f'"{escaped}"')
    return " ".join(quoted)


def launcher_exec(arguments: list[str]) -> str:
    """The Exec line of AppGlider's own entries, kept away from AppImageLauncher too."""
    return desktop_exec(
        ["env", *(f"{name}={value}" for name, value in NO_INTEGRATION.items()), *arguments]
    )


def needs_rewrite(current: str, arguments: list[str], packaged: bool) -> bool:
    """Whether an owned entry running `current` should be rewritten to run `arguments`.

    The same target in an older format is rewritten; another target only when it is gone
    or this is a packaged image newer than it.
    """
    try:
        target = exec_target(shlex.split(current))
        if target == arguments[0]:
            return True
        age = Path(target).stat().st_mtime_ns  # a missing target raises: repair it
        return packaged and Path(arguments[0]).stat().st_mtime_ns > age
    except (ValueError, IndexError, OSError):
        return True


class ShortcutsMixin:
    """Menu entry, launcher and autostart behaviour of `Library`.

    The members below belong to `Library`; they are declared here so the mixin type-checks on
    its own. The stubs exist only for the type checker and never replace `Library`'s own.
    """

    data_dir: Path
    desktop_dir: Path
    autostart_dir: Path
    system_data_dirs: tuple[Path, ...]

    if TYPE_CHECKING:

        @property
        def apps(self) -> tuple[App, ...]: ...

        def records(self) -> dict[str, Installed]: ...

        def launch_options(self, app_id: str) -> LaunchOptions: ...

        def icon_path(self, app: App) -> Path: ...

        def _lock(self, timeout: float = ...) -> contextlib.AbstractContextManager[None]: ...

        def _owned(self, app: App, path: Path) -> Path: ...

    def _remove_dangling_shortcuts(self, removed: list[Path]) -> list[str]:
        """Delete AppGlider's menu entries that launch a removed AppImage.

        Entries without the X-AppGlider marker belong to someone else and are left alone,
        even when they launch the removed file.
        """
        targets = {str(path) for path in removed}
        errors: list[str] = []
        try:
            entries = sorted(self.desktop_dir.glob("*.desktop"))
        except OSError:
            return errors
        for entry in entries:
            try:
                if entry.is_symlink() or not entry.is_file():
                    continue
                lines = entry.read_text().splitlines()
                if "X-AppGlider=true" not in lines:
                    continue
                command = next(shlex.split(line[5:]) for line in lines if line.startswith("Exec="))
            except (OSError, ValueError, StopIteration):
                continue
            if exec_target(command) in targets:
                try:
                    entry.unlink()
                except OSError as error:
                    errors.append(f"{entry}: {error}")
        return errors

    def create_shortcut(self, app: App) -> str:
        """Write the app's menu entry; returns the name it shows."""
        with contextlib.suppress(OSError, ValueError):
            current = self.records().get(app.id)
            if current and current.managed and current.path.is_file():
                self._owned(app, current.path)
                check_appimage(current.path)
                self.collect_desktop_metadata(app, current.path, current.path)
        with self._lock():
            installed = self.records().get(app.id)
            if not installed or not installed.managed or not installed.path.is_file():
                raise ValueError("Install this app with AppGlider first.")
            self._owned(app, installed.path)
            name = self._shortcut(app, installed.path)
        self.update_desktop_database()
        return name

    def refresh_shortcuts(self, cancel: Event | None = None) -> int:
        """Rewrite menu entries from older versions: the app's own details, current Exec.

        Only entries AppGlider wrote for apps it manages are touched, and none is created.
        Run it away from the Qt thread: it starts each app's runtime to read the entry.
        """
        changed = 0
        foreign: set[str] | None = None  # read once, when the first entry needs rewriting
        for app in self.apps:
            if cancel is not None and cancel.is_set():
                break
            shortcut = self.desktop_dir / f"appglider-{app.id}.desktop"
            try:
                installed = self.records().get(app.id)
                if (
                    installed is None
                    or not installed.managed
                    or not installed.path.is_file()
                    or not self._owned_shortcut(shortcut)
                    or METADATA_MARKER in shortcut.read_text().splitlines()
                ):
                    continue
                self._owned(app, installed.path)
                check_appimage(installed.path)
                self.collect_desktop_metadata(app, installed.path, installed.path)
                with self._lock():
                    current = self.records().get(app.id)
                    if current is None or current.path != installed.path:
                        continue
                    if METADATA_MARKER in shortcut.read_text().splitlines():
                        continue
                    if foreign is None:
                        foreign = self._foreign_names()
                    self._shortcut(app, installed.path, foreign)
                changed += 1
            except (OSError, ValueError, UnicodeDecodeError):
                continue
        if changed:
            self.update_desktop_database()
        return changed

    def refresh_launcher_shortcut(self, arguments: list[str], packaged: bool) -> Path:
        """Write the menu entry unless that would needlessly repoint a working one.

        An existing entry is kept while its target still exists, except that a packaged
        image newer than that target takes over. Development runs never repoint it.
        """
        shortcut = self.desktop_dir / "appglider.desktop"
        if shortcut.is_file() and not shortcut.is_symlink():
            lines = shortcut.read_text().splitlines()
            current = next((line[5:] for line in lines if line.startswith("Exec=")), "")
            if "X-AppGlider=true" in lines:
                self._refresh_launcher_icon()
                if current == launcher_exec(arguments) or not needs_rewrite(
                    current, arguments, packaged
                ):
                    return shortcut
        return self.create_launcher_shortcut(arguments)

    def _refresh_launcher_icon(self) -> None:
        """Replace the shortcut's icon copy when a new AppGlider ships a different icon."""
        icon = self.data_dir / "icons" / "appglider.png"
        if icon.parent.is_symlink() or icon.is_symlink():
            return
        with contextlib.suppress(OSError):
            data = APP_TASKBAR_ICON.read_bytes()
            if not icon.is_file() or icon.read_bytes() != data:
                atomic_bytes(icon, data)

    def _write_launcher_icon(self) -> Path:
        icon = self.data_dir / "icons" / "appglider.png"
        if icon.parent.is_symlink() or icon.is_symlink():
            raise OSError("The shortcut icon path is a symbolic link; it was left untouched.")
        atomic_bytes(icon, APP_TASKBAR_ICON.read_bytes())
        return icon

    @property
    def autostart_file(self) -> Path:
        return self.autostart_dir / "appglider.desktop"

    def _autostart_lines(self) -> list[str] | None:
        """Return our autostart entry's lines, or None if it is absent, foreign or a link."""
        path = self.autostart_file
        try:
            if path.is_symlink() or not path.is_file():
                return None
            lines = path.read_text().splitlines()
        except (OSError, ValueError):
            return None
        return lines if "X-AppGlider=true" in lines else None

    def autostart_enabled(self) -> bool:
        return self._autostart_lines() is not None

    def enable_autostart(self, arguments: list[str]) -> Path:
        """Write the login entry that opens AppGlider in the tray."""
        command = launcher_exec([*arguments, AUTOSTART_FLAG])
        path = self.autostart_file
        if (path.is_symlink() or path.exists()) and self._autostart_lines() is None:
            raise OSError(
                f"{path} already exists and belongs to another application; it was left untouched."
            )
        self.autostart_dir.mkdir(parents=True, exist_ok=True)
        icon = self._write_launcher_icon()
        atomic_bytes(
            path,
            (
                "[Desktop Entry]\nType=Application\nName=AppGlider\n"
                "Comment=Install, update and launch Linux AppImages\n"
                f"Exec={command}\nIcon={icon}\nTerminal=false\n"
                "X-GNOME-Autostart-enabled=true\nX-AppGlider=true\n"
            ).encode(),
        )
        return path

    def disable_autostart(self) -> None:
        """Remove our entry; a link or a file without our marker is never touched."""
        path = self.autostart_file
        if self._autostart_lines() is not None:
            path.unlink(missing_ok=True)
        elif path.is_symlink() or path.exists():
            raise OSError(f"{path} belongs to another application; it was left untouched.")

    def refresh_autostart(self, arguments: list[str], packaged: bool) -> None:
        """Repair our entry when its target is gone or a newer packaged image runs.

        Like the menu shortcut, a development run or an older image never repoints a working
        entry, and the entry is never created here.
        """
        lines = self._autostart_lines()
        if lines is None:
            return
        current = next((line[5:] for line in lines if line.startswith("Exec=")), "")
        if current != launcher_exec([*arguments, AUTOSTART_FLAG]) and needs_rewrite(
            current, arguments, packaged
        ):
            self.enable_autostart(arguments)

    def create_launcher_shortcut(self, arguments: list[str]) -> Path:
        command = launcher_exec(arguments)
        self.desktop_dir.mkdir(parents=True, exist_ok=True)
        shortcut = self.desktop_dir / "appglider.desktop"
        if shortcut.is_symlink() or (
            shortcut.exists() and "X-AppGlider=true" not in shortcut.read_text().splitlines()
        ):
            raise OSError("The existing AppGlider shortcut belongs to another application.")
        icon = self._write_launcher_icon()
        atomic_bytes(
            shortcut,
            (
                "[Desktop Entry]\nType=Application\nName=AppGlider\n"
                "Comment=Install, update and launch Linux AppImages\n"
                f"Exec={command}\nIcon={icon}\nTerminal=false\n"
                "Categories=Utility;\nX-AppGlider=true\n"
            ).encode(),
        )
        return shortcut

    def _owned_shortcut(self, shortcut: Path) -> bool:
        """Whether this is a regular menu entry that AppGlider wrote."""
        try:
            return (
                not shortcut.is_symlink()
                and shortcut.is_file()
                and "X-AppGlider=true" in shortcut.read_text().splitlines()
            )
        except (OSError, UnicodeDecodeError):
            return False

    def _metadata_path(self, app: App) -> Path:
        return self.data_dir / "desktop" / f"{app.id}.json"

    @staticmethod
    def _stamp(path: Path) -> dict[str, object]:
        info = path.stat()
        return {"path": str(path), "size": info.st_size, "mtime_ns": info.st_mtime_ns}

    def read_desktop_metadata(
        self, app: App, source: Path, installed: Path
    ) -> tuple[dict[str, object], Groups | None] | None:
        """Read the menu details inside a verified AppImage, without saving them.

        `source` is the file to read; `installed` is where it is, or is about to be, kept,
        which is what the saved details are tied to along with its size and modification
        time. Returns None when the saved details already match or cannot be read, and
        otherwise what `save_desktop_metadata` keeps. This runs the AppImage's own runtime.
        """
        try:
            stamp = {**self._stamp(source), "path": str(installed)}
            cached = self._cached_groups(app)
            if cached is not None and cached[0] == stamp:
                return None
            return stamp, extract_desktop_groups(source, app, clean_environment())
        except (OSError, ValueError):
            return None

    def save_desktop_metadata(
        self, app: App, read: tuple[dict[str, object], Groups | None] | None
    ) -> None:
        """Keep what `read_desktop_metadata` returned; without details the shortcut is plain."""
        if read is None:
            return
        stamp, groups = read
        try:
            path = self._metadata_path(app)
            if groups is None:
                path.unlink(missing_ok=True)
            elif not path.parent.is_symlink():
                atomic_json(path, {**stamp, "groups": groups})
        except (OSError, ValueError):
            pass

    def collect_desktop_metadata(self, app: App, source: Path, installed: Path) -> None:
        """Read and keep the menu details of a file that is already the active one."""
        self.save_desktop_metadata(app, self.read_desktop_metadata(app, source, installed))

    def _cached_groups(self, app: App) -> tuple[dict[str, object], Groups] | None:
        try:
            path = self._metadata_path(app)
            if path.parent.is_symlink() or path.is_symlink() or path.stat().st_size > 256 * 1024:
                return None
            data = json.loads(path.read_text())
            groups = valid_groups(data["groups"])
            stamp = {key: data[key] for key in ("path", "size", "mtime_ns")}
        except (OSError, ValueError, KeyError, TypeError):
            return None
        return (stamp, groups) if groups is not None else None

    def _desktop_metadata(self, app: App, path: Path) -> DesktopMetadata | None:
        cached = self._cached_groups(app)
        try:
            if cached is None or cached[0] != self._stamp(path):
                return None
        except OSError:
            return None
        return metadata_from_groups(cached[1])

    def update_desktop_database(self) -> None:
        """Ask the desktop to notice file types in the entries; a missing tool is fine."""
        tool = shutil.which("update-desktop-database")
        if tool is None:
            return
        with contextlib.suppress(OSError, subprocess.SubprocessError):
            subprocess.run(
                [tool, str(self.desktop_dir)],
                stdin=subprocess.DEVNULL,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                timeout=DATABASE_SECONDS,
                check=False,
            )

    def _foreign_names(self) -> set[str]:
        """Casefolded names of the visible menu entries AppGlider did not write. Read-only.

        Folders are read in XDG order, so a user entry hides a system one with the same file
        name (the usual way to hide an app), as the menu itself does.
        """
        folders = [self.desktop_dir, *self.system_data_dirs]
        names: set[str] = set()
        seen: set[str] = set()
        for folder in folders:
            try:
                entries = sorted(folder.glob("*.desktop"))
            except OSError:
                continue
            for entry in entries:
                if entry.name in seen:
                    continue
                seen.add(entry.name)
                try:
                    if entry.is_symlink() or not entry.is_file():
                        continue
                    with entry.open("rb") as source:
                        data = source.read(MAX_DESKTOP_BYTES + 1)
                    if len(data) > MAX_DESKTOP_BYTES:
                        continue
                    text = data.decode()
                except (OSError, UnicodeDecodeError):
                    continue
                if "X-AppGlider=true" in text.splitlines():
                    continue
                main = parse_groups(text).get("Desktop Entry", {})
                if main.get("NoDisplay", "").lower() == "true":
                    continue
                if main.get("Hidden", "").lower() == "true":
                    continue
                if main.get("Name"):
                    names.add(main["Name"].casefold())
        return names

    @staticmethod
    def _menu_name(app: App, foreign: set[str]) -> str:
        """The app's name, with a suffix only when another visible entry already uses it."""
        return app.name + NAME_SUFFIX if app.name.casefold() in foreign else app.name

    def refresh_shortcut_names(self, cancel: Event | None = None) -> int:
        """Add or drop the name suffix on AppGlider's menu entries as other apps come and go.

        Rewrites only the `Name=` line of the main section; no AppImage is started.
        Foreign entries are only read. Returns how many entries changed.
        """
        foreign = self._foreign_names()
        changed = 0
        for app in self.apps:
            if cancel is not None and cancel.is_set():
                break
            shortcut = self.desktop_dir / f"appglider-{app.id}.desktop"
            wanted = self._menu_name(app, foreign)
            try:
                if not self._owned_shortcut(shortcut):
                    continue
                if _main_name(shortcut.read_text()) in (None, wanted):
                    continue
                with self._lock():
                    if not self._owned_shortcut(shortcut):
                        continue
                    text = shortcut.read_text()
                    if _main_name(text) in (None, wanted):
                        continue
                    atomic_bytes(shortcut, _with_name(text, wanted).encode())
                changed += 1
            except (OSError, ValueError):
                continue
        if changed:
            self.update_desktop_database()
        return changed

    def _shortcut(self, app: App, path: Path, foreign: set[str] | None = None) -> str:
        """Write the app's menu entry; `foreign` is a batch's precomputed `_foreign_names()`."""
        self.desktop_dir.mkdir(parents=True, exist_ok=True)
        shortcut = self.desktop_dir / f"appglider-{app.id}.desktop"
        if shortcut.is_symlink() or (
            shortcut.exists() and "X-AppGlider=true" not in shortcut.read_text().splitlines()
        ):
            raise OSError("An existing desktop shortcut is not owned by this launcher.")
        icon = self.data_dir / "icons" / f"{app.id}.png"
        if icon.parent.is_symlink() or icon.is_symlink():
            raise OSError("The shortcut icon path is a symbolic link; it was left untouched.")
        source = self.icon_path(app)
        if source.resolve() != icon.resolve():
            atomic_bytes(icon, source.read_bytes())
        try:
            options = self.launch_options(app.id)
        except ValueError:
            options = LaunchOptions()  # launching reports the unreadable file
        name = self._menu_name(app, self._foreign_names() if foreign is None else foreign)
        text = shortcut_text(app, path, icon, self._desktop_metadata(app, path), options, name)
        atomic_bytes(shortcut, text.encode())
        return name

    def terminal_launch(self, app: App, path: Path, options: LaunchOptions) -> list[str] | None:
        """The command that opens a terminal app the way its menu entry would, else None.

        Apps whose own entry says Terminal=true get a private entry in AppGlider's data
        folder, run by the desktop, so they open in the terminal the desktop is set to use.
        """
        metadata = self._desktop_metadata(app, path)
        if metadata is None or not metadata.terminal:
            return None
        runner = desktop_runner(dict(os.environ))
        if runner is None:
            raise ValueError(TERMINAL_HELP.format(name=app.name))
        entry = self.data_dir / "launch" / f"{app.id}.desktop"
        if entry.parent.is_symlink() or entry.is_symlink():
            raise OSError("The launch entry path is a symbolic link; it was left untouched.")
        entry.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
        text = shortcut_text(app, path, self.icon_path(app), metadata, options)
        atomic_bytes(entry, text.encode())
        entry.chmod(0o700)  # KDE runs only entries outside the menu that are executable
        return [*runner, str(entry)]


TERMINAL_HELP = (
    "{name} runs in a terminal, and AppGlider found no desktop tool to open one. "
    "Add it to the app menu and open it from there."
)


def desktop_runner(environment: dict[str, str]) -> list[str] | None:
    """The desktop's own tool for running an entry, so Terminal=true uses its terminal."""
    desktops = environment.get("XDG_CURRENT_DESKTOP", "").upper().split(":")
    if "KDE" in desktops:
        for tool in ("kioclient", "kioclient6", "kioclient5"):
            if found := shutil.which(tool):
                return [found, "exec"]
    if found := shutil.which("gio"):
        return [found, "launch"]
    return None


def exec_target(command: list[str]) -> str:
    """The program a menu entry runs, past an `env NAME=value` prefix."""
    if command[:1] == ["env"]:
        command = command[1:]
        while command and "=" in command[0] and not command[0].startswith("/"):
            command = command[1:]
    return command[0] if command else ""


def shortcut_text(
    app: App,
    path: Path,
    icon: Path,
    metadata: DesktopMetadata | None,
    options: LaunchOptions,
    name: str | None = None,
) -> str:
    """The menu entry for an installed app, using the app's own details when it gave any."""
    metadata = metadata or DesktopMetadata()
    environment = NO_INTEGRATION | dict(options.environment)
    prefix = ["env", *(f"{name}={value}" for name, value in environment.items())]
    code = "%U" if metadata.urls else "%F"
    lines = [
        "[Desktop Entry]",
        "Type=Application",
        f"Name={app.name if name is None else name}",
    ]
    if metadata.comment:
        lines.append(f"Comment={metadata.comment}")
    lines += [
        f"Exec={desktop_exec([*prefix, str(path), *options.arguments])} {code}",
        f"Icon={icon}",
        f"Terminal={'true' if metadata.terminal else 'false'}",
        f"Categories={''.join(f'{item};' for item in metadata.categories) or 'Utility;'}",
    ]
    for key, values in (("MimeType", metadata.mime_types), ("Keywords", metadata.keywords)):
        if values:
            lines.append(f"{key}={''.join(f'{item};' for item in values)}")
    if metadata.wm_class:
        lines.append(f"StartupWMClass={metadata.wm_class}")
    if metadata.startup_notify is not None:
        lines.append(f"StartupNotify={'true' if metadata.startup_notify else 'false'}")
    if metadata.actions:
        lines.append(f"Actions={''.join(f'{action.id};' for action in metadata.actions)}")
    lines += ["X-AppGlider=true", METADATA_MARKER]
    for action in metadata.actions:
        command = desktop_exec([*prefix, str(path), *action.arguments])
        lines += ["", f"[Desktop Action {action.id}]", f"Name={action.name}", f"Exec={command}"]
    return "\n".join(lines) + "\n"


def _main_name(text: str) -> str | None:
    """The `Name=` value of the [Desktop Entry] group, or None without one."""
    in_main = False
    for line in text.splitlines():
        if line.startswith("["):
            in_main = line == "[Desktop Entry]"
        elif in_main and line.startswith("Name="):
            return line[5:]
    return None


def _with_name(text: str, name: str) -> str:
    """The entry with its main-section `Name=` line replaced; everything else is kept."""
    in_main = False
    lines = text.splitlines(keepends=True)
    for index, line in enumerate(lines):
        if line.startswith("["):
            in_main = line.rstrip("\r\n") == "[Desktop Entry]"
        elif in_main and line.startswith("Name="):
            lines[index] = f"Name={name}\n"
            break
    return "".join(lines)
