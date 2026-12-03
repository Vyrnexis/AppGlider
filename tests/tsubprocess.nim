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

proc hasZombieChildren(): bool =
  var status: cint = 0
  let w = posix.waitpid(Pid(-1), status, WNOHANG)
  w > 0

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
          argv: @["/bin/true"],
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
  test "inherited non-CLOEXEC fds including fd >= 1500 are closed in the child":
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
      let highFd = posix.fcntl(rawFd, F_DUPFD, cint(1500))
      doAssert highFd >= 1500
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
    var child = start(ProcSpec(
      argv: @["/usr/bin/yes"],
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
        let started = getMonoTime()
        let res = child.wait(0.25)
        let elapsed = inMilliseconds(getMonoTime() - started)
        check res.timedOut
        check not res.cancelled
        check elapsed < 5000
        check fileExists(grandPidFile)
        let grandPid = Pid(parseInt(readFile(grandPidFile).strip()))
        check waitProcessGone(grandPid)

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
      let started = getMonoTime()
      let res = child.wait(10.0, nil, proc (data: openArray[char]) =
        for ch in data: captured.add(ch))
      let elapsed = inMilliseconds(getMonoTime() - started)
      if fileExists(grandPidFile):
        let grandPid = Pid(parseInt(readFile(grandPidFile).strip()))
        killGroup(grandPid)
        discard waitProcessGone(grandPid)
      check res.exitCode == 0
      check not res.timedOut
      check "done" in captured
      check elapsed < 5000

  test "no wall-clock epochTime is used in subprocess.nim":
    let srcPath = currentSourcePath().parentDir.parentDir / "src" / "appglider" / "install" / "subprocess.nim"
    let source = readFile(srcPath)
    check "epochTime" notin source
