# AppGlider branding

This page is for contributors and designers.

AppGlider’s wing has three swept feathers with shaded lower edges and transparent
gaps. The original wing was drawn in VectorCraft. The ivory and green version is for
dark surfaces. The [light-surface version](branding/appglider-icon-light.svg) uses
deeper greens to keep the top feather visible against white. The sidebar and site
header choose the variant that matches the active theme.

The Graphite website uses charcoal (`#14191B`) and green (`#B5DA92`) by default.
Its light theme uses `#F5F6EF` and `#32633D`. Both share the same feather geometry.

The desktop themes and accent colours (System, Light and Dark; Blue, Green, Amber or Teal) and their
colour values are in the [design brief](design.md#visual-tokens).

While updates are waiting, the tray shows `appglider-update.png` (source
`docs/branding/appglider-update-icon.svg`): the same wing with an amber badge and an up arrow
in the lower right, a transparent ring cut around the badge so it separates from the
feathers. The arrow keeps it from relying on colour alone.

`appglider-taskbar.png` (source `docs/branding/appglider-taskbar-icon.svg`) is the same wing on
a dark rounded square. It is the window, taskbar, desktop shortcut and AppImage icon; the
transparent `appglider.png` is used inside the app and for the tray. PNG sizes from 16 to 512 px
for both and the light-surface variant are in `docs/branding/icons/`.

The vector source is `docs/branding/appglider-icon.svg`: the feathers have real gaps cut
between them so they render cleanly across light and dark backgrounds.
`src/appglider/assets/icons/appglider.png` is its 256 px render. AppGlider scales these PNGs
to the sizes it needs for the sidebar, desktop shortcut and tray; no extra dependency is
needed. Keep them at 256 px: they are decoded at every start, and larger ones slow it down.
When `appglider.png` changes, add the size and SHA-256 of the old file to `PastDefaultIcons`
in `src/appglider/install/libraryshortcuts.nim`, so copies saved for apps without an icon of
their own are still recognised. The bundled icons for the ArtCraft example catalog's apps remain separate.

The names, file names and paths AppGlider uses are listed in the
[files and folders page](how-it-works/files-and-folders.md#names-and-identifiers).
