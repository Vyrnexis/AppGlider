# Bundled runtime notices

AppGlider's AppImage contains the AppGlider program, written in Nim, together with the
libraries and fonts compiled into it, a few shared libraries and one tool, and the AppImage
runtime. The bundled libraries and tools are not modified; their debug symbols are removed.
Application artwork and its notices are documented separately in `ATTRIBUTION.md`.

The licence texts named below are in `src/appglider/assets/licenses/` in the source
repository, and in `usr/share/appglider/assets/licenses/` inside the AppImage. AppGlider's
own licence, the GNU General Public License version 3 or later, is
`GPL-3.0-only.txt` there.

## Compiled into AppGlider

- **Nim runtime and standard library 2.4.0:** Copyright (C) 2006-2026 Andreas Rumpf. MIT
  licence (`nim-MIT.txt`). [Source](https://github.com/nim-lang/Nim/tree/v2.4.0).
- **nimvcl:** Copyright (c) 2026 Vyrnexis. MIT licence (`nimvcl-MIT.txt`). Releases are
  built from the commit named `NIMVCL_REF` in
  [`.github/workflows/appimage.yml`](.github/workflows/appimage.yml).
  [Source](https://github.com/Vyrnexis/nimvcl).
- **Noto Sans (regular, bold and italic) and Noto Sans Mono fonts,** embedded by nimvcl:
  Copyright 2022 The Noto Project Authors. SIL Open Font License 1.1
  (`noto-fonts-OFL-1.1.txt`). [Source](https://github.com/notofonts/latin-greek-cyrillic).
- **SDL3 Nim bindings:** the official [nim-lang/sdl3](https://github.com/nim-lang/sdl3)
  package, version 1.1 or newer, by `araq` and contributors. Its package file declares the
  MIT licence; the project does not publish a separate licence file.
- **nimcrypto,** version 0.6.0 or newer: Copyright (c) 2018 Eugene Kabanov. MIT licence
  (`nimcrypto-MIT.txt`). [Source](https://github.com/cheatfate/nimcrypto).
- **Unicode data:** the case-folding table in `src/appglider/core/casefoldtable.nim` is
  derived from Unicode 16.0.0 data. Copyright © 1991-2026 Unicode, Inc. Unicode License v3
  (`unicode-3.0.txt`).

## Bundled shared libraries and tools

These are in `usr/lib/` and `usr/bin/` inside the AppImage.

- **SDL3 3.2.20, SDL3_ttf 3.2.2 and SDL3_image 3.2.4:** Copyright (C) 1997-2025 Sam
  Lantinga. zlib licence (`SDL-zlib.txt`). They are built from the upstream release
  archives by the workflow above: [SDL](https://github.com/libsdl-org/SDL/releases/tag/release-3.2.20),
  [SDL_ttf](https://github.com/libsdl-org/SDL_ttf/releases/tag/release-3.2.2) and
  [SDL_image](https://github.com/libsdl-org/SDL_image/releases/tag/release-3.2.4). Their
  source trees include small third-party components with their own permissive notices; for
  the image decoders in SDL_image (NanoSVG, QOI and stb_image) see
  `SDL_image-components.txt`.
- **unsquashfs** from squashfs-tools 4.5, used to read the details of an AppImage you add:
  Copyright (c) 2002-2021 Phillip Lougher. GNU General Public License version 2 or later
  (`GPL-2.0.txt`). Source: [upstream](https://github.com/plougher/squashfs-tools/tree/4.5)
  and the [Ubuntu source package](https://launchpad.net/ubuntu/+source/squashfs-tools) of
  the Ubuntu 22.04 build machine it is copied from.
- **liblzo2** (LZO), used by unsquashfs: Copyright (C) 1996-2017 Markus Franz Xaver Johannes
  Oberhumer. GNU General Public License version 2 or later (`GPL-2.0.txt`). Source:
  [upstream](https://www.oberhumer.com/opensource/lzo/) and the
  [Ubuntu source package](https://launchpad.net/ubuntu/+source/lzo2).
- **liblz4,** used by unsquashfs: Copyright (c) 2011-2016 Yann Collet. BSD 2-Clause licence
  (`lz4-BSD-2-Clause.txt`). Source: [upstream](https://github.com/lz4/lz4) and the
  [Ubuntu source package](https://launchpad.net/ubuntu/+source/lz4).
- **AppImage runtime:** Copyright (c) 2004-23 probonopd and contributors. MIT licence
  (`appimage-runtime-MIT.txt`). The runtime pinned in `packaging/downloads.json` is built
  from [type2-runtime commit fedfad5](https://github.com/AppImage/type2-runtime/tree/fedfad51acc2860b2916a1eef32ba4a500ff31ef).
  It also contains musl libc, libfuse (GNU Lesser General Public License version 2.1),
  squashfuse, libzstd and zlib; that project provides their licences, source and build
  instructions.

## Used from your system, not included

AppGlider loads these from the computer it runs on: the GNU C Library, OpenSSL 3 (for
secure connections), D-Bus (`libdbus-1`, for the tray icon and notifications), FreeType and
HarfBuzz (for SDL3_ttf), zlib, liblzma and libzstd (for unsquashfs), and the desktop's own
graphics and audio libraries that SDL3 opens.
