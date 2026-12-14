<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/branding/icons/appglider-256.png">
    <source media="(prefers-color-scheme: light)" srcset="docs/branding/icons/appglider-light-256.png">
    <img src="docs/branding/icons/appglider-taskbar-256.png" alt="AppGlider" width="96" height="96">
  </picture>
</p>

<h1 align="center">AppGlider</h1>

<p align="center">
  <strong>Install, update and launch AppImage apps on Linux, from one window.</strong>
</p>

<p align="center">
  <a href="https://github.com/Vyrnexis/AppGlider/releases/latest"><img alt="Latest release" src="https://img.shields.io/github/v/release/Vyrnexis/AppGlider?label=release"></a>
  <a href="https://github.com/Vyrnexis/AppGlider/actions/workflows/appimage.yml?query=branch%3Amain"><img alt="Build and tests" src="https://github.com/Vyrnexis/AppGlider/actions/workflows/appimage.yml/badge.svg?branch=main"></a>
  <a href="LICENSE"><img alt="Licence: GPL-3.0-or-later" src="https://img.shields.io/badge/licence-GPL--3.0--or--later-blue"></a>
  <img alt="Platform: Linux x86_64" src="https://img.shields.io/badge/platform-Linux%20x86__64-lightgrey">
</p>

<p align="center">
  <a href="https://github.com/Vyrnexis/AppGlider/releases/latest"><strong>Download</strong></a> ·
  <a href="https://appglider.org/docs/first-app/">Quick start</a> ·
  <a href="https://appglider.org/docs/">User guide</a> ·
  <a href="https://appglider.org/">Website</a>
</p>

![AppGlider's Library page with one update ready](site/assets/appglider-library.png)

<p align="center"><em>The Library in the Dark theme. The versions shown are made up.</em></p>

## Why AppGlider?

An AppImage is an app packed into a single file that runs on most Linux distributions without being installed the usual way. They are handy, but they do not update themselves or appear in your menu. AppGlider takes care of that: it downloads apps from their GitHub pages, checks each download is intact, adds them to your application menu and tells you when a new version is out.

- Add any public GitHub repository that publishes AppImages, and install it with one button. Every download is checked against the checksum the project published.
- Stay up to date: scheduled checks, release notes, **Update all**, stable versions by default, and a kept previous version to roll back to.
- Fits your desktop: menu entries, a tray icon, light and dark themes, and your own order for the list.
- Share your list as a plain text [catalog](https://appglider.org/docs/catalogs/).
- Add an AppImage you already have by dropping it onto the window, or work from a terminal with `--cli`.

AppGlider only manages the apps it installed itself. AppImages you already have, and apps from other launchers, are left alone.

## Screenshots

<table>
  <tr>
    <td width="50%"><a href="site/assets/appglider-app-page.png"><img src="site/assets/appglider-app-page.png" alt="An app's page with release notes, versions, preferences and Manage"></a></td>
    <td width="50%"><a href="site/assets/appglider-add-app.png"><img src="site/assets/appglider-add-app.png" alt="The Add app page with options for a GitHub repository or a local AppImage"></a></td>
  </tr>
  <tr>
    <td align="center"><strong>An app's page</strong>: release notes, versions and preferences</td>
    <td align="center"><strong>Add app</strong>: paste a GitHub address and check it first</td>
  </tr>
  <tr>
    <td width="50%"><a href="site/assets/appglider-updates.png"><img src="site/assets/appglider-updates.png" alt="The Updates page with one update ready"></a></td>
    <td width="50%"><a href="site/assets/appglider-storage.png"><img src="site/assets/appglider-storage.png" alt="Settings, Storage with the space used by each app"></a></td>
  </tr>
  <tr>
    <td align="center"><strong>Updates</strong>: everything waiting, in one list</td>
    <td align="center"><strong>Storage</strong>: the space your apps use</td>
  </tr>
</table>

## Get AppGlider

1. Download the latest `AppGlider-…-x86_64.AppImage` from the [Releases page](https://github.com/Vyrnexis/AppGlider/releases/latest).
2. Make it runnable: right-click it, open **Properties → Permissions** and tick **Allow executing as a program**, or run `chmod +x AppGlider-*.AppImage` in a terminal.
3. Double-click it, or run it from a terminal.

You need a 64-bit (x86_64) Linux desktop about as new as Ubuntu 22.04 or newer (glibc 2.35 or newer). AppGlider includes its own copies of the SDL3 libraries and uses OpenSSL 3, D-Bus, FreeType and HarfBuzz from your system, which desktop distributions normally include. See [Install AppGlider](https://appglider.org/docs/install/) for the details, including Nix and NixOS, and [Your first app](https://appglider.org/docs/first-app/) for what to do next. With Nix, `nix run github:Vyrnexis/AppGlider` builds and starts it.

AppGlider 2.0 is a rewrite of 1.x that uses the same folders and files, so your library and settings carry over. See the [changelog](https://appglider.org/docs/changelog/) for what changed in each release.

## Documentation

- [User guide](https://appglider.org/docs/): a quick start, a tour of the window and everything AppGlider can do.
- [Troubleshooting](https://appglider.org/docs/troubleshooting/): what to try when something goes wrong.
- [Catalogs](https://appglider.org/docs/catalogs/): share a list of apps, or import the community catalog.
- [How it works](https://appglider.org/docs/release-checks/): release checks, GitHub requests, files and security.
- [Changelog](https://appglider.org/docs/changelog/) and [roadmap](https://appglider.org/docs/roadmap/).
- [Questions and ideas](https://github.com/Vyrnexis/AppGlider/discussions): ask in Discussions.
- [Report a problem](https://github.com/Vyrnexis/AppGlider/issues/new/choose): the form asks for what is needed to fix it.

## For developers

AppGlider is written in [Nim](https://nim-lang.org/) 2.4, and its interface is drawn by
[nimvcl](https://github.com/Vyrnexis/nimvcl) on SDL3. To build it from source you need:

- Linux, with Nim 2.4 and Nimble;
- the SDL3, SDL3_ttf and SDL3_image libraries with their development files, and OpenSSL 3;
- a clone of nimvcl. [`nim.cfg`](nim.cfg) looks for it at `../nimvcl/src`, relative to the
  repository; if yours is somewhere else, add `--path:/path/to/nimvcl/src` to the commands
  below. The command line tool alone does not need nimvcl.

```sh
nimble install -y --depsOnly
nim c -d:release -o:build/appglider src/appglider.nim
bash scripts/test.sh
```

[Development and packaging](docs/development.md) covers setup, checks and building the
AppImage, [GitHub Actions](docs/builds.md) covers automated builds and releases, and the
[design brief](docs/design.md) covers the interface. Want to help? Read
[Contributing](CONTRIBUTING.md) first; it explains what fits AppGlider and how to get a pull
request merged.

## History

AppGlider was called AppHarbour until version 0.3.0. The name had to change because it was
already taken. Version 0.4.0 and later start with a fresh library and settings.

## Licence and credits

Copyright (C) 2026 Vyrnexis

AppGlider is free software: you can redistribute and/or modify it under the terms of the
GNU General Public License version 3, or (at your option) any later version. It is
distributed WITHOUT ANY WARRANTY. See [LICENSE](LICENSE) for details.

Releases up to and including 0.9.2 were published under the MIT licence and remain so.
Later releases are GPL-3.0-or-later.

The interface is original to this project. Application icons belong to their projects; see
[ATTRIBUTION.md](ATTRIBUTION.md) for their sources and licences. The libraries and fonts
included in the AppImage have their own [licences and source links](THIRD_PARTY_NOTICES.md).
