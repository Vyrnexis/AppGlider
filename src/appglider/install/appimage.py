"""Checks and environment shared by installing, launching and reading AppImages."""

import contextlib
import os
import shutil
from pathlib import Path

from appglider.github.versions import architecture

# AppImageLauncher otherwise offers to "integrate" an AppImage it sees start, which moves
# the file into ~/Applications and out of the folder AppGlider manages.
NO_INTEGRATION = {"APPIMAGELAUNCHER_DISABLE": "1"}

# Free space left over after copying or downloading an AppImage.
FREE_SPACE_MARGIN = 64 * 1024 * 1024

LOG_TAIL_BYTES = 8192
LOG_TAIL_LINES = 12
FUSE_MARKERS = (
    "libfuse.so.2",
    "dlopen(): error loading libfuse",
    "fusermount",
    "cannot mount appimage",
    "fuse: device not found",
)
FUSE_HELP = (
    "AppImages need FUSE to start. Install your distribution's FUSE 2 package "
    "(often called fuse2 or libfuse2), then try again."
)

NIXOS_MARKER = Path("/etc/NIXOS")
BINFMT_DIR = Path("/proc/sys/fs/binfmt_misc")
NIXOS_APPIMAGE_HELP = (
    "NixOS cannot start AppImages until AppImage support is turned on. Add "
    "programs.appimage.enable = true; and programs.appimage.binfmt = true; to your NixOS "
    "configuration, run sudo nixos-rebuild switch, then try again."
)


def log_tail(path: Path) -> str:
    """The last few non-empty lines of a log; reads only its end and never fails."""
    try:
        with path.open("rb") as source:
            source.seek(0, os.SEEK_END)
            source.seek(max(0, source.tell() - LOG_TAIL_BYTES))
            data = source.read(LOG_TAIL_BYTES)
    except OSError:
        return ""
    lines = [line.rstrip() for line in data.decode("utf-8", "replace").splitlines()]
    return "\n".join([line for line in lines if line.strip()][-LOG_TAIL_LINES:])


def fuse_explanation(text: str) -> str | None:
    """Plain advice when the text shows the AppImage could not start for lack of FUSE."""
    lowered = text.lower()
    return FUSE_HELP if any(marker in lowered for marker in FUSE_MARKERS) else None


def check_appimage(path: Path) -> None:
    with path.open("rb") as source:
        head = source.read(20)
    if (
        head[:4] != b"\x7fELF"
        or head[4:6] != b"\x02\x01"
        or head[8:11] != b"AI\x02"
        or len(head) < 20
    ):
        raise ValueError("The selected file is not a type 2 AppImage.")
    machine = int.from_bytes(head[18:20], "little")
    expected = {"x86_64": 62, "aarch64": 183}[architecture()]
    if machine != expected:
        raise ValueError("This AppImage was built for a different CPU architecture.")


def clean_environment() -> dict[str, str]:
    """This process's environment without what a running AppImage sets for itself.

    Another AppImage started with it must not inherit our mount's libraries or certificates.
    """
    environment = os.environ.copy()
    appdir = environment.get("APPDIR")
    if appdir:
        for name in ("SSL_CERT_FILE", "SSL_CERT_DIR"):
            value = environment.get(name)
            if value and Path(value).is_relative_to(Path(appdir)):
                environment.pop(name)
    for name in (
        "APPIMAGE",
        "APPDIR",
        "ARGV0",
        "OWD",
        "LD_LIBRARY_PATH",
        "LD_PRELOAD",
        "PYTHONHOME",
        "PYTHONPATH",
        "QT_PLUGIN_PATH",
        "QT_QPA_PLATFORM_PLUGIN_PATH",
        "QML2_IMPORT_PATH",
        "QML_IMPORT_PATH",
    ):
        environment.pop(name, None)
    return environment | NO_INTEGRATION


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
