## Commands the user chose to run before and after AppGlider installs an app.

import std/[deques, monotimes, options, os, posix, strtabs, strutils, times, unicode]
import ../core/[cancel, catalog, shlex]
import ./appimage

const
  BeforeTimeout* = 600.0
  AfterTimeout* = 120.0
  PollSeconds* = 0.1
  OutputLines* = 20
  OutputBytes* = 4096
  DrainAfterExitMs = 1000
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

var
  c_O_CLOEXEC {.importc: "O_CLOEXEC", header: "<fcntl.h>".}: cint
  c_F_DUPFD_CLOEXEC {.importc: "F_DUPFD_CLOEXEC", header: "<fcntl.h>".}: cint

proc c_exit(status: cint) {.importc: "_exit", header: "<unistd.h>", noreturn.}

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

proc makeCloexecPipe(fds: var array[0..1, cint]): bool =
  if posix.pipe(fds) != 0:
    return false
  if posix.fcntl(fds[0], F_SETFD, FD_CLOEXEC) != 0 or
      posix.fcntl(fds[1], F_SETFD, FD_CLOEXEC) != 0:
    discard posix.close(fds[0])
    discard posix.close(fds[1])
    return false
  true

proc moveAboveStdio(fd: var cint): bool =
  if fd > 2:
    return true
  let moved = posix.fcntl(fd, c_F_DUPFD_CLOEXEC, cint(3))
  if moved < 0:
    return false
  discard posix.close(fd)
  fd = moved
  true

proc writeExecError(fd: cint, err: cint) {.inline.} =
  var code = err
  discard posix.write(fd, addr code, sizeof(code))

proc readExecError(fd: cint): cint =
  var code: cint = 0
  var got = 0
  let p = cast[ptr UncheckedArray[byte]](addr code)
  while got < sizeof(code):
    let n = posix.read(fd, addr p[got], sizeof(code) - got)
    if n < 0:
      if errno == EINTR:
        continue
      break
    if n == 0:
      break
    got += n
  if got == sizeof(code): code else: cint(0)

proc reapBlocking(pid: Pid, status: var cint) =
  while true:
    let w = posix.waitpid(pid, status, 0)
    if w < 0 and errno == EINTR:
      continue
    break

proc killGroup(pid: Pid, alreadyReaped: var bool, status: var cint) =
  ## Kills the whole process group at once (as Python's `_kill_group`) and reaps `pid`.
  discard posix.killpg(pid, SIGKILL)
  discard posix.kill(pid, SIGKILL)
  if not alreadyReaped:
    reapBlocking(pid, status)
    alreadyReaped = true

proc drainPipeNonBlocking(fd: cint, collector: var OutputCollector): bool =
  ## Reads all currently available data from non-blocking `fd`.
  ## Returns true while the pipe may still produce more data, false on EOF or error.
  var buf: array[4096, char]
  while true:
    let n = posix.read(fd, addr buf[0], buf.len)
    if n > 0:
      collector.feed(buf.toOpenArray(0, n - 1))
    elif n == 0:
      return false
    else:
      if errno == EINTR:
        continue
      if errno == EAGAIN or errno == EWOULDBLOCK:
        return true
      return false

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

  var outPipe: array[0..1, cint]
  if not makeCloexecPipe(outPipe):
    return ("couldn't start (" & osErrorMsg(osLastError()).strip() & ")", "")
  var errPipe: array[0..1, cint]
  if not makeCloexecPipe(errPipe):
    discard posix.close(outPipe[0])
    discard posix.close(outPipe[1])
    return ("couldn't start (" & osErrorMsg(osLastError()).strip() & ")", "")
  var devNullFd = posix.open("/dev/null", O_RDONLY or c_O_CLOEXEC)
  if devNullFd < 0:
    let errMsg = osErrorMsg(osLastError()).strip()
    discard posix.close(outPipe[0])
    discard posix.close(outPipe[1])
    discard posix.close(errPipe[0])
    discard posix.close(errPipe[1])
    return ("couldn't start (" & errMsg & ")", "")

  if not moveAboveStdio(devNullFd) or
      not moveAboveStdio(outPipe[1]) or
      not moveAboveStdio(errPipe[1]):
    let errMsg = osErrorMsg(osLastError()).strip()
    discard posix.close(devNullFd)
    discard posix.close(outPipe[0])
    discard posix.close(outPipe[1])
    discard posix.close(errPipe[0])
    discard posix.close(errPipe[1])
    return ("couldn't start (" & errMsg & ")", "")

  var envEntries = newSeqOfCap[string](environment.len)
  for k, v in environment.pairs:
    envEntries.add(k & "=" & v)
  let argv = allocCStringArray(arguments)
  let envp = allocCStringArray(envEntries)
  let exeCstr = exePath.cstring
  let cwdCstr = cwd.cstring

  let pid = posix.fork()
  if pid == 0:
    # Child: only async-signal-safe POSIX calls until execve/_exit.
    discard posix.close(outPipe[0])
    discard posix.close(errPipe[0])
    if posix.setsid() < 0:
      writeExecError(errPipe[1], errno)
      c_exit(127)
    if posix.dup2(devNullFd, 0) < 0:
      writeExecError(errPipe[1], errno)
      c_exit(127)
    if posix.dup2(outPipe[1], 1) < 0 or posix.dup2(outPipe[1], 2) < 0:
      writeExecError(errPipe[1], errno)
      c_exit(127)
    discard posix.close(devNullFd)
    discard posix.close(outPipe[1])
    if posix.chdir(cwdCstr) != 0:
      writeExecError(errPipe[1], errno)
      c_exit(127)
    discard posix.execve(exeCstr, argv, envp)
    writeExecError(errPipe[1], errno)
    c_exit(127)

  # Parent
  deallocCStringArray(argv)
  deallocCStringArray(envp)
  discard posix.close(devNullFd)
  discard posix.close(outPipe[1])
  discard posix.close(errPipe[1])

  if pid < 0:
    let errMsg = osErrorMsg(osLastError()).strip()
    discard posix.close(outPipe[0])
    discard posix.close(errPipe[0])
    return ("couldn't start (" & errMsg & ")", "")

  let execErrno = readExecError(errPipe[0])
  discard posix.close(errPipe[0])
  if execErrno != 0:
    var dummyStatus: cint = 0
    reapBlocking(pid, dummyStatus)
    discard posix.close(outPipe[0])
    return ("couldn't start (" & osErrorMsg(OSErrorCode(execErrno)).strip() & ")", "")

  let curFlags = posix.fcntl(outPipe[0], F_GETFL, 0)
  if curFlags >= 0:
    discard posix.fcntl(outPipe[0], F_SETFL, curFlags or O_NONBLOCK)

  var
    collector = initCollector()
    pipeOpen = true
    reaped = false
    status: cint = 0
    timedOut = false
    cancelled = false
  let
    pollMs = max(1, int(PollSeconds * 1000.0))
    deadline = getMonoTime() + initDuration(nanoseconds = int64(timeout * 1e9))

  try:
    while not reaped:
      if cancel.isCancelled:
        cancelled = true
        killGroup(pid, reaped, status)
        break
      let now = getMonoTime()
      if now >= deadline:
        timedOut = true
        killGroup(pid, reaped, status)
        break
      let w = posix.waitpid(pid, status, WNOHANG)
      if w == pid:
        reaped = true
        break
      elif w < 0:
        if errno == EINTR:
          continue
        reaped = true
        break
      let leftMs = int(inMilliseconds(deadline - now))
      let stepMs = cint(max(1, min(pollMs, if leftMs > 0: leftMs else: 1)))
      if pipeOpen:
        var pfd = TPollfd(fd: outPipe[0], events: POLLIN, revents: 0)
        let r = posix.poll(addr pfd, Tnfds(1), stepMs)
        if r > 0:
          if not drainPipeNonBlocking(outPipe[0], collector):
            pipeOpen = false
      else:
        discard posix.poll(nil, Tnfds(0), stepMs)

    if pipeOpen:
      if timedOut or cancelled:
        discard drainPipeNonBlocking(outPipe[0], collector)
      else:
        let drainDeadline = getMonoTime() + initDuration(milliseconds = DrainAfterExitMs)
        while pipeOpen:
          if not drainPipeNonBlocking(outPipe[0], collector):
            pipeOpen = false
            break
          let leftMs = int(inMilliseconds(drainDeadline - getMonoTime()))
          if leftMs <= 0:
            break
          var pfd = TPollfd(fd: outPipe[0], events: POLLIN, revents: 0)
          let r = posix.poll(addr pfd, Tnfds(1), cint(min(50, leftMs)))
          if r < 0 and errno != EINTR:
            break
          if r > 0:
            if not drainPipeNonBlocking(outPipe[0], collector):
              pipeOpen = false
              break
  except CatchableError, Defect:
    if not reaped:
      killGroup(pid, reaped, status)
    raise
  finally:
    discard posix.close(outPipe[0])

  collector.finish()
  if cancelled:
    raise newException(Cancelled, "Cancelled.")
  if timedOut:
    return ("timed out", collector.lastLine())

  let returnCode =
    if WIFEXITED(status): int(WEXITSTATUS(status))
    elif WIFSIGNALED(status): -int(WTERMSIG(status))
    else: -1

  if returnCode == 0:
    return ("", collector.lastLine())
  ("exit code " & $returnCode, collector.lastLine())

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
