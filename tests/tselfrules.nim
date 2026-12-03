## Tests for ui/selfrules.nim: AppGlider's own update banner, restart, schedule, tray
## hint, second launch and notice wrapping. Ported from the rules behind Python's
## test_self_update.py and test_window_ux.py; widgets and signals are not run.

import std/[options, os, posix, strutils, tables, unicode, unittest]
import appglider/instance
import appglider/core/[preferences, qtini]
import appglider/install/selfupdate
import appglider/ui/[checkrules, selfrules]
import ./[helpers, libfixture]

const Current = "0.8.1"

const
  Idle: SelfActivity = (false, false, false)
  Ready: SelfActivity = (true, false, false)

let NoApps: seq[WaitingUpdate] = @[]

proc found(tag: string, checkedAt = 1000.0): SelfUpdate =
  SelfUpdate(checkedAt: checkedAt, tag: tag)

proc image(path: string, extra = "x", executable = true): string =
  writeFile(path, appimageBytes(extra))
  var mode = {fpUserRead, fpUserWrite}
  if executable: mode.incl fpUserExec
  setFilePermissions(path, mode)
  path

proc chars(s: string): float32 = float32(s.runeLen)

suite "self-update banner":
  test "a newer release is available, with its notes and the update button":
    let view = selfBannerView("0.9.1", Idle, replaceable = true)
    check view.lead == "AppGlider 0.9.1"
    check view.rest == "is available"
    check view.button == "Update AppGlider"
    check view.notes
    check view.enabled
    check view.tip == ""

  test "without a replaceable image the button opens the releases page, task or not":
    let view = selfBannerView("0.9.1", (false, true, false), replaceable = false)
    check view.button == "Releases on GitHub ↗"
    check view.enabled
    check view.tip == ""

  test "a downloaded update is ready and offers the restart":
    let view = selfBannerView("0.9.1", Ready, replaceable = true)
    check view.lead & " " & view.rest ==
      "AppGlider 0.9.1 is ready. It starts the next time you open AppGlider."
    check view.button == "Restart now"
    check not view.notes
    check view.enabled
    check view.tip == ""

  test "the banner button is disabled while any task runs":
    let offered = selfBannerView("0.9.1", (false, true, false), replaceable = true)
    check not offered.enabled
    check offered.tip == "Wait for the current task to finish, or cancel it."
    let ready = selfBannerView("0.9.1", (true, true, false), replaceable = true)
    check ready.button == "Restart now"
    check not ready.enabled
    check ready.tip == WaitTip

  test "restart now waits for an update check and says why":
    let view = selfBannerView("0.9.1", (true, false, true), replaceable = true)
    check not view.enabled
    check "update check" in view.tip
    check restartRefusal(busy = false, checking = true) ==
      "Wait for the update check to finish, then try again."
    # A check does not hold back the download, only the restart.
    check selfBannerView("0.9.1", (false, false, true), replaceable = true).enabled

  test "restart now refuses while a task or a release check runs":
    check restartRefusal(busy = true, checking = false) == WaitTip
    check restartRefusal(busy = true, checking = true) == WaitTip
    check restartRefusal(busy = false, checking = true) == WaitForCheck
    check restartRefusal(busy = false, checking = false) == ""

  test "the line after a download says it is ready, with what was not updated":
    check readyMessage("0.9.1", "") == "AppGlider 0.9.1 is ready."
    let problem = "AppGlider 0.9.1 is ready. The menu shortcut was not updated: no"
    check readyMessage("0.9.1", problem) == problem

suite "restarting into a download":
  test "restart now refuses a file that is gone or not an AppImage":
    withTempRoot dir:
      let path = image(dir / "AppGlider-0.9.1-x86_64.AppImage")
      check startProblem(path) == ""
      removeFile(path)
      check "could not be found" in startProblem(path)
      check dir in startProblem(path)
      writeFile(path, "junk")
      check "AppImage" in startProblem(path)

  test "a file that is not executable is not started":
    withTempRoot dir:
      let path = image(dir / "AppGlider-0.9.1-x86_64.AppImage", executable = false)
      check startProblem(path) == "The new file is not executable."

  test "running the old file again offers the ready update, not a download":
    withTempRoot dir:
      let old = image(dir / "AppGlider-0.8.1-x86_64.AppImage", "old")
      let fresh = image(dir / "AppGlider-0.9.1-x86_64.AppImage", "new")
      let conf = dir / "settings.ini"
      var settings = initQtIni()
      record(settings, Downloaded(old: old, new: fresh, version: "0.9.1"), conf)
      let ready = readyUpdate(settings, some(old), Current, conf)
      check ready.isSome
      check ready.get.path == fresh
      let view = selfBannerView(ready.get.version, Ready, replaceable = true)
      check view.button == "Restart now"
      check "is ready" in view.rest

  test "a vanished ready file falls back to the usual banner":
    withTempRoot dir:
      let old = image(dir / "AppGlider-0.8.1-x86_64.AppImage", "old")
      let fresh = dir / "AppGlider-0.9.1-x86_64.AppImage"
      let conf = dir / "settings.ini"
      var settings = initQtIni()
      record(settings, Downloaded(old: old, new: fresh, version: "0.9.1"), conf)
      check readyUpdate(settings, some(old), Current, conf).isNone
      let saved = loadQtIni(conf)
      check selfReady(saved) == ""
      check selfReplaced(saved) == ""
      check selfBannerView("0.9.1", Idle, replaceable = true).button == "Update AppGlider"

suite "startup cleanup":
  test "startup skips the cleanup in smoke mode":
    withTempRoot dir:
      let old = image(dir / "AppGlider-0.8.1-x86_64.AppImage", "old")
      let fresh = image(dir / "AppGlider-0.9.1-x86_64.AppImage", "new")
      let conf = dir / "settings.ini"
      var settings = initQtIni()
      record(settings, Downloaded(old: old, new: fresh, version: "0.9.1"), conf)
      let before = readFile(conf)
      removeReplacedImage(true, conf, some(fresh))
      check fileExists(old)
      check readFile(conf) == before
      removeReplacedImage(false, conf, some(fresh))
      check not fileExists(old)
      check selfReplaced(loadQtIni(conf)) == ""

suite "self-check schedule":
  test "a schedule of only when I choose skips automatic checks":
    var settings = initQtIni()
    setCheckIntervalHours(settings, 0)
    check not automaticSelfCheck(settings)

  test "startup and schedule check AppGlider even when the apps are skipped":
    var settings = initQtIni()
    setCheckIntervalHours(settings, 6)
    check automaticSelfCheck(settings)
    check scheduleMs(6) == 21_600_000
    check shouldRunScheduledAppChecks(6, workBusy = false, checking = false,
                                      quitting = false, hasInstalled = true,
                                      quotaLow = false)
    check not shouldRunScheduledAppChecks(6, false, false, false, true, quotaLow = true)
    check not shouldRunScheduledAppChecks(6, workBusy = true, false, false, true, false)
    check not shouldRunScheduledAppChecks(6, false, checking = true, false, true, false)

  test "a scheduled check announces each version once when enabled":
    var settings = initQtIni()
    setNotifyUpdates(settings, true)
    let first = takeUpdateNotification(settings, NoApps, found("v0.9.1"), Current)
    check first.send
    check first.body == "AppGlider 0.9.1 is available."
    check first.changed
    check notifiedVersions(settings)[NotifyKey] == "0.9.1"
    let again = takeUpdateNotification(settings, NoApps, found("v0.9.1"), Current)
    check not again.send
    check not again.changed
    check takeUpdateNotification(settings, NoApps, found("v0.9.2"), Current).body ==
      "AppGlider 0.9.2 is available."

  test "nothing is sent while notifications are off":
    var settings = initQtIni()
    let quiet = takeUpdateNotification(settings, NoApps, found("v0.9.1"), Current)
    check not quiet.send
    check quiet.changed

  test "an announcement is dropped only once a check finds nothing newer":
    var settings = initQtIni()
    setNotifyUpdates(settings, true)
    discard takeUpdateNotification(settings, NoApps, found("v0.9.1"), Current)
    check not takeUpdateNotification(settings, NoApps, SelfUpdate(), Current).changed
    check NotifyKey in notifiedVersions(settings)
    check takeUpdateNotification(settings, NoApps, found(""), Current).changed
    check NotifyKey notin notifiedVersions(settings)

type FakeTimer = object
  ## Like the window's timer: setting what it already has changes nothing.
  ms: int
  on: bool
  starts: int

proc `interval=`(t: var FakeTimer, ms: int) =
  if ms == t.ms: return
  t.ms = ms
  if t.on: inc t.starts

proc `enabled=`(t: var FakeTimer, on: bool) =
  if on == t.on: return
  t.on = on
  if on: inc t.starts

suite "the schedule timer":
  test "only when I choose stops it, and each choice starts a whole new interval":
    var timer = FakeTimer(ms: 1000)
    restartSchedule(timer, 6)
    check timer.on
    check timer.ms == scheduleMs(6)
    check timer.starts == 1
    restartSchedule(timer, 0)
    check not timer.on
    check timer.starts == 1
    restartSchedule(timer, 6)
    check timer.on
    check timer.starts == 2
    restartSchedule(timer, 6)
    check timer.starts == 3
    restartSchedule(timer, 24)
    check timer.ms == scheduleMs(24)
    check timer.starts == 4

suite "tray hint":
  test "the first hide to the tray explains itself once":
    withTempRoot dir:
      let conf = dir / "settings.ini"
      var settings = initQtIni()
      check takeFirstHideHint(settings)
      check not takeFirstHideHint(settings)
      settings.save(conf)
      var reopened = loadQtIni(conf)
      check not takeFirstHideHint(reopened)
      check "tray" in readFile(conf)
      check FirstHideTitle == "AppGlider is still running"
      check FirstHideText ==
        "Use the tray icon to open it again, or choose Quit AppGlider there to exit."

suite "second launch":
  test "a second launch that cannot wake the first is reported":
    withTempRoot root:
      let dataDir = root / "data"
      let runtimeDir = root / "run"
      createDir(runtimeDir)
      withEnv("XDG_RUNTIME_DIR", runtimeDir):
        var opt = acquire(dataDir)
        doAssert opt.isSome
        var first = opt.take()
        defer: first.release()
        check posix.unlink(first.socketPath.cstring) == 0
        check secondLaunchReport(dataDir, quiet = false, timeoutMs = 200) ==
          "AppGlider is already running. Look for its icon in the system tray."

  test "a quiet second launch neither wakes nor reports":
    withTempRoot root:
      let dataDir = root / "data"
      let runtimeDir = root / "run"
      createDir(runtimeDir)
      withEnv("XDG_RUNTIME_DIR", runtimeDir):
        var opt = acquire(dataDir)
        doAssert opt.isSome
        var first = opt.take()
        defer: first.release()
        check secondLaunchReport(dataDir, quiet = true) == ""
        check not first.acceptWake()

suite "notice wrapping":
  test "a short notice stays on one line":
    check wrapLines("Saved.", 40, 3, chars) == @["Saved."]
    check wrapLines("", 40, 3, chars).len == 0

  test "a long notice wraps at spaces, up to three lines":
    check wrapLines("one two three four five", 9, 3, chars) ==
      @["one two", "three", "four five"]

  test "what does not fit in three lines ends in an ellipsis":
    let lines = wrapLines("aaaa bbbb cccc dddd eeee", 4, 3, chars)
    check lines == @["aaaa", "bbbb", "ccc…"]

  test "a word longer than a line is broken inside, between characters":
    check wrapLines("ééééééé x", 3, 3, chars) == @["ééé", "ééé", "é x"]
    # Even a line too narrow for one character makes progress.
    check wrapLines("ab", 0, 3, chars) == @["a", "b"]

  test "newlines read as spaces":
    check wrapLines("one\ntwo", 20, 3, chars) == @["one two"]

  test "the first line takes the words that fit after the bold start":
    check firstLineWords("is ready. It starts", 9, chars) == ("is ready.", "It starts")
    check firstLineWords("is", 1, chars) == ("", "is")
