## Shared POSIX child-process launcher and waiter.
##
## Every child process started by AppGlider uses one async-signal-safe fork/execve setup:
## `pipe2(O_CLOEXEC)`, child-bound descriptors moved above stdio before fork,
## `close_range` (with a `sysconf(_SC_OPEN_MAX)` fallback) for inherited descriptors,
## an exec-error pipe, and monotonic timeouts with process-group kills.

import std/[monotimes, os, posix, times]
import ../core/cancel

const
  SysPidfdOpen = clong(434)
  SysCloseRange = clong(436)
  PollStepMs = 30
  DrainAfterExitMs = 1000
  MaxDrainBytes = 64 * 1024
  MaxFallbackOpenFd = 1_048_576'i64
  DefaultFallbackOpenFd = 1024'i64
  MaxTimeoutSeconds = 1e9

type
  OutputMode* = enum
    omNull         ## stdout+stderr -> /dev/null
    omAppendFile   ## stdout+stderr appended to `logPath` (O_APPEND|O_CREAT, 0o666 before umask)
    omCapture      ## stdout (and stderr when `mergeStderr`) delivered to `onOutput`

  ProcSpec* = object
    argv*: seq[string]                 ## argv[0] is the program path (no PATH search)
    env*: seq[(string, string)]        ## the full environment; the caller builds it
    cwd*: string                       ## "" = inherit
    output*: OutputMode
    logPath*: string
    mergeStderr*: bool                 ## omCapture: stderr goes to the same pipe (else /dev/null)
    newSession*: bool                  ## setsid() so killGroup reaches grandchildren

  Started* = object
    pid*: Pid
    outFd*: cint                       ## read end for omCapture, else -1 (O_NONBLOCK, O_CLOEXEC)

  RunResult* = object
    exitCode*: int                     ## WEXITSTATUS, or -signal when killed by a signal
    timedOut*, cancelled*: bool

when defined(appgliderTesting):
  var
    forceNoCloseRange* = false
    forceNoPidfd* = false

var
  c_O_CLOEXEC {.importc: "O_CLOEXEC", header: "<fcntl.h>".}: cint
  c_F_DUPFD_CLOEXEC {.importc: "F_DUPFD_CLOEXEC", header: "<fcntl.h>".}: cint

proc c_pipe2(fds: ptr cint, flags: cint): cint {.importc: "pipe2", header: "<unistd.h>".}
proc c_syscall(number: clong): clong {.importc: "syscall", header: "<unistd.h>", varargs.}
proc c_exit(code: cint) {.importc: "_exit", header: "<unistd.h>", noreturn.}

proc closeFd(fd: var cint) {.inline.} =
  if fd >= 0:
    discard posix.close(fd)
    fd = -1

proc makeCloexecPipe(fds: var array[0..1, cint]): bool =
  if c_pipe2(addr fds[0], c_O_CLOEXEC) != 0:
    fds = [cint(-1), cint(-1)]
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

proc dup2Retry(src, dst: cint): cint {.inline.} =
  while true:
    let r = posix.dup2(src, dst)
    if r < 0 and errno == EINTR:
      continue
    return r

proc writeExecError(fd: cint, err: cint) {.inline.} =
  var code = err
  let p = cast[ptr UncheckedArray[byte]](addr code)
  var off = 0
  while off < sizeof(code):
    let n = posix.write(fd, addr p[off], sizeof(code) - off)
    if n < 0:
      if errno == EINTR:
        continue
      break
    if n == 0:
      break
    off += n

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

proc openFdLimit(): int64 =
  let raw = posix.sysconf(SC_OPEN_MAX)
  if raw <= 0:
    DefaultFallbackOpenFd
  else:
    min(int64(raw), MaxFallbackOpenFd)

proc openPidfd(pid: Pid): cint =
  when defined(appgliderTesting):
    if forceNoPidfd:
      return -1
  let fd = c_syscall(SysPidfdOpen, pid, cuint(0))
  if fd < 0: cint(-1) else: cint(fd)

proc killGroup*(pid: Pid) =
  ## Sends SIGKILL to the process group led by `pid` and to `pid` itself.
  if pid <= 0:
    return
  discard posix.killpg(pid, SIGKILL)
  discard posix.kill(pid, SIGKILL)

proc start*(spec: ProcSpec): Started =
  ## Starts a child process via `fork` + `execve`.
  ## Raises `OSError` carrying the child's exec/chdir/setsid errno after reaping the
  ## failed child; never returns a pid whose exec failed.
  if spec.argv.len == 0:
    raiseOSError(OSErrorCode(EINVAL), "")

  var errPipe: array[0..1, cint] = [cint(-1), cint(-1)]
  var outPipe: array[0..1, cint] = [cint(-1), cint(-1)]
  var devNullRead: cint = -1
  var devNullWrite: cint = -1
  var logFd: cint = -1
  var startedOk = false

  defer:
    closeFd(errPipe[0])
    closeFd(errPipe[1])
    closeFd(devNullRead)
    closeFd(devNullWrite)
    closeFd(logFd)
    closeFd(outPipe[1])
    if not startedOk:
      closeFd(outPipe[0])

  if not makeCloexecPipe(errPipe):
    raiseOSError(osLastError(), spec.argv[0])

  devNullRead = posix.open("/dev/null", O_RDONLY or c_O_CLOEXEC)
  if devNullRead < 0:
    raiseOSError(osLastError(), spec.argv[0])

  case spec.output
  of omNull:
    devNullWrite = posix.open("/dev/null", O_WRONLY or c_O_CLOEXEC)
    if devNullWrite < 0:
      raiseOSError(osLastError(), spec.argv[0])
  of omAppendFile:
    logFd = posix.open(
      spec.logPath.cstring,
      O_WRONLY or O_CREAT or O_APPEND or c_O_CLOEXEC,
      Mode(0o666),
    )
    if logFd < 0:
      raiseOSError(osLastError(), spec.logPath)
  of omCapture:
    if not makeCloexecPipe(outPipe):
      raiseOSError(osLastError(), spec.argv[0])
    if not spec.mergeStderr:
      devNullWrite = posix.open("/dev/null", O_WRONLY or c_O_CLOEXEC)
      if devNullWrite < 0:
        raiseOSError(osLastError(), spec.argv[0])

  if not moveAboveStdio(errPipe[1]) or
      not moveAboveStdio(devNullRead) or
      (devNullWrite >= 0 and not moveAboveStdio(devNullWrite)) or
      (logFd >= 0 and not moveAboveStdio(logFd)) or
      (outPipe[1] >= 0 and not moveAboveStdio(outPipe[1])):
    raiseOSError(osLastError(), spec.argv[0])

  let outTargetFd =
    case spec.output
    of omNull: devNullWrite
    of omAppendFile: logFd
    of omCapture: outPipe[1]
  let errTargetFd =
    case spec.output
    of omNull: devNullWrite
    of omAppendFile: logFd
    of omCapture:
      if spec.mergeStderr: outPipe[1] else: devNullWrite

  var envEntries = newSeqOfCap[string](spec.env.len)
  for (k, v) in spec.env:
    envEntries.add(k & "=" & v)

  let argv = allocCStringArray(spec.argv)
  let envp = allocCStringArray(envEntries)
  defer:
    deallocCStringArray(argv)
    deallocCStringArray(envp)

  let progCstr = spec.argv[0].cstring
  let hasCwd = spec.cwd.len > 0
  let cwdCstr = if hasCwd: spec.cwd.cstring else: nil
  let newSession = spec.newSession
  let errWriteFd = errPipe[1]
  let inTargetFd = devNullRead
  let maxFd = openFdLimit()
  let skipCloseRange =
    when defined(appgliderTesting): forceNoCloseRange
    else: false

  let pid = posix.fork()
  if pid < 0:
    raiseOSError(osLastError(), spec.argv[0])

  if pid == 0:
    # Child: async-signal-safe system calls only, no allocations, until execve/_exit.
    if newSession:
      if posix.setsid() < 0:
        writeExecError(errWriteFd, errno)
        c_exit(127)
    if hasCwd:
      if posix.chdir(cwdCstr) != 0:
        writeExecError(errWriteFd, errno)
        c_exit(127)
    if dup2Retry(inTargetFd, STDIN_FILENO) < 0 or
        dup2Retry(outTargetFd, STDOUT_FILENO) < 0 or
        dup2Retry(errTargetFd, STDERR_FILENO) < 0:
      writeExecError(errWriteFd, errno)
      c_exit(127)

    var closeRangeFailed = skipCloseRange
    if not closeRangeFailed and errWriteFd > 3:
      if c_syscall(SysCloseRange, cuint(3), cuint(errWriteFd - 1), cuint(0)) != 0:
        closeRangeFailed = true
    if not closeRangeFailed and cuint(errWriteFd) < high(cuint):
      if c_syscall(SysCloseRange, cuint(errWriteFd) + 1'u32, high(cuint), cuint(0)) != 0:
        closeRangeFailed = true
    if closeRangeFailed:
      var fd = 3'i64
      while fd < maxFd:
        if cint(fd) != errWriteFd:
          discard posix.close(cint(fd))
        inc fd

    discard posix.execve(progCstr, argv, envp)
    writeExecError(errWriteFd, errno)
    c_exit(127)

  # Parent: close child-side descriptors before waiting on the exec-error pipe.
  closeFd(errPipe[1])
  closeFd(devNullRead)
  closeFd(devNullWrite)
  closeFd(logFd)
  closeFd(outPipe[1])

  let execErr = readExecError(errPipe[0])
  closeFd(errPipe[0])
  if execErr != 0:
    var status: cint = 0
    reapBlocking(pid, status)
    raiseOSError(OSErrorCode(execErr), spec.argv[0])

  if spec.output == omCapture:
    let flags = posix.fcntl(outPipe[0], F_GETFL, 0)
    if flags >= 0:
      discard posix.fcntl(outPipe[0], F_SETFL, flags or O_NONBLOCK)

  startedOk = true
  Started(pid: pid, outFd: outPipe[0])

proc drainNonBlocking(fd: cint, onOutput: proc (data: openArray[char]) {.closure.}): bool =
  ## Reads available bytes from non-blocking `fd`; returns true while open. At most
  ## `MaxDrainBytes` are read per call, so a child that writes without pause cannot keep
  ## the caller from checking its deadline and cancel token.
  var buf: array[4096, char]
  var total = 0
  while total < MaxDrainBytes:
    let n = posix.read(fd, addr buf[0], buf.len)
    if n > 0:
      total += n
      if onOutput != nil:
        onOutput(buf.toOpenArray(0, n - 1))
    elif n == 0:
      return false
    else:
      if errno == EINTR:
        continue
      if errno == EAGAIN or errno == EWOULDBLOCK:
        return true
      return false
  true

proc wait*(
    s: var Started,
    timeout: float,
    cancel: CancelToken = nil,
    onOutput: proc (data: openArray[char]) {.closure.} = nil,
): RunResult =
  ## Waits for `s` with a monotonic deadline, polling `s.outFd` and/or a pidfd.
  ## Kills the process group on timeout or cancellation, drains captured output,
  ## and always closes `s.outFd`.
  if s.pid <= 0:
    closeFd(s.outFd)
    return RunResult()

  var pidfd = openPidfd(s.pid)
  var pipeOpen = s.outFd >= 0
  var reaped = false
  var status: cint = 0
  var timedOut = false
  var cancelled = false

  let clampedTimeout =
    if timeout <= 0.0: 0.0
    elif timeout > MaxTimeoutSeconds: MaxTimeoutSeconds
    else: timeout
  let deadline = getMonoTime() + initDuration(nanoseconds = int64(clampedTimeout * 1e9))

  try:
    while not reaped:
      if cancel.isCancelled:
        cancelled = true
        killGroup(s.pid)
        reapBlocking(s.pid, status)
        reaped = true
        break

      let w = posix.waitpid(s.pid, status, WNOHANG)
      if w == s.pid:
        reaped = true
        break
      elif w < 0:
        if errno == EINTR:
          continue
        reaped = true
        break

      let now = getMonoTime()
      if now >= deadline:
        timedOut = true
        killGroup(s.pid)
        reapBlocking(s.pid, status)
        reaped = true
        break

      let leftMs = int(inMilliseconds(deadline - now))
      let stepMs = cint(max(1, min(PollStepMs, if leftMs > 0: leftMs else: 1)))

      if pipeOpen and pidfd >= 0:
        var pfds = [
          TPollfd(fd: s.outFd, events: POLLIN, revents: 0),
          TPollfd(fd: pidfd, events: POLLIN, revents: 0),
        ]
        let r = posix.poll(addr pfds[0], Tnfds(2), stepMs)
        if r > 0 and (pfds[0].revents and (POLLIN or POLLHUP or POLLERR)) != 0:
          pipeOpen = drainNonBlocking(s.outFd, onOutput)
      elif pipeOpen:
        var pfd = TPollfd(fd: s.outFd, events: POLLIN, revents: 0)
        let r = posix.poll(addr pfd, Tnfds(1), stepMs)
        if r > 0 and (pfd.revents and (POLLIN or POLLHUP or POLLERR)) != 0:
          pipeOpen = drainNonBlocking(s.outFd, onOutput)
      elif pidfd >= 0:
        var pfd = TPollfd(fd: pidfd, events: POLLIN, revents: 0)
        discard posix.poll(addr pfd, Tnfds(1), stepMs)
      else:
        discard posix.poll(nil, Tnfds(0), stepMs)

    if pipeOpen:
      if timedOut or cancelled:
        discard drainNonBlocking(s.outFd, onOutput)
      else:
        let drainDeadline = getMonoTime() + initDuration(milliseconds = DrainAfterExitMs)
        while pipeOpen:
          if not drainNonBlocking(s.outFd, onOutput):
            pipeOpen = false
            break
          let leftMs = int(inMilliseconds(drainDeadline - getMonoTime()))
          if leftMs <= 0:
            break
          var pfd = TPollfd(fd: s.outFd, events: POLLIN, revents: 0)
          let r = posix.poll(addr pfd, Tnfds(1), cint(min(50, leftMs)))
          if r < 0 and errno != EINTR:
            break
          if r > 0:
            if not drainNonBlocking(s.outFd, onOutput):
              pipeOpen = false
              break
  except CatchableError, Defect:
    if not reaped:
      killGroup(s.pid)
      reapBlocking(s.pid, status)
      reaped = true
    raise
  finally:
    closeFd(pidfd)
    closeFd(s.outFd)

  let code =
    if WIFEXITED(status): int(WEXITSTATUS(status))
    elif WIFSIGNALED(status): -int(WTERMSIG(status))
    else: -1
  RunResult(exitCode: code, timedOut: timedOut, cancelled: cancelled)
