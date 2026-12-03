## Menu entries, the launcher shortcut, autostart and saved desktop metadata.
##
## The Python original is a mixin on `Library`. Here every operation is a plain proc over a
## `ShortcutContext`, which holds the folders and the few callbacks the mixin read from
## `self`, so the library can embed one. Entries are shared with the Python app: file names,
## keys and `Exec` quoting must stay byte for byte the same. Only files carrying the literal
## `X-AppGlider=true` line are ours; foreign files and symbolic links are never touched.

import std/[algorithm, json, options, os, posix, sets, strtabs, strutils, tables, unicode]
import ../core/[cancel, catalog, shlex, storage]
import ./[appimage, desktopentry, launchoptions, records, subprocess]

const
  AppId* = "io.github.vyrnexis.AppGlider"
  AutostartFlag* = "--tray"
  MetadataMarker* = "X-AppGlider-Metadata=2"  ## raised when entries change, so older ones are rewritten
  NameSuffix* = " (AppGlider)"
  DefaultDataDirs* = "/usr/local/share:/usr/share"
  OwnerLine = "X-AppGlider=true"
  MaxCacheBytes = 256 * 1024
  TerminalHelp* =
    "{name} runs in a terminal, and AppGlider found no desktop tool to open one. " &
    "Add it to the app menu and open it from there."

var databaseMillis* = 10_000  ## how long `update-desktop-database` may run; tests shorten it

type
  ExtractProc* = proc (path: string, app: App,
                       environment: seq[(string, string)]): Option[Groups] {.closure.}
    ## Reads the menu details inside an AppImage; `extractDesktopGroups` unless replaced.

  ShortcutContext* = object
    ## What the shortcut procs read from the library.
    dataDir*, desktopDir*, autostartDir*: string
    systemDataDirs*: seq[string]  ## the `applications` folders of XDG_DATA_DIRS, in order
    launchOptionsPath*: string
    taskbarIcon*: string  ## the PNG bytes of AppGlider's own icon
    apps*: proc (): seq[App] {.closure.}
    records*: proc (): Table[string, Installed] {.closure.}
    iconPath*: proc (app: App): string {.closure.}  ## the app's icon, or a default one
    lock*: proc (action: proc () {.closure.}) {.closure.}  ## runs `action` under the library lock
    owned*: proc (app: App, path: string): string {.closure.}  ## raises unless AppGlider owns `path`
    extract*: ExtractProc

  MetaStamp* = object
    ## What saved details are tied to: where the file is kept, its size and change time.
    path*: string
    size*, mtimeNs*: int64

  DesktopRead* = object
    ## What `readDesktopMetadata` returns and `saveDesktopMetadata` keeps.
    stamp*: MetaStamp
    groups*: Option[Groups]

proc systemDataDirsFromEnv*(): seq[string] =
  ## The `applications` folder of each XDG_DATA_DIRS entry.
  var dirs = getEnv("XDG_DATA_DIRS")
  if dirs.len == 0: dirs = DefaultDataDirs
  for item in dirs.split(':'):
    if item.len > 0: result.add item / "applications"

proc newShortcutContext*(dataDir, desktopDir, autostartDir: string,
                         systemDataDirs: seq[string] = @[],
                         taskbarIcon = ""): ShortcutContext =
  ## A context with the stock callbacks: no apps, no records, no lock, every path owned.
  ShortcutContext(dataDir: dataDir, desktopDir: desktopDir, autostartDir: autostartDir,
                  systemDataDirs: systemDataDirs, taskbarIcon: taskbarIcon,
                  launchOptionsPath: dataDir / "launch-options.json")

# --- small helpers ---------------------------------------------------------------------

proc oserr(msg: string): ref OSError = newException(OSError, msg)

proc exists(path: string): bool = fileExists(path) or dirExists(path)

proc isFile(path: string): bool = fileExists(path)  # follows links, like Path.is_file

proc casefold(s: string): string =
  for r in runes(s):
    if int32(r) == 0xDF: result.add "ss"
    else: result.add $toLower(r)

proc splitLines(text: string, keepEnds = false): seq[string] =
  ## Like Python's `str.splitlines`.
  var start = 0
  var i = 0
  while i < text.len:
    var skip = 0
    let c = text[i]
    if c in {'\n', '\x0b', '\x0c', '\x1c', '\x1d', '\x1e'}: skip = 1
    elif c == '\r': skip = if i + 1 < text.len and text[i + 1] == '\n': 2 else: 1
    elif c == '\xc2' and i + 1 < text.len and text[i + 1] == '\x85': skip = 2
    elif c == '\xe2' and i + 2 < text.len and text[i + 1] == '\x80' and
         text[i + 2] in {'\xa8', '\xa9'}: skip = 3
    if skip > 0:
      result.add text[start ..< (if keepEnds: i + skip else: i)]
      i += skip
      start = i
    else:
      inc i
  if start < text.len: result.add text[start .. ^1]

proc readText(path: string): string =
  ## Strict UTF-8 text with universal newlines (`Path.read_text`).
  try:
    result = readFile(path)
  except IOError:
    raise oserr(path & ": " & getCurrentExceptionMsg())
  if validateUtf8(result) != -1:
    raise newException(ValueError, path & " is not valid UTF-8.")
  result = result.replace("\r\n", "\n").replace('\r', '\n')

proc lines(path: string): seq[string] = splitLines(readText(path))

proc resolved(path: string): string =
  ## Like `Path.resolve()`: links followed as far as the path exists.
  let full = absolutePath(path)
  try: return expandFilename(full)
  except OSError: discard
  let (head, tail) = splitPath(full)
  if head.len == 0 or head == full: return full
  resolved(head) / tail

template locked(ctx: ShortcutContext, body: untyped) =
  if ctx.lock == nil:
    body
  else:
    ctx.lock(proc () = body)

proc allApps(ctx: ShortcutContext): seq[App] =
  if ctx.apps == nil: @[] else: ctx.apps()

proc allRecords(ctx: ShortcutContext): Table[string, Installed] =
  if ctx.records == nil: initTable[string, Installed]() else: ctx.records()

proc ownedPath(ctx: ShortcutContext, app: App, path: string): string =
  if ctx.owned == nil: path else: ctx.owned(app, path)

proc iconOf(ctx: ShortcutContext, app: App): string =
  if ctx.iconPath == nil: ctx.dataDir / "icons" / (app.id & ".png") else: ctx.iconPath(app)

proc entryFiles(folder: string): seq[string] =
  ## The `*.desktop` names in a folder, sorted; none when it cannot be read.
  try:
    if dirExists(folder):
      for kind, path in walkDir(folder):
        if extractFilename(path).endsWith(".desktop"): result.add path
    result.sort()
  except OSError:
    result = @[]

# --- command lines ---------------------------------------------------------------------

proc desktopExec*(arguments: openArray[string]): string =
  ## Quotes a command for an `Exec=` line; control characters are refused.
  var quoted: seq[string]
  for argument in arguments:
    for c in argument:
      if c < ' ' or c == '\x7f':
        raise newException(ValueError, "The shortcut command contains control characters.")
    var escaped = argument.replace("\\", "\\\\\\\\").replace("%", "%%")
    for ch in ["\"", "`", "$"]:
      escaped = escaped.replace(ch, "\\\\" & ch)
    quoted.add "\"" & escaped & "\""
  quoted.join(" ")

proc launcherExec*(arguments: openArray[string]): string =
  ## The Exec line of AppGlider's own entries, kept away from AppImageLauncher too.
  var all = @["env"]
  for (name, value) in NoIntegration: all.add name & "=" & value
  for a in arguments: all.add a
  desktopExec(all)

proc execTarget*(command: seq[string]): string =
  ## The program a menu entry runs, past an `env NAME=value` prefix.
  var rest = command
  if rest.len > 0 and rest[0] == "env":
    rest = rest[1 .. ^1]
    while rest.len > 0 and '=' in rest[0] and not rest[0].startsWith("/"):
      rest = rest[1 .. ^1]
  if rest.len > 0: rest[0] else: ""

proc mtimeOf(path: string): int64 =
  let stamp = currentStamp(path)
  if stamp.isNone: raise oserr("Cannot stat " & path)
  stamp.get.mtimeNs

proc needsRewrite*(current: string, arguments: openArray[string], packaged: bool): bool =
  ## Whether an owned entry running `current` should be rewritten to run `arguments`.
  ##
  ## The same target in an older format is rewritten; another target only when it is gone
  ## or this is a packaged image newer than it.
  try:
    let target = execTarget(shlexSplit(current))
    if arguments.len == 0: return true
    if target == arguments[0]: return true
    let age = mtimeOf(target)  # a missing target raises: repair it
    packaged and mtimeOf(arguments[0]) > age
  except ValueError, OSError:
    true

proc execLine(lines: seq[string]): string =
  ## The value of the first `Exec=` line, or "".
  for line in lines:
    if line.startsWith("Exec="): return line[5 .. ^1]

proc ownedText(lines: seq[string]): bool = OwnerLine in lines

# --- entry text ------------------------------------------------------------------------

func listText(items: seq[string]): string =
  for item in items: result.add item & ";"

proc shortcutText*(app: App, path, icon: string, metadata: Option[DesktopMetadata],
                   options: LaunchOptions, name = none(string)): string =
  ## The menu entry for an installed app, using the app's own details when it gave any.
  let meta = if metadata.isSome: metadata.get else: DesktopMetadata()
  var environment: seq[(string, string)]  # NO_INTEGRATION | options.environment, as a dict
  for pair in @NoIntegration & options.environment:
    var found = false
    for item in environment.mitems:
      if item[0] == pair[0]:
        item[1] = pair[1]
        found = true
    if not found: environment.add pair
  var prefix = @["env"]
  for (k, v) in environment: prefix.add k & "=" & v
  let code = if meta.urls: "%U" else: "%F"
  var lines = @[
    "[Desktop Entry]",
    "Type=Application",
    "Name=" & (if name.isSome: name.get else: app.name),
  ]
  if meta.comment.len > 0: lines.add "Comment=" & meta.comment
  lines.add "Exec=" & desktopExec(prefix & @[path] & options.arguments) & " " & code
  lines.add "Icon=" & icon
  lines.add "Terminal=" & (if meta.terminal: "true" else: "false")
  let categories = listText(meta.categories)
  lines.add "Categories=" & (if categories.len > 0: categories else: "Utility;")
  if meta.mimeTypes.len > 0: lines.add "MimeType=" & listText(meta.mimeTypes)
  if meta.keywords.len > 0: lines.add "Keywords=" & listText(meta.keywords)
  if meta.wmClass.len > 0: lines.add "StartupWMClass=" & meta.wmClass
  if meta.startupNotify.isSome:
    lines.add "StartupNotify=" & (if meta.startupNotify.get: "true" else: "false")
  if meta.actions.len > 0:
    var ids: seq[string]
    for action in meta.actions: ids.add action.id
    lines.add "Actions=" & listText(ids)
  lines.add OwnerLine
  lines.add MetadataMarker
  for action in meta.actions:
    let command = desktopExec(prefix & @[path] & action.arguments)
    lines.add ""
    lines.add "[Desktop Action " & action.id & "]"
    lines.add "Name=" & action.name
    lines.add "Exec=" & command
  lines.join("\n") & "\n"

proc mainName(text: string): Option[string] =
  ## The `Name=` value of the [Desktop Entry] group, or none without one.
  var inMain = false
  for line in splitLines(text):
    if line.startsWith("["): inMain = line == "[Desktop Entry]"
    elif inMain and line.startsWith("Name="): return some(line[5 .. ^1])

proc withName(text, name: string): string =
  ## The entry with its main-section `Name=` line replaced; everything else is kept.
  var inMain = false
  var parts = splitLines(text, keepEnds = true)
  for i, line in parts:
    if line.startsWith("["): inMain = line.strip(leading = false, chars = {'\r', '\n'}) == "[Desktop Entry]"
    elif inMain and line.startsWith("Name="):
      parts[i] = "Name=" & name & "\n"
      break
  parts.join("")

# --- saved desktop metadata ------------------------------------------------------------

proc stampJson(stamp: MetaStamp): JsonNode =
  %*{"path": stamp.path, "size": stamp.size, "mtime_ns": stamp.mtimeNs}

proc stampOf*(path: string): MetaStamp =
  ## The path, size and change time of a file; raises OSError when it cannot be read.
  let s = currentStamp(path)
  if s.isNone: raise oserr("Cannot stat " & path)
  MetaStamp(path: path, size: s.get.size, mtimeNs: s.get.mtimeNs)

proc metadataPath*(ctx: ShortcutContext, app: App): string =
  ctx.dataDir / "desktop" / (app.id & ".json")

proc cachedGroups(ctx: ShortcutContext, app: App): Option[(JsonNode, Groups)] =
  try:
    let path = ctx.metadataPath(app)
    if symlinkExists(parentDir(path)) or symlinkExists(path) or getFileSize(path) > MaxCacheBytes:
      return none((JsonNode, Groups))
    let data = parseJson(readText(path))
    if data.kind != JObject: return none((JsonNode, Groups))
    for key in ["groups", "path", "size", "mtime_ns"]:
      if not data.hasKey(key): return none((JsonNode, Groups))
    let groups = validGroups(data["groups"])
    if groups.isNone: return none((JsonNode, Groups))
    let stamp = newJObject()
    for key in ["path", "size", "mtime_ns"]: stamp[key] = data[key]
    some((stamp, groups.get))
  except OSError, IOError, ValueError, KeyError, JsonParsingError:
    none((JsonNode, Groups))

proc readDesktopMetadata*(ctx: ShortcutContext, app: App,
                          source, installed: string): Option[DesktopRead] =
  ## Reads the menu details inside a verified AppImage, without saving them.
  ##
  ## `source` is the file to read; `installed` is where it is, or is about to be, kept,
  ## which is what the saved details are tied to along with its size and modification
  ## time. Returns none when the saved details already match or cannot be read. This runs
  ## the AppImage's own runtime.
  try:
    var stamp = stampOf(source)
    stamp.path = installed
    let cached = ctx.cachedGroups(app)
    if cached.isSome and cached.get[0] == stampJson(stamp): return none(DesktopRead)
    var environment: seq[(string, string)]
    for k, v in cleanEnvironment().pairs: environment.add (k, v)
    let groups =
      if ctx.extract == nil: extractDesktopGroups(source, app, environment)
      else: ctx.extract(source, app, environment)
    some(DesktopRead(stamp: stamp, groups: groups))
  except OSError, IOError, ValueError:
    none(DesktopRead)

proc saveDesktopMetadata*(ctx: ShortcutContext, app: App, read: Option[DesktopRead]) =
  ## Keeps what `readDesktopMetadata` returned; without details the shortcut is plain.
  if read.isNone: return
  try:
    let path = ctx.metadataPath(app)
    let item = read.get
    if item.groups.isNone:
      removeFile(path)
    elif not symlinkExists(parentDir(path)):
      let data = stampJson(item.stamp)
      data["groups"] = groupsJson(item.groups.get)
      atomicJson(path, data)
  except OSError, IOError, ValueError:
    discard

proc collectDesktopMetadata*(ctx: ShortcutContext, app: App, source, installed: string) =
  ## Reads and keeps the menu details of a file that is already the active one.
  ctx.saveDesktopMetadata(app, ctx.readDesktopMetadata(app, source, installed))

proc desktopMetadata*(ctx: ShortcutContext, app: App, path: string): Option[DesktopMetadata] =
  ## The saved details when they still describe `path`, else none.
  let cached = ctx.cachedGroups(app)
  try:
    if cached.isNone or cached.get[0] != stampJson(stampOf(path)):
      return none(DesktopMetadata)
  except OSError:
    return none(DesktopMetadata)
  some(metadataFromGroups(cached.get[1]))

proc updateDesktopDatabase*(ctx: ShortcutContext, cancel: CancelToken = nil) =
  ## Asks the desktop to notice file types in the entries; a missing tool is fine.
  ## Setting `cancel` stops the tool, or keeps it from starting.
  if cancel.isCancelled: return
  let tool = whichProgram("update-desktop-database")
  if tool.len == 0: return
  var env: seq[(string, string)]
  for k, v in cleanEnvironment().pairs:
    env.add (k, v)
  try:
    var child = start(ProcSpec(
      argv: @[tool, ctx.desktopDir],
      env: env,
      output: omNull,
      newSession: true,
    ))
    discard child.wait(float(databaseMillis) / 1000.0, cancel)
  except OSError, IOError:
    discard

# --- menu entries ----------------------------------------------------------------------

proc ownedShortcut*(path: string): bool =
  ## Whether this is a regular menu entry that AppGlider wrote.
  try:
    not symlinkExists(path) and isFile(path) and ownedText(lines(path))
  except OSError, IOError, ValueError:
    false

proc shortcutPath*(ctx: ShortcutContext, app: App): string =
  ## AppGlider's menu entry for an app.
  ctx.desktopDir / ("appglider-" & app.id & ".desktop")

proc foreignNames*(ctx: ShortcutContext): HashSet[string] =
  ## Casefolded names of the visible menu entries AppGlider did not write. Read-only.
  ##
  ## Folders are read in XDG order, so a user entry hides a system one with the same file
  ## name (the usual way to hide an app), as the menu itself does.
  result = initHashSet[string]()
  var seen = initHashSet[string]()
  for folder in @[ctx.desktopDir] & ctx.systemDataDirs:
    for entry in entryFiles(folder):
      let base = extractFilename(entry)
      if base in seen: continue
      seen.incl base
      var text: string
      try:
        if symlinkExists(entry) or not isFile(entry): continue
        let file = open(entry, fmRead)
        try:
          text = newString(MaxDesktopBytes + 1)
          text.setLen(file.readBuffer(addr text[0], MaxDesktopBytes + 1))
        finally:
          file.close()
        if text.len > MaxDesktopBytes or validateUtf8(text) != -1: continue
      except OSError, IOError:
        continue
      if ownedText(splitLines(text)): continue
      let main = parseGroups(text).getOrDefault("Desktop Entry")
      if main.getOrDefault("NoDisplay").toLowerAscii == "true": continue
      if main.getOrDefault("Hidden").toLowerAscii == "true": continue
      let name = main.getOrDefault("Name")
      if name.len > 0: result.incl casefold(name)

proc menuName*(app: App, foreign: HashSet[string]): string =
  ## The app's name, with a suffix only when another visible entry already uses it.
  if casefold(app.name) in foreign: app.name & NameSuffix else: app.name

proc writeShortcut(ctx: ShortcutContext, app: App, path: string,
                   foreign: Option[HashSet[string]] = none(HashSet[string])): string =
  ## Writes the app's menu entry; `foreign` is a batch's precomputed `foreignNames`.
  createDir(ctx.desktopDir)
  let shortcut = ctx.shortcutPath(app)
  if symlinkExists(shortcut) or (exists(shortcut) and not ownedText(lines(shortcut))):
    raise oserr("An existing desktop shortcut is not owned by this launcher.")
  let icon = ctx.dataDir / "icons" / (app.id & ".png")
  if symlinkExists(parentDir(icon)) or symlinkExists(icon):
    raise oserr("The shortcut icon path is a symbolic link; it was left untouched.")
  let source = ctx.iconOf(app)
  if resolved(source) != resolved(icon):
    atomicBytes(icon, readFile(source))
  var options: LaunchOptions
  try:
    options = loadLaunchOptions(ctx.launchOptionsPath).getOrDefault(app.id)
  except ValueError:
    options = LaunchOptions()  # launching reports the unreadable file
  let name = menuName(app, if foreign.isSome: foreign.get else: ctx.foreignNames())
  atomicBytes(shortcut, shortcutText(app, path, icon, ctx.desktopMetadata(app, path),
                                     options, some(name)))
  name

proc writeShortcut*(ctx: ShortcutContext, app: App, path: string, foreign: HashSet[string]): string =
  ## As above, with the foreign names of a batch.
  writeShortcut(ctx, app, path, some(foreign))

proc removeDanglingShortcuts*(ctx: ShortcutContext, removed: openArray[string]): seq[string] =
  ## Deletes AppGlider's menu entries that launch a removed AppImage.
  ##
  ## Entries without the X-AppGlider marker belong to someone else and are left alone,
  ## even when they launch the removed file.
  for entry in entryFiles(ctx.desktopDir):
    var command: seq[string]
    try:
      if symlinkExists(entry) or not isFile(entry): continue
      let all = lines(entry)
      if not ownedText(all): continue
      var found = false
      for line in all:
        if line.startsWith("Exec="):
          command = shlexSplit(line[5 .. ^1])
          found = true
          break
      if not found: continue
    except OSError, IOError, ValueError:
      continue
    if execTarget(command) in removed:
      try:
        removeFile(entry)
      except OSError:
        result.add entry & ": " & getCurrentExceptionMsg()

proc createShortcut*(ctx: ShortcutContext, app: App): string =
  ## Writes the app's menu entry; returns the name it shows.
  try:
    let records = ctx.allRecords()
    let current = records.getOrDefault(app.id)
    if app.id in records and current.managed and isFile(current.path):
      discard ctx.ownedPath(app, current.path)
      checkAppImage(current.path)
      ctx.collectDesktopMetadata(app, current.path, current.path)
  except OSError, IOError, ValueError:
    discard
  var name = ""
  locked(ctx):
    let records = ctx.allRecords()
    if app.id notin records or not records[app.id].managed or not isFile(records[app.id].path):
      raise newException(ValueError, "Install this app with AppGlider first.")
    let path = records[app.id].path
    discard ctx.ownedPath(app, path)
    name = ctx.writeShortcut(app, path)
  ctx.updateDesktopDatabase()
  name

proc refreshShortcuts*(ctx: ShortcutContext, cancel: CancelToken = nil): int =
  ## Rewrites menu entries from older versions: the app's own details, current Exec.
  ##
  ## Only entries AppGlider wrote for apps it manages are touched, and none is created.
  ## It starts each app's runtime to read the entry, so run it off the UI thread.
  var foreign = none(HashSet[string])  # read once, when the first entry needs rewriting
  let apps = ctx.allApps()
  var records: Table[string, Installed]  # to pick candidates; rechecked under the lock
  try:
    records = ctx.allRecords()
  except OSError, IOError, ValueError:
    return 0
  for item in apps:
    let app = item
    if cancel.isCancelled: break
    let shortcut = ctx.shortcutPath(app)
    try:
      if app.id notin records: continue
      let installed = records[app.id]
      if not installed.managed or not isFile(installed.path) or not ownedShortcut(shortcut) or
          MetadataMarker in lines(shortcut):
        continue
      discard ctx.ownedPath(app, installed.path)
      checkAppImage(installed.path)
      ctx.collectDesktopMetadata(app, installed.path, installed.path)
      var wrote = false
      locked(ctx):
        let now = ctx.allRecords()
        if app.id in now and now[app.id].path == installed.path and
            MetadataMarker notin lines(shortcut):
          if foreign.isNone: foreign = some(ctx.foreignNames())
          discard ctx.writeShortcut(app, installed.path, foreign)
          wrote = true
      if wrote: inc result
    except OSError, IOError, ValueError:
      continue
  if result > 0: ctx.updateDesktopDatabase(cancel)

proc refreshShortcutNames*(ctx: ShortcutContext, cancel: CancelToken = nil): int =
  ## Adds or drops the name suffix on AppGlider's menu entries as other apps come and go.
  ##
  ## Rewrites only the `Name=` line of the main section; no AppImage is started.
  ## Foreign entries are only read. Returns how many entries changed.
  let foreign = ctx.foreignNames()
  for item in ctx.allApps():
    let app = item
    if cancel.isCancelled: break
    let shortcut = ctx.shortcutPath(app)
    let wanted = menuName(app, foreign)
    try:
      if not ownedShortcut(shortcut): continue
      let current = mainName(readText(shortcut))
      if current.isNone or current.get == wanted: continue
      var wrote = false
      locked(ctx):
        if ownedShortcut(shortcut):
          let text = readText(shortcut)
          let name = mainName(text)
          if name.isSome and name.get != wanted:
            atomicBytes(shortcut, withName(text, wanted))
            wrote = true
      if wrote: inc result
    except OSError, IOError, ValueError:
      continue
  if result > 0: ctx.updateDesktopDatabase(cancel)

# --- AppGlider's own launcher and autostart entries -----------------------------------

proc launcherIconPath(ctx: ShortcutContext): string =
  ctx.dataDir / "icons" / "appglider.png"

proc refreshLauncherIcon(ctx: ShortcutContext) =
  ## Replaces the shortcut's icon copy when a new AppGlider ships a different icon.
  let icon = ctx.launcherIconPath
  if symlinkExists(parentDir(icon)) or symlinkExists(icon): return
  try:
    if not isFile(icon) or readFile(icon) != ctx.taskbarIcon:
      atomicBytes(icon, ctx.taskbarIcon)
  except OSError, IOError:
    discard

proc writeLauncherIcon(ctx: ShortcutContext): string =
  result = ctx.launcherIconPath
  if symlinkExists(parentDir(result)) or symlinkExists(result):
    raise oserr("The shortcut icon path is a symbolic link; it was left untouched.")
  atomicBytes(result, ctx.taskbarIcon)

proc hasStartupWmClass(all: seq[string], wmClass: string): bool =
  let wanted = "StartupWMClass=" & wmClass
  for line in all:
    if line == wanted:
      return true
  false

proc withStartupWmClass(text, wmClass: string): string =
  ## Inserts or updates `StartupWMClass=` inside `[Desktop Entry]`.
  var inMain = false
  var inserted = false
  var outParts: seq[string] = @[]
  for line in splitLines(text, keepEnds = true):
    let stripped = line.strip(leading = false, chars = {'\r', '\n'})
    if stripped.startsWith("["):
      if inMain and not inserted:
        outParts.add "StartupWMClass=" & wmClass & "\n"
        inserted = true
      inMain = stripped == "[Desktop Entry]"
      outParts.add line
    elif inMain and stripped.startsWith("StartupWMClass="):
      if not inserted:
        outParts.add "StartupWMClass=" & wmClass & "\n"
        inserted = true
    elif inMain and stripped == OwnerLine and not inserted:
      outParts.add "StartupWMClass=" & wmClass & "\n"
      inserted = true
      outParts.add line
    else:
      outParts.add line
  if inMain and not inserted:
    outParts.add "StartupWMClass=" & wmClass & "\n"
  outParts.join("")

proc createLauncherShortcut*(ctx: ShortcutContext, arguments: openArray[string]): string =
  ## Writes AppGlider's own menu entry and returns its path.
  let command = launcherExec(arguments)
  createDir(ctx.desktopDir)
  let shortcut = ctx.desktopDir / "appglider.desktop"
  if symlinkExists(shortcut) or (exists(shortcut) and not ownedText(lines(shortcut))):
    raise oserr("The existing AppGlider shortcut belongs to another application.")
  let icon = ctx.writeLauncherIcon()
  atomicBytes(shortcut,
    "[Desktop Entry]\nType=Application\nName=AppGlider\n" &
    "Comment=Install, update and launch Linux AppImages\n" &
    "Exec=" & command & "\nIcon=" & icon & "\nTerminal=false\n" &
    "Categories=Utility;\nStartupWMClass=" & AppId & "\nX-AppGlider=true\n")
  shortcut

proc refreshLauncherShortcut*(ctx: ShortcutContext, arguments: openArray[string],
                              packaged: bool): string =
  ## Writes the menu entry unless that would needlessly repoint a working one.
  ##
  ## An existing entry is kept while its target still exists, except that a packaged
  ## image newer than that target takes over. Development runs never repoint it.
  let shortcut = ctx.desktopDir / "appglider.desktop"
  if isFile(shortcut) and not symlinkExists(shortcut):
    let all = lines(shortcut)
    let current = execLine(all)
    if ownedText(all):
      ctx.refreshLauncherIcon()
      let hasWmClass = hasStartupWmClass(all, AppId)
      if current == launcherExec(arguments):
        if hasWmClass:
          return shortcut
      elif not needsRewrite(current, arguments, packaged):
        if not hasWmClass:
          atomicBytes(shortcut, withStartupWmClass(readText(shortcut), AppId))
        return shortcut
  ctx.createLauncherShortcut(arguments)

proc autostartFile*(ctx: ShortcutContext): string =
  ctx.autostartDir / "appglider.desktop"

proc autostartLines(ctx: ShortcutContext): Option[seq[string]] =
  ## Our autostart entry's lines, or none if it is absent, foreign or a link.
  let path = ctx.autostartFile
  try:
    if symlinkExists(path) or not isFile(path): return none(seq[string])
    let all = lines(path)
    if ownedText(all): some(all) else: none(seq[string])
  except OSError, IOError, ValueError:
    none(seq[string])

proc autostartEnabled*(ctx: ShortcutContext): bool =
  ctx.autostartLines().isSome

proc enableAutostart*(ctx: ShortcutContext, arguments: openArray[string]): string =
  ## Writes the login entry that opens AppGlider in the tray and returns its path.
  let command = launcherExec(@arguments & @[AutostartFlag])
  let path = ctx.autostartFile
  if (symlinkExists(path) or exists(path)) and ctx.autostartLines().isNone:
    raise oserr(path & " already exists and belongs to another application; " &
                "it was left untouched.")
  createDir(ctx.autostartDir)
  let icon = ctx.writeLauncherIcon()
  atomicBytes(path,
    "[Desktop Entry]\nType=Application\nName=AppGlider\n" &
    "Comment=Install, update and launch Linux AppImages\n" &
    "Exec=" & command & "\nIcon=" & icon & "\nTerminal=false\n" &
    "X-GNOME-Autostart-enabled=true\nX-AppGlider=true\n")
  path

proc disableAutostart*(ctx: ShortcutContext) =
  ## Removes our entry; a link or a file without our marker is never touched.
  let path = ctx.autostartFile
  if ctx.autostartLines().isSome:
    removeFile(path)
  elif symlinkExists(path) or exists(path):
    raise oserr(path & " belongs to another application; it was left untouched.")

proc refreshAutostart*(ctx: ShortcutContext, arguments: openArray[string], packaged: bool) =
  ## Repairs our entry when its target is gone or a newer packaged image runs.
  ##
  ## Like the menu shortcut, a development run or an older image never repoints a working
  ## entry, and the entry is never created here.
  let all = ctx.autostartLines()
  if all.isNone: return
  let current = execLine(all.get)
  if current != launcherExec(@arguments & @[AutostartFlag]) and
      needsRewrite(current, arguments, packaged):
    discard ctx.enableAutostart(arguments)

# --- terminal apps ---------------------------------------------------------------------

proc desktopRunner*(environment: StringTableRef = nil): Option[seq[string]] =
  ## The desktop's own tool for running an entry, so Terminal=true uses its terminal.
  var desktop = if environment == nil: getEnv("XDG_CURRENT_DESKTOP")
                else: environment.getOrDefault("XDG_CURRENT_DESKTOP")
  if "KDE" in desktop.toUpperAscii.split(':'):
    for tool in ["kioclient", "kioclient6", "kioclient5"]:
      let found = whichProgram(tool)
      if found.len > 0: return some(@[found, "exec"])
  let gio = whichProgram("gio")
  if gio.len > 0: return some(@[gio, "launch"])
  none(seq[string])

proc terminalLaunch*(ctx: ShortcutContext, app: App, path: string,
                     options: LaunchOptions): Option[seq[string]] =
  ## The command that opens a terminal app the way its menu entry would, else none.
  ##
  ## Apps whose own entry says Terminal=true get a private entry in AppGlider's data
  ## folder, run by the desktop, so they open in the terminal the desktop is set to use.
  let metadata = ctx.desktopMetadata(app, path)
  if metadata.isNone or not metadata.get.terminal: return none(seq[string])
  let runner = desktopRunner()
  if runner.isNone:
    raise newException(ValueError, TerminalHelp.replace("{name}", app.name))
  let folder = ctx.dataDir / "launch"
  let entry = folder / (app.id & ".desktop")
  if symlinkExists(folder) or symlinkExists(entry):
    raise oserr("The launch entry path is a symbolic link; it was left untouched.")
  createDir(ctx.dataDir)
  if mkdir(folder.cstring, 0o700) != 0 and errno != EEXIST:
    raiseOSError(osLastError(), folder)
  atomicBytes(entry, shortcutText(app, path, ctx.iconOf(app), metadata, options))
  setFilePermissions(entry, {fpUserRead, fpUserWrite, fpUserExec})  # KDE runs only executable entries outside the menu
  some(runner.get & @[entry])
