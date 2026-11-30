## Menu metadata read from an AppImage's own .desktop file.
##
## The file is untrusted text from a downloaded program. Only a few descriptive keys are
## kept, each sanitised; AppGlider writes its own Name, Exec, Icon and ownership marker.

import std/[algorithm, sugar, json, options, os, posix, strutils, tables, tempfiles, times, unicode]
import ../core/[catalog, shlex]

type
  Groups* = OrderedTable[string, OrderedTable[string, string]]

  ExtractError* = object of CatchableError
    ## The runtime did not finish in time.

  DesktopAction* = object
    id*, name*: string
    arguments*: seq[string]

  DesktopMetadata* = object
    categories*, mimeTypes*, keywords*: seq[string]
    comment*, wmClass*: string
    startupNotify*: Option[bool]
    terminal*, urls*: bool
    actions*: seq[DesktopAction]

  AppImageIdentity* = object
    ## What an AppImage says about itself: its name, version and icon (raw PNG or SVG).
    name*, version*: string
    icon*: Option[string]

  FetchProc* = proc (relative: string): Option[string] {.closure.}

const
  MaxDesktopBytes* = 64 * 1024
  MaxActions* = 10
  MaxActionArguments* = 16
  MaxIconFile* = 2 * 1024 * 1024
  MaxLinkHops* = 8
  EntryKeys* = ["Categories", "MimeType", "Keywords", "Comment", "StartupWMClass",
                "StartupNotify", "Terminal", "Exec", "Actions"]
  RuntimeVariables* = ["APPIMAGE_EXTRACT_AND_RUN", "APPIMAGE_SILENT_INSTALL",
                       "DESKTOPINTEGRATION", "NO_CLEANUP", "TARGET_APPIMAGE"]

var extractSeconds* = 20.0  ## how long the runtime may run; tests shorten it

type Charset = enum csList, csIdentifier, csWmClass, csKey, csIconName

func inSet(c: char, set: Charset): bool =
  case set
  of csList: c in {'A'..'Z', 'a'..'z', '0'..'9', '.', '_', '+', '-', '/'}
  of csIdentifier: c in {'A'..'Z', 'a'..'z', '0'..'9', '-'}
  of csWmClass, csIconName: c in {'A'..'Z', 'a'..'z', '0'..'9', '.', '_', '+', '-'}
  of csKey: c in {'A'..'Z', 'a'..'z', '0'..'9', '-'}

func fits(item: string, set: Charset): bool =
  ## Whole-string match of a character class with its length limit (1 to 40 or 100).
  let maxLen = case set
    of csIdentifier: 40
    of csKey: high(int)
    else: 100
  if item.len < 1 or item.len > maxLen: return false
  for c in item:
    if not inSet(c, set): return false
  true

func isClean(value: string): bool =
  for c in value:
    if c < ' ' or c == '\x7f': return false
  true

func text(value: string, limit: int): string =
  let v = pyStrip(value)
  if v.len > 0 and v.runeLen <= limit and isClean(v) and '\\' notin v: v else: ""

func items(value: string, set: Option[Charset], count: int): seq[string] =
  ## The distinct `;`-separated items that are safe to write back, at most `count`.
  if isClean(value):
    for part in value.split(';'):
      let item = pyStrip(part)
      let ok = if set.isSome: item.fits(set.get)
               else: item.runeLen <= 40
      if item.len > 0 and '\\' notin item and ok and item notin result:
        result.add item
  if result.len > count: result.setLen count

proc pySplitLines(text: string): seq[string] =
  ## Splits like Python's `str.splitlines` (without line ends).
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
      result.add text[start ..< i]
      i += skip
      start = i
    else:
      inc i
  if start < text.len: result.add text[start .. ^1]

proc parseGroups*(text: string): Groups =
  ## Reads `[Group]` sections of `Key=value` lines; localised keys and comments are skipped.
  var current = ""
  var inGroup = false
  for raw in pySplitLines(text):
    let line = pyStrip(raw)
    if line.len == 0 or line[0] == '#': continue
    if line[0] == '[' and line[^1] == ']':
      let name = line[1 ..< line.len - 1]
      if name in result:
        inGroup = false
      else:
        result[name] = initOrderedTable[string, string]()
        current = name
        inGroup = true
      continue
    let at = line.find('=')
    if at < 0: continue
    let key = pyStrip(line[0 ..< at])
    if inGroup and key.fits(csKey) and key notin result[current]:
      result[current][key] = pyStrip(line[at + 1 .. ^1])

proc keepKnown*(groups: Groups): Option[Groups] =
  ## Only the keys and groups this module reads, or none without a [Desktop Entry].
  if "Desktop Entry" notin groups: return none(Groups)
  var kept: Groups
  kept["Desktop Entry"] = initOrderedTable[string, string]()
  for k, v in groups["Desktop Entry"]:
    if k in EntryKeys: kept["Desktop Entry"][k] = v
  for name, group in groups:
    if name.startsWith("Desktop Action ") and
        name["Desktop Action ".len .. ^1].fits(csIdentifier):
      var g = initOrderedTable[string, string]()
      for k, v in group:
        if k in ["Name", "Exec"]: g[k] = v
      kept[name] = g
  some(kept)

type ArgumentsResult = tuple[arguments: seq[string], urls, usable: bool]

proc hasFieldCode(word: string, letters: set[char]): bool =
  for i in 0 ..< word.len - 1:
    if word[i] == '%' and word[i + 1] in letters: return true

proc execArguments(execLine: string): ArgumentsResult =
  ## The arguments of an Exec line without its program and field codes. `urls` says
  ## whether the line takes URLs (%u or %U), `usable` whether it was usable at all.
  if not isClean(execLine): return
  var words: seq[string]
  try:
    words = shlexSplit(execLine)
  except ValueError:
    return
  if words.len == 0 or extractFilename(words[0]) == "env": return
  var arguments: seq[string]
  var urls = false
  for word in words[1 .. ^1]:
    let plain = word.replace("%%", "")
    urls = urls or hasFieldCode(plain, {'u', 'U'})
    if not hasFieldCode(plain, {'a'..'z', 'A'..'Z'}):
      arguments.add word.replace("%%", "%")
  if arguments.len > MaxActionArguments:
    return (@[], urls, false)
  for a in arguments:
    if a.runeLen > 200: return (@[], urls, false)
  (arguments, urls, true)

proc get(group: OrderedTable[string, string], key: string): string =
  group.getOrDefault(key, "")

proc metadataFromGroups*(groups: Groups): DesktopMetadata =
  let entry = groups.getOrDefault("Desktop Entry")
  let notify = pyStrip(entry.get("StartupNotify")).toLowerAscii
  let wmClass = pyStrip(entry.get("StartupWMClass"))
  for actionId in items(entry.get("Actions"), some(csIdentifier), MaxActions):
    let group = groups.getOrDefault("Desktop Action " & actionId)
    let name = text(group.get("Name"), 100)
    let parsed = execArguments(group.get("Exec"))
    if name.len > 0 and parsed.usable:
      result.actions.add DesktopAction(id: actionId, name: name, arguments: parsed.arguments)
  result.categories = items(entry.get("Categories"), some(csList), 12)
  result.mimeTypes = items(entry.get("MimeType"), some(csList), 64)
  result.keywords = items(entry.get("Keywords"), none(Charset), 20)
  result.comment = text(entry.get("Comment"), 200)
  result.wmClass = if wmClass.fits(csWmClass): wmClass else: ""
  if notify == "true": result.startupNotify = some(true)
  elif notify == "false": result.startupNotify = some(false)
  result.terminal = pyStrip(entry.get("Terminal")).toLowerAscii == "true"
  result.urls = execArguments(entry.get("Exec")).urls

proc validGroups*(data: JsonNode): Option[Groups] =
  ## Saved groups with the shape parseGroups gives, or none for anything else.
  if data == nil or data.kind != JObject or data.len > MaxActions + 1:
    return none(Groups)
  var groups: Groups
  for name, group in data:
    if group.kind != JObject or group.len > EntryKeys.len: return none(Groups)
    var g = initOrderedTable[string, string]()
    for k, v in group:
      if v.kind != JString: return none(Groups)
      g[k] = v.getStr
    groups[name] = g
  some(groups)

proc groupsJson*(groups: Groups): JsonNode =
  ## The groups as a JSON object, the shape `validGroups` reads back.
  result = newJObject()
  for name, group in groups:
    let g = newJObject()
    for k, v in group: g[k] = %v
    result[name] = g

# --- extraction ---------------------------------------------------------------------------

proc cSyscall(number: clong): clong {.importc: "syscall", header: "<unistd.h>", varargs.}

proc cExit(code: cint) {.importc: "_exit", header: "<unistd.h>", noreturn.}

proc runExtract(path, pattern, directory: string,
                environment: openArray[(string, string)]) =
  ## Runs `<path> --appimage-extract <pattern>` in `directory`, in its own session with
  ## no input or output, and kills the whole group when it takes too long.
  var vars: seq[string]
  for (k, v) in environment:
    if k notin RuntimeVariables: vars.add k & "=" & v
  let argv = allocCStringArray([path, "--appimage-extract", pattern])
  let envp = allocCStringArray(vars)
  let cpath = path.cstring
  let cdir = directory.cstring
  let devnull = "/dev/null".cstring
  defer:
    deallocCStringArray(argv)
    deallocCStringArray(envp)
  let pid = fork()
  if pid < 0: raiseOSError(osLastError(), path)
  if pid == 0:
    # Child: only system calls from here to exec.
    discard setsid()
    if chdir(cdir) != 0: cExit(126)
    let nullFd = posix.open(devnull, O_RDWR)
    if nullFd < 0: cExit(126)
    for fd in 0 .. 2: discard dup2(nullFd, fd.cint)
    if cSyscall(436, 3, cuint.high, 0) != 0:
      for fd in 3 .. 1023: discard posix.close(fd.cint)
    discard execve(cpath, argv, envp)
    cExit(127)
  let deadline = epochTime() + extractSeconds
  var status: cint
  while true:
    let r = waitpid(pid, status, WNOHANG)
    if r == pid: return
    if r < 0 and errno != EINTR: raiseOSError(osLastError(), path)
    if epochTime() >= deadline:
      discard kill(-pid, SIGKILL)
      discard kill(pid, SIGKILL)
      discard waitpid(pid, status, 0)
      raise newException(ExtractError, "The AppImage runtime did not finish.")
    sleep(5)

proc resolved(path: string): string =
  expandFilename(path)

proc readBytes(root, relative: string, limit: int): Option[string] =
  ## Reads a regular file of at most `limit` bytes strictly inside the extracted tree.
  let target = root / relative
  try:
    if getFileInfo(target, followSymlink = false).kind != pcFile: return none(string)
    # A folder on the way may itself be a link out of the tree.
    let base = resolved(root)
    let real = resolved(target)
    if real != base and not real.startsWith(base & "/"): return none(string)
    let source = open(target, fmRead)
    defer: source.close()
    var data = newString(limit + 1)
    let n = source.readBuffer(addr data[0], limit + 1)
    if n > limit: return none(string)
    data.setLen n
    some(data)
  except OSError, IOError:
    none(string)

proc readRegular(root, relative: string): Option[string] =
  ## Reads a small regular text file strictly inside the extracted tree.
  let data = readBytes(root, relative, MaxDesktopBytes)
  if data.isSome and validateUtf8(data.get) == -1: data else: none(string)

proc normPath(path: string): string =
  ## Python's `os.path.normpath` for a relative path.
  var parts: seq[string]
  for p in path.split('/'):
    if p == "" or p == ".": continue
    if p == ".." and parts.len > 0 and parts[^1] != "..": discard parts.pop()
    else: parts.add p
  if parts.len == 0: "." else: parts.join("/")

proc leavesTree(relative: string): bool =
  ## An empty, `.`, `..` or `../x` path does not point inside the tree.
  relative == "." or relative == ".." or relative.startsWith("../") or relative.len == 0

proc simplify(text: string): string =
  for c in text.toLowerAscii:
    if c in {'a'..'z', '0'..'9'}: result.add c

proc matches(app: App, name: string): bool =
  let simple = simplify(name.toLowerAscii.dup(removeSuffix(".desktop")))
  for item in [app.assetStem, app.name]:
    let needle = simplify(item)
    if needle.len > 0 and needle in simple: return true

proc desktopNames(root: string): seq[string] =
  if dirExists(root):
    for _, p in walkDir(root, relative = true):
      if p.endsWith(".desktop"): result.add p

proc extractDesktopGroups*(path: string, app: App,
                           environment: openArray[(string, string)]): Option[Groups] =
  ## Reads the known parts of the .desktop file an AppImage carries, or none if unavailable.
  ##
  ## Runs the file's own type 2 runtime to extract only its .desktop file into a temporary
  ## directory. Call it only for an AppImage that has been verified and is owned by AppGlider.
  var directory = ""
  try:
    directory = createTempDir("appglider-desktop-", "")
    runExtract(path, "*.desktop", directory, environment)
    let root = directory / "squashfs-root"
    var names = desktopNames(root)
    names.sort(proc (a, b: string): int =
      let (ma, mb) = (matches(app, a), matches(app, b))
      if ma != mb: (if ma: -1 else: 1) else: cmp(a, b))
    if names.len == 0: return none(Groups)
    var relative = names[0]
    if symlinkExists(root / relative):
      let link = expandSymlink(root / relative)
      if link.len > 0 and link[0] == '/': return none(Groups)
      relative = normPath(link)
      if leavesTree(relative): return none(Groups)
      runExtract(path, relative, directory, environment)
    let body = readRegular(root, relative)
    if body.isSome: keepKnown(parseGroups(body.get)) else: none(Groups)
  except OSError, IOError, ValueError, ExtractError:
    none(Groups)
  finally:
    if directory.len > 0:
      try: removeDir(directory)
      except OSError: discard

proc isIconName(value: string): bool =
  ## A bare icon name; a path or an odd name is not looked up.
  value notin ["", ".", ".."] and value.fits(csIconName)

proc identityInTree*(root: string, desktop: Option[string], fetch: FetchProc,
                     needEntry = false): Option[AppImageIdentity] =
  ## Name, version and icon from the files of an AppImage extracted under `root`.
  ##
  ## `fetch` extracts one path relative to `root` and returns where it ended up after links
  ## that stay inside the tree, or none. With `needEntry`, none is returned when `desktop`
  ## cannot be read; otherwise whatever cannot be read is left empty.
  var body = none(string)
  if desktop.isSome:
    let found = fetch(desktop.get)
    if found.isSome: body = readRegular(root, found.get)
  if body.isNone and needEntry: return none(AppImageIdentity)
  var entry = initOrderedTable[string, string]()
  if body.isSome and body.get.len > 0:
    entry = parseGroups(body.get).getOrDefault("Desktop Entry")
  var identity = AppImageIdentity(name: text(entry.get("Name"), 128),
                                  version: text(entry.get("X-AppImage-Version"), 128))
  let iconName = pyStrip(entry.get("Icon"))
  var candidates: seq[string]
  if isIconName(iconName): candidates = @[iconName & ".png", iconName & ".svg"]
  candidates.add ".DirIcon"
  for relative in candidates:
    let file = fetch(normPath(relative))
    if file.isSome:
      let data = readBytes(root, file.get, MaxIconFile)
      if data.isSome and data.get.len > 0:
        identity.icon = data
        break
  some(identity)

proc extractFile(path, root, directory: string, environment: openArray[(string, string)],
                 relative: string): Option[string] =
  ## Extracts one named file, following a chain of links that stays inside the tree.
  runExtract(path, relative, directory, environment)
  var current = relative
  var seen = @[current]
  for _ in 0 ..< MaxLinkHops:
    let found = root / current
    if not symlinkExists(found):
      return if fileExists(found): some(current) else: none(string)
    let link = expandSymlink(found)
    if link.len > 0 and link[0] == '/': return none(string)
    let parent = parentDir(current)
    let target = normPath(if parent.len == 0: link else: parent & "/" & link)
    if leavesTree(target) or target in seen: return none(string)
    seen.add target
    runExtract(path, target, directory, environment)
    current = target
  none(string)

proc readIdentity*(path: string, environment: openArray[(string, string)]): AppImageIdentity =
  ## Reads the name, `X-AppImage-Version` and icon from the AppImage's own files.
  ##
  ## Runs the file's type 2 runtime as `--appimage-extract <name>` for one file at a time in
  ## a temporary directory, like `extractDesktopGroups`. Call it only on a file that passed
  ## `checkAppImage` and is executable. Whatever cannot be read is left empty.
  var directory = ""
  let env = @environment  # copied so the fetch closure may hold it
  try:
    directory = createTempDir("appglider-identity-", "")
    runExtract(path, "*.desktop", directory, env)
    let root = directory / "squashfs-root"
    var names = desktopNames(root)
    names.sort()
    let found = identityInTree(
      root, if names.len > 0: some(names[0]) else: none(string),
      proc (relative: string): Option[string] =
        extractFile(path, root, directory, env, relative))
    if found.isSome: found.get else: AppImageIdentity()
  except OSError, IOError, ValueError, ExtractError:
    AppImageIdentity()
  finally:
    if directory.len > 0:
      try: removeDir(directory)
      except OSError: discard
