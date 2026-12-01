# AppGlider in Nim: plan

Status: approved 2026-12-01; Phase 1 in progress.

The Python original (`~/Projects/Python/AppGlider`, 1.0.3 on `main`) is the reference and is
only ever read. Its tests (917 `def test_` cases in 35 files, 265 of them GUI-only) are the
behaviour spec: each case is ported next to the Nim module it covers, or listed as dropped
with a reason.

Targets: Nim 2.2+ (2.4.0 installed), `--mm:orc --threads:on` (nimvcl requires ORC/ARC),
Linux x86_64. The GUI uses nimvcl from the local clone at `~/Projects/Github/Vyrnexis/nimvcl`
(0.4.1 at clone time), with forms written in code through nimvcl's `form` macro (no NimRAD).
This port doubles as a real-world test of nimvcl. The output is a small, fast-starting AppImage.

## Progress

Updated 2026-12-01. Steps refer to the module map in §2. Run `bash scripts/test.sh` (all) or
`bash scripts/test.sh tests/tX.nim` (one file). Nothing is committed yet.

| Step | Module | State |
| --- | --- | --- |
| 1 | core/storage, core/cancel | done |
| 2 | github/versions | done (`isVersion` exported, `stems(App)`) |
| 3 | core/qtini, core/preferences | done; byte-identical with PySide6 output and the real AppGlider.conf |
| 4-5 | core/toml, core/catalogfile, core/catalog | done; TOML parser fuzzed against tomllib |
| 6 | github/transport (own HTTP/1.1 + TLS on std/net), github/http | done; no std/httpclient; `download` streams with per-hop redirect checks |
| 7 | github/status | done |
| 8 | github/assets | done; procs take `arch = ""` for other-CPU tests |
| 9 | github/htmlscan, github/pages | done |
| 10-11 | github/download, github/releaseinfo | done; pass the same cache folder as the client's |
| 12 | install/appimage | done (`cleanEnvironment` returns StringTableRef) |
| 13 | install/records | done (keeps unknown JSON fields) |
| 14 | core/shlex, install/launchoptions | done; shlex fuzzed against Python |
| 15 | install/hooks | done |
| 16 | install/desktopentry | done (takes env as pairs; adapt from `cleanEnvironment`) |
| 17 | github/icons | done (SDL3_image, headless, halving downscale) |
| 18 | install/shortcuts | done (`ShortcutContext` for Library; Exec quoting fuzzed against Python) |
| 19 | install/library | done (reviewed against Python; fixed multi-app retire mutation, monotonic lock wait, ns mtime, gated test hooks behind `-d:appgliderTesting`) |
| 20 | install/place done (offsets identical to Python on 23 real AppImages; real-unsquashfs test skipped: squashfs-tools not installed); install/manual done (32 tests; reviewed against Python) | |
| 21 | install/processes | done |
| 22 | install/updateall | done (reviewed against Python) |
| 23 | instance | done (+ `acquireAfterUpdate`) |
| 24 | install/selfupdate | done (51 tests; reviewed against Python) |
| 25 | CLI | done (29 tests; 1.4 MB release binary, ~1.5 ms startup; reviewed) |

### Phase 1–3 completion status

- **Phase 1 (core + CLI):** complete and committed (`7cd33f5`..`ab612ba`). All 25 module-map steps ported, reviewed against Python, two-way Python ↔ Nim compatibility verified in a disposable `HOME`, and 917/917 Python tests mapped in `tests/PORTED.md`.
- **Phase 2 (Library page in `nimvcl`):** complete and committed (`b4fdb59`). Dark/Light visual tokens (`ui/tokens.nim`, `ui/theme.nim`), WCAG AA contrast tests (`tests/tcontrast.nim`), status/row view-model (`ui/appstatus.nim`, `tests/tappstatus.nim`), real bundled icons, `form`-macro `MainWindow` with background checks via `runOnUi`, `--smoke`, and Dark/Light screenshots.
- **`nimvcl` additions & fixes:** 10 individual commits landed in `~/Projects/Github/Vyrnexis/nimvcl` (`Control.onPaint` + `Button.paint`, `Application.appId` + `stayAliveWhenHidden`, `Form.close` + `caHide` respecting `stayAliveWhenHidden`, `Form.bringToFront` with `XDG_ACTIVATION_TOKEN`, `ToggleSwitch`, `SegmentedControl`, `RichView`, dynamic `libdbus-1` `Notifier`, SDL3 `TrayIcon` with UI-thread dispatch, and exports).
- **Phase 3 (full GUI + desktop integration):** complete. Added sanitized release-notes Markdown converter (`ui/notes.nim`, `tests/tnotes.nim`), App details page (`ui/apppage.nim`), Add app page (`ui/addpage.nim`), Settings page with Space used chart (`ui/settingspage.nim`), self-update banner, `TrayIcon` close-to-tray, D-Bus `Notifier`, and single-instance lock + wake-up.
- **Next (Phase 4):** Packaging (AppImage build, host-library audit, clean distro smoke test) and accessibility backend (AccessKit / AT-SPI) once approved.

---

## 1. Repository layout

```
appglider.nimble          deps, tasks: test, cli, gui, appimage
nim.cfg                   --mm:orc, --threads:on, -d:ssl, paths (nimvcl clone)
src/
  appglider.nim           GUI main (Phase 2)
  appglider_cli.nim       CLI main (Phase 1)
  appglider/
    core/  github/  install/      pure logic, no nimvcl import
    ui/                           forms via nimvcl's `form` macro, Phase 2+
tests/
  tversions.nim ...       one file per ported Python test file
  fixtures/               copied from the Python tests/fixtures (read-only source)
  helpers.nim             temp HOME/XDG dirs, fake GitHub server
packaging/                AppImage build (Phase 4)
```

Rule: nothing under `core/`, `github/` or `install/` imports nimvcl. The CLI and the tests
build without SDL. This mirrors the Python split, where `update_all.py` is "Qt-free".

## 2. Module map, in build order

Each step ports its module and the matching Python tests. The column "Tests" names the Python
files whose cases carry over.

| # | Python | Nim | Tests |
| --- | --- | --- | --- |
| 1 | `core/storage.py` | `core/storage.nim`: atomic write (temp in same dir, fsync, rename), `flock` helper | parts of `test_library` |
| 2 | `github/versions.py` | `github/versions.nim`: `releaseVersion`, `versionKey`, arch names, `Cancelled`/cancel token | `test_releases`, `test_prereleases` (version parts) |
| 3 | `core/preferences.py` | `core/qtini.nim` (Qt-compatible INI read/write) + `core/preferences.nim` | new compat tests (see §4) |
| 4 | `core/catalogfile.py` | `core/catalogfile.nim` (TOML subset, render) | `test_catalogfile`, `test_catalog_import` |
| 5 | `core/catalog.py` | `core/catalog.nim`: built-in + custom repos, release/build prefs | `test_catalog_address`, `test_check_catalog` |
| 6 | `github/http.py` | `github/http.nim`: host allowlist, redirect checks, retries, rate limits + `limits.json`, ETag cache, feed, `releases/latest` redirect, optional token | `test_repositories` (http parts), `test_error_messages` (http parts) |
| 7 | `github/status.py` | `github/status.nim` | `test_github_status` |
| 8 | `github/assets.py` | `github/assets.nim`: asset/CPU/variant choice, `one_file` same-digest rule, checksums, API listing sizes | `test_releases`, `test_builds`, `test_discovery` |
| 9 | `github/pages.py` | `github/pages.nim`: public-page fallback (small tolerant HTML tokenizer) | `test_discovery`, `test_releases` (page parts) |
| 10 | `github/download.py` | `github/download.nim`: release cache, `latestRelease`, verified streaming download | `test_releases`, `test_install_fixes` |
| 11 | `github/release_info.py` | `github/releaseinfo.nim`: stable/preview/newer-stable, cheap checks, catalog cache | `test_release_info`, `test_prereleases` |
| 12 | `install/appimage.py` | `install/appimage.nim`: ELF/AI header + CPU check, clean env, free space | `test_log_tail`, parts of `test_library` |
| 13 | `install/records.py` | `install/records.nim`: `Installed` records, file stamps | `test_library` |
| 14 | `install/launch_options.py` | `install/launchoptions.nim` (shlex-compatible split) | `test_launch_options` |
| 15 | `install/hooks.py` | `install/hooks.nim`: before/after commands, process groups, timeouts | `test_install_commands` |
| 16 | `install/desktopentry.py` | `install/desktopentry.nim` | `test_desktopentry` |
| 17 | `github/icons.py` | `github/icons.nim`: icon discovery, SVG safety pass, normalise to 512 px PNG | `test_icons` |
| 18 | `install/shortcuts.py` | `install/shortcuts.nim`: menu entries, launcher, autostart, metadata cache | `test_desktopentry`, `test_library` |
| 19 | `install/library.py` | `install/library.nim`: registry, lock, install, rollback, staged uninstall, portable folders, launch | `test_library`, `test_moves`, `test_install_fixes` |
| 20 | `install/place.py`, `install/manual.py` | `install/place.nim`, `install/manual.nim` (unsquashfs, never run the file) | `test_file_flow`, `test_manual_apps` |
| 21 | `install/processes.py` | `install/processes.nim`: `/proc` scan, pidfd force close | `test_polish` (process parts) |
| 22 | `install/update_all.py` | `install/updateall.nim` with a per-app step callback | `test_update_all` |
| 23 | `instance.py` | `instance.nim`: flock + AF_UNIX wake socket, `SO_PEERCRED` | `test_instance` |
| 24 | `install/self_update.py` | `install/selfupdate.nim` | `test_self_update`, `test_move_self` |
| 25 | (none) | `appglider_cli.nim`: `list`, `add`, `install`, `update`, `check` | new CLI tests |
| 26+ | `ui/*` | nimvcl forms, Phase 2+ (see §6) | `test_gui`, `test_app_page`, `test_window_ux`, `test_add_settings_ux`, `test_icon_picker`, `test_contrast` |

Steps 1 to 11 can be built and tested with no install side effects. Steps 12 to 22 need the
fake-HOME helpers. Step 24 waits until a Nim build exists to update itself.

Two things to check during the port (from the code reading):
- `desktopentry.py` can run the AppImage with `--appimage-extract` (`identity_in_tree`), while
  `place.py` promises never to run a picked file. I will confirm which paths reach it before
  porting and keep "never run a picked file" as the rule.
- `squashfs_offset` reads `e_shnum`/`e_shentsize` in one go; port it bit-exact and test it on
  real type-2 AppImages.

## 3. Library choices

| Need | Choice | Why |
| --- | --- | --- |
| HTTPS | `std/httpclient` with `-d:ssl`, OpenSSL 3 loaded from the host (`libssl.so.3`) | No extra code or packages. Gives HEAD, `maxRedirects = 0` for the redirect checks, custom headers and progress callbacks. Every distro AppGlider supports ships OpenSSL 3, and the Python AppImage already relies on host libraries for X11. Certificates come from the host's default verify paths plus the usual bundle locations. If a host without `libssl.so.3` turns up, bundling `libssl`/`libcrypto` in the AppImage is a packaging change (+~5 MB), not a code change. |
| HTTPS, rejected | BearSSL | It is installed, but std/httpclient cannot use it, so we would write and maintain our own HTTP/1.1 client and CA store. |
| HTTPS, rejected | libcurl | Solid, but it is another dynlib and a binding for things httpclient already does. Keep it as plan B if httpclient's streaming or timeouts prove inadequate in step 10. |
| Download streaming | `HttpClient` stream to the staging file in 1 MiB chunks, SHA-256 as the bytes arrive, cancel and progress from the chunk loop | Bounded memory for 300 MB+ AppImages. The download runs on a worker thread, so a blocking client is fine. Timeouts use `HttpClient(timeout = 20_000)`. |
| JSON | `std/json` (`JsonNode` keeps key order and unknown keys) + `std/jsonutils` for typed records | Unknown ids and fields in `library.json` must survive a rewrite ("do not overwrite records"). Working on `JsonNode` and mapping known fields keeps them. |
| TOML | Own small parser for the catalog subset, in `core/catalogfile.nim` | Catalogs use `format`, `name` and `[[app]]` tables with strings and booleans. Python's `tomllib` accepts full TOML, so the parser handles every string form (basic, literal, multi-line, `\u`/`\U` escapes), comments, and inline whitespace, and rejects the rest with a clear error. About 300 lines, no dependency, and the 25 catalog test cases pin it down. `parsetoml` (nimble) is the fallback if that proves wrong, but it is a TOML 0.5 parser with little upkeep. |
| SHA-256 | `nimcrypto/sha2` (already installed, pure Nim) | Incremental API, no linking. std has only SHA-1. OpenSSL's `EVP_Digest` is faster but would tie hashing (and the tests) to the TLS dynlib. |
| HTML (public pages) | Small tolerant tag/attribute tokenizer in `github/pages.nim` | We only need `<a href>`, `rel=next` and `clipboard-copy` values. `std/htmlparser` is now a separate package and builds a whole DOM. |
| Atom feed, SVG checks | `std/parsexml` | Streaming, rejects DOCTYPE/ENTITY easily, which the SVG safety pass needs. |
| Images | SDL3_image (PNG decode, SVG via `IMG_LoadSizedSVG_IO`, `IMG_SavePNG`) | The GUI ships it anyway. It replaces Qt's `QImageReader`. SDL video is not needed, so the CLI and tests still run headless. |
| Shell-style split | Own `shlexSplit` matching Python's `shlex.split` (POSIX mode) | Launch options are stored as lists, but the GUI field parses with shlex and the tests pin its edge cases. |
| Processes, locks | `std/osproc`, `std/posix` (`flock`, `setsid`, `kill`), raw `syscall` for `pidfd_open`/`pidfd_send_signal` | The same as the Python ctypes path, with the `ENOSYS` fallback. |
| Tests | `std/unittest`, one `tests/t<name>.nim` per Python test file, run by `nimble test` | It is in the standard library. A local fake GitHub server (`std/asynchttpserver` on 127.0.0.1, with an allowlist override for tests only, compiled under `-d:appgliderTesting`) replaces Python's `urlopen` patches. |
| Threads | `std/typedthreads` + `Channel`s or `Isolated` data, results via `Application.queue(data, handler)` | This is how nimvcl expects workers to hand data back (`core/application.nim:153`). |

## 4. Data compatibility

### What the Python app keeps on disk

Data folder `D = $XDG_DATA_HOME/appglider` (default `~/.local/share/appglider`):

| Item | Format | Notes |
| --- | --- | --- |
| `library.json` | JSON `{id: {path, version, managed, previous, prerelease, previous_prerelease, previous_version?, retired?}}` | Atomic write. Unknown ids kept as orphans. Guarded by `library.lock` (flock, 3 s). |
| `repositories.json` | JSON array of `{repo, name, id?, description?}` or `{id, name, file}` | Custom apps, at most 100. |
| `release-preferences.json`, `update-holds.json`, `build-preferences.json`, `launch-options.json` | JSON objects `id -> value` | Removed when empty. |
| `apps/<id>/<version>/<file>.AppImage` | AppImages, mode 0755 | Folder can be moved by `installation/folder`. Also `.appglider` ownership marker, `<file>.home`/`.config` portable folders, `.download-*`, `.uninstall-*`, `.appglider-*.part` staging names. |
| `icons/<id>.png`, `icons/appglider.png` | PNG 512 px | |
| `desktop/<id>.json` | JSON metadata cache keyed by path, size, mtime_ns | |
| `launch/<id>.desktop` | Desktop entry, 0700 | Terminal apps. |
| `release-cache/*.json`, `etags.json`, `limits.json`, `<id>-feed.json` | JSON | Caches only. |
| `logs/<id>.log[.1]` | Text | Output of launched apps. |
| `appglider.lock`, socket `$XDG_RUNTIME_DIR/appglider-<sha256(D)[:16]>.sock` | flock, AF_UNIX, one byte `1` | Single instance and wake-up. |

Outside `D`:
- `$XDG_DATA_HOME/applications/appglider-<id>.desktop` (`X-AppGlider=true`,
  `X-AppGlider-Metadata=2`, `Exec=env APPIMAGELAUNCHER_DISABLE=1 "<path>" … %F`), plus
  `appglider.desktop` (the launcher) and `$XDG_CONFIG_HOME/autostart/appglider.desktop`
  (`--tray`).
- `~/.config/AppGlider/AppGlider.conf`: QSettings INI. Sections `General`, `appearance`,
  `banners`, `installation`, `install`, `library`, `notifications`, `tray`, `window`,
  `selfupdate`. Lists and maps are stored as JSON strings. `window/geometry` is a Qt
  `@ByteArray(...)` blob.

Only `AppGlider.conf` is Qt-specific. Everything else is plain JSON, PNG and desktop entries.

### Options

- **A. Shared, in place (recommended).** The Nim app uses the same paths and formats and
  passes every compatibility test. A user switches by running the new AppImage: the library,
  menu entries and preferences are all there, and switching back works too.
  - `AppGlider.conf` goes through `core/qtini.nim`, which reads and writes Qt's INI dialect
    (`%General`, quoting and escapes, `true`/`false`, JSON-string values) and keeps keys it
    does not know. `window/geometry` is left alone; the Nim app stores its own
    `window/nim-rect` and ignores the Qt blob.
  - The lock and socket are byte-compatible (the path hash uses the same string), so a
    second copy, Python or Nim, wakes the running one rather than both writing the library.
  - The launcher and autostart entries are rewritten to whichever AppGlider ran last as the
    packaged launcher, as today.
  - Caches stay in the same formats. If a format must change, it gets a new file name rather
    than a different shape under the old name.
  - Risk: a later change in either app must keep both readers working. This is controlled
    by a compat test suite that reads fixtures written by the Python app (generated once
    into `tests/fixtures/python-written/` from a disposable HOME, never the real one).
- **B. One-way import.** The Nim app gets its own folder (`~/.local/share/appglider-nim`) and
  offers to import the Python library on first run (moving or copying AppImages, rewriting
  records and menu entries). Cleaner long-term, but it means a migration step, a moment where
  both apps claim the same menu entries, and doubled disk use if copied.
- **C. Separate.** No sharing; users reinstall. Simplest, but it fails the stated goal.

Recommendation: **A**, treating the on-disk formats as a frozen contract (`docs/data-format.md`
in this repo, written from the Python code). Your decision.

### Linked decision: how users get the Nim build

The Python app updates itself from `Vyrnexis/AppGlider` releases via the `releases/latest`
redirect and expects `AppGlider-<v>-x86_64.AppImage`. If Nim builds are published there, the
Python app will offer them as a normal update (and with option A nothing breaks). If they go
to a new repository, Python users never see them. This needs your call before the first
public build, not now.

## 5. nimvcl gaps

All fixes below go into nimvcl, proposed to you first. Nothing is patched in this repo. Each
item lists what AppGlider needs, what nimvcl has, and the proposed fix.

1. **Tray icon.** Needed: icon, menu (Open, Check for updates, Update all, Quit), click to show
   the window, start hidden with `--tray`, close to tray.
   - Has: nothing in nimvcl. The sdl3 binding exposes `createTray`/`TrayMenu`/entries
     (`sdl3.nim:4349-4378`).
   - Fix: a `TrayIcon` component in nimvcl wrapping SDL's tray (icon from a `Picture`, menu
     built from a `PopupMenu`, entry callbacks delivered as normal UI-thread events). On
     Linux SDL loads GTK3 + (ayatana-)appindicator at run time and offers **no left-click
     activate**: clicking shows the menu. So "Open AppGlider" becomes the first menu item. A
     later StatusNotifierItem backend over D-Bus (item 2) would remove the GTK dependency and
     restore click-to-open. Also needed: confirm that the loop keeps running with no visible
     form (close action "hide") and add it if not.
2. **Desktop notifications.** Needed: "Updates available" and "X updated" messages, with click
   opening the window.
   - Has: nothing. SDL3 has no notification API.
   - Fix: `nimvcl/platform/dbus.nim`, a minimal libdbus-1 binding loaded with `dlopen` (so no
     hard dependency), plus a `Notifier` that calls `org.freedesktop.Notifications.Notify` and
     delivers `ActionInvoked`/`NotificationClosed` to the UI thread. The same bus layer
     serves items 1 and 3. If D-Bus is missing, notifications silently do nothing.
3. **Accessibility.** Needed: screen readers, which Qt gave the Python app for free.
   - Has: keyboard focus and Tab order only. Self-drawn controls are invisible to AT-SPI.
   - Fix, staged:
     a) An accessibility model in `Control` (role, name, description, value, states,
        default action), filled automatically from caption/hint/text where possible.
     b) A Linux backend. I recommend **AccessKit** through its C API (`accesskit_c`, Unix
        adapter over AT-SPI). It is what egui and Slint use, and it is far less work than
        speaking AT-SPI ourselves. The cost is one bundled shared library of a few MB. The
        alternative is a hand-written AT-SPI2 exporter on the item 2 D-Bus layer.
   - Decision for you: is screen reader support a blocker for the first Nim release? The
     Python version has it (unverified on a real desktop, per its handoff), so dropping it is
     a regression.
4. **Background jobs.** Needed: downloads with progress, release checks (overlapping when the
   quota allows), cancel, results that are safely dropped when the target page or dialog is
   gone.
   - Has: `Application.queue(data, handler)` / `runOnUi` (SDL user event wake-up) and `Timer`.
     That is enough to build on.
   - Fix: a small `Job` helper (worker thread, atomic cancel flag, throttled progress,
     completion delivered via `queue`, an owner `Component` whose destruction drops pending
     callbacks). It is generic, so I propose it for nimvcl (`core/jobs.nim`). If you would
     rather keep nimvcl smaller, it can live in this repo as app code, since it only uses
     public nimvcl API.
5. **Release notes view.** Needed: GitHub Markdown rendered (headings, lists, emphasis, code,
   links that open in the browser), wrapping, selection and copy. Python sanitises and renders
   with Qt rich text.
   - Has: `Memo` (plain text).
   - Fix: a read-only `RichView` control in nimvcl with a small document model (paragraph,
     heading, list item, code block; runs with bold/italic/code/link). The Markdown-subset
     converter stays in AppGlider (`ui/notes.nim`), because the sanitising rules are
     AppGlider's.
6. **Switch and segmented control.** The design brief uses a switch for on/off settings and a
   segmented control for theme and channel.
   - Has: `CheckBox`, `RadioButton`.
   - Fix: `ToggleSwitch` and `SegmentedControl` in nimvcl.
7. **Library rows.** Needed: compact rows with icon, name and version, one status chip, one
   primary button and a ⋯ menu, keyboard navigation, and drag reordering.
   - Has: `ListView` with owner draw and virtual mode, but no controls inside rows and no
     drag-and-drop.
   - Fix (two options, to settle in Phase 2): (a) an owner-drawn `ListView` with hit-tested
     "cell buttons" and a drag-to-reorder mode added to nimvcl's row views; or (b) a
     `ScrollBox` of row `Frame`s plus a reorder mode in nimvcl. (a) scales and keeps focus
     handling in one control; (b) is simpler to compose. I lean to (a).
8. **Smaller items.**
   - Wayland app id / X11 `WM_CLASS` must match `StartupWMClass` in the launcher entry
     (`SDL_HINT_APP_ID`), and the window icon must be set. Fix: `Application.appId`.
   - Bringing the window forward on a socket wake-up from another process needs
     `raiseWindow` plus an activation token on Wayland (`XDG_ACTIVATION_TOKEN`). Fix: pass
     the token through `Form.bringToFront`.
   - Optional: drag a `.AppImage` file onto the window to add it (`SDL_EVENT_DROP_FILE`
     routing). Python does not have it, so this is not needed for parity.
   - Embedded fonts add ~2.4 MB. Keep them (consistent rendering) or build with
     `-d:nimvclNoEmbedFonts` and rely on fontconfig. Decide at packaging time.

Not gaps: native file dialogs (SDL, portal-backed), message/input dialogs, menus and popups,
hints, timers, progress bar, theme tokens with light/dark and an accent, clipboard,
`openURL`, PNG/SVG through SDL_image.

## 6. Phases and milestones

| Phase | Content | Done when (verification) |
| --- | --- | --- |
| **0** | This plan | You approve it, and decide §4 option, distribution, accessibility priority, row approach. |
| **1a** | Steps 1 to 11: storage, versions, prefs/Qt INI, catalogs, HTTP, status, assets, pages, download, release info | `nimble test` passes the ported cases from `test_releases`, `test_prereleases`, `test_builds`, `test_discovery`, `test_release_info`, `test_catalogfile`, `test_catalog_import`, `test_catalog_address`, `test_check_catalog`, `test_github_status`, and the http parts of `test_repositories`/`test_error_messages`. A table in `tests/PORTED.md` lists every Python case as ported, adapted or dropped (with reason). Live smoke: `check` against 3 real repos (ArtCraft, OrcaSlicer prerelease, BambuStudio four-part tags) gives the same versions as the Python app. |
| **1b** | Steps 12 to 25: install, records, hooks, desktop entries, icons, library, place/manual, processes, update all, instance, CLI | Ported cases from `test_library`, `test_moves`, `test_install_fixes`, `test_desktopentry`, `test_icons`, `test_launch_options`, `test_install_commands`, `test_file_flow`, `test_manual_apps`, `test_update_all`, `test_instance`, `test_log_tail` pass. Compat suite: the Nim CLI reads a library written by the Python app in a disposable HOME, installs an update into it, and the Python app then reads the result without changes (both directions). CLI `install`/`update`/rollback in a disposable HOME, with a tampered download refused. `nim c -d:release` CLI binary size and start time noted. |
| **2** | Library page (nimvcl `form` macro) on the Phase 1 core, background checks via jobs | Mockup/screenshot shown to you **before** any further UI. Page loads a real (disposable) library, checks run off the UI thread, rows update live. Window smoke test (`--smoke` flag, as in Project1). Relevant `test_gui`/`test_window_ux` cases ported as model-level tests (row state, chip choice, counts) where they don't need pixels. |
| **3** | App page, Add page, Settings, release notes, tray, notifications, self-update | Each page shown as a screenshot first. Remaining GUI cases ported or listed as dropped. Depends on the nimvcl items you approve (§5). |
| **4** | Packaging | **Done (local x86_64 AppImage built & smoke-tested).** `packaging/build_appimage.py` bundles `libSDL3.so.0`, `libSDL3_ttf.so.0`, `libSDL3_image.so.0`, and `assets/` using pinned `appimagetool-1.9.1` + `type2-runtime` (zstd). Result: **6.12 MB** (vs 46.6 MB Python 1.0.3), **84–106 ms** `--appimage-extract-and-run --smoke` / **121 ms** FUSE-mounted in a disposable first-run `HOME`. Remaining before public release: CI build on an older glibc baseline (e.g. Ubuntu 22.04/24.04) and clean-VM check. |

Each phase ends with a short report: what was run now, what was run earlier, what was skipped
or blocked. Nothing is committed, pushed or tagged without your go-ahead.

## 7. Decisions

Taken 2026-12-01: no NimRAD; nimvcl from the local clone; Phase 1 proceeds on the
recommendations below (data option A, CLI-only token). Still open: items 2, 3 and 5.

Original list:

1. Data compatibility: option A (shared in place), B (import) or C (separate). §4.
2. Accessibility: blocker for the first release, or follows later? AccessKit or a
   hand-written AT-SPI backend? §5.3.
3. Which nimvcl items (§5) to build, and in what order. Suggested: jobs, tray +
   hide-to-tray, D-Bus + notifications, switch/segmented, rows, RichView, app id/activation,
   then accessibility.
4. Optional GitHub token: the Python app deferred it, but the Phase 1 brief lists it. I will
   support `GITHUB_TOKEN`/`APPGLIDER_GITHUB_TOKEN` in the CLI only (sent to `api.github.com`
   only, stripped on cross-host redirects) unless you say otherwise.
5. Distribution channel for Nim builds (same repo or new). This can wait until Phase 4.
