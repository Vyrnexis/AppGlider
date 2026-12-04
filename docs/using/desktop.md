# Your desktop

How AppGlider fits into your desktop: the tray icon, starting when you log in, menu shortcuts and icons.

## The tray icon

If your desktop has a system tray, AppGlider sits in it. Click the icon to show or hide the window. Right-click it for **Update all (3)** (greyed out when no updates are waiting), **Open AppGlider**, **Check for updates**, an **Installed apps** menu to launch an app (apps with an update say so), and **Quit AppGlider**. **Check for updates** works with no apps installed too; it then checks AppGlider itself. The icon changes while an update is waiting.

Closing the window hides AppGlider in the tray, so update checks and downloads carry on. To make closing quit instead, turn off **Close to tray** in **Settings → General**. The first time you close the window, AppGlider tells you it is still running. To quit while it is in the tray, use **Quit AppGlider**. Without a tray, closing the window quits.

Only one AppGlider runs at a time. Starting it again shows the window that is already open. If that one does not answer, AppGlider says it is already running and to look for its icon in the system tray.

Some desktops, such as GNOME, need an extension to show tray icons. See [There is no tray icon](../troubleshooting.md#there-is-no-tray-icon).

## Starting with your desktop

Turn on **Start with my desktop** in **Settings → General** and AppGlider starts in the tray when you log in, so it can check for updates without opening its window. (Without a tray, start AppGlider again to see the window.) It is off at first. It works by adding `~/.config/autostart/appglider.desktop`; deleting that file turns the setting off too. If your network isn't connected yet when AppGlider starts, it tries again a few times over the next few minutes.

## Menu shortcuts

AppGlider adds an entry to your application menu for itself and for each app it installs, named after the app (**PhotoCraft**). "(AppGlider)" is added only when another visible menu entry has the same name, and dropped again once that entry has gone. If an app's entry goes missing, it is written again the next time the app is updated or rolled back.

Each entry uses what the app says about itself: its menu category, description, the file types it opens and any extra actions (such as "New window"). An app that says nothing goes under **Utility**. Entries you or other programs made are never changed.

Some apps add a menu entry of their own the first time they run. AppGlider then adds "(AppGlider)" to its own entry's name so you can tell them apart, but both start the same program. When you uninstall the app through AppGlider, that extra entry is removed too.

## Icons

When you add an app, AppGlider looks for icons in the project's repository and lets you pick one, or use **Choose icon…** to pick your own image, such as a PNG or SVG file. Looking usually takes a second or two. When GitHub's allowance is low it browses the project's web pages instead, which takes longer.

To change an icon later, open the app's page and under **Icon** use **Find on GitHub** (press it again to try the next icon it found), **Choose file…** or **Reset** for the default icon. **Settings → Catalogs → Fetch icons** looks for icons for every GitHub app still using the default one. Icons are saved on your computer. An app still using the default icon when you install it takes the one inside its AppImage, if there is one. Apps from the example catalog come with their icons, and an app without one gets AppGlider's. How the search works is described in [GitHub requests](../how-it-works/github-requests.md#icon-search).
