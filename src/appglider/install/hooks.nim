## Commands the user chose to run before and after AppGlider installs an app.

import std/[deques, options, os, posix, strtabs, strutils, unicode]
import ../core/[cancel, catalog, shlex]
import ./[appimage, subprocess]

const
  BeforeTimeout* = 600.0
  AfterTimeout* = 120.0
  PollSeconds* = 0.1
  OutputLines* = 20
  OutputBytes* = 4096
  LastLineLimit = 300

type
  InstallCommands* = object
    before*: string  ## a command line run before an install is activated; empty = off
    after*: string   ## a command line run once it is active; empty = off

  InstallCommandFailed* = object of ValueError
    ## The before-install command did not succeed, so the install was stopped.

  ProgressCallback* = proc(message: string, done, total: int) {.closure.}

  OutputCollector = object
    tail: Deque[string]
    current: string
    lineTruncated: bool

proc firstRunes(s: string, limit: int): string =
  let runes = toRunes(s)
  if runes.len <= limit:
    return s
  $runes[0 ..< limit]

proc lastRunes(s: string, limit: int): string =
  let runes = toRunes(s)
  if runes.len <= limit:
    return s
  $runes[runes.len - limit .. ^1]

proc initCollector(): OutputCollector =
  OutputCollector(tail: initDeque[string]())

proc pushLine(c: var OutputCollector, rawLine: string) =
  let decoded = decodeUtf8Replace(rawLine)
  let trimmed = unicode.strip(decoded, leading = false, trailing = true)
  let bounded = firstRunes(trimmed, OutputBytes)
  if c.tail.len >= OutputLines:
    discard c.tail.popFirst()
  c.tail.addLast(bounded)

proc feed(c: var OutputCollector, data: openArray[char]) =
  const maxRawLine = OutputBytes * 4 + 16
  for ch in data:
    if ch == '\n':
      c.pushLine(c.current)
      c.current.setLen(0)
      c.lineTruncated = false
    elif not c.lineTruncated:
      if c.current.len < maxRawLine:
        c.current.add(ch)
      else:
        c.lineTruncated = true

proc finish(c: var OutputCollector) =
  if c.current.len > 0:
    c.pushLine(c.current)
    c.current.setLen(0)
    c.lineTruncated = false

proc lastLine(c: OutputCollector): string =
  for i in countdown(c.tail.len - 1, 0):
    let stripped = unicode.strip(c.tail[i])
    if stripped.len > 0:
      return lastRunes(stripped, LastLineLimit)
  ""

proc commandProblem*(text: string): string =
  ## Why this command line cannot be run, or "" when it is empty or fine.
  var words: seq[string]
  try:
    words = shlexSplit(text)
  except ValueError:
    return "Check the quotes in the command."
  if words.len == 0:
    return ""
  let program = words[0]
  let found =
    if '/' in program:
      let path = expandHome(program)
      fileExists(path) and posix.access(path.cstring, X_OK) == 0
    else:
      whichProgram(program).len > 0
  if found: "" else: program & " was not found."

proc commandArguments*(text: string, file: string): seq[string] =
  ## Parses `text` with POSIX shell rules, expands `~` on path programs, and replaces
  ## `{file}` or appends `file` when `{file}` is absent.
  var words = shlexSplit(text)
  if words.len == 0:
    raise newException(ValueError, "The command is empty.")
  if '/' in words[0]:
    words[0] = expandHome(words[0])
  var hasPlaceholder = false
  for word in words:
    if "{file}" in word:
      hasPlaceholder = true
      break
  if hasPlaceholder:
    result = newSeqOfCap[string](words.len)
    for word in words:
      result.add(word.replace("{file}", file))
  else:
    result = words
    result.add(file)

proc resolveProgram(program: string, env: StringTableRef): tuple[path: string, err: cint] =
  if '/' in program:
    return (program, cint(0))
  let pathVal =
    if "PATH" in env: some(env["PATH"])
    else: none(string)
  let found = whichProgram(program, pathVal)
  if found.len > 0:
    return (found, cint(0))
  # Check if a matching file existed without execute permission so we report EACCES.
  let searchPath = if pathVal.isSome: pathVal.get else: "/bin:/usr/bin"
  if searchPath.len > 0:
    for rawDir in searchPath.split(':'):
      let dir = if rawDir.len == 0: "." else: rawDir
      let candidate = dir / program
      if fileExists(candidate):
        return ("", EACCES)
  ("", ENOENT)

proc executeCommand(
    text: string,
    file: string,
    stage: string,
    app: App,
    version: string,
    oldVersion: string,
    cancel: CancelToken,
    timeout: float,
): tuple[reason, line: string] =
  ## Runs one command in a new session/process group. Returns (error or "", last line).
  var arguments: seq[string]
  try:
    arguments = commandArguments(text, file)
  except ValueError as err:
    return ("couldn't start (" & err.msg & ")", "")

  let environment = cleanEnvironment()
  environment["APPGLIDER_STAGE"] = stage
  environment["APPGLIDER_FILE"] = file
  environment["APPGLIDER_APP"] = app.name
  environment["APPGLIDER_APP_ID"] = app.id
  environment["APPGLIDER_VERSION"] = version
  environment["APPGLIDER_OLD_VERSION"] = oldVersion

  let (exePath, resolveErr) = resolveProgram(arguments[0], environment)
  if resolveErr != 0:
    return ("couldn't start (" & osErrorMsg(OSErrorCode(resolveErr)).strip() & ")", "")

  let cwd =
    if parentDir(file).len > 0: parentDir(file)
    else: "."

  var envSeq = newSeqOfCap[(string, string)](environment.len)
  for k, v in environment.pairs:
    envSeq.add((k, v))
  arguments[0] = exePath

  var child: Started
  try:
    child = start(ProcSpec(
      argv: arguments,
      env: envSeq,
      cwd: cwd,
      output: omCapture,
      mergeStderr: true,
      newSession: true,
    ))
  except OSError as err:
    let detail =
      if err.errorCode != 0: osErrorMsg(OSErrorCode(err.errorCode)).strip()
      else: err.msg.strip()
    return ("couldn't start (" & detail & ")", "")

  var collector = initCollector()
  let res = child.wait(
    timeout,
    cancel,
    proc (data: openArray[char]) =
      collector.feed(data),
  )
  collector.finish()
  if res.cancelled:
    raise newException(Cancelled, "Cancelled.")
  if res.timedOut:
    return ("timed out", collector.lastLine())
  if res.exitCode == 0:
    return ("", collector.lastLine())
  ("exit code " & $res.exitCode, collector.lastLine())

proc runBefore*(
    commands: InstallCommands,
    app: App,
    file: string,
    version: string,
    oldVersion: string,
    cancel: CancelToken,
    progress: ProgressCallback,
    kept: string,
    timeout = BeforeTimeout,
) =
  ## Runs the before-install command; raises `InstallCommandFailed` to stop the install.
  ## `kept` ends the message: what stays as it was.
  if commands.before.strip().len == 0:
    return
  if progress != nil:
    progress("Checking " & app.name & " with your before-install command…", 0, 0)
  let (reason, line) = executeCommand(
    commands.before, file, "before", app, version, oldVersion, cancel, timeout
  )
  if reason.len == 0:
    return
  let shown =
    if version.len > 0 and version[0] in {'0'..'9'}:
      app.name & " v" & version
    else:
      (app.name & " " & version).strip()
  let detail = if line.len > 0: " " & line else: ""
  raise newException(
    InstallCommandFailed,
    "The before-install command failed for " & shown & ": " & reason & "." & detail & " " & kept,
  )

proc runAfter*(
    commands: InstallCommands,
    app: App,
    file: string,
    version: string,
    oldVersion: string,
    cancel: CancelToken,
    progress: ProgressCallback,
    timeout = AfterTimeout,
): string =
  ## Runs the after-install command. Returns a warning for the user, or "" when it went well.
  if commands.after.strip().len == 0:
    return ""
  if progress != nil:
    progress("Running your after-install command…", 0, 0)
  var reason, line: string
  try:
    (reason, line) = executeCommand(
      commands.after, file, "after", app, version, oldVersion, cancel, timeout
    )
  except Cancelled:
    return "The after-install command was cancelled for " & app.name & "."
  if reason.len == 0:
    return ""
  let detail = if line.len > 0: " " & line else: ""
  "The after-install command failed for " & app.name & ": " & reason & "." & detail
