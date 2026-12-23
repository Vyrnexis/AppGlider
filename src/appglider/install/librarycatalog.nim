## Changing which apps are in the library: adding, importing, holding, removing, forgetting
## and following moved repositories. Part of `install/library`.

import std/[importutils, locks, options, os, posix, sequtils, sets, strutils, tables]
import ../core/[catalog, catalogfile, storage]
import ../github/http
import ./[launchoptions, librarycore, libraryprefs, libraryregistry, libraryretire,
          libraryshortcuts, records, shortcuts]

privateAccess(LibraryState)

type
  ImportPlan* = object
    new*, existing*: seq[CatalogEntry]

# --- repositories ------------------------------------------------------------------------

proc addRepository*(lib: Library, app: App) =
  if app != customApp(app.repo, app.name, app.includePrereleases, app.buildVariant,
                      app.description):
    raise newException(ValueError, "Invalid custom repository details.")
  if isOwnRepo(app.repo): raise newException(ValueError, OwnRepoNote)
  libLocked(lib):
    let known = lib.apps
    # A moved repository keeps the id its old address gives, so compare ids too.
    for item in known:
      if (not item.manual and item.repo.toLowerAscii == app.repo.toLowerAscii) or
          item.id == app.id:
        raise newException(ValueError, "This repository is already in the catalog.")
    discard lib.records
    lib.saveReleasePreference(app.id, app.includePrereleases)
    lib.saveBuildVariant(app.id, app.buildVariant)
    lib.saveUpdateHold(app.id, app.holdUpdates)
    lib.saveRepositories(known & @[app])

proc planImport*(lib: Library, entries: openArray[CatalogEntry]): ImportPlan =
  ## Says which catalog entries would be added and which are already in the library.
  let all = lib.apps
  var known = initHashSet[string]()
  var ids = initHashSet[string]()
  for app in all:
    if not app.manual: known.incl app.repo.toLowerAscii
    ids.incl app.id  # a moved repository keeps the id of its old address
  for entry in entries:
    let appId = customApp(entry.repo).id
    if isOwnRepo(entry.repo) or entry.repo.toLowerAscii in known or appId in ids:
      result.existing.add entry
    else:
      known.incl entry.repo.toLowerAscii
      ids.incl appId
      result.new.add entry

proc importCatalog*(lib: Library, entries: openArray[CatalogEntry]): ImportPlan =
  ## Adds the entries that are not in the library yet; existing apps are left unchanged.
  libLocked(lib):
    let known = lib.apps
    result = lib.planImport(entries)
    if known.len + result.new.len > MaxApps:
      raise newException(ValueError,
        "The library supports up to " & $MaxApps & " repositories; this import would make " &
        $(known.len + result.new.len) & ".")
    var added: seq[App]
    for entry in result.new:
      added.add customApp(entry.repo, entry.name, not entry.stableOnly, entry.build,
                          entry.description)
    if added.len > 0:
      discard lib.records
      for app in added:
        lib.saveReleasePreference(app.id, app.includePrereleases)
        lib.saveBuildVariant(app.id, app.buildVariant)
        lib.saveUpdateHold(app.id, app.holdUpdates)
      lib.saveRepositories(known & added)

proc exportEntries*(lib: Library): seq[CatalogEntry] =
  ## The catalog entries of the library's apps. An app added from a file has no repository,
  ## and its file cannot travel in a catalog.
  for app in lib.apps:
    if not app.manual: result.add entryFor(app)

proc setUpdateHold*(lib: Library, appId: string, held: bool) =
  libLocked(lib):
    if not lib.inCatalog(appId): raise notInCatalog()
    let records = lib.records
    if held and (appId notin records or not records[appId].managed):
      raise newException(ValueError, "Only applications installed by AppGlider can be held.")
    lib.saveUpdateHold(appId, held)

# --- discarding what is kept about an app ------------------------------------------------

proc forget(lib: Library, appId: string, records: var OrderedTable[string, Installed]) =
  # Called with the lock held. Only the record and AppGlider's own files about it go.
  let stale = records[appId]
  records.del(appId)
  lib.saveRecords(records)
  lib.discardDesktopFiles(appId)
  let shortcut = lib.desktopDir / ("appglider-" & appId & ".desktop")
  try:
    if ownedShortcut(shortcut): removeFile(shortcut)
  except OSError: discard
  if not exists(stale.path):
    discard lib.shortcuts.removeDanglingShortcuts([stale.path])

proc discardSettings*(lib: Library, appId: string) =
  ## Forgets the choices and icon kept for an app that has left the library. Called with
  ## the lock held.
  # An orphan preference is harmless: adding this repository resets it.
  try: lib.saveReleasePreference(appId, false)
  except OSError, IOError: discard
  try: lib.saveBuildVariant(appId, "")
  except OSError, IOError: discard
  try: lib.saveUpdateHold(appId, false)
  except OSError, IOError: discard
  try: lib.saveLaunchOptions(appId, LaunchOptions())
  except OSError, IOError, ValueError: discard
  try:
    if not isLink(lib.dataDir / "icons"):
      removeFile(lib.dataDir / "icons" / (appId & ".png"))
  except OSError: discard

proc removeRepository*(lib: Library, appId: string) =
  libLocked(lib):
    let known = lib.apps
    if not known.anyIt(it.id == appId):
      raise newException(ValueError, "This repository is not in the library.")
    var records = lib.records
    if appId in records:
      let stale = records[appId]
      if stale.managed and isFile(stale.path):
        raise newException(ValueError,
          "Uninstall this application's managed copy before removing its repository.")
      # The file was moved or deleted outside AppGlider, so the app already shows as not
      # installed and there is nothing to uninstall: forget the record.
      lib.forget(appId, records)
    lib.saveRepositories(known.filterIt(it.id != appId))
    lib.discardSettings(appId)

proc discardManualFiles*(lib: Library, app: App, stale: Installed) =
  ## Removes what is left of an app added from a file, once nothing points at it.
  ## Such an app has no repository to install it again from, so its roll-back copy and
  ## folder would otherwise stay on disk unreachable. Only paths AppGlider owns go.
  for path in uniquePaths(@[stale.path, stale.previous] & stale.retired):
    var root = ""
    try: root = lib.owned(app, path)
    except ValueError: continue
    try: lib.removeAppFile(app, path)
    except OSError, IOError, ValueError: discard
    discard rmdir(parentDir(path).cstring)
    lib.removeEmptyRoot(root)

proc forgetMissing*(lib: Library, appId: string) =
  ## Stops tracking an installation whose AppImage is gone; no file is deleted.
  libLocked(lib):
    var records = lib.records
    if appId notin lib.missing(records):
      raise newException(ValueError, "Only an installation whose file is missing can be forgotten.")
    let stale = records[appId]
    lib.forget(appId, records)
    for app in lib.apps:
      if app.id == appId and app.manual:
        if lib.discardManual != nil: lib.discardManual(app, stale)
        else: lib.discardManualFiles(app, stale)

proc moveRepository*(lib: Library, appId, repo: string): App =
  ## Points an app at the address its repository moved to, keeping its id.
  ##
  ## The install, preferences, icon and menu entries are all tied to the id, so they stay;
  ## the ownership marker of its install folder is rewritten for the new address.
  libLocked(lib):
    let known = lib.apps
    var current = none(App)
    for app in known:
      if app.id == appId: current = some(app)
    if current.isNone or current.get.manual:
      raise newException(ValueError, "This repository is not in the library.")
    let old = current.get
    var moved = customApp(
      repo, old.name, old.includePrereleases, old.buildVariant,
      if old.description == defaultDescription(old.repo): "" else: old.description,
      appId = some(old.id))
    moved.holdUpdates = old.holdUpdates
    if moved.repo == old.repo: return old
    for app in known:
      if not app.manual and app.repo.toLowerAscii == moved.repo.toLowerAscii:
        raise newException(ValueError,
          old.repo & " moved to " & moved.repo & " on GitHub, which is already in your " &
          "library. Remove one of them.")
    var roots = @[resolved(lib.appsDir) / appId]
    let records = lib.records
    if appId in records and records[appId].managed:
      let root = parentDir(parentDir(records[appId].path))
      if root notin roots: roots.add root
    var renewed: seq[string]
    try:
      for root in roots:
        if not isLink(root) and hasMarker(root, old):
          atomicBytes(root / MarkerFile, marker(moved))
          renewed.add root
      lib.saveRepositories(known.mapIt(if it.id == appId: moved else: it))
    except CatchableError:
      let failure = getCurrentException()
      for root in renewed:
        try: atomicBytes(root / MarkerFile, marker(old))
        except CatchableError: discard
      raise failure
    withLock lib.memLock:
      lib.moves.add (old.name, old.repo, moved.repo)
    return moved

proc followingMoves*[T](lib: Library, app: App, run: proc (app: App): T): T =
  ## Runs `run(app)`; if GitHub says the repository moved, records it and runs once more.
  try:
    result = run(app)
  except RepositoryMoved as moved:
    result = run(lib.moveRepository(app.id, moved.newRepo))

proc renameManualApp*(lib: Library, appId, newName: string, refreshDatabase = true): App =
  ## Changes the display name of an app added from a file, updating its menu entry.
  var shortcutUpdated = false
  libLocked(lib):
    let known = lib.apps
    var current = none(App)
    for app in known:
      if app.id == appId:
        current = some(app)
        break
    if current.isNone or not current.get.manual:
      raise newException(ValueError, "Only apps added from a file can be renamed.")
    let old = current.get
    result = manualApp(newName, old.file, some(old.id))
    if result.name == old.name:
      return old
    lib.saveRepositories(known.mapIt(if it.id == appId: result else: it))
    let scanned = lib.scan(lib.records)
    if appId in scanned:
      try:
        discard lib.writeMenuEntry(result, scanned[appId].path)
        shortcutUpdated = true
      except OSError, IOError, ValueError:
        discard
  if shortcutUpdated and refreshDatabase:
    lib.updateDesktopDatabase()
