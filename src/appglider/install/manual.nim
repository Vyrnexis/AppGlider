## Apps added from a file on this computer, which have no repository.
##
## These procs extend `Library` (from `install/library`), sharing its lock, ownership marker,
## registry and portable-data rules with repository-backed installs.

import std/[options, os, posix, strtabs, tables]
import nimcrypto/[hash, sha2, utils]
import ../core/[cancel, catalog]
import ../github/[download, icons, versions]
import ./[appimage, desktopentry, hooks, library, place, records, shortcuts]

export library.discardManualFiles

type
  HashedFiles* = Table[string, tuple[stamp: Stamp, digest: string]]
    ## Stamps and SHA-256 digests of managed files of a given size, collected outside the lock.

when defined(appgliderTesting):
  type
    IdentityReader* = proc (path: string,
                            environment: seq[(string, string)]): AppImageIdentity {.closure.}
    ManualFolderProc* = proc (root, version, digest: string): string {.closure.}
    MenuEntryWriter* = proc (lib: Library, app: App, path: string): string {.closure.}
    DesktopDbUpdater* = proc (lib: Library) {.closure.}

  var
    testReadIdentity*: IdentityReader = nil
    testManualFolder*: ManualFolderProc = nil
    testWriteMenuEntry*: MenuEntryWriter = nil
    testUpdateDesktopDatabase*: DesktopDbUpdater = nil

  proc resetManualTestHooks*() =
    testReadIdentity = nil
    testManualFolder = nil
    testWriteMenuEntry = nil
    testUpdateDesktopDatabase = nil

# --- small helpers ------------------------------------------------------------------------

proc lexists(path: string): bool =
  var st: Stat
  lstat(path.cstring, st) == 0

proc pathName(path: string): string =
  ## Final path component, matching Python's `Path.name`.
  let cleaned = normalizedPath(path)
  if cleaned == "/" or cleaned == ".":
    return ""
  extractFilename(cleaned)

proc isPlainFile(path: string): bool =
  ## True when `path` is a regular file and not a symbolic link.
  var st: Stat
  lstat(path.cstring, st) == 0 and S_ISREG(st.st_mode)

proc sameRecord(a, b: Installed): bool =
  ## Equal in every field the library keeps (not the raw JSON).
  a.path == b.path and a.version == b.version and a.managed == b.managed and
    a.previous == b.previous and a.prerelease == b.prerelease and
    a.previousPrerelease == b.previousPrerelease and a.previousVersion == b.previousVersion and
    a.retired == b.retired

proc hookProgress(progress: Progress): hooks.ProgressCallback =
  if progress == nil:
    return nil
  result = proc (message: string, done, total: int) =
    progress(message, int64(done), int64(total))

proc writeShortcut(lib: Library, app: App, path: string): string =
  when defined(appgliderTesting):
    if testWriteMenuEntry != nil:
      return testWriteMenuEntry(lib, app, path)
  lib.writeMenuEntry(app, path)

proc updateDatabase(lib: Library, cancel: CancelToken) =
  ## The last, optional step: cancelling skips or stops it and undoes nothing.
  when defined(appgliderTesting):
    if testUpdateDesktopDatabase != nil:
      testUpdateDesktopDatabase(lib)
      return
  lib.updateDesktopDatabase(cancel)

# --- validation, hashing and folder naming ------------------------------------------------

proc sourceDigest*(source: string): string =
  ## Lowercase SHA-256 hex digest of a plain file; refuses symlinks and non-files.
  if not isPlainFile(source):
    raise newException(ValueError, pathName(source) & " is not a plain file.")
  let fd = posix.open(source.cstring, O_RDONLY or O_CLOEXEC)
  if fd < 0:
    raiseOSError(osLastError(), source)
  defer:
    discard posix.close(fd)
  var ctx: sha256
  ctx.init()
  var buffer = newSeq[byte](1024 * 1024)
  while true:
    let n = posix.read(fd, addr buffer[0], buffer.len)
    if n < 0:
      if errno == EINTR:
        continue
      raiseOSError(osLastError(), source)
    if n == 0:
      break
    ctx.update(addr buffer[0], uint(n))
  toHex(ctx.finish().data, true)

proc manualVersion*(version: string): string =
  ## Validates a version string for a manual app ("" means unknown).
  if version.len > 0 and not isVersion(version):
    raise newException(ValueError, "The version is not one AppGlider can read.")
  version

proc hashInstalled*(records: OrderedTable[string, Installed], size: int64): HashedFiles =
  ## Digests of the managed files of this size; runs outside the lock.
  result = initTable[string, tuple[stamp: Stamp, digest: string]]()
  for record in records.values:
    let path = record.path
    try:
      if record.managed and path notin result:
        var info: Stat
        if stat(path.cstring, info) == 0 and int64(info.st_size) == size:
          result[path] = hashFile(path)
    except OSError, IOError:
      discard

proc hashedDigest*(path: string, size: int64, hashed: HashedFiles): Option[string] =
  ## The digest of `path` from `hashed`, under the lock; none when its size differs.
  let stamp = currentStamp(path)
  if stamp.isNone or stamp.get.size != size:
    return none(string)
  if path notin hashed or hashed[path].stamp != stamp.get:
    raise newException(ValueError, "The library changed while the file was checked. Try again.")
  some(hashed[path].digest)

proc sameFile*(lib: Library, digest: string, size: int64,
               hashed: HashedFiles): Option[tuple[name, path: string]] =
  ## The app whose installed file has these exact contents, if any.
  var names = initTable[string, string]()
  for app in lib.apps:
    names[app.id] = app.name
  for appId, record in lib.records:
    if record.managed and hashedDigest(record.path, size, hashed) == some(digest):
      return some((names.getOrDefault(appId, appId), record.path))
  none(tuple[name, path: string])

proc manualFolder*(root, version, digest: string): string =
  ## Where a file of this version goes under the app's folder; never an existing one.
  var name = if version.len > 0: version else: "0.0"
  if version.len == 0 or lexists(root / name):
    # A version allows only one "+"; after it the digest follows a dot.
    let sep = if '+' in name: "." else: "+"
    let shortDigest = if digest.len >= 8: digest[0 ..< 8] else: digest
    name = name & sep & shortDigest
  let folder = root / name
  if lexists(folder):
    raise newException(ValueError, "A copy of this file is already kept for this app.")
  folder

proc chooseManualFolder(root, version, digest: string): string =
  when defined(appgliderTesting):
    if testManualFolder != nil:
      return testManualFolder(root, version, digest)
  manualFolder(root, version, digest)

proc identified*(
    app: App,
    source: string,
    placed: string,
    version: string,
    png: Option[string],
    cancel: CancelToken,
): tuple[app: App, version: string, png: Option[string]] =
  ## Name, version and icon read from the placed copy; what it lacks stays as given.
  var env: seq[(string, string)]
  for key, value in cleanEnvironment().pairs:
    env.add (key, value)
  let identity =
    when defined(appgliderTesting):
      if testReadIdentity != nil: testReadIdentity(placed, env)
      else: readIdentity(placed, env)
    else:
      readIdentity(placed, env)
  if cancel != nil:
    checkCancel(cancel)
  var nextApp = app
  var nextVersion = version
  var nextPng = png
  if identity.name.len > 0 and app.name == nameFromFile(pathName(source)):
    try:
      nextApp = manualApp(identity.name, app.file, some(app.id))
    except ValueError:
      discard
  let found = releaseVersion(identity.version)
  if found.isSome and isVersion(found.get):
    nextVersion = found.get
  if nextPng.isNone and identity.icon.isSome and identity.icon.get.len > 0:
    try:
      nextPng = some(normaliseIcon(identity.icon.get))
    except ValueError:
      discard
  (nextApp, nextVersion, nextPng)

# --- add, replace and remove --------------------------------------------------------------

proc addFile*(
    lib: Library,
    app: App,
    source: string,
    version: string,
    icon: Option[string],
    cancel: CancelToken = nil,
    identify = false,
    progress: Progress = nil,
    warnings: ptr seq[string] = nil,
): string =
  ## Copy an AppImage from this computer into the library as a new app.
  ##
  ## The copy is made in `<apps>/<id>/<version>/` under AppGlider's marker, so it is owned
  ## like any install; the original is never changed. Returns a warning to show, or "".
  ## With `identify`, the name (when it is still the one from the file name), version and
  ## icon are read from the placed copy, which runs its runtime. `cancel` stops the copy.
  ## The before-install command runs on the placed copy and can stop the add; a warning
  ## about the after-install command is appended to `warnings`, when given.
  let srcName = pathName(source)
  if app != manualApp(app.name, app.file, some(app.id)) or srcName != app.file:
    raise newException(ValueError, "Invalid file details.")
  var curApp = app
  var ver = manualVersion(version)
  var png = if icon.isSome: some(normaliseIcon(icon.get)) else: none(string)
  let digest = sourceDigest(source)
  let size = getFileSize(source)
  let hashed = hashInstalled(lib.records, size)
  var root = ""
  libLocked(lib):
    let knownApps = lib.apps
    if knownApps.len >= MaxApps:
      raise newException(ValueError, "The library supports up to " & $MaxApps & " apps.")
    for known in knownApps:
      if known.id == curApp.id:
        raise newException(ValueError, "This app is already in the library.")
    let same = lib.sameFile(digest, size, hashed)
    if same.isSome:
      raise newException(ValueError, srcName & " is already in the library as " & same.get.name & ".")
    root = resolved(lib.appsDir) / curApp.id
    if lexists(root):
      raise newException(ValueError, "The installation folder already exists.")
    createDir(root)
    writeFile(root / ".appglider", marker(curApp))
  var folder = root
  var committed = false
  var warning = ""
  try:
    folder = chooseManualFolder(root, ver, digest)
    let placed = placeAppImage(source, folder, cancel)
    if identify:
      (curApp, ver, png) = identified(curApp, source, placed, ver, png, cancel)
    let ctx = lib.shortcuts
    let metadata = ctx.readDesktopMetadata(curApp, placed, placed)
    let timeouts = lib.hookTimeouts
    runBefore(
      lib.installCommands,
      curApp,
      placed,
      ver,
      "",
      cancel,
      hookProgress(progress),
      curApp.name & " was not added.",
      timeouts.before,
    )
    libLocked(lib):
      let apps = lib.apps
      for known in apps:
        if known.id == curApp.id:
          raise newException(ValueError, "This app is already in the library.")
      var records = lib.records
      lib.saveRepositories(apps & @[curApp])
      records[curApp.id] = Installed(
        path: placed,
        version: if ver.len > 0: some(ver) else: none(string),
        managed: true,
      )
      try:
        lib.saveRecords(records)
      except CatchableError:
        lib.saveRepositories(apps)
        raise
      committed = true  # from here the app is in the library; nothing is undone
      if png.isSome:
        try:
          lib.writeIcon(curApp, png.get)
        except OSError, IOError, ValueError:
          warning = " Icon could not be saved: " & getCurrentExceptionMsg()
      try:
        ctx.saveDesktopMetadata(curApp, metadata)
      except OSError, IOError, ValueError:
        warning.add " Its menu details could not be saved: " & getCurrentExceptionMsg()
      try:
        discard writeShortcut(lib, curApp, placed)
      except OSError, IOError, ValueError:
        warning.add " Its menu shortcut could not be saved: " & getCurrentExceptionMsg()
    try:
      updateDatabase(lib, cancel)
    except OSError, IOError:
      discard
    let hookWarning = runAfter(
      lib.installCommands,
      curApp,
      placed,
      ver,
      "",
      cancel,
      hookProgress(progress),
      timeouts.after,
    )
    if hookWarning.len > 0 and warnings != nil:
      warnings[].add hookWarning
  except CatchableError:
    if committed:
      raise
    if folder != root:
      discard tryRemoveFile(folder / srcName)
      discard rmdir(folder.cstring)
    lib.removeEmptyRoot(root)
    raise
  warning

proc addFile*(
    lib: Library,
    app: App,
    source: string,
    version: string,
    icon: Option[string],
    cancel: CancelToken,
    identify: bool,
    progress: Progress,
    warnings: var seq[string],
): string =
  lib.addFile(app, source, version, icon, cancel, identify, progress, addr warnings)

proc replaceFile*(
    lib: Library,
    app: App,
    source: string,
    version: string,
    cancel: CancelToken = nil,
    identify = false,
    progress: Progress = nil,
    warnings: ptr seq[string] = nil,
) =
  ## Make a newer AppImage from this computer the active file, keeping the old one.
  ##
  ## The old file becomes the roll-back copy (the one before it is removed), exactly as
  ## after an update, and portable-mode folders follow the active file. With `identify`, the
  ## version is read from the placed copy (which runs its runtime); `cancel` stops the copy.
  ## The before-install command runs on the placed copy and can stop the replacement; a
  ## warning about the after-install command is appended to `warnings`, when given.
  var ver = manualVersion(version)
  let srcName = pathName(source)
  if not validFileName(srcName):
    raise newException(ValueError, "Choose a file whose name ends in .AppImage.")
  let digest = sourceDigest(source)
  let size = getFileSize(source)
  var onlyThis = initOrderedTable[string, Installed]()
  let initialRecords = lib.records
  if app.id in initialRecords:
    onlyThis[app.id] = initialRecords[app.id]
  let hashed = hashInstalled(onlyThis, size)
  var current: App
  var old: Installed
  var folder = ""
  libLocked(lib):
    var found = none(App)
    for known in lib.apps:
      if known.id == app.id:
        found = some(known)
        break
    if found.isNone or not found.get.manual:
      raise newException(ValueError, "Only an app added from a file can be replaced by a file.")
    current = found.get
    let recs = lib.records
    if app.id notin recs or not recs[app.id].managed:
      raise newException(ValueError, current.name & " is not installed.")
    old = recs[app.id]
    let root = lib.owned(current, old.path)
    if hashedDigest(old.path, size, hashed) == some(digest):
      raise newException(ValueError, "This is the file already in use.")
    folder = chooseManualFolder(root, ver, digest)
  lib.requireClosed(current, old.path, folder / srcName, "the new file")
  var activated = false
  # Only what this call made is undone: another replace may have taken the same folder.
  let madeFolder = not lexists(folder)
  var placed = ""
  try:
    placed = placeAppImage(source, folder, cancel)
    if identify:
      ver = identified(current, source, placed, ver, none(string), cancel).version
    let ctx = lib.shortcuts
    let metadata = ctx.readDesktopMetadata(current, placed, placed)
    let timeouts = lib.hookTimeouts
    let oldVer = old.version.get("")
    runBefore(
      lib.installCommands,
      current,
      placed,
      ver,
      oldVer,
      cancel,
      hookProgress(progress),
      "Your current version was kept.",
      timeouts.before,
    )
    libLocked(lib):
      var records = lib.records
      if app.id notin records or not sameRecord(records[app.id], old):
        raise newException(ValueError,
          "The library changed while " & current.name & " was copied. Try again.")
      let prev = keptPrevious(some(old), placed, manual = true)
      let installed = Installed(
        path: placed,
        version: if ver.len > 0: some(ver) else: none(string),
        managed: true,
        previous: prev.path,
        prerelease: false,
        previousPrerelease: prev.prerelease,
        previousVersion: prev.version,
      )
      lib.commitActive(current, records, installed, old.path, "the new file")
      activated = true
      ctx.saveDesktopMetadata(current, metadata)
      var candidates = old.retired
      if old.previous.len > 0:
        candidates.add old.previous
      discard lib.retireFiles(current, installed, candidates, addr records)
      try:
        discard writeShortcut(lib, current, placed)
      except OSError, IOError:
        raise newException(ValueError,
          current.name & " was replaced, but its shortcut could not be saved: " &
          getCurrentExceptionMsg())
    updateDatabase(lib, cancel)
    let hookWarning = runAfter(
      lib.installCommands,
      current,
      placed,
      ver,
      oldVer,
      cancel,
      hookProgress(progress),
      timeouts.after,
    )
    if hookWarning.len > 0 and warnings != nil:
      warnings[].add hookWarning
  except CatchableError:
    if not activated:
      if placed.len > 0:
        discard tryRemoveFile(placed)
      if madeFolder:
        discard rmdir(folder.cstring)
    raise

proc replaceFile*(
    lib: Library,
    app: App,
    source: string,
    version: string,
    cancel: CancelToken,
    identify: bool,
    progress: Progress,
    warnings: var seq[string],
) =
  lib.replaceFile(app, source, version, cancel, identify, progress, addr warnings)

proc removeFileApp*(lib: Library, app: App): string =
  ## Uninstall an app added from a file and drop it: with no repository, nothing is left.
  ## Returns the note from `remove`.
  try:
    result = lib.remove(app)
  except OSError, IOError:
    try:
      lib.removeRepository(app.id)
    except ValueError:
      discard
    raise
  lib.removeRepository(app.id)
