## What every part of the library shares: the `Library` type, its construction and settings,
## the small file helpers and the `library.lock` flock. Import `install/library` instead;
## names it does not re-export are for the `install/library*` modules only.

import std/[algorithm, locks, monotimes, os, posix, sequtils, sets, strutils, tables, times]
import ../core/[catalog, paths, storage]
import ../github/[http, versions]
import ./[appimage, hooks, processes, records, shortcuts]

const
  LockWaitSeconds* = 3.0
  LockFile = "library.lock"
  MarkerFile* = ".appglider"

type
  AppRunning* = object of ValueError
    ## An action needs the app closed; the window can offer to force close it.
    appId*: string

  LibraryLockHeld* = object of CatchableError
    ## The thread already holds the library lock; taking it again would only wait.

when defined(appgliderTesting):
  type
    Hook* = proc (event, path: string) {.closure.}
      ## Tests only. Called at "save", "preference", "icon", "rename", "unlink", "hash", "hashed"
      ## and "download"; raising an `OSError` there simulates a failure.

type
  Spawner* = proc (command: seq[string], environment: seq[(string, string)], cwd,
                   logPath: string): int {.closure.}
    ## Starts a process in its own session with output appended to `logPath`; returns its pid.

  LibraryState* = object
    memLock: Lock
    commands: InstallCommands
    moves: seq[(string, string, string)]
    launched: Table[string, int]
    exits: Table[int, int]  ## exit status of reaped launches, by pid, until taken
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

var heldLocks {.threadvar.}: seq[string]  # the library locks this thread holds

# --- small file helpers ------------------------------------------------------------------

proc oserr*(msg: string): ref OSError = newException(OSError, msg)

proc isLink*(path: string): bool = symlinkExists(path)

proc lexists*(path: string): bool = fileExists(path) or dirExists(path) or symlinkExists(path)

proc exists*(path: string): bool = fileExists(path) or dirExists(path)

proc isFile*(path: string): bool = fileExists(path)  # follows links, like Path.is_file

proc isDir*(path: string): bool = dirExists(path)

proc nameOf*(path: string): string = extractFilename(path)

proc suffixOf*(name: string): string =
  ## Like `Path.suffix`: a leading dot is not an extension.
  let dot = name.rfind('.')
  if dot <= 0 or dot == name.high: "" else: name[dot .. ^1]

proc resolved*(path: string): string {.inline.} =
  ## Like `Path.resolve()`: links followed as far as the path exists.
  resolvePath(path)

proc raiseLast*(path: string) = raiseOSError(osLastError(), path)

proc cRename(source, target: cstring): cint {.importc: "rename", header: "<stdio.h>".}

proc renamePath*(source, target: string) =
  ## `os.replace`: atomic, replaces a file at `target`.
  if cRename(source.cstring, target.cstring) != 0: raiseLast(source)

proc dirNames*(folder: string): seq[string] =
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

proc uniquePaths*(paths: openArray[string]): seq[string] =
  for path in paths:
    if path.len > 0 and path notin result: result.add path

# --- construction ------------------------------------------------------------------------

proc newLibrary*(dataDir, appsDir: string, desktopDir = "", autostartDir = ""): Library =
  ## A library over `dataDir` and `appsDir`. The menu and autostart folders default to the
  ## user's XDG ones.
  result = cast[Library](allocShared0(sizeof(LibraryState)))
  initLock(result.memLock)
  result.dataDir = dataDir
  result.appsDir = appsDir
  let home = homeDirectory()
  let xdgData = block:
    let configured = getEnv("XDG_DATA_HOME")
    if configured.isAbsolute: configured else: home / ".local/share"
  result.desktopDir = if desktopDir.len > 0: desktopDir else: xdgData / "applications"
  let xdgConfig = block:
    let configured = getEnv("XDG_CONFIG_HOME")
    if configured.isAbsolute: configured else: home / ".config"
  result.autostartDir = if autostartDir.len > 0: autostartDir else: xdgConfig / "autostart"
  result.systemDataDirs = systemDataDirsFromEnv()
  when defined(appgliderTesting):
    result.nixosMarker = NixosMarker
    result.binfmtDir = BinfmtDir
    result.beforeTimeout = BeforeTimeout
    result.afterTimeout = AfterTimeout
  result.launched = initTable[string, int]()
  result.exits = initTable[int, int]()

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

proc runningAmong*(lib: Library, paths: openArray[string]): HashSet[string] =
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
