# AppGlider interface design

This is the design brief for AppGlider's interface: the layout, the visual tokens and the
rules for new screens. Change it deliberately, in its own commit, before changing the
interface it describes.

AppGlider is a hobbyist Linux tool. The goal is an interface that is calm, obvious and
consistent rather than flashy: people open it to launch an app or apply an update and leave.

## Who it is for and what they do

Linux desktop users who run AppImages from GitHub and want them kept current. In order of
frequency, they:

1. Launch an installed app.
2. See whether anything needs updating, and update it.
3. Add a repository and install its app.
4. Change one app's settings (release channel, build, hold, icon), roll back or uninstall.
5. Change AppGlider's own settings.

Every screen should make the most frequent task the most obvious one.

## Layout

One main window. No modal dialogs for browsing or settings; dialogs are kept for
confirmations, file pickers, choices that block an action (such as choosing a build or
linking an app to GitHub) and failures that need the user to act.

```
┌──────────────┬─────────────────────────────────────────────┐
│ ◢ AppGlider  │ Library [All|Installed] [Search…] [Sort] [⟳]│
│              │ ┌ AppGlider banner (new version, accent)  ┐ │
│              │ │ AppGlider 2.0.1 is available [Update]   │ │
│              │ └─────────────────────────────────────────┘ │
│              │ ┌ updates banner (only when updates wait) ┐ │
│ ▣ Library 12 │ │ 2 updates ready.        [Update all]    │ │
│ ↓ Updates  2 │ └─────────────────────────────────────────┘ │
│ + Add app    │ ┌ row: icon · name/sub · version · chip · ┐ │
│              │ │      primary button · ⋯                 │ │
│              │ └─────────────────────────────────────────┘ │
│ ⚙ Settings   │                                             │
│ Checked 21:56│                                             │
│ GitHub 49/60 │                                             │
└──────────────┴─────────────────────────────────────────────┘
```

- **Sidebar** (fixed width 210 px): logo, name and version, then Library, Updates and Add app,
  a stretch, Settings, and a status block with the last check and the GitHub allowance.
  Library shows the number of apps; the Updates entry shows an amber count badge while updates
  wait. Clicking the GitHub line shows its details.
- **Pages** to the right: Library, Updates, Add app, App, Settings. The sidebar selection
  follows the page; the App page keeps Library (or Updates) selected and shows a "‹ Library"
  (or "‹ Updates") back link.
- **Library** lists every app as a row, with All and Installed buttons (with counts) beside
  the title. **Updates** is the same list filtered to apps with an update, with Update all.
  While the library is empty a welcome panel stands in for the list: add your first app,
  import a catalog file, or try the example list. Rows can be dragged into the user's own
  order, the only order (apps without a place, such as new ones, follow A–Z; Sort A–Z in the
  toolbar puts them back in A–Z order after a confirmation). Dragging works in Library with
  All or Installed and no search text, never in Updates; hidden apps keep their places. Pinned
  apps stay on top whatever the order.
- **Search** filters as you type. Ctrl+F focuses the field. Escape or × clears it.
  If Installed hides every match, **Show in All** keeps the query and switches to All.
- Results and problems are reported in a notice line at the bottom of the window, on
  every page, which can be closed.
- **App page**: header (large icon, name, repository as a link to GitHub and description,
  status chips, Launch and the primary action; the Update button always reads "Update", the
  version is in the chip, so Launch never moves; the Preview chip shows only when previews are
  on), then two columns. Left: What's new (release notes of the offered release: the first
  five lines fading out, with Show all notes / Show less to expand them in place, never a
  scroll area inside the page, and a link to the release on GitHub) and Versions (installed,
  previous copy, latest stable, latest preview, last checked with Check now). Right: Preferences (release
  channel, hold, pin, icon with Find on GitHub / Choose file… / Reset, and the Arguments and
  Environment launch options), then Manage, styled as a danger area: Repair shortcut while
  the app is installed, Change build for a GitHub app, Rename… for a manual app, Force close
  while the app is running, then Uninstall while the app is installed, Remove from library once it is not
  installed, or only Forget missing copy when the file has gone, never two of them (the file
  and the library entry are separate; the dialogs offer "Also remove from my library"). Roll
  back is not in Manage: it is a link on the Previous copy line of Versions (a manual app,
  which has no Versions, keeps it in Manage). While the app runs, Uninstall and Roll back say
  to close it first or use Force close. A row that does not apply is hidden, not disabled; a
  running task disables what is shown (except Force close). Hold shows once the app is
  installed.
- **Manual app** (added from a file, no repository): the header names the file it came from
  instead of a repository link and has no update action. There is no What's new or Versions
  column. Preferences hide release channel, hold and build, and add **Link to GitHub…** and
  **Replace with a newer file…**, which keeps the old file as the roll-back copy; with those
  two columns gone, Preferences take the full width. In Manage, Uninstall (and Forget missing copy) also
  remove a manual app from the library, since it could not be installed again.
- **Link to GitHub** (a manual app whose file is present): one dialog for the address and
  the result, so a wrong address is easy to correct. **Look up** is the primary button until
  something is found, then **Link app** is. The address is filled in when the AppImage names
  its project. The result shows the user's version, the latest release and its file, and says
  whether the user's file is one of the published ones (`ok`) or not (`warn`; linking is still
  allowed). It is refused when the project is already in the library, has no AppImage
  AppGlider can use, or only has releases older than the installed version. Linking downloads
  nothing: the app keeps its name, icon, pin and launch options and becomes an ordinary
  GitHub app.
- **Repository address** shows local format, duplicate and self-update errors below the field.
  An empty field shows a hint. **Look up app** requires a valid address and never runs as you type.
- **Add app page**: **Add from GitHub** (address, optional name, Look up app; the result
  offers an icon, Include pre-releases and Add to library), then **Add a file from this
  computer** with a one-line note that AppGlider cannot check such apps for updates and a
  **Choose AppImage…** button. A chosen file fills the same details (name, version, file and
  size, icon) from the AppImage itself, and **Add to library** copies it into the install
  folder; the original is left where it was. When the details could not be read from the file,
  a muted note says they come from the file name and are read once the file is added. Dropping
  an AppImage onto the window opens this page.
- **Settings page**: a secondary list (General, Updates, Catalogs, Storage, About)
  and panels of setting rows. Changes apply immediately; there is no Save or Cancel.
  Storage has a **Move AppGlider here** row under the install folder, shown only when the
  AppImage of AppGlider runs from another folder; it copies AppGlider there, restarts from
  the copy and removes the old file.
  Storage also has a read-only Space used panel: the total, one bar split into the versions
  in use and the copies kept for roll back, and every installed app largest first with its
  own bar. It has no actions.

The AppGlider banner shows when a new version of AppGlider is out. It sits above the amber
updates banner on Library and Updates, tinted in the accent colour, with a "What's new ↗"
link and one normal-style button (Update AppGlider, Restart now or Releases on GitHub ↗).

Both banners end with a muted **×** (32 px) that closes them until
there is something new: a newer AppGlider, or an update that was not on the banner when it
was closed. A closed updates banner stays on the Updates page, without the ×, so Update all
is always reachable; an explicit check brings the AppGlider banner back.
AppGlider is never a row. Settings → About has a row with the version, a hint with the result
of the last check and a Check now button.

Space bars have no track behind them, so no part reads as free space. The version in use
is solid accent; the kept copy is accent stripes, so the two differ by pattern as well as
shade.

Minimum window size 860 × 560. Nothing may require horizontal scrolling at that size. The
window opens at the size it was last closed with, kept within the screen.

## Rows

A row is 60 px tall: a drag handle (six dots in `faint`, `muted` on hover, brighter under the
pointer; hidden but still taking its space whenever reordering is off, and the only place a
drag starts), icon (40 px, 9 px radius, or the app's initial on a coloured badge), name in bold
with a `pin`-coloured ★ when pinned and a one-line muted subtitle (the description, else
`owner/repo`, or "Added from a file" for a manual app), installed version (a dash when there is
none), one status chip, one primary button (84 px wide, 96 px for Choose build) and a ⋯ menu.
The list is one control that draws its rows; the arrow keys move between them and Enter or
Space runs the primary action.

Status chips, one per row, in priority order:

| State | Chip text | Colour token | Primary button |
| --- | --- | --- | --- |
| Waiting its turn in Update all | Waiting | neutral | its usual button, disabled |
| Busy (installing, updating) | Installing… / Updating… 43%, then speed and time left | accent | Cancel |
| Choose build | Choose build | warn | Choose build |
| Update available | ↑ v1.4.0 (versions read as in the row: a leading v) | warn | Update (primary style) |
| Held with a newer release | ‖ Held · v2.3.0 out | held | Launch |
| Held, nothing newer | ‖ Held | held | Launch |
| File missing | ⚠ File missing | danger | Reinstall |
| Checking | Checking… | neutral | Launch |
| Release check failed | Check failed | danger | Launch |
| Preview installed, waiting for a stable release | Waiting for stable | accent | Launch |
| Installed preview | Preview channel | accent | Launch |
| Up to date | ✓ Up to date | ok | Launch |
| Only previews published | Only previews | neutral | Launch |
| Installed, never checked | Not checked | neutral | Launch |
| Running, nothing more important to say | ▶ Running (replaces Up to date, Only previews, Not checked and Manual; other chips keep their place and add "Running now" to their details) | accent | Launch |
| Not installed | Not installed | neutral | Install |
| Added from a file | ◇ Manual | neutral | Launch |
| Manual app, file missing | ⚠ File missing | danger | Replace… |

The rules live in `ui/appstatus.nim`.

When GitHub cannot be reached at all, rows keep their last known chip (Check failed is for
real failures) and the sidebar GitHub status reads **GitHub: offline** instead.

Chips always pair colour with a symbol or word; colour is never the only signal. The ⋯ menu
holds quick actions only: Open details, Launch, Pin to top (or Unpin), Move up and Move down,
Hold updates (or Resume updates), Roll back, and below a separator Uninstall, Forget missing
copy or Remove from library. It shows only the actions that fit the app's state: Move up and
Move down only while the list can be reordered, Roll back only when a copy is kept. Everything
else is on the App page. Clicking anywhere on a row except its buttons opens the App page.

## Visual tokens

Colours are defined once, in `ui/tokens.nim` (`DarkTokens` and `LightTokens`, with the
contrast and accent maths). `ui/theme.nim` turns them into nimvcl colours and a nimvcl
`Theme`, so stock controls match the drawn ones. Never write a colour in a view. Radii and
sizes are named constants, shared ones in `ui/metrics.nim`.

| Token | Dark | Light | Use |
| --- | --- | --- | --- |
| `bg` | `#15181e` | `#eef0f4` | Window background |
| `surface` | `#1c2028` | `#ffffff` | Sidebar, panels, list |
| `surface2` | `#232833` | `#f5f6f9` | Inputs, hovered rows, buttons |
| `raised` | `#2a303c` | `#eceef3` | Selected segment, switch track, hover |
| `line` | `#2f3542` | `#dde0e7` | Borders, row dividers |
| `text` | `#e8eaef` | `#1b1f27` | Primary text |
| `muted` | `#9ba2ae` | `#5a616f` | Secondary text |
| `faint` | `#888f9b` | `#666d7c` | Hints, subtitles, counts |
| `ok` | `#6fcf97` | `#196e3d` | Up to date |
| `warn` | `#f0b860` | `#8a5408` | Updates waiting |
| `held` | `#c7a6ff` | `#7044c4` | Held |
| `danger` | `#ff8a8a` | `#b22b2b` | Errors, destructive actions |
| `pin` | `#e6a817` | `#8a5408` | The pin star |

Chip and banner backgrounds are the state colour at 14 % opacity.

**Accent** is chosen separately from the theme (`Accents` in `core/preferences.nim`): Blue
`#8fb3ff` / `#3563d8`, Green `#6fcf97` / `#1f8a4c`, Amber `#d9a35b` / `#9a6512`, Teal
`#4fc8c8` / `#0f7c80` (dark / light). Text on an accent-filled button uses `bg` in dark mode
and white in light mode.

Every text pair reaches WCAG AA (4.5:1): the tokens above on `bg`, `surface` and `surface2`
and on their own 14 % chip tint, and focus rings reach 3:1. Accent text (links, hover, chips)
and the filled-button colour are the accent nudged darker (light) or lighter (dark) in
lightness, same hue, only when needed (`accentRoles` in `ui/tokens.nim`).
`tests/tcontrast.nim` guards this.

**Themes** are System (follows the desktop's light or dark preference, asked of the XDG
desktop portal and then `gsettings`, Dark when neither says), Light and Dark. Forest, Earthy
and Sandstone are retired; a saved retired theme maps to Dark with the nearest accent
(Forest → Green, Earthy → Amber, Sandstone → Amber; the retired Clay accent → Amber).

**Shape and spacing**: radius 10 px for panels and the list, 8 px for buttons, inputs and
segments, pills for chips. Spacing steps are 4, 8, 12, 16 and 22 px; page padding is 22 px,
gaps between panels 16 px.

**Type**: Noto Sans, embedded in the program by nimvcl, so it looks the same everywhere. Sizes:
page title 20 px bold, app name on the App page 22 px bold, row name 14 px bold, body 14 px,
secondary 13 px, hints and chips 12 px. Section headings in panels are 13 px bold, upper case.

## Controls

- Yes/no settings are switches, aligned right in a setting row.
- Two to four exclusive choices are a segmented control; longer lists are a dropdown.
- A setting row has a bold label, a one-line hint in `faint` and the control on the right.
  Hints are one line at the usual window size and wrap when it is narrow. Longer explanations belong in the documentation.
- There is one primary (accent-filled) button per area: the action people most likely want.
- Destructive actions use `danger` text and border, sit in a Manage area at the end of the
  page and always confirm.
- Confirmations show the question above the consequences, with any optional choice below.
  The action button names the operation. Cancel has initial focus. Escape and closing the
  window cancel. Running-app choices keep stacked buttons when the labels need more room.
- Every interactive control is reachable by keyboard with a visible focus ring (2 px accent
  outline) and has a name, role and action for screen readers (AT-SPI). A control without a
  caption of its own is named by its row's label (`focusControl`). A drawn control with
  several parts is one Tab stop; the arrow keys move between the parts.

## Words

Short and plain. Sentence case. Name the thing, then the action ("Update all", "Roll back
to v1.3.1"). Say what happened in the notice line rather than in a dialog when nothing needs
deciding. A failure that needs the user to act (close a running app, free disk space,
choose another folder) gets a dialog that names the cause and the next step; the notice
alone is missed, especially when the window is hidden or another page is open. Do not
mention GitHub's API; say "GitHub's allowance".

## What must not change

A change to the interface changes presentation only. Install safety, checksums, rollback,
holds, release checks and their request budget, tray and single-instance behaviour, ownership
rules and stored data stay as described in the
[how-it-works pages](how-it-works/files-and-folders.md). Settings keep their keys in
`AppGlider.conf`, which 1.x also reads, unless a migration is written and tested.
