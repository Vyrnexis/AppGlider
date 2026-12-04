# Development and packaging

## Layout

```text
src/             Application code, icons and asset licences
tests/           Automated tests
scripts/         The test runner
packaging/       AppImage and documentation build scripts
.github/         GitHub Actions workflows
docs/            User guide and how-it-works pages, changelog, roadmap, design brief,
                 development and build docs, screenshots, catalogs and branding sources
site/            The website
```

Local generated directories are ignored by Git:

- `build/` — compiler caches, test binaries and logs, packaging staging and cached downloads.
- `dist/` — finished AppImage, its `.zsync` file and checksum file.
- `deps/` — dependencies checked out by CI, such as nimvcl.
- `.venv/` — an optional Python environment for the documentation tools.
- `.backups/` — local recovery archives; preserve these when cleaning generated files.

Keep obsolete research and extra screenshots in `.backups/`, outside the published docs.
Loose AppImages, logs, local `.env` files and editor temporary files are also ignored.

## Set up

You need, on a Linux desktop:

- [Nim](https://nim-lang.org/) 2.2 or newer with nimble (CI uses 2.4.0) and a C compiler;
- the SDL3, SDL3_ttf and SDL3_image libraries and OpenSSL 3. D-Bus (`libdbus-1`) is used for
  the tray and notifications when present, and `squashfs-tools` for reading AppImages added
  from a file;
- a checkout of [nimvcl](https://github.com/Vyrnexis/nimvcl) at the commit CI pins
  (`NIMVCL_REF` in [`appimage.yml`](../.github/workflows/appimage.yml)).

`nim.cfg` sets the compiler options (`--mm:orc`, `--threads:on`, `-d:ssl`) and looks for
nimvcl at `../../../Github/Vyrnexis/nimvcl/src`, relative to the repository folder. If yours
is elsewhere, add `--path:/path/to/nimvcl/src` to the compiler command (and set
`NIMVCL_PATH` for the AppImage build). Install the other dependencies, `nimcrypto` and
`sdl3`, with nimble:

```sh
nimble install -y --depsOnly
nim c -r src/appglider.nim
```

`nimble gui` and `nimble cli` build release programs into `build/`.

## Command-line flags

The command line is `appglider --cli <command>` (or the `appglider_cli` program); run it with
`--help` for the commands. The graphical program accepts these flags:

- `--tray`: used by the login entry to start hidden in the tray, without raising a window that
  is already open.
- `--after-update`: used by **Restart now** after a self-update to wait for the closing
  instance to release its lock and retry removing the replaced image after 10 s.
- `--smoke`: shows the window once, prints a JSON status summary and exits, skipping the
  single-instance lock and self-update cleanup (used by `packaging/smoke_test.py`). It skips
  the normal startup, so also open the window itself before handing a build to someone.
- `--demo`: runs on a temporary library of sample apps.
- `--screenshot <file.png>`, `--theme dark|light`, `--accent blue|green|amber|teal`,
  `--page library|updates|app|add|settings`, `--settings-section 0..4`: for pictures of the
  interface.

## Source layout

The interface is one main window with a sidebar and stacked pages. The module map, the
threading model, the data shared with 1.x and the test layout are in the
[technical notes](technical-notes.md).

Visual values are theme tokens, defined in `ui/tokens.nim` and mapped to nimvcl in
`ui/theme.nim`; [the design brief](design.md) describes them and the rules for new screens.
Sidebar and button icons are drawn in the current theme's colours, so they need no image
files. App icons are validated and turned into PNG by `github/icons.nim` with SDL3_image.

## Checks

```sh
nim check src/appglider.nim
nim check src/appglider_cli.nim
bash scripts/test.sh
```

`scripts/test.sh` compiles and runs every `tests/t*.nim` in parallel, one job per CPU
(`-j N` changes that). Name files to run only those, as in
`bash scripts/test.sh tests/tversions.nim`; other options such as `-d:` flags and `--path:`
go to the compiler. Each test program runs with an empty `HOME` and XDG folders of its own,
without your `GITHUB_TOKEN` or `APPGLIDER_*` variables, and is stopped after 300 seconds
(`TEST_TIMEOUT`). Logs are in `build/test-logs/`. `nimble test` runs the same script. Set
`SDL_VIDEODRIVER=dummy` on a machine without a display, as CI does. One test of real
`unsquashfs` extraction is skipped when `squashfs-tools` is not installed.

The community catalog has its own check, which asks GitHub about each entry:

```sh
nim c -r src/appglider_cli.nim check-catalog docs/catalogs/community.toml
```

## Build the AppImage

Build on Linux x86_64 with Nim set up as above, Python 3.11 or newer (the build scripts use
only its standard library) and `binutils`, plus `zsync` for the `.zsync` file and
`squashfs-tools` so that `unsquashfs` can be bundled.

```sh
python3 packaging/build_appimage.py
```

The script compiles the release program, bundles SDL3, SDL3_ttf and SDL3_image from
`SDL3_LIB_DIR` or the usual library folders, and takes nimvcl from `NIMVCL_PATH` if set. It
ignores `APPDIR`, `APPIMAGE`, `ARGV0` and `OWD`, so it also works from a terminal that was
itself started inside an AppImage.

Output goes to `dist/`: `AppGlider-<version>-x86_64.AppImage` and `SHA256SUMS.txt`.
The build embeds update information (`gh-releases-zsync|Vyrnexis|AppGlider|latest|…`, or
`APPGLIDER_UPDATE_INFORMATION`), checks it with `--appimage-updateinformation`, and writes
`AppGlider-<version>-x86_64.AppImage.zsync` so AppImageUpdate and similar tools can update the
image. If appimagetool cannot write that file, a local build skips it and CI stops.
The version comes from `appglider.nimble` and must match `src/appglider/version.nim`.

Test the package without FUSE, using a disposable first-run home:

```sh
python3 packaging/smoke_test.py dist/AppGlider-<version>-x86_64.AppImage
```

The smoke test runs the window three times (an empty first run, two sample repositories and
the demo library) and `--cli --version`. Use the exact filename of your build. Verify the
checksum from inside `dist/` with `sha256sum -c SHA256SUMS.txt`.
Before a release, also exercise the tray, folder picker, themes and launching on real
X11/Wayland desktops. The headless check does not qualify those interactions.

## Bundled runtime

The AppImage holds the program, the SDL3, SDL3_ttf and SDL3_image libraries, `unsquashfs`
with the less common libraries it needs, and the assets. Fonts are embedded in the program by
nimvcl. The host provides glibc, OpenSSL 3, D-Bus, FreeType and HarfBuzz; CI builds on
Ubuntu 22.04, which sets the oldest supported glibc. User settings and installed apps are
never included. Keep [THIRD_PARTY_NOTICES.md](../THIRD_PARTY_NOTICES.md) current when
dependencies change.

`packaging/io.github.vyrnexis.AppGlider.appdata.xml` is the AppStream metadata (description,
release list and screenshot URLs) that software catalogs and AppStream tools read. Its
screenshots point at files in `docs/previews/`. Add each new version at the top of its
`<releases>` list; the build stops if the newest entry does not match the project version.
Check it with `appstreamcli validate packaging/io.github.vyrnexis.AppGlider.appdata.xml`.

Review these when updating what is bundled:

| File | Purpose |
| --- | --- |
| `packaging/downloads.json` | appimagetool and AppImage runtime downloads and hashes |
| `.github/workflows/appimage.yml` | Nim, nimvcl and SDL3 versions used for releases |
| `appglider.nimble` | Nim package requirements |

appimagetool is pinned to its numbered 1.9.1 release: its `continuous` build is replaced
without notice, which once stopped a release build. A changed download fails the hash check
deliberately; review the replacement before updating its recorded hash.
The AppImage runtime is pinned to a specific GitHub asset ID and SHA-256; its cache
filename includes that ID. The download requests binary content from GitHub's asset API.

## Local cleanup

Extracted AppImages, old comparison builds, logs and compiler caches are disposable.
Keep `.backups/` separate from build output, and retain `dist/` while testing the current
AppImage. Recreating the cached downloads in `build/` requires network access.

See [GitHub Actions](builds.md) for the automated build process, and the
[how-it-works pages](how-it-works/files-and-folders.md) for how the application itself behaves.

## Documentation

Each topic has one home; link to it from elsewhere instead of repeating it.

| Document | Holds |
| --- | --- |
| `README.md` | What AppGlider is, install and links to the docs; short |
| `docs/index.md` and `docs/get-started/` | The documentation home, installing and the first app |
| `docs/using/`, `docs/catalogs.md`, `docs/troubleshooting.md` | Everyday behaviour, buttons and settings, in plain language, plus what to try when something goes wrong |
| `docs/how-it-works/` | How it works: release matching, request budgets, files, identifiers, recovery, security |
| `docs/changelog.md` | What changed in each release, newest first |
| `docs/roadmap.md` | Unapproved ideas |
| `CONTRIBUTING.md` | How to contribute (published as a docs page too) |
| `docs/development.md` | Contributor setup, checks and local builds (this page) |
| `docs/technical-notes.md` | Module map, threading, data shared with 1.x and test layout |
| `docs/builds.md` | GitHub Actions and the release process |
| `docs/design.md` | Interface layout, tokens and wording rules |
| `docs/branding.md` | Icons and brand colours |
| `site/` | The website, appglider.org |

`docs/nav.toml` lists the pages that are published at `https://appglider.org/docs/<slug>/`, in sidebar order, with a file and a slug for each. The first `# ` heading of a file is the page title and its first paragraph is the page description. `design.md`, `branding.md`, `builds.md`, `development.md` and `technical-notes.md` stay in the repository only. To add a page, write the Markdown file in its section folder and add it to `docs/nav.toml`.

Install `packaging/docs-requirements.txt` into a virtual environment, run `python packaging/build_docs.py` there to build the pages into `site/docs/` (`--check` only checks pages and links; `python -m unittest tests/test_build_docs.py` tests the builder), and preview the site with `python -m http.server -d site`. Link between pages with relative links to the `.md` files, so they also work on GitHub, and use GitHub's alert syntax (`> [!NOTE]`, `> [!TIP]`, `> [!WARNING]`) for callouts.

The README and the user guide pages are for everyday users, who are not expected to be technical:
plain language, no jargon, and what to try when something goes wrong. Update
the pages under `docs/using/` whenever a button, menu item or setting changes, and re-take the screenshots
in `docs/previews/` after visible interface changes. Take them in the Dark theme from a
disposable library, never your own (`--demo --theme dark --screenshot <file.png>` makes one),
with neutral paths such as `/home/you/.local/share/appglider/apps`. The website keeps its own
copies in `site/assets/`, so refresh those at the same time.

The user guide uses annotated copies, `docs/previews/guide-*.png`: numbered pink outlines
(`#ff4d8d`, a colour the interface never uses) drawn at the live widgets' positions, with
the badge just outside each outline, and a numbered key under each picture in the guide.
Draw them from the same disposable library as the plain screenshots, so the two match, and
keep the numbers in the guide's keys in step with the pictures.

## Website

`site/` is the website at [appglider.org](https://appglider.org/). Cloudflare Pages
publishes that folder from `main` on every push after building the ignored `site/docs/`
output with `python packaging/build_docs.py` (using `packaging/docs-requirements.txt`). The
rest of the site is plain HTML, `styles.css` and `site.js`, with no external fonts, scripts
or tracking. `_headers` sets a strict Content Security Policy, so keep scripts and styles in
their files: no inline `style` attributes or event handlers. The only outside request is
`site.js` asking GitHub's API for the latest release.

- **Version:** `data-version` on `<body>` is the only hard-coded version, a fallback until
  `site.js` reads the latest release; update it when you release. Download buttons always
  fall back to the latest-release page, never a guessed file name.
- **Screenshots:** `site/assets/appglider-*.png` are copies of `docs/previews/`. The share
  image `appglider-social.png` (1200×630) shows the Library screenshot, so redraw it when
  that changes.
- **Search engines:** keep the title, description, structured data (`application/ld+json`)
  and `sitemap.xml` accurate. Update `<lastmod>` in the sitemap when the page changes.
- **Preview locally:** `python3 -m http.server --bind 127.0.0.1 --directory site`.
