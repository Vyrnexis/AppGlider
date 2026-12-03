## What Settings and AppGlider's own files need that no widget is part of: space used,
## the install folder and commands, moving and restarting AppGlider, catalog export.
## Pure Nim with no SDL or nimvcl dependencies so it can be tested headless.

import std/[algorithm, options, os, strtabs, strutils, tables]
from std/posix import nil
import ../../core/[cancel, catalog, catalogfile, preferences, qtini, storage]
import ../../install/[appimage, hooks, library, place, processes, records, selfupdate,
                      shortcuts]

type
  SpaceEntry* = object
    name*: string
    activeBytes*, prevBytes*: int64

  CommandKind* = enum
    ckBefore, ckAfter

  CommandResult* = object
    problem*: string  ## why the command was refused, "" when accepted
    text*: string     ## the command as saved
    changed*: bool

proc computeSpaceEntries*(lib: Library): seq[SpaceEntry] =
  ## Computes active and kept-rollback byte sizes per installed app, sorted largest first.
  if lib == nil: return @[]
  var apps: seq[App]
  var scanned: OrderedTable[string, Installed]
  try:
    apps = lib.apps
    scanned = lib.scan()
  except CatchableError:
    return @[]
  for app in apps:
    if app.id notin scanned: continue
    let inst = scanned[app.id]
    var activeBytes = 0'i64
    try:
      if fileExists(inst.path):
        activeBytes = getFileSize(inst.path)
    except OSError:
      discard
    let prev = previousCopy(some(inst))
    let prevBytes = if prev.isSome: prev.get.size else: 0'i64
    if activeBytes > 0 or prevBytes > 0:
      result.add SpaceEntry(
        name: app.name,
        activeBytes: activeBytes,
        prevBytes: prevBytes,
      )
  result.sort(proc(a, b: SpaceEntry): int =
    let ta = a.activeBytes + a.prevBytes
    let tb = b.activeBytes + b.prevBytes
    if ta != tb: cmp(tb, ta)
    else: cmpIgnoreCase(a.name, b.name))

# ------------------------------------------------------- settings helpers

proc checkedFolder*(text: string): tuple[folder, problem: string] =
  ## A folder entry expanded, or the reason it cannot be used.
  for c in text:
    if c < ' ' or c == '\x7f':
      return ("", "The path contains control characters.")
  var folder = expandTilde(text.strip())
  if folder.len == 0 or not folder.isAbsolute:
    return ("", "Enter an absolute path or use Browse.")
  folder = normalizedPath(folder)
  if fileExists(folder):
    return ("", "The selected path is a file.")
  var parent = folder
  while not dirExists(parent) and not fileExists(parent) and
      parentDir(parent).len > 0 and parentDir(parent) != parent:
    parent = parentDir(parent)
  if posix.access(parent.cstring, posix.W_OK or posix.X_OK) != 0:
    return ("", "AppGlider can't write to " & folder & ".")
  (folder, "")

proc folderChangeProblem*(folder: string, workBusy, checking, readersBusy: bool): string =
  ## Why a newly entered install folder cannot be taken into use now, or "".
  if not dirExists(folder):
    "Not applied: that folder does not exist. Create it first, or use Browse."
  elif workBusy:
    "Wait for the current install or update to finish, then try again."
  elif checking:
    "Wait for the update check to finish, then try again."
  elif readersBusy:
    "Wait for the current task to finish, then try again."
  else:
    ""

proc sharedFolderWarning*(folder: string): string =
  ## Says when AppImageLauncher also looks after the chosen folder.
  let theirs = appimagelauncherFolder()
  if theirs.isNone or folder.len == 0: return ""
  try:
    let mine = resolved(expandTilde(folder))
    let other = resolved(theirs.get)
    if mine != other and not mine.startsWith(other & DirSep): return ""
  except OSError:
    return ""
  "AppImageLauncher manages " & theirs.get & " and may add its own menu entries " &
    "for apps installed there. A folder outside it is safer."

proc movableImageFolder*(folder: string): string =
  ## Where the running AppImage sits when that is not the install folder, else "".
  let image = selfupdate.runningImage()
  if image.isNone or folder.len == 0: return ""
  let parent = parentDir(image.get)
  try:
    if resolved(parent) == resolved(expandTilde(folder)): return ""
  except OSError:
    discard
  parent

proc launcherCommand*(): seq[string] =
  @[selfupdate.runningImage().get(getAppFilename())]

proc planInstallCommand*(current: preferences.InstallCommands, kind: CommandKind,
                         text: string):
    tuple[outcome: CommandResult, commands: preferences.InstallCommands] =
  ## What entering `text` as a command does: refused, unchanged, or the commands to save.
  result.commands = current
  result.outcome.text = text.strip()
  let problem = commandProblem(result.outcome.text)
  if problem.len > 0:
    let reason =
      if problem.startsWith("Check the quotes"): "check the quotes."
      else: problem
    result.outcome.problem = "Not saved: " & reason & " The previous command is still used."
    return
  let previous = if kind == ckBefore: current.before else: current.after
  if result.outcome.text == previous: return
  if kind == ckBefore: result.commands.before = result.outcome.text
  else: result.commands.after = result.outcome.text
  result.outcome.changed = true

# ------------------------------------------------------- AppGlider's own files

proc moveSelfQuestion*(folder, image: string, targetExists: bool): string =
  result = "AppGlider copies itself to " & folder &
    " and restarts from the new copy. The old file, " & image & ", is then removed."
  if targetExists:
    result.add " The copy of " & extractFilename(image) &
      " already in that folder is replaced."

proc copySelfInto*(source, folder: string, cancel: CancelToken = nil): string =
  ## Copies the running AppImage into `folder` and returns the new file. An older copy
  ## there is replaced unless it is running.
  let target = folder / extractFilename(source)
  if fileExists(target) and not selfupdate.sameFile(target, source) and
      replaceable(target) and processes.running(target):
    raise newException(ValueError,
      "The copy of AppGlider in " & folder & " is running. Close it first.")
  placeAppImage(source, folder, cancel, replace = true)

proc updateSelfShortcuts*(entries: ShortcutContext, targetPath: string): seq[string] =
  ## Updates AppGlider's launcher shortcut and autostart entry (if enabled) to
  ## point at `targetPath`, returning any non-fatal warning messages.
  try:
    discard entries.createLauncherShortcut([targetPath])
  except CatchableError as e:
    result.add "The menu shortcut was not updated: " & e.msg
  try:
    if entries.autostartEnabled:
      discard entries.enableAutostart([targetPath])
  except CatchableError as e:
    result.add "The login entry was not updated: " & e.msg

proc takeDownloadedSelf*(entries: ShortcutContext, settings: var QtIni, settingsPath: string,
                         done: Downloaded): string =
  ## Records a downloaded AppGlider and points the menu and login entries at it. When one
  ## could not be updated, returns what to say, so it can be read before any restart;
  ## else "".
  selfupdate.record(settings, done, settingsPath)
  let problems = updateSelfShortcuts(entries, done.new)
  if problems.len > 0:
    result = "AppGlider " & done.version & " is ready. " & problems.join(" ")

proc startImage*(targetPath: string) =
  ## Spawns `targetPath` with `--after-update` in a clean environment. Raises on spawn
  ## failure so callers can report context.
  var environment: seq[(string, string)]
  for key, value in cleanEnvironment().pairs:
    environment.add (key, value)
  discard spawnProcess(@[targetPath, AfterUpdateFlag], environment,
                       parentDir(targetPath), "/dev/null")

# --------------------------------------------------------------- catalog files

proc exportCatalog*(lib: Library, chosen: string): tuple[dest: string, entries: int] =
  ## Writes the library's repositories to `chosen`, adding `.toml` when it lacks it.
  result.dest = chosen
  if not result.dest.toLowerAscii.endsWith(".toml"):
    result.dest &= ".toml"
  let entries = lib.exportEntries()
  atomicBytes(result.dest, catalogfile.render(entries, "My AppGlider catalog"))
  result.entries = entries.len
