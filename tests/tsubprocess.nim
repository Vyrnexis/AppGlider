## Tests for install/subprocess: exec errors, closed stdio, fd hygiene,
## process-group timeout/cancel kills, capture modes and monotonic deadlines.

import std/[monotimes, os, posix, sequtils, strutils, times, typedthreads, unittest]
import appglider/core/cancel
import appglider/install/subprocess
import ./helpers

proc c_exit(code: cint) {.importc: "_exit", header: "<unistd.h>", noreturn.}

proc baseEnv(): seq[(string, string)] =
  for k, v in envPairs():
    result.add((k, v))

proc makeScript(dir, name, body: string): string =
  result = dir / name
  writeFile(result, "#!/bin/sh\n" & body & "\n")
  doAssert posix.chmod(result.cstring, Mode(0o755)) == 0

proc waitProcessGone(pid: Pid, timeoutSec = 5.0): bool =
  let deadline = getMonoTime() + initDuration(nanoseconds = int64(timeoutSec * 1e9))
  while getMonoTime() < deadline:
    if posix.kill(pid, 0) != 0 and errno == ESRCH:
      return true
    sleep(20)
  posix.kill(pid, 0) != 0 and errno == ESRCH

proc killLeftover(pid: int) =
  ## SIGKILLs a process a test may have left running; 0 means there is none.
  if pid > 0:
    discard posix.kill(Pid(pid), SIGKILL)

proc waitPidFile(path: string, timeoutSec = 10.0): int =
  ## Waits for a script to write a process id to `path`; 0 if it never does.
  let deadline = getMonoTime() + initDuration(nanoseconds = int64(timeoutSec * 1e9))
  while true:
    result = readPidFile(path)
    if result > 0 or getMonoTime() >= deadline:
      return
    sleep(10)

proc wallClockUses(source: string): seq[string] =
  ## The wall-clock APIs named in Nim `source`, outside comments and literals.
  var i = 0
  while i < source.len:
    case source[i]
    of '#':
      if source.continuesWith("#[", i):
        let stop = source.find("]#", i + 2)
        i = if stop < 0: source.len else: stop + 2
      else:
        while i < source.len and source[i] != '\n': inc i
    of '"':
      if source.continuesWith("\"\"\"", i):
        let stop = source.find("\"\"\"", i + 3)
        i = if stop < 0: source.len else: stop + 3
      else:
        inc i
        while i < source.len and source[i] notin {'"', '\n'}:
          if source[i] == '\\': inc i
          inc i
        inc i
    of '\'':
      if i > 0 and source[i - 1] in IdentChars:  # a suffix, as in 1'u32
        inc i
      else:
        inc i
        while i < source.len and source[i] notin {'\'', '\n'}:
          if source[i] == '\\': inc i
          inc i
        inc i
    of IdentStartChars:
      let start = i
      while i < source.len and source[i] in IdentChars: inc i
      let word = source[start ..< i]
      var after = i
      while after < source.len and source[after] == ' ': inc after
      case word.replace("_", "").toLowerAscii
      of "epochtime", "gettime", "getdatetime", "gettimeofday", "clockgettime",
         "clockrealtime":
        result.add word
      of "now":  # also a fine variable name; only the call reads the clock
        if after < source.len and source[after] == '(': result.add word
      else: discard
    of Digits:
      while i < source.len and source[i] in IdentChars: inc i
    else:
      inc i

proc hasZombieChildren(): bool =
  var status: cint = 0
  let w = posix.waitpid(Pid(-1), status, WNOHANG)
  w > 0

proc isZombie(pid: Pid): bool =
  try:
    let stat = readFile("/proc/" & $pid & "/stat")
    result = stat[stat.rfind(')') + 2] == 'Z'
  except IOError, OSError:
    result = false

proc stopChild(pid: Pid, ownGroup = true) =
  ## Kills and reaps a child the test did not see reaped. A child that is already
  ## reaped is left alone, so a reused pid is never signalled.
  var status: cint = 0
  if posix.waitpid(pid, status, WNOHANG) == 0:
    if ownGroup: discard posix.killpg(pid, SIGKILL)
    discard posix.kill(pid, SIGKILL)
    discard posix.waitpid(pid, status, 0)

proc isReaped(pid: Pid): bool =
  ## Whether nothing is left to wait for: neither a running child nor a zombie.
  var status: cint = 0
  posix.waitpid(pid, status, WNOHANG) == -1 and errno == ECHILD

proc runCaptured(spec: ProcSpec): tuple[res: RunResult, output: string] =
  var child = start(spec)
  defer: stopChild(child.pid, spec.newSession)
  var output = ""
  result.res = child.wait(10.0, nil, proc (data: openArray[char]) =
    for ch in data: output.add(ch))
  result.output = output

proc shellSpec(command: string, output = omNull, logPath = "", cwd = "",
               newSession = true): ProcSpec =
  ProcSpec(argv: @["/bin/sh", "-c", command], env: baseEnv(), cwd: cwd,
           output: output, logPath: logPath, newSession: newSession)

type
  CancelWatch = object
    marker: string
    token: CancelToken

proc cancelWatcher(watch: CancelWatch) {.thread.} =
  let deadline = getMonoTime() + initDuration(seconds = 10)
  while getMonoTime() < deadline:
    if fileExists(watch.marker):
      try:
        if readFile(watch.marker).strip().len > 0:
          break
      except IOError, OSError:
        discard
    sleep(20)
  cancel(watch.token)

suite "subprocess start and exec errors":
  test "exec of a missing program raises OSError with ENOENT and leaves no zombie":
    withTempRoot root:
      let missing = root / "no-such-program"
      var raised = false
      try:
        discard start(ProcSpec(
          argv: @[missing],
          env: baseEnv(),
          output: omNull,
          newSession: true,
        ))
      except OSError as err:
        raised = true
        check err.errorCode == int32(ENOENT)
        check osErrorMsg(OSErrorCode(ENOENT)).strip() in err.msg
      check raised
      check not hasZombieChildren()

  test "invalid cwd raises OSError and leaves no zombie":
    withTempRoot root:
      var raised = false
      try:
        discard start(ProcSpec(
          argv: @["/bin/sh", "-c", "exit 0"],  # present everywhere: only cwd can be missing
          env: baseEnv(),
          cwd: root / "missing-dir",
          output: omNull,
          newSession: true,
        ))
      except OSError as err:
        raised = true
        check err.errorCode == int32(ENOENT)
      check raised
      check not hasZombieChildren()

  test "with fds 0, 1 and 2 closed, omAppendFile logs output and exec failure is reported":
    withTempRoot root:
      let script = makeScript(root, "emit.sh", "echo hello-out; echo hello-err >&2")
      let logPath = root / "app.log"
      let missing = root / "does-not-exist"
      let env = baseEnv()

      let helperPid = posix.fork()
      doAssert helperPid >= 0
      if helperPid == 0:
        # Close stdio in the helper so the test runner's own stdio stays intact.
        discard posix.close(0)
        discard posix.close(1)
        discard posix.close(2)
        try:
          var child = start(ProcSpec(
            argv: @[script],
            env: env,
            cwd: root,
            output: omAppendFile,
            logPath: logPath,
            newSession: true,
          ))
          let res = child.wait(5.0)
          if res.exitCode != 0:
            c_exit(10)
        except CatchableError:
          c_exit(11)

        var execFailedWithEnoent = false
        try:
          discard start(ProcSpec(
            argv: @[missing],
            env: env,
            cwd: root,
            output: omAppendFile,
            logPath: logPath,
            newSession: true,
          ))
        except OSError as err:
          execFailedWithEnoent = (err.errorCode == int32(ENOENT))
        except CatchableError:
          c_exit(12)

        if not execFailedWithEnoent:
          c_exit(13)
        c_exit(0)

      var status: cint = 0
      while true:
        let w = posix.waitpid(helperPid, status, 0)
        if w < 0 and errno == EINTR:
          continue
        check w == helperPid
        break
      check WIFEXITED(status) and WEXITSTATUS(status) == 0
      let logged = readFile(logPath)
      check "hello-out" in logged
      check "hello-err" in logged

suite "subprocess fd hygiene":
  test "inherited non-CLOEXEC fds, a high one included, are closed in the child":
    withTempRoot root:
      let markerFile = root / "leaked-marker.txt"
      writeFile(markerFile, "secret")
      let probe = makeScript(
        root, "fds.sh",
        "for p in /proc/self/fd/*; do\n" &
        "  n=$(basename \"$p\")\n" &
        "  t=$(readlink \"$p\" 2>/dev/null || true)\n" &
        "  printf '%s=%s\\n' \"$n\" \"$t\"\n" &
        "done"
      )
      let rawFd = posix.open(markerFile.cstring, O_RDONLY)
      doAssert rawFd >= 0
      let lowFd = posix.fcntl(rawFd, F_DUPFD, cint(20))
      doAssert lowFd >= 20
      let room = makeFdRoom()
      defer: room.restore()
      let highFd = posix.fcntl(rawFd, F_DUPFD, room.target)
      doAssert highFd >= room.target
      defer:
        discard posix.close(rawFd)
        discard posix.close(lowFd)
        discard posix.close(highFd)

      for useFallback in [false, true]:
        forceNoCloseRange = useFallback
        defer: forceNoCloseRange = false
        var child = start(ProcSpec(
          argv: @[probe],
          env: baseEnv(),
          output: omCapture,
          mergeStderr: false,
          newSession: true,
        ))
        var captured = ""
        let res = child.wait(5.0, nil, proc (data: openArray[char]) =
          for ch in data: captured.add(ch))
        check res.exitCode == 0
        check not res.timedOut
        check not res.cancelled
        check markerFile notin captured
        let lines = captured.splitLines()
        check not lines.anyIt(it.startsWith($lowFd & "="))
        check not lines.anyIt(it.startsWith($highFd & "="))

suite "subprocess arguments, log file and environment":
  test "an empty argv raises OSError with EINVAL":
    var raised = false
    try:
      discard start(ProcSpec(env: baseEnv(), output: omNull, newSession: true))
    except OSError as err:
      raised = true
      check err.errorCode == int32(EINVAL)
    check raised
    check not hasZombieChildren()

  test "omAppendFile adds to an existing log without truncating it":
    withTempRoot root:
      let log = root / "app.log"
      writeFile(log, "earlier line\n")
      for word in ["first", "second"]:
        let ran = runCaptured(shellSpec("echo " & word, omAppendFile, log))
        check ran.res.exitCode == 0
      check readFile(log) == "earlier line\nfirst\nsecond\n"

  test "a log that cannot be opened raises OSError and starts nothing":
    withTempRoot root:
      let ranMarker = root / "ran"
      var cases = @[(root / "missing-folder" / "app.log", ENOENT), (root, EISDIR)]
      if posix.getuid() != 0:  # root writes read-only files too
        let readOnly = root / "read-only.log"
        writeFile(readOnly, "kept")
        doAssert posix.chmod(readOnly.cstring, Mode(0o444)) == 0
        cases.add((readOnly, EACCES))
      for (log, code) in cases:
        var raised = false
        try:
          var child = start(shellSpec(": > '" & ranMarker & "'", omAppendFile, log))
          stopChild(child.pid)
        except OSError as err:
          raised = true
          check err.errorCode == int32(code)
          check log in err.msg
        check raised
        check not hasZombieChildren()
      check not fileExists(ranMarker)

  test "the child gets only the environment in the spec":
    let envProgram = findExe("env", followSymlinks = false)
    require envProgram.len > 0
    withEnv("APPGLIDER_PARENT_ONLY", "leaked"):
      let ran = runCaptured(ProcSpec(
        argv: @[envProgram], env: @[("ONLY_THIS", "yes")], output: omCapture,
        newSession: true))
      check ran.res.exitCode == 0
      check ran.output == "ONLY_THIS=yes\n"

  test "cwd is the child's working folder":
    withTempRoot root:
      let folder = root / "work folder"
      createDir(folder)
      let ran = runCaptured(shellSpec("pwd -P", omCapture, cwd = folder))
      check ran.res.exitCode == 0
      check ran.output == expandFilename(folder) & "\n"

suite "subprocess exit status and lifecycle":
  test "the exit code is the status, or minus the signal that ended the child":
    check runCaptured(shellSpec("exit 42")).res.exitCode == 42
    let killed = runCaptured(shellSpec("kill -9 $$")).res
    check killed.exitCode == -int(SIGKILL)
    check killed.exitCode == -9
    check not killed.timedOut
    check not killed.cancelled

  test "an exception from onOutput kills the group and reaps the child":
    withTempRoot root:
      let grandPidFile = root / "grand.pid"
      var child = start(shellSpec(
        "sleep 30 &\necho $! > '" & grandPidFile & "'\necho ready\nwait", omCapture))
      var grandPid = 0
      defer:
        stopChild(child.pid)
        killLeftover(grandPid)
      expect ValueError:
        discard child.wait(10.0, nil, proc (data: openArray[char]) =
          raise newException(ValueError, "output refused"))
      grandPid = readPidFile(grandPidFile)
      check grandPid > 0
      check isReaped(child.pid)
      check child.outFd == -1
      if grandPid > 0 and waitProcessGone(Pid(grandPid)):
        grandPid = 0
      else:
        fail()

  test "waiting on a pid of zero or less reaps nothing and closes the pipe":
    var bystander = start(shellSpec("exit 7", newSession = false))
    defer: stopChild(bystander.pid, ownGroup = false)
    let deadline = getMonoTime() + initDuration(seconds = 10)
    while not isZombie(bystander.pid) and getMonoTime() < deadline:
      sleep(5)
    require isZombie(bystander.pid)  # exited, so a wait for "any child" would take it
    for pid in [Pid(0), Pid(-1)]:
      let fd = posix.open("/dev/null", O_RDONLY)
      doAssert fd >= 0
      var none = Started(pid: pid, outFd: fd)
      let res = none.wait(1.0)
      check res == RunResult()
      check none.outFd == -1
      check posix.fcntl(fd, F_GETFD) == -1
    check bystander.wait(5.0).exitCode == 7

  test "a timeout of zero or less ends a running child at once":
    for timeout in [0.0, -5.0]:
      var child = start(shellSpec("exec sleep 20"))
      defer: stopChild(child.pid)
      let began = getMonoTime()
      let res = child.wait(timeout)
      check res.timedOut
      check not res.cancelled
      check res.exitCode == -int(SIGKILL)
      check (getMonoTime() - began).inMilliseconds < 5000
      check isReaped(child.pid)

  test "without newSession the child stays in this group and a timeout still kills it":
    var own = start(shellSpec("exec sleep 20"))
    defer: stopChild(own.pid)
    check posix.getpgid(own.pid) == own.pid

    var shared = start(shellSpec("exec sleep 20", newSession = false))
    defer: stopChild(shared.pid, ownGroup = false)
    check posix.getpgid(shared.pid) == posix.getpgrp()
    check posix.getsid(shared.pid) == posix.getsid(Pid(0))
    let res = shared.wait(0.1)
    check res.timedOut
    check res.exitCode == -int(SIGKILL)

suite "subprocess capture, timeout and cancel":
  test "omCapture separates or merges stderr as requested":
    withTempRoot root:
      let script = makeScript(root, "out.sh", "echo OUT; echo ERR >&2")
      var childMerged = start(ProcSpec(
        argv: @[script],
        env: baseEnv(),
        output: omCapture,
        mergeStderr: true,
        newSession: true,
      ))
      var merged = ""
      let resMerged = childMerged.wait(5.0, nil, proc (data: openArray[char]) =
        for ch in data: merged.add(ch))
      check resMerged.exitCode == 0
      check "OUT" in merged
      check "ERR" in merged

      var childStdout = start(ProcSpec(
        argv: @[script],
        env: baseEnv(),
        output: omCapture,
        mergeStderr: false,
        newSession: true,
      ))
      var onlyOut = ""
      let resStdout = childStdout.wait(5.0, nil, proc (data: openArray[char]) =
        for ch in data: onlyOut.add(ch))
      check resStdout.exitCode == 0
      check "OUT" in onlyOut
      check "ERR" notin onlyOut

  test "a child that writes without pause still times out on time":
    let yes = findExe("yes", followSymlinks = false)
    if yes.len == 0:
      echo "  [SKIP] no `yes` program on PATH to write without pause"
      skip()
    else:
      var child = start(ProcSpec(
        argv: @[yes],
        env: baseEnv(),
        output: omCapture,
        mergeStderr: true,
        newSession: true,
      ))
      var lines = 0
      let began = getMonoTime()
      let res = child.wait(0.2, nil, proc (data: openArray[char]) =
        for ch in data:
          if ch == '\n': inc lines)
      check res.timedOut
      check lines > 0
      check (getMonoTime() - began).inMilliseconds < 1500

  test "timeout kills a background grandchild in the process group":
    withTempRoot root:
      let grandPidFile = root / "grand.pid"
      let script = makeScript(
        root, "hang.sh",
        "sleep 60 &\necho $! > '" & grandPidFile & "'\nwait"
      )
      for noPidfd in [false, true]:
        forceNoPidfd = noPidfd
        defer: forceNoPidfd = false
        discard tryRemoveFile(grandPidFile)
        var child = start(ProcSpec(
          argv: @[script],
          env: baseEnv(),
          output: omNull,
          newSession: true,
        ))
        var waited = false
        var grandPid = 0
        defer:
          if not waited:
            killGroup(child.pid)
            var status: cint
            discard posix.waitpid(child.pid, status, 0)
          killLeftover(grandPid)
        # The short timeout starts only once the grandchild is known to exist.
        grandPid = waitPidFile(grandPidFile)
        check grandPid > 0
        let started = getMonoTime()
        let res = child.wait(0.25)
        waited = true
        let elapsed = inMilliseconds(getMonoTime() - started)
        check res.timedOut
        check not res.cancelled
        check elapsed < 5000
        if grandPid > 0 and waitProcessGone(Pid(grandPid)):
          grandPid = 0
        else:
          fail()

  test "cancel ends the wait promptly and kills the process group":
    withTempRoot root:
      let marker = root / "grand.pid"
      let script = makeScript(
        root, "cancel.sh",
        "sleep 60 &\necho $! > '" & marker & "'\nwait"
      )
      let token = newCancelToken()
      defer: free(token)
      var watcher: Thread[CancelWatch]
      createThread(watcher, cancelWatcher, CancelWatch(marker: marker, token: token))
      var child = start(ProcSpec(
        argv: @[script],
        env: baseEnv(),
        output: omCapture,
        mergeStderr: true,
        newSession: true,
      ))
      let started = getMonoTime()
      let res = child.wait(30.0, token)
      let elapsed = inMilliseconds(getMonoTime() - started)
      joinThread(watcher)
      check res.cancelled
      check not res.timedOut
      check elapsed < 5000
      let grandPid = Pid(parseInt(readFile(marker).strip()))
      check waitProcessGone(grandPid)

  test "normal exit bounds post-exit pipe drain when a grandchild keeps stdout open":
    withTempRoot root:
      let grandPidFile = root / "holder.pid"
      let script = makeScript(
        root, "holder.sh",
        "echo done\nsleep 30 &\necho $! > '" & grandPidFile & "'\nexit 0"
      )
      var child = start(ProcSpec(
        argv: @[script],
        env: baseEnv(),
        output: omCapture,
        mergeStderr: true,
        newSession: true,
      ))
      var captured = ""
      var grandPid = 0
      var waited = false
      defer:
        if not waited:  # the wait raised: stop and reap the whole group
          discard posix.killpg(child.pid, SIGKILL)
          var status: cint
          discard posix.waitpid(child.pid, status, 0)
        # The group is still the grandchild's after its leader has exited.
        if grandPid > 0:
          discard posix.killpg(child.pid, SIGKILL)
          killLeftover(grandPid)
          discard waitProcessGone(Pid(grandPid))
      let started = getMonoTime()
      let res = child.wait(10.0, nil, proc (data: openArray[char]) =
        for ch in data: captured.add(ch))
      waited = true
      let elapsed = inMilliseconds(getMonoTime() - started)
      grandPid = readPidFile(grandPidFile)
      check grandPid > 0
      # Still running, so the pipe never closed: the drain waited its second and gave up.
      check grandPid > 0 and posix.kill(Pid(grandPid), 0) == 0
      check res.exitCode == 0
      check not res.timedOut
      check "done" in captured
      check elapsed >= 900
      check elapsed < 5000

  test "subprocess.nim reads no wall clock":
    check wallClockUses("let a = epoch_time(); b = times.now (); c = getTime()") ==
      @["epoch_time", "now", "getTime"]
    check wallClockUses("let now = getMonoTime() # now()\ndiscard \"getTime()\"").len == 0
    let srcPath = currentSourcePath().parentDir.parentDir / "src" / "appglider" / "install" / "subprocess.nim"
    check wallClockUses(readFile(srcPath)) == newSeq[string]()
