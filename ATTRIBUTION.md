# Bundled assets

AppGlider's own generated icon and the individual applications' icons are bundled.
No ArtCraft launcher marks are used.
The source projects' MIT notices are distributed in `src/appglider/assets/licenses/`.

| Files | Author / source | Licence |
| --- | --- | --- |
| `assets/icons/appglider-update.png` | The AppGlider icon with an update badge (based on the original VectorCraft wing). Source in [`docs/branding/appglider-update-icon.svg`](docs/branding/appglider-update-icon.svg). | Original project branding. |
| `assets/icons/appglider-taskbar.png` | The AppGlider wing on a dark rounded square (based on the original VectorCraft wing). Source in [`docs/branding/appglider-taskbar-icon.svg`](docs/branding/appglider-taskbar-icon.svg). | Original project branding. |
| `assets/icons/appglider.png`, `assets/icons/appglider-light.png` | Shaded versions of the original VectorCraft wing. See the [light-surface source](docs/branding/appglider-icon-light.svg) and [`docs/branding/appglider-icon.svg`](docs/branding/appglider-icon.svg), details in [branding](docs/branding.md). | Original project branding; no upstream artwork used. |
| `assets/icons/{photocraft,vectorcraft,filmcraft,lightcraft,pdfcraft,effectcraft,designcraft,figcraft,wordcraft,soundcraft,deckcraft,cadcraft,gridcraft}.png` | ArtCraft Team and each application's contributors. Copied unmodified from [ArtCraft Launcher's app icons](https://github.com/storytold/craft-launcher/tree/main/assets/app-icons); original per-app source paths and notices are in its [ATTRIBUTION.md](https://github.com/storytold/craft-launcher/blob/main/ATTRIBUTION.md). | MIT, selected from MIT OR Apache-2.0; `assets/licenses/artcraft-MIT.txt` |
| `assets/icons/solidcraft.png` | SolidCraft contributors; copied unmodified from [the SolidCraft repository](https://github.com/tangency-labs/solidcraft/blob/main/assets/icons/app/linux/exports/hicolor/128x128/apps/ai.storyteller.solidcraft.png). | MIT, selected from MIT OR Apache-2.0; `assets/licenses/solidcraft-MIT.txt` |

Paths in this table are relative to `src/appglider/`. App names identify the managed
projects and do not imply endorsement. The example catalog's factual names and repository locations
were checked against the upstream repositories; GUI implementation is original to this project.

## Fonts

The Noto Sans and Noto Sans Mono fonts that AppGlider draws its text with come from nimvcl
and are built into the program. They are licensed under the SIL Open Font License 1.1; see
[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md), which also lists the libraries in the
AppImage.

## Nix flake

`flake.nix` was originally contributed by NAX LAB under the MIT licence, and has since been
rewritten for the Nim version; the permission notice is in
`src/appglider/assets/licenses/nax-lab-MIT.txt`. It is distributed with AppGlider, which is
otherwise GPL-3.0-or-later.
