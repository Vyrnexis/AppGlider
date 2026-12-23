# Adding and installing apps

AppGlider installs apps from public GitHub repositories, and can also add an AppImage you already have on your computer. This page covers adding, installing and launching.

## Add an app from GitHub

![The Add app page after looking up a repository](../previews/guide-add-app.png)

1. Choose **Add app** in the sidebar and paste the repository's address, such as `https://github.com/owner/project`, into **Repository address**. `github.com/owner/project`, `owner/project` or a link to one of its pages, such as its releases, work too. **Display name** is optional: it is what the app is called in your library.
2. Switch on **Include pre-releases** if you want to try test versions ([previews](updates-and-versions.md#stable-versions-and-previews)).
3. Choose **Look up app** (or press **Enter** in either box). If several builds fit your computer, pick one from **Build variant** and AppGlider checks that build.
4. AppGlider shows what it found: the app's name, newest version, download file and size, and confirms a published checksum was found.
5. Pick one of the icons AppGlider found, **AppGlider default**, or use **Choose icon…** for your own.
6. Choose **Add to library** to add it without downloading yet, or **Add and install** to add and install it straight away.

To add a project, AppGlider needs a published release with a version number it can read. To install it, the release also needs an AppImage file and a published checksum. If something is missing, AppGlider tells you what.

To add many apps at once, use a [catalog](../catalogs.md).

> [!NOTE]
> AppGlider's own repository is refused: it already updates itself and keeps its own menu entry.

## An AppImage already on your computer

If you have an AppImage that did not come from GitHub, or from a project AppGlider cannot use, add it from a file. On the Add app page, at the bottom under **Add a file from this computer**:

1. Choose **Choose AppImage…** and pick the file, or drag the file onto AppGlider's window.
2. AppGlider reads its name, version and icon from inside the file and shows them, with the file's name and size.
3. Choose **Add to library**. The file is copied into AppGlider's install folder. The original stays where it is, and you can delete it afterwards.

If a file you drag in says which GitHub project it comes from, AppGlider asks whether to follow that project for updates instead.

The app gets a **◇ Manual** chip and works like any other installed app: **Launch**, a menu entry, launch options, **Pin to top**, **Force close** and **Uninstall**. The difference is that AppGlider cannot check it for updates, so it is left out of **Updates**, **Update all** and the update counts, and its page has no release notes or Versions.

To update it, download a newer file yourself, open the app's page and choose **Replace with a newer file…** under **Preferences**. The old file is kept, so **Roll back** still works. **Uninstall** removes the app from your list as well, since there is nothing to download again. The file you first added is never touched. Replacing it with the very same file is refused.

### Get updates from GitHub later

If the app is also published on GitHub, you can link it to its project there, without removing it or downloading it again:

1. Open the app's page and choose **Link to GitHub…** under **Preferences**.
2. Paste the project's address, such as `github.com/owner/app`, and choose **Look up**. The address is already filled in when the AppImage names its project.
3. Check that it is the right project, then choose **Link app**.

AppGlider tells you whether your file is one of the versions published there. If it is not, for example because it came from the app's own website, you can still link it: your file stays until you update, and is then kept for **Roll back**.

From then on the app gets updates like any other. It keeps its name, icon, menu entry, pin and launch options. The link row shows only while the app's file is in place. If the project is also in your library but not installed, for example from a catalog, AppGlider tells you, and linking removes that second entry. Linking is refused when you already installed a copy from that project, or when the project has no AppImage AppGlider can use or only versions older than yours.

## Installing and launching

Press **Install** on an app's row or its page. If several downloads fit your computer, AppGlider asks you to [choose a build](updates-and-versions.md#choosing-a-build). It then:

1. downloads the version that matches your computer,
2. checks it against the checksum the project published, and that it really is an AppImage,
3. adds an entry to your application menu, named after the app (**PhotoCraft**). If another menu entry already uses that name, AppGlider's reads **PhotoCraft (AppGlider)**.

The row then shows **Launch**. A download that fails or that you cancel leaves nothing behind. Installed apps work offline. If AppGlider cannot start an app, or if it quits right after starting, AppGlider shows the exit code, the end of its log and FUSE advice when relevant; see [An app quits right after it starts](../troubleshooting.md#an-app-quits-right-after-it-starts).

If you want a program to run before or after each install, such as a virus scan, see [Install commands](install-commands.md).

AppGlider only manages the apps it installed itself. AppImages you downloaded some other way, or installed with another program, are left alone.

If an app does not start or cannot be added, see [Troubleshooting](../troubleshooting.md).
