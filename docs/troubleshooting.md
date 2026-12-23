# Troubleshooting

Answers to common problems, each under the thing you see. If yours is not here, [ask in Discussions](https://github.com/Vyrnexis/AppGlider/discussions) or [report a problem](https://github.com/Vyrnexis/AppGlider/issues/new/choose).

## AppGlider will not start, and the message mentions FUSE

Start it with `--appimage-extract-and-run` added, for example `./AppGlider-*.AppImage --appimage-extract-and-run`.

## AppGlider will not start, and a library is missing

AppGlider brings its own SDL3 libraries, but uses OpenSSL 3, D-Bus, FreeType and HarfBuzz from your system. Start it from a terminal to see which library cannot be loaded, then install what is missing with your package manager. If the message names `libSDL3_ttf`, which AppGlider includes, check that FreeType and HarfBuzz are installed. See [What you need](get-started/install.md#what-you-need).

## An app quits right after it starts

AppGlider watches a launched app for a moment and, if it exits with an error right away, shows the exit code, the end of its log and FUSE advice when relevant. The full log is kept in `~/.local/share/appglider/logs/`. If it mentions FUSE, for example `libfuse.so.2`, install your distribution's FUSE 2 package (often called `fuse2` or `libfuse2`) and try again.

## An app will not run

Apps installed through AppGlider are the projects' own AppImages, and some need libraries your system does not have. Check the project's page for what it needs, and the app's log file in `~/.local/share/appglider/logs/`.

## AppGlider's own menu entry stopped working

You probably moved AppGlider's file. Start it once from its new place and the entry is repaired.

## An app shows ⚠ File missing

AppGlider keeps each app's file in its own folder (see **Settings → Storage**). If something else moves or deletes that file, AppGlider can no longer launch or update the app, and its row looks like this:

![A row whose file is missing](previews/guide-file-missing.png)

1. The **⚠ File missing** chip. Click the row to open the app's page, which says under **Versions** where the file used to be.
2. **Reinstall** downloads and checks the app again.

The usual cause is **AppImageLauncher**, a separate program that, the first time an AppImage runs, offers to "integrate" it and moves the file into `~/Applications`. AppGlider tells AppImageLauncher to leave its apps, and AppGlider itself, alone. A file it moved earlier stays where it went.

You have these choices:

| Choose | If you want to | What happens |
| --- | --- | --- |
| **Reinstall** | keep using the app through AppGlider | A fresh copy is downloaded into AppGlider's folder |
| **⋯ → Forget missing copy** | look after the moved file yourself | The app stays on your list, as not installed |
| **⋯ → Forget missing copy**, with **Also remove from my library** ticked | stop using the app | The app is taken off your list too |

None of these touches the moved file. If you no longer need it, delete it yourself, for example from `~/Applications`. More about these actions is in [Uninstalling, forgetting and removing](using/updates-and-versions.md#uninstalling-forgetting-and-removing).

## A project cannot be added

To add a project, AppGlider needs a published release with a version number it can read. To install it, the release also needs an AppImage file and a published checksum; if one is missing, **Install** says which. If a project only publishes test versions, turn on **Include pre-releases** before you choose **Add to library**, or set **Release channel** to **Preview** on the app's page. See [Adding apps](using/adding-apps.md).

## A project renamed or moved its repository

For an app already on your list, there is nothing to do. When GitHub sends the old address to a new one, AppGlider follows it the next time it checks or installs the app, remembers the new address and says so in the message bar at the bottom of the window ("LightCraft Classic moved to emmertex/chromaforge on GitHub; AppGlider now uses the new address."). The app keeps its install, preferences and icon. If you try to add an app by its old address, AppGlider tells you the new one; add it by that.

## There is no tray icon

Some desktops, such as GNOME, need an extension to show tray icons. AppGlider works without one; closing the window then quits it. See [Your desktop](using/desktop.md#the-tray-icon).

## The sidebar says few GitHub requests remain

The line at the bottom of the sidebar, such as **GitHub: 12/60**, shows how much of GitHub's hourly allowance is left; click it for details, including when it resets. When fewer than 30 requests remain, scheduled checks of your apps wait. **GitHub: limited** means requests are paused. The allowance resets by itself. See [GitHub requests](how-it-works/github-requests.md).

## An app you installed is no longer on your list

AppGlider keeps its record of an app it installed even when the app is missing from your list. Add the same GitHub repository again, or import a catalog that includes it, and the install is recognised. If you no longer want the record, press **Review … unrecognised entries…** on the Library page and choose what to forget. Nothing on your disk is deleted. See [Files and folders](how-it-works/files-and-folders.md).

## On NixOS, no app will start

NixOS cannot run AppImages until its AppImage support is turned on; AppGlider says so when you press **Launch**. Add this to your NixOS configuration and run `sudo nixos-rebuild switch`:

```nix
programs.appimage = {
  enable = true;
  binfmt = true;
};
```

Menu entries for your apps start working at the same time.
