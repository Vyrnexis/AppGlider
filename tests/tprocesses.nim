## Ported from tests/test_library.py (RunningTests and force_close / pidfd cases),
## plus extra edge-case tests for processes.nim.

import std/[monotimes, os, osproc, posix, sets, streams, strtabs, strutils, times, unittest]
import appglider/install/processes
import ./helpers

proc sleepBinary(): string =
  result = findExe("sleep")
  if result.len == 0:
    result = "/bin/sleep"

proc pidfdMissing(): string =
  ## Why this host has no usable pidfds (an old kernel or a seccomp filter), or "".
  forceNoPidfd = false
  try:
    let handle = pidfdOpen(posix.getpid())
    try:
      pidfdSendSignal(handle, 0)
    finally:
      discard posix.close(handle)
  except OSError as err:
    if err.errorCode notin [int32(ENOSYS), int32(EPERM)]:
      raise
    result = "pidfd system calls are unavailable here: " & err.msg.strip()

proc childEnv(extra: openArray[(string, string)] = []): StringTableRef =
  result = newStringTable(modeCaseSensitive)
  for k, v in envPairs():
    result[k] = v
  for (k, v) in extra:
    result[k] = v

proc killAndReap(p: Process) =
  if p == nil:
    return
  if osproc.running(p):
    p.kill()
  discard p.waitForExit()
  p.close()

proc startAppChild(appimage: string, stubborn = false): Process =
  ## Starts a real child process with `APPIMAGE=appimage`; stubborn ignores SIGTERM.
  let sleepBin = quoteShell(sleepBinary())
  let script =
    if stubborn:
      "trap '' TERM; echo ready; exec " & sleepBin & " 60"
    else:
      "echo ready; exec " & sleepBin & " 60"
  result = startProcess(
    "/bin/sh",
    args = ["-c", script],
    env = childEnv({"APPIMAGE": appimage}),
    options = {},
  )
  let line = result.outputStream.readLine()
  doAssert line == "ready", "unexpected child readiness output: " & line

proc waitSeen(path: string, timeoutSec = 5.0): bool =
  ## Waits until `running(path)` becomes true after exec finishes.
  let deadline = getMonoTime() + initDuration(nanoseconds = int64(timeoutSec * 1e9))
  while not processes.running(path) and getMonoTime() < deadline:
    sleep(20)
  processes.running(path)

proc waitSeenInFolder(folder: string, pid: Pid, timeoutSec = 5.0): bool =
  let deadline = getMonoTime() + initDuration(nanoseconds = int64(timeoutSec * 1e9))
  while pid notin appProcesses(folder) and getMonoTime() < deadline:
    sleep(20)
  pid in appProcesses(folder)

proc checkForceClose(appDir, externalDir: string) =
  let currentPath = appDir / "1.0.0" / "app.AppImage"
  createDir(parentDir(currentPath))
  writeFile(currentPath, "")
  let earlierPath = appDir / "0.9.0" / "old.AppImage"
  let bystanderPath = externalDir / "other.AppImage"

  var spawned: seq[Process]
  defer:
    for p in spawned:
      killAndReap(p)

  let polite = startAppChild(currentPath)
  spawned.add(polite)
  let stubborn = startAppChild(currentPath, stubborn = true)
  spawned.add(stubborn)
  # A copy from an earlier version still open after an update.
  let earlier = startAppChild(earlierPath)
  spawned.add(earlier)
  let bystander = startAppChild(bystanderPath, stubborn = true)
  spawned.add(bystander)

  let pids = appProcesses(appDir)
  check Pid(polite.processID) in pids
  check Pid(stubborn.processID) in pids
  check Pid(earlier.processID) in pids
  check Pid(bystander.processID) notin pids
  check posix.getpid() notin pids

  let started = getMonoTime()
  check forceClose(appDir, grace = 0.3)
  let elapsed = float(inNanoseconds(getMonoTime() - started)) / 1e9
  check elapsed < 3.0

  check polite.waitForExit(5000) == 128 + SIGTERM
  check earlier.waitForExit(5000) == 128 + SIGTERM
  check stubborn.waitForExit(5000) == 128 + SIGKILL
  check osproc.running(bystander)
  check appProcesses(appDir).len == 0
  # Calling forceClose when nothing is left succeeds quickly.
  check forceClose(appDir, grace = 0.3)

suite "processes":
  test "running finds the executable and the APPIMAGE variable and nothing else":
    withTempRoot root:
      let image = root / "App.AppImage"
      copyFileWithPermissions(sleepBinary(), image)
      let other = root / "Other.AppImage"
      writeFile(other, "")

      var spawned: seq[Process]
      defer:
        for p in spawned:
          killAndReap(p)

      check not processes.running(image)
      let byExe = startProcess(image, args = ["30"], options = {})
      spawned.add(byExe)
      check waitSeen(image)

      check not processes.running(other)
      let byEnv = startProcess(
        sleepBinary(),
        args = ["30"],
        env = childEnv({"APPIMAGE": other}),
        options = {},
      )
      spawned.add(byEnv)
      check waitSeen(other)

  test "forceClose stops every process of the app and nothing else (pidfd syscalls)":
    withTempRoot root:
      let appDir = root / "apps" / "artcraft"
      let externalDir = root / "external"
      createDir(appDir)
      createDir(externalDir)
      forceNoPidfd = false
      checkForceClose(appDir, externalDir)

  test "forceClose stops every process of the app and nothing else (ENOSYS fallback)":
    withTempRoot root:
      let appDir = root / "apps" / "artcraft"
      let externalDir = root / "external"
      createDir(appDir)
      createDir(externalDir)
      forceNoPidfd = true
      defer:
        forceNoPidfd = false
      checkForceClose(appDir, externalDir)

  test "runningPaths and runningRoots answer for many in one pass":
    withTempRoot root:
      let appDir = root / "apps" / "one"
      let idleDir = root / "apps" / "idle"
      let envDir = root / "apps" / "env"
      createDir(appDir / "1.0.0")
      createDir(idleDir)
      createDir(envDir)
      let image = appDir / "1.0.0" / "App.AppImage"
      copyFileWithPermissions(sleepBinary(), image)
      let idle = idleDir / "Idle.AppImage"
      writeFile(idle, "")
      let named = envDir / "Named.AppImage"
      let link = root / "link.AppImage"
      createSymlink(image, link)

      let child = startProcess(image, args = ["30"], options = {})
      defer:
        killAndReap(child)
      let other = startAppChild(named)
      defer:
        killAndReap(other)
      check waitSeen(image)
      check waitSeen(named)

      procScans = 0
      let paths = runningPaths([idle, image, named, link, root / "absent"])
      check procScans == 1
      check paths == [image, named, link].toHashSet

      procScans = 0
      let roots = runningRoots([idleDir, appDir, envDir, ""])
      check procScans == 1
      check roots == [appDir, envDir].toHashSet

      check runningPaths([]).len == 0
      check runningRoots([parentDir(getAppFilename())]).len == 0  # never ourselves

  test "a running file that was unlinked is still found":
    withTempRoot root:
      let image = root / "App.AppImage"
      copyFileWithPermissions(sleepBinary(), image)
      let child = startProcess(image, args = ["30"], options = {})
      defer:
        killAndReap(child)
      check waitSeen(image)
      removeFile(image)
      check processes.running(image)
      check image in runningPaths([root / "other", image])
      check root in runningRoots([root])
      check Pid(child.processID) in appProcesses(root)

  test "this system can hold processes":
    let missing = pidfdMissing()
    defer:
      forceNoPidfd = false
    forceNoPidfd = true
    check not processHandlesWork()
    forceNoPidfd = false
    if missing.len > 0:
      echo "  [SKIP] ", missing
      skip()
    else:
      check processHandlesWork()

  test "extra: running sees the current process, appProcesses never lists it":
    let selfExe = getAppFilename()
    check processes.running(selfExe)
    check posix.getpid() notin appProcesses(parentDir(selfExe))

  test "extra: folder prefix boundary does not match sibling folders":
    withTempRoot root:
      let appDir = root / "apps" / "app"
      let siblingDir = root / "apps" / "app2"
      createDir(appDir)
      createDir(siblingDir)

      let sibling = startAppChild(siblingDir / "1.0.0" / "sib.AppImage")
      defer:
        killAndReap(sibling)

      check appProcesses(appDir).len == 0
      check Pid(sibling.processID) in appProcesses(siblingDir)

  test "extra: forceClose stops a direct executable inside the app folder":
    withTempRoot root:
      let appDir = root / "apps" / "direct"
      let exePath = appDir / "1.0.0" / "App.AppImage"
      createDir(parentDir(exePath))
      copyFileWithPermissions(sleepBinary(), exePath)

      let child = startProcess(exePath, args = ["30"], options = {})
      defer:
        killAndReap(child)

      check waitSeenInFolder(appDir, Pid(child.processID))
      check forceClose(appDir, grace = 0.3)
      check child.waitForExit(5000) == 128 + SIGTERM
      check appProcesses(appDir).len == 0

  test "extra: symlinked app folder matches processes under resolved path":
    withTempRoot root:
      let realDir = root / "real" / "artcraft"
      let linkDir = root / "link"
      createDir(realDir)
      createSymlink(realDir, linkDir)

      let child = startAppChild(realDir / "1.0.0" / "App.AppImage")
      defer:
        killAndReap(child)

      check Pid(child.processID) in appProcesses(linkDir)
      check processes.running(linkDir / "1.0.0" / "App.AppImage")

  test "extra: pidfdOpen fails cleanly for non-existent pid":
    let missing = pidfdMissing()
    if missing.len > 0:
      echo "  [SKIP] ", missing
      skip()
    else:
      var raised = false
      try:
        discard posix.close(pidfdOpen(Pid(2_000_000_000)))
      except OSError as err:
        raised = true
        check err.errorCode == int32(ESRCH)
        check osErrorMsg(OSErrorCode(ESRCH)) in err.msg
      check raised

  test "a live file named like an unlinked one does not match the shorter name":
    withTempRoot root:
      let plain = root / "Foo"
      let named = root / "Foo (deleted)"
      copyFileWithPermissions(sleepBinary(), named)
      let child = startProcess(named, args = ["30"], options = {})
      defer:
        killAndReap(child)
      check waitSeen(named)
      check not processes.running(plain)
      check runningPaths([plain, named]) == [named].toHashSet
      writeFile(plain, "")  # nor once a file of that name exists
      check runningPaths([plain, named]) == [named].toHashSet

  test "runningRoots answers for a symlinked folder under the name it was given":
    withTempRoot root:
      let realExe = root / "real" / "by-exe"
      let realEnv = root / "real" / "by-env"
      createDir(realExe)
      createDir(realEnv)
      let linkExe = root / "link-exe"
      let linkEnv = root / "link-env"
      createSymlink(realExe, linkExe)
      createSymlink(realEnv, linkEnv)
      let image = realExe / "App.AppImage"
      copyFileWithPermissions(sleepBinary(), image)

      let direct = startProcess(image, args = ["30"], options = {})
      defer:
        killAndReap(direct)
      let started = startAppChild(realEnv / "App.AppImage")
      defer:
        killAndReap(started)
      check waitSeen(image)

      check runningRoots([linkExe, linkEnv]) == [linkExe, linkEnv].toHashSet

  test "asking about nothing never lists the processes":
    procScans = 0
    check runningPaths([]).len == 0
    check runningRoots([]).len == 0
    check runningRoots(["", ""]).len == 0
    check procScans == 0
