## Starting installed apps, tracking and reaping them, and seeing or force closing what
## runs. Part of `install/library`.

import std/[importutils, locks, options, os, posix, sets, strtabs, tables]
import ../core/catalog
import ./[appimage, launchoptions, librarycore, libraryprefs, libraryregistry,
          libraryshortcuts, processes, records, shortcuts, subprocess]

privateAccess(LibraryState)

const
  MaxLogBytes* = 5 * 1024 * 1024
  ForceCloseGraceSeconds* = 2.0  ## how long a force-closed app may take to close by itself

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

proc exited(pid: int): tuple[ended: bool, code: Option[int]] =
  ## Whether a launched process has ended (and is now reaped), with its exit status: the
  ## exit code, or minus the signal that killed it; none when someone else reaped it.
  ## Test pids (<= 0) never end.
  if pid <= 0: return
  var status: cint
  let r = waitpid(Pid(pid), status, WNOHANG)
  if r == Pid(pid):
    let code =
      if WIFSIGNALED(status): -int(WTERMSIG(status))
      else: int(WEXITSTATUS(status))
    (true, some(code))
  else:
    (r < 0 and errno == ECHILD, none(int))

proc reapProcesses*(lib: Library) =
  ## Forgets launched applications that have exited so they do not linger as zombies.
  ## Their exit status is kept for `takeExit`.
  withLock lib.memLock:
    var alive = initTable[string, int]()
    for appId, pid in lib.launched:
      let (ended, code) = exited(pid)
      if not ended: alive[appId] = pid
      elif code.isSome: lib.exits[pid] = code.get
    lib.launched = alive

proc takeExit*(lib: Library, pid: int): Option[int] =
  ## How the launched process `pid` ended, once; none while it runs, or when its status is
  ## not known. Whichever thread reaped it, the status is here.
  lib.reapProcesses()
  withLock lib.memLock:
    if pid in lib.exits:
      result = some(lib.exits[pid])
      lib.exits.del(pid)

proc trackProcess*(lib: Library, appId: string, pid: int) =
  ## Records a launched process for `launch` and `reapProcesses`.
  withLock lib.memLock:
    lib.exits.del(pid)  # left by an earlier process that had the same number
    lib.launched[appId] = pid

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

proc launchTracked*(lib: Library, app: App, installed: Installed): tuple[log: string, pid: int] =
  ## Starts the installed app with its launch options; returns the log file and the
  ## process, whose end `takeExit` reports.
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
  (log, pid)

proc launch*(lib: Library, app: App, installed: Installed): string =
  ## Starts the installed app with its launch options; returns the log file.
  lib.launchTracked(app, installed).log
