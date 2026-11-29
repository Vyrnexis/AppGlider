"""The example catalog as apps, for tests that need a library of real-looking applications."""

from pathlib import Path

from appglider.core.catalog import KNOWN_IDS, custom_app
from appglider.core.catalogfile import read
from appglider.install.library import Library

STARTER = Path(__file__).parents[1] / "docs" / "catalogs" / "artcraft.toml"
_BY_REPO = {entry.repo: entry for entry in read(STARTER).entries}
STARTER_ENTRIES = tuple(_BY_REPO[repo] for repo in KNOWN_IDS)
APPS = tuple(
    custom_app(entry.repo, entry.name, not entry.stable_only, entry.build, entry.description)
    for entry in STARTER_ENTRIES
)


def stock(library: Library) -> Library:
    """Fill a fresh library with the example apps, as importing the starter catalog does."""
    library.system_data_dirs = ()  # never read the real /usr/share
    library.import_catalog(STARTER_ENTRIES)
    return library


def make_test_library(
    root: Path,
    *,
    data_dir: Path | None = None,
    apps_dir: Path | None = None,
    desktop_dir: Path | None = None,
) -> Library:
    """An empty library whose every folder is under ``root``, so no test reads or writes the
    real ~/.local/share/applications, ~/.config/autostart or /usr/share/applications."""
    root = Path(root)
    library = Library(
        data_dir or root / "data",
        apps_dir or root / "apps",
        desktop_dir=desktop_dir or root / "desktop",
        autostart_dir=root / "autostart",
    )
    library.system_data_dirs = ()
    return library


def reopen(library: Library) -> Library:
    """A second library over the same folders, as a restart would open it."""
    other = Library(
        library.data_dir,
        library.apps_dir,
        desktop_dir=library.desktop_dir,
        autostart_dir=library.autostart_dir,
    )
    other.system_data_dirs = library.system_data_dirs
    return other
