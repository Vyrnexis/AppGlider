# Included by librarywindow.nim; not a module.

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

proc checkedFolder(text: string): tuple[folder, problem: string] =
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

proc sharedFolderWarning(folder: string): string =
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

proc movableImageFolder(folder: string): string =
  ## Where the running AppImage sits when that is not the install folder, else "".
  let image = selfupdate.runningImage()
  if image.isNone or folder.len == 0: return ""
  let parent = parentDir(image.get)
  try:
    if resolved(parent) == resolved(expandTilde(folder)): return ""
  except OSError:
    discard
  parent

proc launcherCommand(): seq[string] =
  @[selfupdate.runningImage().get(getAppFilename())]
