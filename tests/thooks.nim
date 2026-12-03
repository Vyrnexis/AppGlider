## Ported from tests/test_install_commands.py (all hooks-level cases that do not
## require Library or the GUI), plus extra process-group and edge-case tests.

import std/[monotimes, options, os, posix, strutils, tables, times, typedthreads, unittest]
import appglider/core/[cancel, catalog, shlex]
import appglider/install/hooks
import ./helpers

const
  TestApp = App(
    id: "photocraft",
    name: "PhotoCraft",
    description: "Photo editor",
    repo: "storytold/photocraft",
    assetStem: "photocraft",
  )

proc makeScript(dir, name, body: string): string =
  let path = dir / name
  writeFile(path, "#!/bin/sh\n" & body & "\n")
  discard posix.chmod(path.cstring, 0o755)
  shlexQuote(path)

proc ignoreProgress(message: string, done, total: int) =
  discard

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

proc waitProcessGone(pid: Pid, timeoutSec = 5.0): bool =
  let deadline = getMonoTime() + initDuration(nanoseconds = int64(timeoutSec * 1e9))
  while getMonoTime() < deadline:
    if posix.kill(pid, 0) != 0 and errno == ESRCH:
      return true
    sleep(30)
  posix.kill(pid, 0) != 0 and errno == ESRCH

suite "placeholders and environment":
  test "file placeholder replaces inside arguments":
    withTempRoot root:
      let scripts = root / "scripts"
      createDir(scripts)
      let outFile = root / "argv.txt"
      let staged = root / ".download-abc.AppImage"
      writeFile(staged, "")
      let cmds = InstallCommands(
        before: makeScript(scripts, "rec.sh", "printf '%s\\n' \"$@\" > " & shlexQuote(outFile)) &
          " --path={file} extra"
      )
      let token = newCancelToken()
      defer: free(token)
      runBefore(cmds, TestApp, staged, "1.0.0", "", token, ignoreProgress, "PhotoCraft was not installed.")
      let lines = readFile(outFile).strip(leading = false, chars = {'\n'}).splitLines
      check lines.len == 2
      check lines[0] == "--path=" & staged
      check lines[1] == "extra"

  test "path is appended when there is no placeholder":
    withTempRoot root:
      let scripts = root / "scripts"
      createDir(scripts)
      let outFile = root / "argv.txt"
      let image = root / "PhotoCraft-1.0.0.AppImage"
      writeFile(image, "")
      let cmds = InstallCommands(
        after: makeScript(scripts, "rec.sh", "printf '%s\\n' \"$@\" > " & shlexQuote(outFile)) & " one"
      )
      let token = newCancelToken()
      defer: free(token)
      let warning = runAfter(cmds, TestApp, image, "1.0.0", "", token, ignoreProgress)
      check warning == ""
      let lines = readFile(outFile).strip(leading = false, chars = {'\n'}).splitLines
      check lines == @["one", image]

  test "a program under home is expanded":
    withEnv([("HOME", some("/home/someone"))]):
      let args = commandArguments("~/bin/scan --quiet", "/apps/x.AppImage")
      check args == @["/home/someone/bin/scan", "--quiet", "/apps/x.AppImage"]

  test "environment is set and AppImage variables are removed":
    withTempRoot root:
      let scripts = root / "scripts"
      let appDir = root / "apps" / "1.1.0"
      createDir(scripts)
      createDir(appDir)
      let image = appDir / "PhotoCraft-1.1.0.AppImage"
      writeFile(image, "")
      let outBase = root / "env.txt"
      let body =
        "{ echo \"stage=$APPGLIDER_STAGE\"; echo \"file=$APPGLIDER_FILE\"; " &
        "echo \"app=$APPGLIDER_APP\"; echo \"id=$APPGLIDER_APP_ID\"; " &
        "echo \"version=$APPGLIDER_VERSION\"; echo \"old=$APPGLIDER_OLD_VERSION\"; " &
        "echo \"appimage=${APPIMAGE-unset}\"; echo \"appdir=${APPDIR-unset}\"; " &
        "echo \"ld=${LD_LIBRARY_PATH-unset}\"; echo \"noint=${APPIMAGELAUNCHER_DISABLE-unset}\"; " &
        "echo \"cwd=$(pwd)\"; } > " & shlexQuote(outBase) & ".$APPGLIDER_STAGE"
      let cmd = makeScript(scripts, "env.sh", body)
      let cmds = InstallCommands(before: cmd, after: cmd)
      let token = newCancelToken()
      defer: free(token)

      withEnv([
        ("APPIMAGE", some("/x.AppImage")),
        ("APPDIR", some("/mnt")),
        ("LD_LIBRARY_PATH", some("/mnt/lib")),
      ]):
        runBefore(cmds, TestApp, image, "1.1.0", "1.0.0", token, ignoreProgress, "Your current version was kept.")
        check runAfter(cmds, TestApp, image, "1.1.0", "1.0.0", token, ignoreProgress) == ""

      proc readEnvFile(stage: string): Table[string, string] =
        result = initTable[string, string]()
        for line in readFile(outBase & "." & stage).strip(leading = false, chars = {'\n'}).splitLines:
          let eq = line.find('=')
          if eq >= 0:
            result[line[0 ..< eq]] = line[eq + 1 .. ^1]

      let before = readEnvFile("before")
      let after = readEnvFile("after")
      check before["stage"] == "before"
      check after["stage"] == "after"
      for seen in [before, after]:
        check seen["app"] == TestApp.name
        check seen["id"] == TestApp.id
        check seen["version"] == "1.1.0"
        check seen["old"] == "1.0.0"
        check seen["appimage"] == "unset"
        check seen["appdir"] == "unset"
        check seen["ld"] == "unset"
        check seen["noint"] == "1"
        check seen["file"] == image
        check expandFilename(seen["cwd"]) == expandFilename(appDir)

  test "first install has an empty old version":
    withTempRoot root:
      let scripts = root / "scripts"
      createDir(scripts)
      let outFile = root / "old.txt"
      let image = root / "app.AppImage"
      writeFile(image, "")
      let cmds = InstallCommands(
        before: makeScript(scripts, "old.sh", "echo \"[$APPGLIDER_OLD_VERSION]\" > " & shlexQuote(outFile))
      )
      let token = newCancelToken()
      defer: free(token)
      runBefore(cmds, TestApp, image, "1.0.0", "", token, ignoreProgress, "PhotoCraft was not installed.")
      check readFile(outFile).strip() == "[]"

  test "empty commands start nothing":
    withTempRoot root:
      let image = root / "app.AppImage"
      writeFile(image, "")
      var called = false
      let track = proc(message: string, done, total: int) =
        called = true
      let token = newCancelToken()
      defer: free(token)
      let cmds = InstallCommands(before: "   ", after: "\t\n ")
      runBefore(cmds, TestApp, image, "1.0.0", "", token, track, "kept")
      check runAfter(cmds, TestApp, image, "1.0.0", "", token, track) == ""
      check not called

suite "before command failures":
  test "a failed before command includes app, version, exit code, stderr and kept":
    withTempRoot root:
      let scripts = root / "scripts"
      createDir(scripts)
      let image = root / "app.AppImage"
      writeFile(image, "")
      let cmds = InstallCommands(
        before: makeScript(scripts, "fail.sh", "echo not today >&2; exit 3")
      )
      let token = newCancelToken()
      defer: free(token)
      try:
        runBefore(cmds, TestApp, image, "1.1.0", "1.0.0", token, ignoreProgress, "Your current version was kept.")
        fail()
      except InstallCommandFailed as err:
        check err.msg ==
          "The before-install command failed for PhotoCraft v1.1.0: exit code 3. not today Your current version was kept."

  test "a failed first install ends with the kept sentence and handles non-numeric version":
    withTempRoot root:
      let scripts = root / "scripts"
      createDir(scripts)
      let image = root / "app.AppImage"
      writeFile(image, "")
      let cmds = InstallCommands(before: makeScript(scripts, "fail.sh", "exit 1"))
      let token = newCancelToken()
      defer: free(token)
      try:
        runBefore(cmds, TestApp, image, "1.0.0", "", token, ignoreProgress, "PhotoCraft was not installed.")
        fail()
      except InstallCommandFailed as err:
        check err.msg ==
          "The before-install command failed for PhotoCraft v1.0.0: exit code 1. PhotoCraft was not installed."

      try:
        runBefore(cmds, TestApp, image, "nightly", "", token, ignoreProgress, "PhotoCraft was not installed.")
        fail()
      except InstallCommandFailed as err:
        check err.msg ==
          "The before-install command failed for PhotoCraft nightly: exit code 1. PhotoCraft was not installed."

  test "a command that cannot start fails with couldn't start":
    withTempRoot root:
      let image = root / "app.AppImage"
      writeFile(image, "")
      let token = newCancelToken()
      defer: free(token)
      try:
        runBefore(
          InstallCommands(before: "/nonexistent/program"),
          TestApp, image, "1.0.0", "", token, ignoreProgress, "PhotoCraft was not installed.",
        )
        fail()
      except InstallCommandFailed as err:
        check "couldn't start" in err.msg

      try:
        runBefore(
          InstallCommands(before: "echo 'unterminated"),
          TestApp, image, "1.0.0", "", token, ignoreProgress, "PhotoCraft was not installed.",
        )
        fail()
      except InstallCommandFailed as err:
        check "couldn't start" in err.msg

suite "after command":
  test "a failed after command returns a warning":
    withTempRoot root:
      let scripts = root / "scripts"
      createDir(scripts)
      let image = root / "app.AppImage"
      writeFile(image, "")
      let cmds = InstallCommands(after: makeScript(scripts, "fail.sh", "echo oops; exit 3"))
      let token = newCancelToken()
      defer: free(token)
      let warning = runAfter(cmds, TestApp, image, "1.0.0", "", token, ignoreProgress)
      check warning == "The after-install command failed for PhotoCraft: exit code 3. oops"

  test "a good after command returns no warning":
    withTempRoot root:
      let scripts = root / "scripts"
      createDir(scripts)
      let image = root / "app.AppImage"
      writeFile(image, "")
      let cmds = InstallCommands(after: makeScript(scripts, "ok.sh", "exit 0"))
      let token = newCancelToken()
      defer: free(token)
      check runAfter(cmds, TestApp, image, "1.0.0", "", token, ignoreProgress) == ""

  test "cancel during the after command is a warning":
    withTempRoot root:
      let scripts = root / "scripts"
      createDir(scripts)
      let image = root / "app.AppImage"
      writeFile(image, "")
      let pidfile = root / "pid"
      let cmds = InstallCommands(
        after: makeScript(scripts, "slow.sh", "echo $$ > " & shlexQuote(pidfile) & "; sleep 30")
      )
      let token = newCancelToken()
      defer: free(token)
      var watcher: Thread[CancelWatch]
      createThread(watcher, cancelWatcher, CancelWatch(marker: pidfile, token: token))
      let warning = runAfter(cmds, TestApp, image, "1.0.0", "", token, ignoreProgress)
      joinThread(watcher)
      check warning == "The after-install command was cancelled for PhotoCraft."

suite "running, cancellation, timeouts and output":
  test "cancel kills the whole process group":
    withTempRoot root:
      let scripts = root / "scripts"
      createDir(scripts)
      let image = root / "app.AppImage"
      writeFile(image, "")
      let pidfile = root / "child.pid"
      let cmds = InstallCommands(
        before: makeScript(
          scripts, "tree.sh",
          "sleep 60 &\necho $! > " & shlexQuote(pidfile) & "\nwait"
        )
      )
      let token = newCancelToken()
      defer: free(token)
      var watcher: Thread[CancelWatch]
      createThread(watcher, cancelWatcher, CancelWatch(marker: pidfile, token: token))
      expect Cancelled:
        runBefore(cmds, TestApp, image, "1.0.0", "", token, ignoreProgress, "PhotoCraft was not installed.")
      joinThread(watcher)
      let childPid = Pid(parseInt(readFile(pidfile).strip()))
      check waitProcessGone(childPid)

  test "a before command that runs too long fails with timed out":
    withTempRoot root:
      let scripts = root / "scripts"
      createDir(scripts)
      let image = root / "app.AppImage"
      writeFile(image, "")
      let cmds = InstallCommands(before: makeScript(scripts, "slow.sh", "sleep 60"))
      let token = newCancelToken()
      defer: free(token)
      try:
        runBefore(
          cmds, TestApp, image, "1.0.0", "", token, ignoreProgress,
          "PhotoCraft was not installed.", timeout = 0.3
        )
        fail()
      except InstallCommandFailed as err:
        check "timed out" in err.msg

  test "an after command that runs too long returns a timed out warning":
    withTempRoot root:
      let scripts = root / "scripts"
      createDir(scripts)
      let image = root / "app.AppImage"
      writeFile(image, "")
      let cmds = InstallCommands(after: makeScript(scripts, "slow.sh", "sleep 60"))
      let token = newCancelToken()
      defer: free(token)
      let warning = runAfter(cmds, TestApp, image, "1.0.0", "", token, ignoreProgress, timeout = 0.3)
      check warning == "The after-install command failed for PhotoCraft: timed out."

  test "the last line of long output is kept":
    withTempRoot root:
      let scripts = root / "scripts"
      createDir(scripts)
      let image = root / "app.AppImage"
      writeFile(image, "")
      let loop = "i=0; while [ $i -lt 500 ]; do echo line$i; i=$((i+1)); done; exit 9"
      let cmds = InstallCommands(before: makeScript(scripts, "noisy.sh", loop))
      let token = newCancelToken()
      defer: free(token)
      try:
        runBefore(cmds, TestApp, image, "1.0.0", "", token, ignoreProgress, "PhotoCraft was not installed.")
        fail()
      except InstallCommandFailed as err:
        check "exit code 9" in err.msg
        check "line499" in err.msg

  test "progress names the commands":
    withTempRoot root:
      let scripts = root / "scripts"
      createDir(scripts)
      let image = root / "app.AppImage"
      writeFile(image, "")
      let cmds = InstallCommands(
        before: makeScript(scripts, "ok.sh", "exit 0"),
        after: makeScript(scripts, "ok2.sh", "exit 0"),
      )
      var messages: seq[string]
      let record = proc(message: string, done, total: int) =
        messages.add(message)
      let token = newCancelToken()
      defer: free(token)
      runBefore(cmds, TestApp, image, "1.0.0", "", token, record, "kept")
      check runAfter(cmds, TestApp, image, "1.0.0", "", token, record) == ""
      check messages == @[
        "Checking PhotoCraft with your before-install command…",
        "Running your after-install command…",
      ]

  test "extra: stubborn SIGTERM-ignoring grandchild is killed by SIGKILL on timeout":
    withTempRoot root:
      let scripts = root / "scripts"
      createDir(scripts)
      let image = root / "app.AppImage"
      writeFile(image, "")
      let pidfile = root / "stubborn.pid"
      let leaderFile = root / "leader.pid"
      let cmds = InstallCommands(
        before: makeScript(
          scripts, "stubborn.sh",
          "trap '' TERM\necho $$ > " & shlexQuote(leaderFile) &
            "\n/bin/sh -c 'trap \"\" TERM; sleep 60' &\necho $! > " &
            shlexQuote(pidfile) & "\nwait"
        )
      )
      let token = newCancelToken()
      defer: free(token)
      var leader, childPid = 0
      defer:
        # Still set: not seen to die. The leader's group goes too, even before the child's pid
        # was recorded.
        if leader > 0: discard posix.killpg(Pid(leader), SIGKILL)
        if childPid > 0: discard posix.kill(Pid(childPid), SIGKILL)
      # A busy host may not get as far as the pid file in time; then allow it longer.
      for timeout in [0.4, 2.0, 10.0]:
        removeFile(leaderFile)
        removeFile(pidfile)
        try:
          runBefore(
            cmds, TestApp, image, "1.0.0", "", token, ignoreProgress,
            "PhotoCraft was not installed.", timeout = timeout
          )
          fail()
        except InstallCommandFailed as err:
          check "timed out" in err.msg
        leader = readPidFile(leaderFile)
        childPid = readPidFile(pidfile)
        if childPid > 0: break
      check childPid > 0
      if childPid > 0 and waitProcessGone(Pid(childPid)):
        childPid = 0
        leader = 0
      else:
        fail()

  test "extra: stdin comes from /dev/null and very long output line is bounded to last 300 chars":
    withTempRoot root:
      let scripts = root / "scripts"
      createDir(scripts)
      let image = root / "app.AppImage"
      writeFile(image, "")
      let cmds = InstallCommands(
        before: makeScript(scripts, "stdin.sh", "if read line; then exit 5; fi; exit 0")
      )
      let token = newCancelToken()
      defer: free(token)
      runBefore(cmds, TestApp, image, "1.0.0", "", token, ignoreProgress, "kept")

      let longLine = "a".repeat(350) & "TAIL"
      let longCmd = InstallCommands(
        after: makeScript(scripts, "long.sh", "printf '%s\\r\\n' " & shlexQuote(longLine) & "; exit 2")
      )
      let warning = runAfter(longCmd, TestApp, image, "1.0.0", "", token, ignoreProgress)
      check warning.endsWith("a".repeat(296) & "TAIL")

  test "extra: inherited non-CLOEXEC fds are closed in hook children":
    withTempRoot root:
      let scripts = root / "scripts"
      createDir(scripts)
      let image = root / "app.AppImage"
      writeFile(image, "")
      let leaked = root / "leaked.txt"
      writeFile(leaked, "secret")
      let fdList = root / "fds.txt"
      let rawFd = posix.open(leaked.cstring, O_RDONLY)
      doAssert rawFd >= 0
      let room = makeFdRoom()
      defer: room.restore()
      let highFd = posix.fcntl(rawFd, F_DUPFD, room.target)
      doAssert highFd >= room.target
      defer:
        discard posix.close(rawFd)
        discard posix.close(highFd)
      let body =
        "for p in /proc/self/fd/*; do\n" &
        "  printf '%s=%s\\n' \"$(basename \"$p\")\" \"$(readlink \"$p\" 2>/dev/null || true)\"\n" &
        "done > " & shlexQuote(fdList)
      let cmds = InstallCommands(before: makeScript(scripts, "fds.sh", body))
      let token = newCancelToken()
      defer: free(token)
      runBefore(cmds, TestApp, image, "1.0.0", "", token, ignoreProgress, "kept")
      let seen = readFile(fdList)
      check leaked notin seen
      check ($highFd & "=") notin seen

suite "commandProblem":
  test "each command problem is explained":
    withTempRoot root:
      let plain = root / "plain"
      writeFile(plain, "x")
      for (command, problem) in [
        ("", ""),
        ("   ", ""),
        ("sh -c 'echo {file}'", ""),
        ("/bin/sh", ""),
        ("echo 'oops", "Check the quotes in the command."),
        ("no-such-program-here --x", "no-such-program-here was not found."),
        ("/nonexistent/tool", "/nonexistent/tool was not found."),
        (plain, plain & " was not found."),
      ]:
        check commandProblem(command) == problem
