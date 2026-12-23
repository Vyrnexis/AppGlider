# Technical notes

How AppGlider is put together: the modules, the threads, the data it shares with 1.x and the
tests. This page is for contributors. Setting up and building is in
[Development and packaging](development.md); how the application behaves is in the
[how-it-works pages](how-it-works/files-and-folders.md). The user guide is in
[the documentation index](index.md) and at <https://appglider.org/docs/>.

AppGlider is written in Nim (ORC memory management, threads on). Its interface uses
[nimvcl](https://github.com/Vyrnexis/nimvcl), which draws every control with SDL3. GitHub
access uses AppGlider's own HTTP/1.1 client on `std/net` with the system's OpenSSL 3.

## Module map

Code lives in `src/`:

| Module | Responsibility |
| --- | --- |
| `appglider.nim` | Graphical program: command-line flags, single instance, demo and smoke modes, `--cli` |
| `appglider_cli.nim` | Command line: `list`, `add`, `install`, `update`, `check`, `check-catalog` |
| `appglider/bootstrap.nim`, `appglider/version.nim` | Data folder and library setup shared by both programs; the version |
| `appglider/instance.nim` | Single-instance lock and the local socket that wakes the running window |
| `appglider/core/` | Repository list and preferences (`catalog`, `preferences`), the settings file (`qtini`), catalog files (`catalogfile`, `toml`), atomic writes (`storage`), cancellation, paths, text and shell-style splitting |
| `appglider/github/` | HTTP and TLS (`transport`, `http`), request status, versions, release and asset selection (`assets`, `releaseinfo`), public pages (`pages`, `htmlscan`), verified downloads, icons, the community catalog check |
| `appglider/install/` | The library (`library` and the `library*` modules), records, AppImage checks, apps added from a file (`manual`, `place`), menu and login entries (`shortcuts`, `desktopentry`), launch options, install commands, processes and child processes (`processes`, `subprocess`), Update all, AppGlider's own updates |
| `appglider/ui/` | Window, pages and drawn controls. `librarywindow.nim` includes the files in `ui/mainwindow/` |
| `appglider/assets/` | Icons, the example catalog and licence texts |

Rules that keep the layers apart:

- Nothing under `core/`, `github/` or `install/` imports nimvcl, so the command line and most
  tests build without it. (`github/icons` uses SDL3_image to decode images, without a display.)
- What the window decides, as opposed to what it draws, lives in modules with no SDL or nimvcl
  import (`ui/appstatus`, `ui/viewlogic`, `ui/actionrules`, `ui/addrules`, `ui/checkrules`,
  `ui/launchrules`, `ui/linkrules`, `ui/selfrules`, `ui/pagedetails`, `ui/notices`, `ui/tokens`, `ui/mainwindow/settingshelpers`), so it can be
  tested headless.
- Every child process is started through `install/subprocess`.
- Release notes from GitHub reach the screen only through `ui/notes`.

## Threading model

- One UI thread runs the nimvcl event loop and owns every control.
- Anything that can block runs on a worker thread: release checks, installs and other library
  actions, repository and catalog lookups, icon searches, reading a picked file, AppGlider's
  own check and download, the startup sweep, the running-apps scan and the desktop database
  refresh. Library actions that change apps share one work slot, so only one runs at a time;
  Force close has its own thread. Release checks use up to four workers while GitHub's
  allowance is plentiful.
- A worker hands its result back as a message object with `runOnUi`. The handler looks up the
  active window again and drops results that arrive late. Do not share `ref` objects between a
  worker and the UI; move them.
- Long operations take a `CancelToken` (`core/cancel`), a shared atomic flag, and call
  `checkCancel` between steps. Closing the window cancels every token first and then joins the
  threads.
- `Library` and `GitHubClient` are `ptr` objects in shared memory with their own locks.
  Changes to the library on disk also hold the `library.lock` file lock, which covers other
  processes. Taking it twice on one thread is refused.
- Each thread has its own TLS context, released when the thread ends.

## Data compatibility with 1.x

1.x was written in Python with Qt. 2.0 uses the same folders and file formats, so a user can
move between the two and the library, menu entries and settings stay usable. Treat the formats
as fixed:

- `library.json`, `repositories.json`, the per-app preference files, the
  `apps/<id>/<version>/` layout, the `.appglider` marker, staging file names, menu and login
  entries and the release cache keep their 1.x names and shapes. Unknown ids and fields in
  `library.json` survive a rewrite. If a cache has to change shape, give it a new file name.
- `AppGlider.conf` is a Qt INI file. `core/qtini` reads and writes that dialect and rewrites
  only the keys that change. Lists and maps are JSON text. `window/geometry` belongs to 1.x;
  2.0 uses `window/nim-rect`.
- `appglider.lock` and the wake-up socket use the same names, so a 1.x and a 2.0 copy never
  both run on one data folder.
- Behaviour that decides what is stored or run matches the Python original: version
  ordering, shell-style splitting of options, path resolution, Unicode case folding, catalog
  TOML and `Exec` quoting.

The places AppGlider writes to are listed in
[Files and folders](how-it-works/files-and-folders.md).

## Tests

Tests are in `tests/`, use `std/unittest` and are run with `bash scripts/test.sh` (see
[Checks](development.md#checks)). Each `tests/t<name>.nim` is its own program, named after the
module or area it covers; the library's tests are split like the library
(`tlibinstall.nim`, `tlibregistry.nim` and so on).

- `tests/helpers.nim` gives each test temporary folders and environment helpers,
  `tests/libfixture.nim` builds libraries with fake AppImages, and `tests/fakegithub.nim` is a
  small GitHub on `127.0.0.1`.
- Tests are compiled with `-d:appgliderTesting`, which adds hooks for faults, clocks and the
  fake server. Nothing behind that define exists in a release build.
- Tests never use the network, the real home folder or the real library.
- `tests/fixtures/qtini/` holds settings files written by Qt, which keep `core/qtini`
  compatible with 1.x.
- Drawing and widget wiring are not unit tested; check them with `--demo`, `--screenshot` and
  by using the window.
- `tests/test_build_docs.py` is a Python test of the documentation builder.
