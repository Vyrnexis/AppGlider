## The private AppImage library: registry, install, rollback, uninstall, launch and the
## preferences kept beside it.
##
## `library.json`, `repositories.json`, the per-app preference files, the
## `apps/<id>/<version>/` layout, the `.appglider` ownership marker and the staging names
## are shared with the Python app, so formats and messages here match it word for word.
##
## A `Library` is a shared `ptr`, like `GitHubClient`: allocate with `newLibrary`, release
## with `free`, and call it from worker threads. In-memory state sits behind one lock, and
## every change to the files happens under the `library.lock` flock.
##
## Extension points for the file-based apps (`install/manual.nim`): the procs marked
## "extension point" below (`owned`, `marker`, `hasMarker`, `requireClosed`, `commitActive`,
## `removeAppFile`, `retireFiles`, `removeEmptyRoot`, `saveRecords`, `saveRepositories`,
## `writeIcon`, `libLocked`, `inject`) and the `discardManual` field, which `forgetMissing`
## calls for an app added from a file.

import std/[algorithm, json, locks, monotimes, options, os, posix, sequtils, sets, strtabs,
            strutils, tables, times]
import ../core/[cancel, catalog, catalogfile, storage]
import ../github/[assets, download, http, icons, releaseinfo, versions]
import ./[appimage, hooks, launchoptions, processes, records, shortcuts, subprocess]

export records.Installed, records.Stamp, processes.running

const
  MaxLogBytes* = 5 * 1024 * 1024
  StaleStageSeconds* = 24 * 60 * 60
  LockWaitSeconds* = 3.0
  ForceCloseGraceSeconds* = 2.0  ## how long a force-closed app may take to close by itself
  PortableSuffixes* = [".home", ".config"]  ## folders next to an AppImage in portable mode
  LockFile = "library.lock"
  MarkerFile = ".appglider"

type
  AppRunning* = object of ValueError
    ## An action needs the app closed; the window can offer to force close it.
    appId*: string

  LibraryLockHeld* = object of CatchableError
    ## The thread already holds the library lock; taking it again would only wait.

  Orphan* = object
    ## A library entry for an application this catalog does not currently know.
    appId*, path*, version*: string

  ImportPlan* = object
    new*, existing*: seq[CatalogEntry]

  PreviousCopy* = object
    path*, version*: string
    prerelease*: bool
    size*: int64

when defined(appgliderTesting):
  type
    Hook* = proc (event, path: string) {.closure.}
      ## Tests only. Called at "save", "preference", "icon", "rename", "unlink", "hash", "hashed"
      ## and "download"; raising an `OSError` there simulates a failure.

type
  Spawner* = proc (command: seq[string], environment: seq[(string, string)], cwd,
                   logPath: string): int {.closure.}
    ## Starts a process in its own session with output appended to `logPath`; returns its pid.

  FileStamp = object
    ok: bool
    sec, nsec, size: int64
    ino: uint64

  LibraryState = object
    memLock: Lock
    commands: InstallCommands
    moves: seq[(string, string, string)]
    launched: Table[string, int]
    catalogStamps: seq[FileStamp]
    catalogApps: seq[App]
    catalogLoaded: bool
    httpClient: GitHubClient
    ownsClient: bool
    dataDir*, appsDir*, desktopDir*, autostartDir*: string
    systemDataDirs*: seq[string]  ## the `applications` folders searched for menu name clashes
    defaultIcon*: string  ## AppGlider's own icon (a PNG file), the fallback of `iconPath`
    bundledIcon*: proc (app: App): string {.closure.}  ## an app's bundled icon, or ""
    taskbarIcon*: string  ## the bytes of AppGlider's taskbar icon, for the launcher entry
    discardManual*: proc (app: App, stale: Installed) {.closure.}
      ## extension point: `forgetMissing` calls it for an app added from a file
    runningImage*: proc (): string {.closure.}
      ## the AppImage this process runs from, or ""; `cleanupStale` leaves it alone
    when defined(appgliderTesting):
      runningCheck*: proc (path: string): bool {.closure.}  ## `processes.running` unless replaced
      extract*: ExtractProc  ## reads the menu details inside an AppImage; nil for the real one
      spawn*: Spawner  ## `spawnProcess` unless replaced
      freeSpaceOf*: proc (path: string): int64 {.closure.}  ## `appimage.freeSpace` unless replaced
      nixosMarker*, binfmtDir*: string
      beforeTimeout*, afterTimeout*: float  ## seconds the install commands may run
      testHook*: Hook
      parses: int  # how many times library.json was parsed

  Library* = ptr LibraryState
    ## Allocate with `newLibrary`, release with `free`.

  InstallPlan = object
    root: string
    old: Option[Installed]
    destination: string
    exists, madeRoot: bool
    stamp: Option[Stamp]  # of `destination` when it existed and was verified

var heldLocks {.threadvar.}: seq[string]  # the library locks this thread holds

# library.json as this thread last parsed it. A `JsonNode` is counted without atomics, so
# each thread keeps its own and the shared `LibraryState` never holds one.
var
  parsedEntries {.threadvar.}: tuple[path: string, stamp: FileStamp, data: JsonNode]
  parsedCleanupRegistered {.threadvar.}: bool

# --- small file helpers ------------------------------------------------------------------

proc oserr(msg: string): ref OSError = newException(OSError, msg)

proc isLink(path: string): bool = symlinkExists(path)

proc lexists(path: string): bool = fileExists(path) or dirExists(path) or symlinkExists(path)

proc exists(path: string): bool = fileExists(path) or dirExists(path)

proc isFile(path: string): bool = fileExists(path)  # follows links, like Path.is_file

proc isDir(path: string): bool = dirExists(path)

proc nameOf(path: string): string = extractFilename(path)

proc suffixOf(name: string): string =
  ## Like `Path.suffix`: a leading dot is not an extension.
  let dot = name.rfind('.')
  if dot <= 0 or dot == name.high: "" else: name[dot .. ^1]

proc resolved*(path: string): string =
  ## Like `Path.resolve()`: links followed as far as the path exists.
  let full = normalizedPath(absolutePath(path))
  try: return expandFilename(full)
  except OSError: discard
  let (head, tail) = splitPath(full)
  if head.len == 0 or head == full: return full
  resolved(head) / tail

proc raiseLast(path: string) = raiseOSError(osLastError(), path)

var
  LOCK_EX {.importc: "LOCK_EX", header: "<sys/file.h>".}: cint
  LOCK_NB {.importc: "LOCK_NB", header: "<sys/file.h>".}: cint
  LOCK_UN {.importc: "LOCK_UN", header: "<sys/file.h>".}: cint

proc flock(fd: cint, operation: cint): cint {.importc: "flock", header: "<sys/file.h>".}

proc cRename(source, target: cstring): cint {.importc: "rename", header: "<stdio.h>".}

proc renamePath(source, target: string) =
  ## `os.replace`: atomic, replaces a file at `target`.
  if cRename(source.cstring, target.cstring) != 0: raiseLast(source)

proc mkstemps(tmpl: cstring, suffixLen: cint): cint {.importc, header: "<stdlib.h>".}

proc makeStage(folder, prefix, suffix: string): string =
  ## Creates an empty file named like Python's `mkstemp(prefix=, suffix=, dir=)` and returns it.
  var tmpl = folder / (prefix & "XXXXXX" & suffix)
  let fd = mkstemps(tmpl.cstring, cint(suffix.len))
  if fd < 0: raiseLast(folder)
  discard posix.close(fd)
  tmpl

proc mtimeSeconds(info: Stat): float =
  float(info.st_mtim.tv_sec) + float(info.st_mtim.tv_nsec) / 1e9

proc isStaleFile(path: string, now: float): bool =
  var info: Stat
  if lstat(path.cstring, info) != 0: return false
  S_ISREG(info.st_mode) and now - mtimeSeconds(info) > StaleStageSeconds

proc isStageName(name: string): bool =
  name.startsWith(".download-") or name.startsWith(".uninstall-") or
    (name.startsWith(".appglider-") and name.endsWith(".part"))

proc dirNames(folder: string): seq[string] =
  ## The entry names of a folder, sorted; raises `OSError` when it cannot be read.
  if not dirExists(folder): raise oserr("Cannot read " & folder)
  for _, path in walkDir(folder, relative = true): result.add path
  result.sort()

proc tagChars(text: string): bool =
  text.len > 0 and text.allIt(it in {'A' .. 'Z', 'a' .. 'z', '0' .. '9', '.', '-'})

proc legacyFolder(name: string): bool =
  ## Version folders made by an old bug carry two "+" signs; they are still owned.
  let parts = name.split('+')
  parts.len == 3 and isVersion(parts[0]) and tagChars(parts[1]) and tagChars(parts[2])

proc validVersionFolder*(name: string): bool = isVersion(name) or legacyFolder(name)

proc isManualId(name: string): bool =
  name.len == 17 and name.startsWith("file-") and
    name[5 .. ^1].allIt(it in {'0' .. '9', 'a' .. 'f'})

proc uniquePaths(paths: openArray[string]): seq[string] =
  for path in paths:
    if path.len > 0 and path notin result: result.add path

proc sameRecord(a, b: Installed): bool =
  ## Equal in every field the library keeps (not the raw JSON).
  a.path == b.path and a.version == b.version and a.managed == b.managed and
    a.previous == b.previous and a.prerelease == b.prerelease and
    a.previousPrerelease == b.previousPrerelease and a.previousVersion == b.previousVersion and
    a.retired == b.retired

# --- construction ------------------------------------------------------------------------

proc newLibrary*(dataDir, appsDir: string, desktopDir = "", autostartDir = ""): Library =
  ## A library over `dataDir` and `appsDir`. The menu and autostart folders default to the
  ## user's XDG ones.
  result = cast[Library](allocShared0(sizeof(LibraryState)))
  initLock(result.memLock)
  result.dataDir = dataDir
  result.appsDir = appsDir
  let home = homeDirectory()
  let xdgData = getEnv("XDG_DATA_HOME", home / ".local/share")
  result.desktopDir = if desktopDir.len > 0: desktopDir else: xdgData / "applications"
  let xdgConfig = block:
    let configured = getEnv("XDG_CONFIG_HOME")
    if configured.len > 0: configured else: home / ".config"
  result.autostartDir = if autostartDir.len > 0: autostartDir else: xdgConfig / "autostart"
  result.systemDataDirs = systemDataDirsFromEnv()
  when defined(appgliderTesting):
    result.nixosMarker = NixosMarker
    result.binfmtDir = BinfmtDir
    result.beforeTimeout = BeforeTimeout
    result.afterTimeout = AfterTimeout
  result.launched = initTable[string, int]()

proc free*(lib: Library) =
  ## Releases the library, and the GitHub client it made for itself.
  if lib != nil:
    if lib.ownsClient and lib.httpClient != nil: free(lib.httpClient)
    deinitLock(lib.memLock)
    `=destroy`(lib[])
    deallocShared(lib)

proc inject*(lib: Library, event: string, path = "") =
  ## Runs the test hook, if any. Extension point.
  when defined(appgliderTesting):
    if lib.testHook != nil: lib.testHook(event, path)

proc hookTimeouts*(lib: Library): tuple[before, after: float] =
  ## Timeouts for before- and after-install commands. Extension point.
  when defined(appgliderTesting):
    (lib.beforeTimeout, lib.afterTimeout)
  else:
    (BeforeTimeout, AfterTimeout)

proc cacheDir*(lib: Library): string =
  ## Where release information from GitHub is cached.
  lib.dataDir / "release-cache"

proc client*(lib: Library): GitHubClient =
  ## The client used for downloads and release checks, made on first use over `cacheDir`.
  withLock lib.memLock:
    if lib.httpClient == nil:
      lib.httpClient = newGitHubClient(lib.cacheDir)
      lib.ownsClient = true
    result = lib.httpClient

proc useClient*(lib: Library, client: GitHubClient) =
  ## Uses `client` (which the caller keeps) instead of the library's own.
  withLock lib.memLock:
    if lib.ownsClient and lib.httpClient != nil: free(lib.httpClient)
    lib.httpClient = client
    lib.ownsClient = false

proc installCommands*(lib: Library): InstallCommands =
  withLock lib.memLock: result = lib.commands

proc setInstallCommands*(lib: Library, commands: InstallCommands) =
  ## The user's before- and after-install commands.
  withLock lib.memLock: lib.commands = commands

proc moves*(lib: Library): seq[(string, string, string)] =
  ## (app name, old repository, new repository) for each move not yet shown.
  withLock lib.memLock: result = lib.moves

proc clearMoves*(lib: Library) =
  withLock lib.memLock: lib.moves.setLen(0)

proc takeMoves*(lib: Library): seq[(string, string, string)] =
  ## The moves not yet shown, which then count as shown.
  withLock lib.memLock: swap(result, lib.moves)

proc isRunning*(lib: Library, path: string): bool =
  when defined(appgliderTesting):
    if lib.runningCheck != nil: return lib.runningCheck(path)
  running(path)

proc runningAmong(lib: Library, paths: openArray[string]): HashSet[string] =
  ## `isRunning` for several paths at once, with one pass over the processes.
  when defined(appgliderTesting):
    if lib.runningCheck != nil:
      result = initHashSet[string]()
      for path in paths:
        if lib.runningCheck(path): result.incl path
      return
  runningPaths(paths)

# --- the library lock --------------------------------------------------------------------

proc acquireLock(lib: Library, timeout: float): cint =
  # flock on a new open file conflicts with this process too, so a nested call would wait
  # and then blame another launcher; refuse it at once instead.
  let path = lib.dataDir / LockFile
  if path in heldLocks:
    raise newException(LibraryLockHeld, "The library lock is already held by this thread.")
  createDir(lib.dataDir)
  let fd = posix.open(path.cstring, O_WRONLY or O_CREAT or O_APPEND or O_CLOEXEC, 0o666)
  if fd < 0: raiseLast(path)
  let deadline = getMonoTime() + initDuration(nanoseconds = int64(timeout * 1e9))
  while true:
    if flock(fd, LOCK_EX or LOCK_NB) == 0: break
    if errno notin [EWOULDBLOCK, EINTR]:
      let failure = osLastError()
      discard posix.close(fd)
      raiseOSError(failure, path)
    if getMonoTime() >= deadline:
      discard posix.close(fd)
      raise newException(ValueError,
        "Another launcher is changing this library. Try again shortly.")
    sleep(50)
  heldLocks.add path
  fd

proc releaseLock(lib: Library, fd: cint) =
  let path = lib.dataDir / LockFile
  let at = heldLocks.find(path)
  if at >= 0: heldLocks.delete(at)
  discard flock(fd, LOCK_UN)
  discard posix.close(fd)

template libLockedFor*(lib: Library, timeout: float, body: untyped) =
  ## Runs `body` under the library lock, waiting up to `timeout` seconds. Extension point.
  let lockFd = lib.acquireLock(timeout)
  try:
    body
  finally:
    lib.releaseLock(lockFd)

template libLocked*(lib: Library, body: untyped) =
  ## Runs `body` under the library lock, waiting up to three seconds. Extension point.
  libLockedFor(lib, LockWaitSeconds, body)

# --- the catalog and its preferences -----------------------------------------------------

proc fileStamp(path: string): FileStamp =
  var info: Stat
  if stat(path.cstring, info) != 0: return
  FileStamp(ok: true, sec: int64(info.st_mtim.tv_sec), nsec: int64(info.st_mtim.tv_nsec),
            size: int64(info.st_size), ino: uint64(info.st_ino))

proc apps*(lib: Library): seq[App] =
  ## The library's apps with their preferences. The answer is kept until a file changes;
  ## a corrupt file raises `ValueError` every time.
  let paths = [lib.dataDir / "repositories.json", lib.dataDir / "release-preferences.json",
               lib.dataDir / "build-preferences.json", lib.dataDir / "update-holds.json"]
  var stamps: seq[FileStamp]
  for path in paths: stamps.add fileStamp(path)
  withLock lib.memLock:
    if lib.catalogLoaded and lib.catalogStamps == stamps: return lib.catalogApps
  # Failures raise before anything is stored, so a corrupt file is reported every time.
  let loaded = loadApps(paths[0], paths[1], paths[2], paths[3])
  withLock lib.memLock:
    lib.catalogStamps = stamps
    lib.catalogApps = loaded
    lib.catalogLoaded = true
  loaded

proc inCatalog(lib: Library, appId: string): bool =
  for app in lib.apps:
    if app.id == appId: return true

proc readObject(path: string): JsonNode =
  ## The preference file as saved (so key order stays), or an empty object.
  if fileExists(path): parseJson(readFile(path)) else: newJObject()

proc savePreference(lib: Library, file: string, check: proc (path: string) {.closure.},
                    appId: string, value: JsonNode, set: bool) =
  ## Keeps one app's choice in a preference file; a false or empty one is the default.
  let path = lib.dataDir / file
  check(path)  # a corrupt file raises "preserved" and is left alone
  var preferences = readObject(path)
  if set: preferences[appId] = value
  elif preferences.hasKey(appId): preferences.delete(appId)
  if preferences.len > 0 or exists(path):
    lib.inject("preference", path)
    atomicJson(path, preferences)

proc saveBuildVariant*(lib: Library, appId, variant: string) =
  ## Writes the build preference without taking the lock (extension point).
  if not validBuildVariant(variant):
    raise newException(ValueError, "Invalid AppImage build preference.")
  lib.savePreference("build-preferences.json",
                     proc (path: string) = discard loadBuildPreferences(path), appId,
                     %variant, variant.len > 0)

proc saveReleasePreference*(lib: Library, appId: string, included: bool) =
  lib.savePreference("release-preferences.json",
                     proc (path: string) = discard loadReleasePreferences(path), appId,
                     %included, included)

proc saveUpdateHold*(lib: Library, appId: string, held: bool) =
  lib.savePreference("update-holds.json",
                     proc (path: string) = discard loadUpdateHolds(path), appId, %held, held)

proc notInCatalog(): ref ValueError =
  newException(ValueError, "This application is not in the catalog.")

proc setBuildVariant*(lib: Library, appId, variant: string) =
  libLocked(lib):
    if not lib.inCatalog(appId): raise notInCatalog()
    lib.saveBuildVariant(appId, variant)

proc setReleasePreference*(lib: Library, appId: string, included: bool) =
  libLocked(lib):
    if not lib.inCatalog(appId): raise notInCatalog()
    lib.saveReleasePreference(appId, included)

proc launchOptions*(lib: Library, appId: string): LaunchOptions =
  loadLaunchOptions(lib.dataDir / "launch-options.json").getOrDefault(appId)

proc saveLaunchOptions*(lib: Library, appId: string, options: LaunchOptions) =
  setLaunchOptions(lib.dataDir / "launch-options.json", appId, options)

# --- the registry ------------------------------------------------------------------------

proc libraryPath(lib: Library): string = lib.dataDir / "library.json"

proc forgetParsedEntries() {.gcsafe, raises: [].} =
  parsedEntries = (path: "", stamp: FileStamp(), data: JsonNode(nil))

proc keepParsedEntries(path: string, stamp: FileStamp, data: JsonNode) =
  if not parsedCleanupRegistered:
    parsedCleanupRegistered = true
    onThreadDestruction(forgetParsedEntries)  # workers are short-lived
  parsedEntries = (path: path, stamp: stamp, data: data)

when defined(appgliderTesting):
  proc libraryParses*(lib: Library): int =
    ## How many times library.json was parsed (it is read again only when it changes).
    withLock lib.memLock: result = lib.parses

proc sharedEntries(lib: Library): JsonNode =
  ## `entries` without the copy: the node kept for this thread, which must not be changed.
  let path = lib.libraryPath
  if not exists(path): return newJObject()
  let stamp = fileStamp(path)  # taken before reading, so a later write is noticed
  if stamp.ok and parsedEntries.data != nil and parsedEntries.path == path and
      parsedEntries.stamp == stamp:
    return parsedEntries.data
  try:
    if getFileSize(path) > 1024 * 1024:
      raise newException(ValueError, "The library file is too large.")
    when defined(appgliderTesting):
      withLock lib.memLock: inc lib.parses
    result = parseJson(readFile(path))
    if result.kind != JObject:
      raise newException(ValueError, "Invalid library records.")
  except OSError, IOError, ValueError:
    raise newException(ValueError,
      "Cannot read " & path & ". The file was preserved: " & getCurrentExceptionMsg())
  if stamp.ok: keepParsedEntries(path, stamp, result)

proc entries*(lib: Library): JsonNode =
  ## `library.json` as saved; raises `ValueError` naming the file when it cannot be used.
  ## The answer is the caller's own copy.
  lib.sharedEntries.copy()

proc orphanEntries(lib: Library): seq[(string, JsonNode)] =
  var known = initHashSet[string]()
  for app in lib.apps: known.incl app.id
  let data = lib.sharedEntries
  for appId, item in data:
    if appId notin known and item.kind == JObject: result.add (appId, item)

proc orphans*(lib: Library): seq[Orphan] =
  ## Entries for apps the catalog does not know; they are kept until discarded.
  func clip(text: string, limit: int): string =
    if text.len <= limit: text else: text[0 ..< limit]
  for (appId, item) in lib.orphanEntries:
    let location = item.getOrDefault("path")
    let version = item.getOrDefault("version")
    result.add Orphan(
      appId: appId,
      path: if location == nil: "" else: clip(if location.kind == JString: location.getStr
                                               else: $location, 512),
      version: if version == nil or version.kind == JNull: ""
               else: clip(if version.kind == JString: version.getStr else: $version, 128))

proc records*(lib: Library): OrderedTable[string, Installed] =
  ## The installations of the apps the catalog knows. A damaged file is never rewritten:
  ## `ValueError` says it was preserved.
  let path = lib.libraryPath
  let data = lib.sharedEntries
  result = initOrderedTable[string, Installed]()
  try:
    var known = initHashSet[string]()
    for app in lib.apps: known.incl app.id
    for appId, item in data:
      if item.kind != JObject: raise newException(ValueError, "Invalid library entry.")
      if appId notin known: continue  # kept in the file by saveRecords until discarded
      result[appId] = fromJson(item)
  except OSError, IOError, ValueError:
    raise newException(ValueError,
      "Cannot read " & path & ". The file was preserved: " & getCurrentExceptionMsg())

proc saveRecords*(lib: Library, records: OrderedTable[string, Installed],
                  drop: HashSet[string] = initHashSet[string]()) =
  ## Writes the registry atomically, keeping entries of unknown apps. Extension point.
  lib.inject("save", lib.libraryPath)
  var saved = newJObject()
  for (appId, item) in lib.orphanEntries:
    if appId notin drop: saved[appId] = item
  for appId, item in records: saved[appId] = item.toJson
  atomicJson(lib.libraryPath, saved)
  forgetParsedEntries()

proc discardOrphans*(lib: Library, appIds: HashSet[string]) =
  ## Forgets the listed unrecognised entries; their files on disk are never touched.
  libLocked(lib):
    lib.saveRecords(lib.records, appIds)

proc scan*(lib: Library, records: OrderedTable[string, Installed]
          ): OrderedTable[string, Installed] =
  ## The records of installations AppGlider made whose file is there.
  result = initOrderedTable[string, Installed]()
  for appId, item in records:
    if item.managed and isFile(item.path): result[appId] = item

proc scan*(lib: Library): OrderedTable[string, Installed] = lib.scan(lib.records)

proc missing*(lib: Library, records: OrderedTable[string, Installed]
             ): OrderedTable[string, Installed] =
  ## Installations AppGlider made whose AppImage was since moved or deleted.
  result = initOrderedTable[string, Installed]()
  for appId, item in records:
    if item.managed and not isFile(item.path): result[appId] = item

proc missing*(lib: Library): OrderedTable[string, Installed] = lib.missing(lib.records)

proc previousCopy*(installed: Option[Installed]): Option[PreviousCopy] =
  ## Describes the kept previous copy, or none when there is none or it is not a file.
  if installed.isNone or installed.get.previous.len == 0: return none(PreviousCopy)
  let item = installed.get
  var info: Stat
  if stat(item.previous.cstring, info) != 0 or not S_ISREG(info.st_mode):
    return none(PreviousCopy)
  some(PreviousCopy(
    path: item.previous,
    version: if item.previousVersion.isSome: item.previousVersion.get
             else: nameOf(parentDir(item.previous)),
    prerelease: item.previousPrerelease, size: int64(info.st_size)))

# --- ownership ---------------------------------------------------------------------------

proc marker*(app: App): string =
  ## The text of the `.appglider` ownership marker. Extension point.
  "AppGlider\n" & app.id & "\n" & app.repo & "\n"

proc hasMarker*(root: string, app: App): bool =
  ## Whether `root` carries this app's ownership marker. Extension point.
  try: readFile(root / MarkerFile) == marker(app)
  except IOError, OSError: false

proc owned*(lib: Library, app: App, path: string): string =
  ## The app's folder when AppGlider owns `path`; raises `ValueError` otherwise.
  ## Extension point.
  let folder = parentDir(path)
  let root = parentDir(folder)
  if nameOf(root) != app.id or isLink(root) or isLink(folder) or isLink(path) or
      not validVersionFolder(nameOf(folder)) or suffixOf(nameOf(path)).toLowerAscii != ".appimage" or
      not hasMarker(root, app):
    raise newException(ValueError, "This path is not owned by AppGlider; it was left untouched.")
  root

proc appFolder(lib: Library, app: App): string =
  ## The app's own folder, only when AppGlider made it; "" otherwise.
  let root = lib.appsDir / app.id
  if isLink(root) or not isDir(root) or not hasMarker(root, app): "" else: root

proc appRunning*(lib: Library, app: App): bool =
  ## Whether any AppImage AppGlider installed for this app is running, however started.
  let root = lib.appFolder(app)
  root.len > 0 and appProcesses(root).len > 0

proc reapProcesses*(lib: Library)

proc runningApps*(lib: Library, apps: openArray[App]): HashSet[string] =
  ## The ids of `apps` with any AppImage AppGlider installed for them running, however
  ## started, found in one pass over /proc. Launched apps that have exited are reaped first.
  lib.reapProcesses()
  result = initHashSet[string]()
  var idOf = initTable[string, string]()  # app folder -> app id
  var roots: seq[string]
  for app in apps:
    let root = lib.appFolder(app)
    if root.len > 0 and root notin idOf:
      idOf[root] = app.id
      roots.add root
  if roots.len == 0:
    return
  for root in runningRoots(roots):
    result.incl idOf[root]

proc forceClose*(lib: Library, app: App, grace = ForceCloseGraceSeconds): bool =
  ## Closes every process of the app, killing what has not closed after `grace` seconds.
  ## Returns true when nothing of the app is left running.
  let root = lib.appFolder(app)
  if root.len == 0:
    raise newException(ValueError, "Only apps installed by AppGlider can be closed here.")
  result = processes.forceClose(root, grace)
  lib.reapProcesses()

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

proc shortcutFile(lib: Library, app: App): string =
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

proc setUpdateHold*(lib: Library, appId: string, held: bool) =
  libLocked(lib):
    if not lib.inCatalog(appId): raise notInCatalog()
    let records = lib.records
    if held and (appId notin records or not records[appId].managed):
      raise newException(ValueError, "Only applications installed by AppGlider can be held.")
    lib.saveUpdateHold(appId, held)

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

# --- repositories ------------------------------------------------------------------------

proc saveRepositories*(lib: Library, apps: openArray[App]) =
  ## Writes the custom app list. Extension point.
  saveApps(lib.dataDir / "repositories.json", apps)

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

# --- discarding what is kept about an app ------------------------------------------------

proc discardDesktopFiles(lib: Library, appId: string) =
  ## Drops the saved desktop details and the private launch entry of an app.
  for (folder, name) in [("desktop", appId & ".json"), ("launch", appId & ".desktop")]:
    try:
      if not isLink(lib.dataDir / folder): removeFile(lib.dataDir / folder / name)
    except OSError: discard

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

proc removeAppFile*(lib: Library, app: App, path: string)
proc removeEmptyRoot*(lib: Library, root: string)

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
    for root in roots:
      if not isLink(root) and hasMarker(root, old):
        atomicBytes(root / MarkerFile, marker(moved))
    lib.saveRepositories(known.mapIt(if it.id == appId: moved else: it))
    withLock lib.memLock:
      lib.moves.add (old.name, old.repo, moved.repo)
    return moved

proc followingMoves*[T](lib: Library, app: App, run: proc (app: App): T): T =
  ## Runs `run(app)`; if GitHub says the repository moved, records it and runs once more.
  try:
    result = run(app)
  except RepositoryMoved as moved:
    result = run(lib.moveRepository(app.id, moved.newRepo))

# --- processes ---------------------------------------------------------------------------

proc spawnProcess*(command: seq[string], environment: seq[(string, string)], cwd,
                   logPath: string): int =
  ## Starts `command` detached in its own session, with no input and its output appended to
  ## `logPath`. Raises `OSError` when the program cannot be started.
  int(start(ProcSpec(
    argv: command,
    env: environment,
    cwd: cwd,
    output: omAppendFile,
    logPath: logPath,
    newSession: true,
  )).pid)

proc exited(pid: int): bool =
  ## Whether a launched process has ended (and is now reaped). Test pids (<= 0) never end.
  if pid <= 0: return false
  var status: cint
  let r = waitpid(Pid(pid), status, WNOHANG)
  r == Pid(pid) or (r < 0 and errno == ECHILD)

proc reapProcesses*(lib: Library) =
  ## Forgets launched applications that have exited so they do not linger as zombies.
  withLock lib.memLock:
    var alive = initTable[string, int]()
    for appId, pid in lib.launched:
      if not exited(pid): alive[appId] = pid
    lib.launched = alive

proc trackProcess*(lib: Library, appId: string, pid: int) =
  ## Records a launched process for `launch` and `reapProcesses`.
  withLock lib.memLock: lib.launched[appId] = pid

proc forgetProcess*(lib: Library, appId: string) =
  ## Drops the record of a launched process (it stays running).
  withLock lib.memLock: lib.launched.del(appId)

proc launchedProcess*(lib: Library, appId: string): Option[int] =
  ## The pid of the process AppGlider launched for an app, while it runs.
  withLock lib.memLock:
    if appId in lib.launched: result = some(lib.launched[appId])

proc launchedApps*(lib: Library): seq[string] =
  withLock lib.memLock:
    for appId in lib.launched.keys: result.add appId

proc launch*(lib: Library, app: App, installed: Installed): string =
  ## Starts the installed app with its launch options; returns the log file.
  if not installed.managed:
    raise newException(ValueError, "Only apps installed by AppGlider can be launched here.")
  discard lib.owned(app, installed.path)
  checkAppImage(installed.path)
  if access(installed.path.cstring, X_OK) != 0:
    raise newException(ValueError,
      "Make this AppImage executable in file properties, then try again.")
  let nixBlocked =
    when defined(appgliderTesting): nixosCannotStart(lib.nixosMarker, lib.binfmtDir)
    else: nixosCannotStart()
  if nixBlocked:
    raise newException(ValueError, NixosAppImageHelp)
  let options = lib.launchOptions(app.id)
  var environment: seq[(string, string)]
  for key, value in cleanEnvironment().pairs: environment.add (key, value)
  var plain = environment
  for (name, value) in options.environment:
    var replaced = false
    for item in environment.mitems:
      if item[0] == name:
        item[1] = value
        replaced = true
    if not replaced: environment.add (name, value)
  let log = lib.dataDir / "logs" / (app.id & ".log")
  createDir(parentDir(log))
  lib.reapProcesses()
  if lib.launchedProcess(app.id).isSome:
    raise newException(ValueError, app.name & " is already running from this launcher.")
  try:
    if getFileSize(log) > MaxLogBytes: renamePath(log, log & ".1")
  except OSError: discard
  # A terminal app goes through the desktop, which opens it in the user's terminal.
  let terminal = lib.shortcuts.terminalLaunch(app, installed.path, options)
  var command = @[installed.path] & options.arguments
  if terminal.isSome:
    command = terminal.get
    environment = plain  # the entry carries the app's own variables
  close(open(log, fmAppend))  # the log exists once the app is started, as when it opens it
  let pid =
    when defined(appgliderTesting):
      if lib.spawn != nil: lib.spawn(command, environment, parentDir(installed.path), log)
      else: spawnProcess(command, environment, parentDir(installed.path), log)
    else:
      spawnProcess(command, environment, parentDir(installed.path), log)
  lib.trackProcess(app.id, pid)
  log

# --- stale leftovers ---------------------------------------------------------------------

proc removeEmptyRoot*(lib: Library, root: string) =
  ## Drops the ownership marker and folder only when nothing else is left inside.
  ## Extension point.
  try:
    if dirNames(root) == @[MarkerFile]:
      removeFile(root / MarkerFile)
      removeDir(root)
  except OSError: discard

proc removeFileChecked(lib: Library, path: string) =
  ## Unlinks one file; an `OSError` from the hook or the system is passed on.
  lib.inject("unlink", path)
  removeFile(path)

proc retireFiles*(lib: Library, app: App, installed: Installed, candidates: openArray[string],
                  records: ptr OrderedTable[string, Installed] = nil): Installed

proc clearStaleStages(lib: Library, root: string) =
  # Interrupted downloads leave hidden staging files; only old regular files qualify.
  let now = epochTime()
  try:
    for name in dirNames(root):
      if name.startsWith(".download-") and isStaleFile(root / name, now):
        removeFile(root / name)
  except OSError: discard

proc ownedRoots(lib: Library, app: App, record: Option[Installed]): seq[string] =
  var candidates = @[lib.appsDir / app.id, resolved(lib.appsDir) / app.id]
  if record.isSome and record.get.managed:
    let item = record.get
    for reference in @[item.path, item.previous] & item.retired:
      if reference.len > 0: candidates.add parentDir(parentDir(reference))
  for root in candidates:
    if root notin result and nameOf(root) == app.id and not isLink(root) and isDir(root) and
        hasMarker(root, app):
      result.add root

proc sweepVersionFolder(lib: Library, app: App, folder: string, record: Option[Installed],
                        now: float): int =
  var names: seq[string]
  try: names = dirNames(folder)
  except OSError: return 0
  for name in names:
    if name.startsWith(".appglider-") and name.endsWith(".part") and
        isStaleFile(folder / name, now):
      try:
        removeFile(folder / name)
        inc result
      except OSError: discard
  for name in names:
    let stage = folder / name
    if not name.startsWith(".uninstall-") or not isStaleFile(stage, now): continue
    var target = ""
    if record.isSome and record.get.managed:
      for path in [record.get.path, record.get.previous]:
        if path.len > 0 and parentDir(path) == folder and not lexists(path):
          target = path
          break
    try:
      var info: Stat
      if lstat(stage.cstring, info) != 0: raiseLast(stage)
      if target.len > 0 and info.st_size > 0:
        discard lib.owned(app, target)
        renamePath(stage, target)
      else:
        removeFile(stage)
      inc result
    except OSError, ValueError: discard
  try:
    var info: Stat
    if lstat(folder.cstring, info) != 0: raiseLast(folder)
    if result > 0 or now - mtimeSeconds(info) > StaleStageSeconds:
      if rmdir(folder.cstring) != 0: raiseLast(folder)
  except OSError: discard

proc sweepAppRoot(lib: Library, app: App, root: string, record: Option[Installed],
                  now: float): int =
  try:
    for name in dirNames(root):
      let entry = root / name
      if name.startsWith(".download-") or (name.startsWith(".appglider-") and name.endsWith(".part")):
        if isStaleFile(entry, now):
          try:
            removeFile(entry)
            inc result
          except OSError: discard
      elif not isLink(entry) and isDir(entry) and validVersionFolder(name):
        result += lib.sweepVersionFolder(app, entry, record, now)
  except OSError: discard
  if record.isNone and (result > 0 or isStaleFile(root / MarkerFile, now)):
    lib.removeEmptyRoot(root)

proc sweepAbandonedManualRoot(lib: Library, root: string, now: float): int =
  let marker = root / MarkerFile
  try:
    if not isStaleFile(marker, now): return 0
    if readFile(marker) != "AppGlider\n" & nameOf(root) & "\n\n": return 0
    var stages, folders: seq[string]
    for name in dirNames(root):
      let entry = root / name
      if name == MarkerFile: continue
      if isStageName(name) and isStaleFile(entry, now):
        stages.add entry
      elif not isLink(entry) and isDir(entry) and validVersionFolder(name):
        let children = dirNames(entry)
        if children.len == 0:
          var info: Stat
          if lstat(entry.cstring, info) != 0: raiseLast(entry)
          if now - mtimeSeconds(info) <= StaleStageSeconds: return 0
          folders.add entry
        elif children.allIt(isStageName(it) and isStaleFile(entry / it, now)):
          for child in children: stages.add entry / child
          folders.add entry
        else:
          return 0
      else:
        return 0
    for stage in stages: removeFile(stage)
    for folder in folders: removeDir(folder)
    removeFile(marker)
    removeDir(root)
    return max(1, stages.len)
  except OSError, IOError: return 0

proc cleanupStale*(lib: Library, cancel: CancelToken = nil): int =
  ## Sweeps stale crash leftovers in owned folders and next to the running AppImage.
  ## Run it in a background worker at startup; returns how many leftovers were handled.
  if cancel.isCancelled: return 0
  let now = epochTime()
  try:
    libLocked(lib):
      let known = lib.apps
      var records = lib.records
      let saved = lib.sharedEntries
      for app in known:
        if cancel.isCancelled: return result
        var record = if app.id in records: some(records[app.id]) else: none(Installed)
        if record.isSome and record.get.managed and record.get.retired.len > 0:
          let before = record.get.retired.len
          record = some(lib.retireFiles(app, record.get, record.get.retired, addr records))
          result += before - record.get.retired.len
        for root in lib.ownedRoots(app, record):
          result += lib.sweepAppRoot(app, root, record, now)
      for appsDir in uniquePaths([lib.appsDir, resolved(lib.appsDir)]):
        if isLink(appsDir) or not isDir(appsDir): continue
        for name in dirNames(appsDir):
          if cancel.isCancelled: return result
          let root = appsDir / name
          if isManualId(name) and not known.anyIt(it.id == name) and not saved.hasKey(name) and
              not isLink(root) and isDir(root):
            result += lib.sweepAbandonedManualRoot(root, now)
  except OSError, IOError, ValueError: discard
  let image = if lib.runningImage != nil: lib.runningImage() else: ""
  if image.len > 0 and not isLink(parentDir(image)) and isDir(parentDir(image)):
    try:
      for name in dirNames(parentDir(image)):
        if cancel.isCancelled: break
        let stage = parentDir(image) / name
        if name.startsWith(".AppGlider-update-") and stage != image and isStaleFile(stage, now):
          try:
            removeFile(stage)
            inc result
          except OSError: discard
    except OSError: discard

# --- portable folders --------------------------------------------------------------------

proc portableMoves*(source, target: string): seq[(string, string)] =
  ## The AppImage portable-mode folders next to `source` and where they would go.
  ##
  ## The AppImage runtime uses `<file>.home` and `<file>.config` next to the file as the
  ## app's home and settings folders. Each version has its own folder, so these follow the
  ## active version, as settings in ~/.config are shared by every version. A folder that
  ## already exists at the target is never overwritten; both are then left as they are.
  for suffix in PortableSuffixes:
    let folder = source & suffix
    let moved = target & suffix
    if folder != moved and isDir(folder) and not isLink(folder) and not lexists(moved):
      result.add (folder, moved)

proc requireClosed*(lib: Library, app: App, source, target, purpose: string) =
  ## Raises `AppRunning` when portable data would move from a running app. Extension point.
  if portableMoves(source, target).len > 0 and lib.isRunning(source):
    let error = newException(AppRunning,
      "Close " & app.name & " first: its portable data moves to " & purpose & ".")
    error.appId = app.id
    raise error

proc undoMoves(lib: Library, moves: seq[(string, string)]) =
  for i in countdown(moves.high, 0):
    try: renamePath(moves[i][1], moves[i][0])
    except OSError: discard

proc carryPortable(lib: Library, app: App, source, target, purpose: string
                  ): seq[(string, string)] =
  ## Moves the portable-mode folders; returns the moves so a failed next step can undo them.
  lib.requireClosed(app, source, target, purpose)
  try:
    for (folder, moved) in portableMoves(source, target):
      lib.inject("rename", folder)
      renamePath(folder, moved)
      result.add (folder, moved)
  except OSError, IOError:
    lib.undoMoves(result)
    raise

proc commitActive*(lib: Library, app: App, records: var OrderedTable[string, Installed],
                   installed: Installed, source, purpose: string) =
  ## Saves `installed` as the app's active file, moving portable data from `source` ("" for
  ## none). An app added from a file is named after the file in use, so its entry follows.
  ## When saving fails, the folders are moved back and the entry is restored.
  ## Extension point.
  records[app.id] = installed
  let moved = if source.len == 0: @[] else: lib.carryPortable(app, source, installed.path, purpose)
  let known = lib.apps
  let renamed = app.manual and nameOf(installed.path) != app.file
  try:
    if renamed:
      lib.saveRepositories(known.mapIt(
        if it.id == app.id: (var changed = it; changed.file = nameOf(installed.path); changed)
        else: it))
    lib.saveRecords(records)
  except CatchableError:
    lib.undoMoves(moved)
    if renamed: lib.saveRepositories(known)
    raise

proc removeClosedFile(lib: Library, app: App, path: string, running: bool) =
  ## Deletes an owned AppImage unless it was found `running`.
  if running:
    let error = newException(AppRunning,
      app.name & " is running. Close it before removing this version.")
    error.appId = app.id
    raise error
  lib.removeFileChecked(path)
  try:
    if rmdir(parentDir(path).cstring) != 0: raiseLast(path)
  except OSError: discard

proc removeAppFile*(lib: Library, app: App, path: string) =
  ## Deletes one superseded AppImage when it is closed. Extension point.
  discard lib.owned(app, path)
  lib.removeClosedFile(app, path, lib.isRunning(path))

proc retireFiles*(lib: Library, app: App, installed: Installed, candidates: openArray[string],
                  records: ptr OrderedTable[string, Installed] = nil): Installed =
  ## Deletes superseded copies when closed; keeps any still-running ones tracked.
  ## Extension point.
  var superseded: seq[string]
  for path in uniquePaths(candidates):
    if path == installed.path or path == installed.previous: continue
    try: discard lib.owned(app, path)
    except ValueError: continue
    superseded.add path
  let busy = lib.runningAmong(superseded)
  var remaining: seq[string]
  for path in superseded:
    try:
      discard lib.owned(app, path)  # checked again right before deleting
      lib.removeClosedFile(app, path, path in busy)
    except OSError, IOError, ValueError:
      if isFile(path): remaining.add path
  result = installed
  if remaining != installed.retired:
    result.retired = remaining
    try:
      if records != nil:
        records[][app.id] = result
        lib.saveRecords(records[])
      else:
        var current = lib.records
        current[app.id] = result
        lib.saveRecords(current)
    except OSError, IOError, ValueError: discard

# --- install -----------------------------------------------------------------------------

proc installChecks(lib: Library, app: App, release: Release
                  ): tuple[records: OrderedTable[string, Installed], old: Option[Installed]] =
  # Settings may change during a download, so use the catalog's current preferences.
  var current = none(App)
  for item in lib.apps:
    if item.id == app.id and item.repo == app.repo: current = some(item)
  if current.isNone or current.get.manual:
    raise newException(ValueError, "Add this app to your library before installing it.")
  if release.prerelease and not current.get.includePrereleases:
    raise newException(ValueError, "Set Release channel to Preview before installing a preview.")
  if not isVersion(release.version) or nameOf(release.name) != release.name or
      suffixOf(release.name).toLowerAscii != ".appimage":  # what `owned` requires later
    raise newException(ValueError, "The release has an unsafe filename or version.")
  result.records = lib.records
  if app.id in result.records:
    let old = result.records[app.id]
    # Ignore legacy links; a successful install replaces only their registry entry.
    if old.managed:
      result.old = some(old)
      if old.version.isSome and versionKey(release.version) < versionKey(old.version.get):
        raise newException(ValueError,
          "The selected release is older than the installed version; it was kept.")

proc prepareInstall(lib: Library, app: App, release: Release): InstallPlan =
  let old = lib.installChecks(app, release).old
  let root = if old.isSome: lib.owned(app, old.get.path) else: resolved(lib.appsDir) / app.id
  if isLink(root): raise newException(ValueError, "The installation folder is a symbolic link.")
  let madeRoot = not lexists(root)
  if madeRoot:
    createDir(root)
    writeFile(root / MarkerFile, marker(app))
  elif not hasMarker(root, app):
    raise newException(ValueError, "The installation folder belongs to another application.")
  try:
    lib.clearStaleStages(root)
    let versionDir = root / release.version
    if isLink(versionDir):
      raise newException(ValueError, "The installation folder is a symbolic link.")
    let destination = versionDir / release.name
    if isLink(destination):
      raise newException(ValueError, "The installed file is a symbolic link.")
    result = InstallPlan(root: root, old: old, destination: destination,
                         exists: exists(destination), madeRoot: madeRoot)
  except CatchableError:
    if madeRoot: lib.removeEmptyRoot(root)
    raise

proc verifyExisting(lib: Library, release: Release, destination: string): Stamp =
  ## Checks a file already at `destination` is this release; runs outside the lock.
  lib.inject("hash", destination)
  let (stamp, digest) = hashFile(destination)
  lib.inject("hashed", destination)
  if digest != release.sha256 or stamp.size != release.size:
    raise newException(ValueError, "The existing version has a different checksum; it was kept.")
  checkAppImage(destination)
  stamp

proc activateInstall(lib: Library, app: App, release: Release, plan: InstallPlan,
                     stage: string): Installed =
  var (records, old) = lib.installChecks(app, release)
  if old.isSome != plan.old.isSome or
      (old.isSome and not sameRecord(old.get, plan.old.get)):
    raise newException(ValueError,
      "The library changed while " & app.name & " was downloading. Try the update again.")
  let destination = plan.destination
  let versionDir = parentDir(destination)
  if isLink(versionDir) or isLink(destination):
    raise newException(ValueError, "The installation folder is a symbolic link.")
  let kept = old.isSome and isFile(old.get.path)
  let previous = keptPrevious(old, destination)
  let madeDir = not lexists(versionDir)
  var created = false
  var done = false
  try:
    createDir(versionDir)
    if exists(destination):
      # Hashed before the lock was taken; only a cheap re-check happens here.
      if not plan.exists:
        raise newException(ValueError,
          "The library changed while " & app.name & " was downloading. Try the update again.")
      if currentStamp(destination) != plan.stamp:
        raise newException(ValueError, "The existing version changed; it was kept.")
      checkAppImage(destination)
    elif stage.len > 0:
      renamePath(stage, destination)
      created = true
    else:
      raise newException(ValueError, "The downloaded file is missing. Try the update again.")
    if old.isSome and kept and old.get.path == destination:
      done = true
      return old.get
    result = Installed(path: destination, version: some(release.version), managed: true,
                       previous: previous.path, prerelease: release.prerelease,
                       previousPrerelease: previous.prerelease,
                       previousVersion: previous.version)
    lib.commitActive(app, records, result, if old.isSome: old.get.path else: "",
                     "the new version")
    done = true
  finally:
    if not done:
      if created:
        try: removeFile(destination)
        except OSError: discard
      if madeDir:
        try: removeDir(versionDir)
        except OSError: discard

proc hookProgress(progress: Progress): hooks.ProgressCallback =
  if progress == nil: return nil
  result = proc (message: string, done, total: int) =
    progress(message, int64(done), int64(total))

proc install*(lib: Library, app: App, release: Release, cancel: CancelToken,
              progress: Progress, warnings: var seq[string]): Installed =
  ## Downloads, verifies and activates a release. A warning about the after-install command
  ## is appended to `warnings`.
  # The download runs outside the library lock so other changes are not blocked by it.
  var plan: InstallPlan
  libLocked(lib):
    plan = lib.prepareInstall(app, release)
  if plan.exists: plan.stamp = some(lib.verifyExisting(release, plan.destination))
  if plan.old.isSome and plan.exists and plan.old.get.path == plan.destination:
    checkCancel(cancel)
    return plan.old.get
  if plan.old.isSome:
    # Asked again on activation; checked now so a running app is not downloaded for.
    lib.requireClosed(app, plan.old.get.path, plan.destination, "the new version")
  let oldVersion = if plan.old.isSome: plan.old.get.version.get("") else: ""
  var stage = ""
  var ok = false
  try:
    block activation:
      if not plan.exists:
        # Named and made executable like the final file, so the before-install command sees
        # the same kind of file as for an app added from a file.
        stage = makeStage(plan.root, ".download-", ".AppImage")
        let free =
          when defined(appgliderTesting):
            if lib.freeSpaceOf != nil: lib.freeSpaceOf(plan.root) else: freeSpace(plan.root)
          else:
            freeSpace(plan.root)
        if free < release.size + FreeSpaceMargin:
          raise newException(ValueError, "There is not enough free disk space for this download.")
        lib.inject("download", stage)
        download(lib.client(), release, stage, cancel, progress, plan.old.isSome)
        checkAppImage(stage)
        setFilePermissions(stage, {fpUserRead, fpUserWrite, fpUserExec, fpGroupRead,
                                   fpGroupExec, fpOthersRead, fpOthersExec})
      let beforeFile = if stage.len > 0: stage else: plan.destination
      let timeouts = lib.hookTimeouts
      runBefore(lib.installCommands, app, beforeFile, release.version, oldVersion, cancel,
                hookProgress(progress),
                if plan.old.isSome: "Your current version was kept."
                else: app.name & " was not installed.", timeouts.before)
      checkCancel(cancel)
      # Reading the menu metadata runs the AppImage's own runtime, so it happens here, on the
      # verified file, rather than while the library lock is held. It is only saved once the
      # install is active, so a failed one leaves the details of the version that stays.
      let ctx = lib.shortcuts
      let metadata = ctx.readDesktopMetadata(app, beforeFile, plan.destination)
      libLocked(lib):
        result = lib.activateInstall(app, release, plan, stage)
        ctx.saveDesktopMetadata(app, metadata)
        if plan.old.isSome:
          let old = plan.old.get
          result = lib.retireFiles(app, result, old.retired & (if old.previous.len > 0: @[old.previous] else: @[]))
        try:
          discard lib.writeMenuEntry(app, result.path)
        except OSError, IOError:
          raise newException(ValueError,
            app.name & " was installed, but its shortcut could not be saved: " &
            getCurrentExceptionMsg())
      lib.updateDesktopDatabase(cancel)
      ok = true
  finally:
    if stage.len > 0:
      try: removeFile(stage)
      except OSError: discard
    if not ok and plan.madeRoot and not plan.exists: lib.removeEmptyRoot(plan.root)
  let warning = runAfter(lib.installCommands, app, result.path, release.version, oldVersion,
                         cancel, hookProgress(progress), lib.hookTimeouts.after)
  if warning.len > 0: warnings.add warning

proc install*(lib: Library, app: App, release: Release, cancel: CancelToken,
              progress: Progress): Installed =
  var warnings: seq[string]
  lib.install(app, release, cancel, progress, warnings)

proc rollback*(lib: Library, app: App, cancel: CancelToken = nil) =
  ## Brings back the previous version, which becomes the one a later update can reuse.
  ## `cancel` only skips or stops the final desktop database refresh; the roll back stays.
  var read = none(DesktopRead)
  try:
    let records = lib.records
    if app.id in records:
      let kept = records[app.id]
      if kept.managed and kept.previous.len > 0:
        discard lib.owned(app, kept.previous)
        checkAppImage(kept.previous)
        read = lib.shortcuts.readDesktopMetadata(app, kept.previous, kept.previous)
  except OSError, IOError, ValueError: discard
  libLocked(lib):
    var records = lib.records
    if app.id notin records or not records[app.id].managed or records[app.id].previous.len == 0:
      raise newException(ValueError, "There is no previous managed version to restore.")
    let old = records[app.id]
    discard lib.owned(app, old.path)
    discard lib.owned(app, old.previous)
    checkAppImage(old.previous)
    let restored =
      if old.previousVersion.isSome: old.previousVersion.get
      else: nameOf(parentDir(old.previous))
    let retired = old.retired.filterIt(it != old.previous and it != old.path)
    let installed = Installed(
      path: old.previous, version: if restored.len > 0: some(restored) else: none(string),
      managed: true, previous: old.path, prerelease: old.previousPrerelease,
      previousPrerelease: old.prerelease,
      previousVersion: if app.manual: some(old.version.get("")) else: none(string),
      retired: retired)
    lib.commitActive(app, records, installed, old.path, "the restored version")
    discard lib.retireFiles(app, installed, retired, addr records)
    lib.shortcuts.saveDesktopMetadata(app, read)
    discard lib.writeMenuEntry(app, old.previous)
  lib.updateDesktopDatabase(cancel)

# --- uninstall ---------------------------------------------------------------------------

proc remove*(lib: Library, app: App): string =
  ## Uninstalls an app's files; returns a note to show when its portable data was kept.
  libLocked(lib):
    var records = lib.records
    if app.id notin records or not records[app.id].managed:
      raise newException(ValueError,
        "Only applications installed by this launcher can be removed.")
    let old = records[app.id]
    let paths = uniquePaths(@[old.path, old.previous] & old.retired)
    let root = lib.owned(app, old.path)
    let busy = lib.runningAmong(paths)
    for path in paths:
      discard lib.owned(app, path)
      if path in busy:
        let error = newException(AppRunning, "Close " & app.name & " before removing it.")
        error.appId = app.id
        raise error
      if exists(path) and not isFile(path):
        raise newException(ValueError, "The AppImage path is not a regular file: " & path)
    # Keep both binaries recoverable until the library change has been saved.
    var staged: seq[(string, string)]
    try:
      for path in paths:
        if not exists(path): continue
        let stage = makeStage(parentDir(path), ".uninstall-", "")
        try:
          lib.inject("rename", path)
          renamePath(path, stage)
        except OSError, IOError:
          try: removeFile(stage)
          except OSError: discard
          raise
        staged.add (path, stage)
      records.del(app.id)
      lib.saveRecords(records)
    except OSError, IOError:
      let failure = getCurrentExceptionMsg()
      var recovery: seq[string]
      for i in countdown(staged.high, 0):
        let (path, stage) = staged[i]
        try:
          lib.inject("rename", stage)
          renamePath(stage, path)
        except OSError, IOError:
          recovery.add stage & " → " & path
      if recovery.len > 0:
        raise oserr("Uninstall failed (" & failure &
                    "). Restore these preserved AppImages manually: " & recovery.join("; "))
      raise
    var errors: seq[string]
    for (path, stage) in staged:
      try: lib.removeFileChecked(stage)
      except OSError, IOError: errors.add stage & ": " & getCurrentExceptionMsg()
      discard rmdir(parentDir(path).cstring)
    lib.removeEmptyRoot(root)
    try: lib.saveUpdateHold(app.id, false)
    except OSError, IOError, ValueError: errors.add getCurrentExceptionMsg()
    lib.discardDesktopFiles(app.id)
    let shortcut = lib.shortcutFile(app)
    try:
      if ownedShortcut(shortcut): removeFile(shortcut)
    except OSError: errors.add shortcut & ": " & getCurrentExceptionMsg()
    errors.add lib.shortcuts.removeDanglingShortcuts(paths)
    if errors.len > 0:
      raise oserr(app.name & " was uninstalled, but cleanup failed: " & errors.join("; "))
    # The app's own home and settings folders are user data, so they stay.
    var kept: seq[string]
    for path in paths:
      for suffix in PortableSuffixes:
        let folder = path & suffix
        if isDir(folder) and not isLink(folder) and parentDir(path) notin kept:
          kept.add parentDir(path)
    result = if kept.len > 0: "Its portable data was kept in " & kept.join(", ") & "." else: ""

# --- release checks ----------------------------------------------------------------------

proc latestRelease*(lib: Library, app: App, cancel: CancelToken = nil): Release =
  ## The newest release of `app`, using the library's release cache.
  download.latestRelease(lib.client(), app, cancel, lib.cacheDir)

proc discoverReleases*(lib: Library, app: App, cancel: CancelToken, force = false,
                       cheap = false): ReleaseInfo =
  ## Finds the releases of an app, using the library's release cache.
  releaseinfo.discoverReleases(lib.client(), app, cancel, lib.cacheDir, force, cheap)
