# A tour of the window

This page explains the parts of AppGlider's window: the Library, the rows, each app's page, your own order and the keyboard shortcuts.

## The Library

![The Library page, with numbered parts](../previews/guide-library.png)

1. **Library, Updates and Add app.** **Library** lists every app (the number is how many you have). **Updates** lists only the apps with an update waiting; the amber badge says how many. **Add app** opens the page for [adding an app](adding-apps.md). AppGlider's version is shown under its name at the top.
2. **All / Installed** shows every app, or only the ones you have installed (including any whose file went missing).
3. **Search** matches app names, descriptions and repository names.
4. **Sort A–Z** puts the list in A–Z order, after asking. It is hidden on the Updates page.
5. **Check for updates**, the round arrow, looks for new versions of your installed apps and of AppGlider itself. With no apps installed it checks only AppGlider.
6. **The updates banner** appears when updates are waiting. **Update all** installs them all, and **×** closes it until another update comes out. If the only updates waiting need you to pick a build, the button says **Choose build** instead.
7. **A row** for each app. Click anywhere on it (except its buttons) to open the [app's page](#the-apps-page).
8. **Settings** opens AppGlider's own [settings](settings.md).
9. **The status block** shows when releases were last checked and how much of GitHub's allowance is left. Click the GitHub line for details.

When a newer AppGlider is out, a second banner appears above the list, with **What's new ↗** and **Update AppGlider** (or **Releases on GitHub ↗**), and later **Restart now**. See [Updating AppGlider](../get-started/updating-appglider.md).

The result of something you did, such as "Updated 2 apps.", appears in a message bar at the bottom of the window, visible on every page. Close it with **×**; choosing **Library** or **Updates** in the sidebar clears it too. A download shows its progress on the app's own row.

While your library is empty, a [welcome screen](../get-started/first-app.md#add-some-apps) takes the list's place.

## Rows

![One row, with numbered parts](../previews/guide-row.png)

1. **Drag handle.** Drag the row up or down to put your apps in your own order.
2. **Icon.**
3. **Name and description.** A gold ★ beside the name means the app is pinned to the top.
4. **Installed version**, or **—** when it is not installed or the file does not say. Hover over it to see where the app is installed.
5. **Status chip**: what is going on with the app (see the table below).
6. **Main button**: the thing you most likely want to do next.
7. **⋯ menu**: more actions for this app.

| Chip | Main button | What it means |
| --- | --- | --- |
| ✓ Up to date | Launch | You have the newest version on offer |
| ↑ v1.4.0 | Update | A newer version is waiting |
| Choose build | Choose build | Several downloads fit; see [Choosing a build](updates-and-versions.md#choosing-a-build) |
| ‖ Held, or ‖ Held · v2.3.0 out | Launch | The app is [held](updates-and-versions.md#holding-a-version) at its version |
| Preview channel | Launch | The installed copy is a preview version |
| ▶ Running | Launch | The app is open now, and nothing more important needs saying (an available update, a failed check or a missing file still show instead) |
| ◇ Manual | Launch | The app was [added from a file](adding-apps.md#an-appimage-already-on-your-computer), so there are no updates to check |
| Waiting for stable | Launch | You have a preview and are waiting for a newer stable release |
| Only previews | Launch | The project has published only preview versions; turn on previews to use them |
| Not checked | Launch | AppGlider has not looked for releases for this app yet |
| Checking… | Launch | AppGlider is looking for releases right now |
| Check failed | Launch | The last check failed; what was known before is kept |
| ⚠ File missing | Reinstall (**Replace…** for an app added from a file) | The app's file was moved or deleted; see [When an app's file goes missing](../troubleshooting.md#an-app-shows--file-missing) |
| Not installed | Install | On your list but not downloaded yet |
| Installing… / Updating… (with a percentage, speed and time left while a download runs) | Cancel | Work is in progress |
| Checking builds… | Cancel | AppGlider is looking up which downloads there are to choose from |
| Waiting | Update (greyed out) | **Update all** will get to this app next |

Every chip has a word or symbol as well as a colour. Hovering over a row's chip or the top panel on the app's page explains it.

Without an internet connection, rows keep showing what AppGlider knew from its last check, and the GitHub status at the bottom of the sidebar says **GitHub: offline**. Your apps still launch as usual.

## The ⋯ menu

The menu only offers what makes sense for the app right now:

| An installed app | An app that is not installed |
| --- | --- |
| ![The menu of an installed app](../previews/guide-menu-installed.png) | ![The menu of an app that is not installed](../previews/guide-menu-not-installed.png) |

**Open repository** opens the project on GitHub, **Force close** appears while the app is running, **Hold updates** (or **Resume updates**) appears for installed apps from GitHub, **Roll back** when AppGlider kept an earlier copy, and **Move up** and **Move down** while the list can be reordered. At the bottom is the one way out that fits the app: **Uninstall** for an installed app, **Forget missing copy** for one whose file went missing, or **Remove from library** otherwise. While AppGlider is busy installing or updating something, other installs, updates, uninstalls and roll backs have to wait, and AppGlider says so.

## Your own order and pinning

There is one order, and it is yours. At first the apps are sorted A–Z; once you have arranged them, an app you add later goes to the end.

- **Drag a row** by its handle to move it; a line shows where it will land. **⋯ → Move up** and **Move down** do the same one step at a time.
- **⋯ → Pin to top** keeps an app above all the others; **Unpin** puts it back.
- **Sort A–Z** in the toolbar puts everything back in A–Z order, after asking. Pinned apps stay on top.

Reordering works on the Library page with an empty search box, not on the Updates page. While it is off, the handles are hidden. With **Installed** selected, an app moves among the rows you can see and the hidden ones keep their places. The tray menu lists your installed apps in the same order.

## The app's page

Click an app's row to open its page. **‹ Library** (or **‹ Updates**) at the top takes you back to the list.

![An app's page, with numbered parts](../previews/guide-app-page.png)

1. **Launch**, and the main action when there is one: Install, Update, Choose build, Reinstall or Cancel.
2. **Status chips**: the app's state, and **Preview** when the app follows the preview channel. The repository name above them opens the project on GitHub.
3. **What's new**: the release on offer, marked **Latest** or **Pre-release**, with its date, download size and whether there is a published checksum to check it against, followed by its release notes. Long notes start with the first few lines; **Show all notes** opens the rest right there, and **On GitHub ↗** opens the release page.
4. **Versions**: the installed version, the earlier copy kept for rolling back, the newest stable and preview versions, and when they were last checked, with **Check now** to check this app on demand. See [Versions on an app's page](updates-and-versions.md#versions-on-an-apps-page).
5. **Preferences** for this app. Switches and the channel apply straight away.
   - **Release channel**: see [Stable versions and previews](updates-and-versions.md#stable-versions-and-previews).
   - **Hold updates** (once the app is installed): see [Holding a version](updates-and-versions.md#holding-a-version).
   - **Pin to top**: keep the app at the top of the list.
   - **Link to GitHub…** (apps added from a file): see [Get updates from GitHub later](adding-apps.md#get-updates-from-github-later).
   - **Icon**: see [Icons](desktop.md#icons).
   - **Launch options**: **Arguments** and **Environment**, kept with **Save**. See [Launch options](launch-options.md).
6. **Manage** (in red): **Repair shortcut** for installed apps, **Change build** for GitHub apps, **Rename…** for apps added from a file, **Force close** while the app is running, and **Uninstall**, **Forget missing copy** or **Remove from library** depending on the app's state. An app added from a file also has **Roll back** here, as it has no Versions list. Destructive actions ask first. See [Uninstalling, forgetting and removing](updates-and-versions.md#uninstalling-forgetting-and-removing).

## Keyboard

**Tab** moves between controls, and the one you are on has an outline.

| Key | What it does |
| --- | --- |
| **Tab** / **Shift+Tab** | Move to the next or previous control |
| **↑** / **↓** | In the list of apps, pick a row; in the sidebar or Settings, move between pages or sections. **↓** after **Settings** reaches the GitHub status; press **Enter** to open it |
| **←** / **→** | On **All / Installed**, switch the filter |
| **←** / **→** | On the AppGlider update banner, move between its buttons |
| **Enter** or **Space** | Press the focused button, banner or link; in the list, press the picked row's main button |
| **Shift+F10** | Open the picked row's **⋯** menu |
| **Ctrl+F** | Focus the search box in Library |
| **F5** or **Ctrl+R** | Check for updates (or check the open app on an app's page) |
| **Esc** | Return from an app's page, clear search, dismiss a focused banner, or answer **Cancel** in a dialog |

## Size and screen readers

If the interface is too small or too large, start AppGlider with `APPGLIDER_SCALE` set to a number from `0.5` to `3`, for example `APPGLIDER_SCALE=1.25`.

AppGlider works with screen readers such as Orca. To turn that off, start it with `NO_AT_BRIDGE=1`.
