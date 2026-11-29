"""Installation records and the file checks the library and its mixins share."""

import hashlib
import os
from dataclasses import dataclass
from pathlib import Path

from appglider.core.catalog import MAX_APPS as MAX_APPS  # one limit for every list

# What a file's identity, size and change time were when it was hashed. Hashing runs outside
# the library lock (a large AppImage takes longer than other changes wait for it), so the
# result is trusted under the lock only while the stamp still matches.
Stamp = tuple[int, int, int]


def stamp_of(info: os.stat_result) -> Stamp:
    return info.st_ino, info.st_size, info.st_mtime_ns


def hash_file(path: Path) -> tuple[Stamp, str]:
    with path.open("rb") as handle:
        before = stamp_of(os.fstat(handle.fileno()))
        digest = hashlib.file_digest(handle, "sha256").hexdigest()
        if stamp_of(os.fstat(handle.fileno())) != before:
            raise OSError(f"{path.name} changed while it was read.")
    return before, digest


def current_stamp(path: Path) -> Stamp | None:
    try:
        return stamp_of(path.stat())
    except OSError:
        return None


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


def kept_previous(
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
