## The library's side of `install/shortcuts`: icons, menu entries, saved launch options and
## the desktop files kept about an app. Part of `install/library`.

import std/[options, os, sequtils, strutils, tables]
import nimcrypto/[hash, sha2]
import ../core/[cancel, catalog, storage]
import ../github/icons
import ./[launchoptions, librarycore, libraryprefs, libraryregistry, records, shortcuts]

# --- shortcuts ---------------------------------------------------------------------------

proc iconPath*(lib: Library, app: App): string =
  ## The app's saved icon, or its bundled one, or AppGlider's own.
  let path = lib.dataDir / "icons" / (app.id & ".png")
  if not isLink(parentDir(path)) and not isLink(path):
    try:
      if getFileSize(path) <= MaxIconBytes:
        let source = open(path, fmRead)
        defer: source.close()
        var head = newString(8)
        if source.readBuffer(addr head[0], 8) == 8 and head == "\x89PNG\r\n\x1a\n": return path
    except OSError, IOError: discard
  let bundled = if lib.bundledIcon != nil: lib.bundledIcon(app) else: ""
  if bundled.len > 0: bundled else: lib.defaultIcon

proc shortcuts*(lib: Library): ShortcutContext =
  ## The shortcut procs of `install/shortcuts`, reading this library's apps and records.
  result = newShortcutContext(lib.dataDir, lib.desktopDir, lib.autostartDir,
                              lib.systemDataDirs, lib.taskbarIcon)
  result.apps = proc (): seq[App] = lib.apps
  result.records = proc (): Table[string, Installed] =
    for appId, item in lib.records: result[appId] = item
  result.iconPath = proc (app: App): string =
    let path = lib.iconPath(app)
    if path.len > 0: path else: lib.dataDir / "icons" / (app.id & ".png")
  result.lock = proc (action: proc () {.closure.}) =
    libLocked(lib): action()
  result.owned = proc (app: App, path: string): string = lib.owned(app, path)
  when defined(appgliderTesting):
    result.extract = lib.extract

proc shortcutFile*(lib: Library, app: App): string =
  lib.desktopDir / ("appglider-" & app.id & ".desktop")

proc writeMenuEntry*(lib: Library, app: App, path: string): string =
  ## Writes the app's menu entry; the lock is held by the caller. Extension point.
  let ctx = lib.shortcuts
  ctx.writeShortcut(app, path, ctx.foreignNames())

proc updateDesktopDatabase*(lib: Library, cancel: CancelToken = nil) =
  lib.shortcuts.updateDesktopDatabase(cancel)

proc setLaunchOptions*(lib: Library, appId: string, options: LaunchOptions,
                       refreshDatabase = true) =
  ## Saves the options and, when the app has a menu entry of ours, rewrites it to match.
  ## The desktop database refresh runs a program; a caller on the UI thread passes false
  ## and runs `updateDesktopDatabase` elsewhere.
  libLocked(lib):
    var found = none(App)
    for app in lib.apps:
      if app.id == appId: found = some(app)
    if found.isNone: raise notInCatalog()
    let app = found.get
    lib.saveLaunchOptions(appId, options)
    let recs = lib.records
    let have = appId in recs
    let installed = if have: recs[appId] else: Installed()
    let shortcut = lib.shortcutFile(app)
    if have and installed.managed and isFile(installed.path) and ownedShortcut(shortcut):
      try:
        discard lib.owned(app, installed.path)
        discard lib.writeMenuEntry(app, installed.path)
      except OSError, IOError, ValueError:
        raise newException(ValueError,
          "The options were saved, but the menu shortcut could not be updated: " &
          getCurrentExceptionMsg())
  if refreshDatabase: lib.updateDesktopDatabase()

proc writeIcon*(lib: Library, app: App, png: string) =
  ## Saves the app's icon. Extension point.
  let directory = lib.dataDir / "icons"
  if isLink(directory):
    raise newException(ValueError, "The icon folder is a symbolic link; it was left untouched.")
  lib.inject("icon", directory / (app.id & ".png"))
  atomicBytes(directory / (app.id & ".png"), png)

proc usesDefaultIcon*(lib: Library, app: App): bool =
  ## True when `app` currently has no custom or bundled icon of its own — either
  ## `iconPath(app)` is empty / `defaultIcon`, or its saved icon copy has the
  ## exact bytes of `defaultIcon` (as written by `writeShortcut` on install).
  let path = lib.iconPath(app)
  if path.len == 0 or path == lib.defaultIcon:
    return true
  if lib.defaultIcon.len == 0 or not fileExists(lib.defaultIcon) or not fileExists(path):
    return false
  try:
    getFileSize(path) == getFileSize(lib.defaultIcon) and
      readFile(path) == readFile(lib.defaultIcon)
  except OSError, IOError:
    false

const PastDefaultIcons = [
  ## Size and SHA-256 of AppGlider's own icon in earlier releases.
  (889832, "f168539a7bcc6acb437ff97cfdf94879194a4021786c7718ee8b89f393973109"),  # 0.1.0
  (30578, "ff74d79e73579ff9fc2cd0140b8c59e86c48fb9eaeb2988040cf565ce572bd6e"),   # 0.4.0
  (43576, "09b2a24a55e27d5c612b0dd281ddb9da83a7ac8e6a8cb7fe1325f7df49b01db4"),   # 0.7.1
  (95706, "564450bcf6f1247006a66aef6128d6e5aade6c010f93ee927a9bb7587db88e78")]   # 2.1.1

func isPastDefaultIcon*(png: string): bool =
  for (size, digest) in PastDefaultIcons:
    if png.len == size: return ($sha256.digest(png)).toLowerAscii == digest

proc refreshDefaultIcons*(lib: Library, cancel: CancelToken = nil): int =
  ## Installing an app without an icon saves a copy of AppGlider's own. Replaces copies
  ## of an earlier release's icon with the current one, so `usesDefaultIcon` still knows
  ## them and the smaller file loads faster. Icons of any other content are not touched.
  ## Returns how many were replaced.
  let directory = lib.dataDir / "icons"
  if lib.defaultIcon.len == 0 or isLink(directory): return
  let current = readFile(lib.defaultIcon)
  for app in lib.apps:
    if cancel.isCancelled: break
    let path = directory / (app.id & ".png")
    try:
      if isLink(path) or not fileExists(path) or
          not PastDefaultIcons.anyIt(it[0] == getFileSize(path)): continue
      libLocked(lib):  # an icon chosen meanwhile is saved under the same lock
        if not isLink(directory) and not isLink(path) and
            isPastDefaultIcon(readFile(path)):
          atomicBytes(path, current)
          inc result
    except OSError, IOError:
      continue

proc refreshOwnedShortcut(lib: Library, app: App): bool =
  ## Rewrites the app's menu entry when it is installed and has a shortcut of ours.
  ## Returns true when a shortcut was rewritten. The lock is held by the caller.
  let recs = lib.records
  if app.id notin recs: return false
  let installed = recs[app.id]
  let shortcut = lib.shortcutFile(app)
  if not (installed.managed and isFile(installed.path) and ownedShortcut(shortcut)):
    return false
  discard lib.owned(app, installed.path)
  discard lib.writeMenuEntry(app, installed.path)
  result = true

proc currentApp(lib: Library, appId: string): App =
  ## The library's app with this id as it is now: a caller's copy may predate a preference
  ## change or a repository move.
  for app in lib.apps:
    if app.id == appId: return app
  raise newException(ValueError, "This repository is not in the library.")

proc setIcon*(lib: Library, app: App, data: Option[string], refreshDatabase = true,
              cancel: CancelToken = nil) =
  ## Saves a picture as the app's icon; none removes any custom icon so `iconPath`
  ## falls back to the app's bundled icon or AppGlider's default. When the app is
  ## installed and has a menu shortcut of ours, rewrites the shortcut so the desktop
  ## menu reflects the new icon.
  var shortcutUpdated = false
  if data.isNone:
    libLocked(lib):
      let app = lib.currentApp(app.id)
      let directory = lib.dataDir / "icons"
      if isLink(directory):
        raise newException(ValueError, "The icon folder is a symbolic link; it was left untouched.")
      let target = directory / (app.id & ".png")
      if isLink(target):
        raise newException(ValueError, "The icon file is a symbolic link; it was left untouched.")
      discard tryRemoveFile(target)
      try:
        shortcutUpdated = lib.refreshOwnedShortcut(app)
      except OSError, IOError, ValueError:
        discard
  else:
    let png = normaliseIcon(data.get)
    libLocked(lib):
      let app = lib.currentApp(app.id)
      lib.writeIcon(app, png)
      try:
        shortcutUpdated = lib.refreshOwnedShortcut(app)
      except OSError, IOError, ValueError:
        discard
  if shortcutUpdated and refreshDatabase:
    lib.updateDesktopDatabase(cancel)

proc discardDesktopFiles*(lib: Library, appId: string) =
  ## Drops the saved desktop details and the private launch entry of an app.
  for (folder, name) in [("desktop", appId & ".json"), ("launch", appId & ".desktop")]:
    try:
      if not isLink(lib.dataDir / folder): removeFile(lib.dataDir / folder / name)
    except OSError: discard

proc repairShortcut*(lib: Library, app: App, refreshDatabase = true): string =
  ## Creates or rewrites the desktop menu shortcut for an installed app.
  libLocked(lib):
    let current = lib.currentApp(app.id)
    let scanned = lib.scan(lib.records)
    if current.id notin scanned:
      raise newException(ValueError, "The app is not installed.")
    result = lib.writeMenuEntry(current, scanned[current.id].path)
  if refreshDatabase:
    lib.updateDesktopDatabase()
