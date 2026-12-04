import std/[monotimes, options, os, strutils, times, unittest]
import appglider/core/catalog
import appglider/install/library
import appglider/ui/[launchrules, notices]

suite "launchrules":
  test "startFailureText includes exit code, log tail, path and FUSE advice":
    let plain = startFailureText(2, "/tmp/app.log", "boom")
    check "code 2" in plain
    check "boom" in plain
    check "/tmp/app.log" in plain
    check "FUSE" notin plain

    let fuse = startFailureText(127, "/tmp/app.log", "dlopen(): error loading libfuse.so.2")
    check "FUSE" in fuse or "fuse" in fuse.toLowerAscii
    check "code 127" in fuse

  test "takeDue splits watches at the deadline":
    let app = customApp("owner/demo")
    let t0 = getMonoTime()
    let w1 = newLaunchWatch(app, "/tmp/a.log", 1, "avLibrary", now = t0)
    let w2 = newLaunchWatch(app, "/tmp/b.log", 2, "avApp demo",
                            now = t0 + initDuration(milliseconds = 5000))
    var watches = @[w1, w2]
    let due = takeDue(watches, now = t0 + initDuration(milliseconds = StartupCheckMs))
    check due.len == 1
    check due[0].pid == 1
    check watches.len == 1
    check watches[0].pid == 2

  test "startupFailure reports non-zero exit once and ignores clean exit":
    let tmp = getTempDir() / "appglider_tlaunchrules_" & $getCurrentProcessId()
    createDir(tmp)
    defer: removeDir(tmp)
    let lib = newLibrary(tmp / "data", tmp / "apps")
    defer: lib.free()

    let app = customApp("owner/demo")
    let failLog = tmp / "fail.log"
    let okLog = tmp / "ok.log"
    let failPid = spawnProcess(@["/bin/sh", "-c", "echo failed_start; exit 3"], @[], tmp, failLog)
    lib.trackProcess(app.id, failPid)
    let okPid = spawnProcess(@["/bin/sh", "-c", "exit 0"], @[], tmp, okLog)
    lib.trackProcess("other", okPid)

    var failWatch = newLaunchWatch(app, failLog, failPid, "avLibrary")
    var found = none(StartupFailure)
    for _ in 0 .. 40:
      found = startupFailure(lib, failWatch)
      if found.isSome: break
      sleep(25)
    check found.isSome
    check "code 3" in found.get.note
    check "failed_start" in found.get.text
    # Taken once: second call returns none
    check startupFailure(lib, failWatch).isNone

    var okWatch = newLaunchWatch(app, okLog, okPid, "avLibrary")
    for _ in 0 .. 20:
      if lib.launchedProcess("other").isNone: break
      sleep(25)
    check startupFailure(lib, okWatch).isNone

  test "orphan notice formatting":
    check orphansButtonLabel(1) == "Review 1 unrecognised entry…"
    check orphansButtonLabel(3) == "Review 3 unrecognised entries…"
    check orphanEntryText("old-app", "1.2.3", "/apps/old.AppImage") ==
      "old-app v1.2.3 · /apps/old.AppImage"
    check orphanEntryText("old-app", "", "/apps/old.AppImage") ==
      "old-app · /apps/old.AppImage"
    check forgotOrphansNote(1) == "Forgot 1 unrecognised entry. No files were deleted."
    check forgotOrphansNote(2) == "Forgot 2 unrecognised entries. No files were deleted."
