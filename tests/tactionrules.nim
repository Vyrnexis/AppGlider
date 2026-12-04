## The rules behind the window's actions, from tests/test_error_messages.py,
## test_window_ux.py, test_gui.py, test_app_page.py and test_manual_apps.py, without a
## window: error wording, the questions asked first, what each action does and reports,
## Update all's summary, Sort A–Z, the pin limit and the retired Sort choice. Test names
## are the Python ones in words.

import std/[options, os, posix, sequtils, sets, strutils, tables, unittest]
import appglider/core/[cancel, catalog, preferences, qtini]
import appglider/github/[assets, http, releaseinfo]
import appglider/install/[library, manual, records, updateall]
import appglider/ui/[actionrules, appstatus, viewlogic]
import ./[fakegithub, helpers, libfixture]

var fake = startFake()

template withLib(e, body: untyped) =
  let e = newLibEnv(fake)
  try:
    body
  finally:
    e.close()

proc osError(code: cint, path = ""): ref Exception =
  newOSError(OSErrorCode(code), path)

proc example(id, name: string): App = App(id: id, repo: "example/" & id, name: name)

proc listed(lib: Library, id: string): Option[App] =
  for known in lib.apps:
    if known.id == id: return some(known)

proc installedAt(version: string): Option[Installed] =
  some(Installed(path: "/apps/x.AppImage", version: some(version), managed: true))

proc found(target: App, version: string): Option[Release] =
  some(releaseFor(target, version, "payload"))

suite "plain error wording":
  test "common errno values get a sentence and a next step":
    for (code, words) in [(ENOENT, "could not be found"), (ENOTDIR, "could not be found"),
                          (EBUSY, "in use")]:
      let text = describeError(osError(code, "/nowhere/apps/file.part"))
      check words in text
      check "Errno" notin text
      check "Additional info" notin text
    for (code, words) in [(ENOSPC, "not enough free disk space"),
                          (EDQUOT, "not enough free disk space"),
                          (EACCES, "not allowed"), (EPERM, "not allowed"),
                          (EROFS, "read-only"), (ENAMETOOLONG, "too long")]:
      let text = describeError(osError(code, "/nowhere/apps/file.part"))
      check words in text
      check "/nowhere/apps" in text
      check "file.part" notin text
      check "Settings → Storage" in text

  test "the sentences are the Python ones":
    check describeError(osError(EACCES, "/nowhere/apps/file.part")) ==
      "AppGlider is not allowed to change files in /nowhere/apps. Check the folder's " &
      "permissions or change the install folder in Settings → Storage."
    check describeError(osError(EROFS, "/nowhere/apps/file.part")) ==
      "The disk in /nowhere/apps is read-only. Choose a folder that can be written: " &
      "change the install folder in Settings → Storage."
    check describeError(osError(ENOENT, "/nowhere/apps/file.part")) ==
      "A file or folder in /nowhere/apps could not be found. It may have been moved or " &
      "deleted."

  test "a missing file name leaves the folder out":
    check describeError(osError(ENOSPC)).startsWith("There is not enough free disk space.")

  test "other errors keep their text":
    check describeError(newException(ValueError, "plain")) == "plain"

  test "an unknown os error gets a short reason not the raw errno text":
    check describeError(osError(EIO, "/x/y")) ==
      "Something went wrong: input/output error. " &
      "Try again; if it keeps happening, check the log."
    check describeError(newException(OSError, "odd")) == "odd"

  test "a move names the folder of the file it started from":
    withTempRoot(root):
      var text = ""
      try:
        moveFile(root / "gone" / "a", root / "b")
      except OSError:
        text = describeError(getCurrentException())
      check text.startsWith("A file or folder in " & root / "gone" & " could not be found.")

  test "a file that cannot be opened says why":
    withTempRoot(root):
      var text = ""
      try:
        discard readFile(root / "gone.png")
      except IOError:
        text = describeError(getCurrentException())
      check text.startsWith("A file or folder in " & root & " could not be found.")
      if getuid() != 0:
        let locked = root / "locked"
        writeFile(locked, "x")
        setFilePermissions(locked, {})
        try:
          discard readFile(locked)
        except IOError:
          text = describeError(getCurrentException())
        check text.startsWith("AppGlider is not allowed to change files in " & root & ".")

  test "a write error that carries its number is worded too":
    check describeError(newException(IOError, "errno: " & $ENOSPC & " `No space left`"))
      .startsWith("There is not enough free disk space.")
    check describeError(newException(IOError, "Could not write the download.")) ==
      "Could not write the download."

  test "a failure line names what could not be done":
    check failureNote("Couldn't uninstall PhotoCraft", "Why.") ==
      "Couldn't uninstall PhotoCraft: Why."
    check failureNote("", "Why.") == "Why."

suite "confirmations":
  test "cancel is the default and the checkbox starts unticked":
    let prompt = uninstallPrompt(app)
    check prompt.buttons == @["Uninstall", "Cancel"]
    check prompt.buttons[prompt.defaultButton] == "Cancel"
    check prompt.buttons[prompt.escapeButton] == "Cancel"
    check not prompt.checked
    check not prompt.accepted(prompt.escapeButton)

  test "the action button is reported":
    let prompt = removePrompt(app)
    check prompt.accepted(prompt.buttons.find("Remove"))
    check not prompt.accepted(prompt.buttons.find("Cancel"))

  test "uninstalling a repository app offers to remove it too":
    let prompt = uninstallPrompt(app)
    check prompt.title == "Uninstall " & app.name & "?"
    check prompt.text ==
      "This deletes the app file and the kept previous copy, and releases any hold " &
      "on updates. Your documents and the app's settings are kept."
    check prompt.checkbox == "Also remove from my library"

  test "uninstalling a manual app says it leaves the library":
    let own = manualApp("Sketchpad", "Sketchpad.AppImage")
    let prompt = uninstallPrompt(own)
    check prompt.text ==
      "Sketchpad was added from a file, so it also leaves your library. The file you " &
      "added is not touched. Your documents and the app's settings are kept."
    check prompt.checkbox == ""

  test "forgetting a missing copy asks in the app's own words":
    let prompt = forgetPrompt(app, "/apps/x.AppImage")
    check prompt.title == "Forget the missing " & app.name & " copy?"
    check prompt.text ==
      "AppGlider will stop tracking the AppImage it installed at\n/apps/x.AppImage\n" &
      "No files are deleted. You can install the app again afterwards."
    check prompt.buttons == @["Forget", "Cancel"]
    check prompt.checkbox == "Also remove from my library"
    let own = forgetPrompt(manualApp("Sketchpad", "Sketchpad.AppImage"), "/apps/s")
    check own.title == "Forget Sketchpad?"
    check own.text ==
      "The file AppGlider kept at\n/apps/s\nis gone. Sketchpad is removed from your " &
      "library, and its kept previous copy in AppGlider's apps folder is deleted. " &
      "The file you added is not touched."
    check own.checkbox == ""

  test "removing from the library asks first":
    let prompt = removePrompt(app)
    check prompt.title == "Remove " & app.name & " from the library?"
    check prompt.text ==
      app.name & " will no longer be listed. No application files are deleted."

  test "force close asks first and a stopped action offers it":
    let prompt = forceClosePrompt("Krita")
    check prompt.title == "Force close Krita?"
    check prompt.detail == "Any unsaved work in it will be lost."
    check prompt.buttons == @["Force close", "Cancel"]
    check prompt.defaultButton == 1
    let offer = runningPrompt("Krita", closeBeforeUninstall("Krita"))
    check offer.title == "Krita is running"
    check offer.text == "Krita is running."
    check offer.detail == "Close Krita before uninstalling it, or force close it."
    check offer.buttons == @["OK", "Force close…"]
    check offer.escapeButton == 0
    check closeBeforeRollback("Krita") ==
      "Close Krita before rolling it back, or force close it."
    check forceClosedNote("Krita", true) == "Closed Krita."
    check forceClosedNote("Krita", false) == "Krita is still running."

  test "the skipped apps are listed with a force close button for three of them":
    let apps = ["Krita", "GIMP", "Inkscape", "Blender"].mapIt(example(it.toLowerAscii, it))
    let one = skippedPrompt(apps[0 .. 0])
    check one.title == "Some apps are running"
    check one.text == "Update all skipped Krita because it is running."
    check one.detail == "Close them and press Update all again, or force close them " &
      "here. Unsaved work in a force closed app is lost."
    check one.buttons == @["OK", "Force close Krita…"]
    let four = skippedPrompt(apps)
    check four.text ==
      "Update all skipped Krita, GIMP, Inkscape, Blender because they are running."
    check four.buttons == @["OK", "Force close Krita…", "Force close GIMP…",
                            "Force close Inkscape…"]

suite "uninstall, remove and forget":
  test "each answer to the uninstall question":
    withLib e:
      discard e.install("1.0.0")
      check uninstallApp(e.lib, app, false) == "Uninstalled " & app.name &
        ". It stays in your library, so you can install it again."
      check app.id notin e.lib.scan()
      check e.lib.listed(app.id).isSome
      discard e.install("1.0.0")
      check uninstallApp(e.lib, app, true) ==
        "Uninstalled " & app.name & " and removed it from your library."
      check e.lib.listed(app.id).isNone

  test "uninstall drops a manual app":
    withLib e:
      let source = e.external / "Sketchpad.AppImage"
      write(source, appimageBytes("one"))
      let own = manualApp("Sketchpad", extractFilename(source))
      discard e.lib.addFile(own, source, "1.2.0", none(string))
      check uninstallApp(e.lib, own, false) ==
        "Uninstalled Sketchpad and removed it from your library."
      check e.lib.listed(own.id).isNone
      check fileExists(source)

  test "forgetting a missing copy can also remove the card":
    withLib e:
      removeFile(e.install("1.0.0").path)
      check forgetApp(e.lib, app, false) ==
        "Forgot the missing " & app.name & " copy. No files were deleted."
      check e.lib.listed(app.id).isSome
      removeFile(e.install("1.0.0").path)
      check forgetApp(e.lib, app, true) == "Forgot the missing " & app.name &
        " copy and removed it from your library. No files were deleted."
      check e.lib.listed(app.id).isNone

  test "remove from library is not the way out of a missing copy":
    let missing = RowItem(app: app, status: AppStatus(state: "missing"))
    check removalKind(missing) == rakForgetMissing
    withLib e:
      check removeApp(e.lib, app) ==
        "Removed " & app.name & " from the library. No application files were deleted."
      check e.lib.listed(app.id).isNone

suite "roll back":
  test "rolling back asks first and says the current version is kept":
    withLib e:
      discard e.install("1.0.0")
      discard e.install("1.1.0")
      let target = rollbackTarget(some(e.lib.scan()[app.id]))
      check target == "v1.0.0"
      let prompt = rollbackPrompt(app, target)
      check prompt.title == "Roll back " & app.name & "?"
      check prompt.text == "Go back to v1.0.0 of " & app.name &
        "? The current version is kept, so you can switch back to it."
      check prompt.buttons == @["Roll back", "Cancel"]
      check prompt.checkbox == "Hold at v1.0.0 so the newer version isn't offered again"
      check prompt.checked

  test "an app that cannot be held, or is held already, has no checkbox":
    check rollbackPrompt(manualApp("S", "S.AppImage"), "v1").checkbox == ""
    var held = app
    held.holdUpdates = true
    check rollbackPrompt(held, "v1").checkbox == ""
    check rollbackTarget(none(Installed)) == "the previous version"

  test "rollback holds the restored version when ticked":
    withLib e:
      discard e.install("1.0.0")
      discard e.install("1.1.0")
      check rollBackApp(e.lib, app, true, "v1.0.0") == "Restored the previous " &
        app.name & " version. It is held at v1.0.0, so the newer version isn't offered."
      check e.lib.scan()[app.id].version == some("1.0.0")
      check e.lib.listed(app.id).get.holdUpdates

  test "rollback without the tick sets no hold":
    withLib e:
      discard e.install("1.0.0")
      discard e.install("1.1.0")
      check rollBackApp(e.lib, app, false, "v1.0.0") ==
        "Restored the previous " & app.name & " version."
      check not e.lib.listed(app.id).get.holdUpdates

proc ignoreStep(id: string, releases: OrderedTable[string, Release],
                errors: OrderedTable[string, string]) = discard

proc describe(error: ref Exception): string = describeError(error)

let pair = @[example("first", "First"), example("second", "Second")]

proc runPair(failure: proc (): ref Exception {.closure.}): UpdateRun =
  ## A run over two apps with 1.1.0 waiting, where the first one fails with `failure`.
  var ops: UpdateOps
  ops.following = proc (item: App, run: proc (item: App): Release {.closure.}): Release =
    run(item)
  ops.latest = proc (item: App, cancel: CancelToken): Release =
    if item.id == "first": raise failure()
    releaseFor(item, "1.1.0", "payload")
  ops.install = proc (item: App, release: Release, cancel: CancelToken, progress: Progress,
                      warnings: var seq[string]) = discard
  var versions: Table[string, Option[string]]
  for item in pair: versions[item.id] = some("1.0.0")
  runUpdateAll(ops, pair, versions, nil, noProgress, ignoreStep, describe)

suite "update all":
  test "plural and empty results":
    check updateAllMessage(1, 0) == "Updated 1 app."
    check updateAllMessage(2, 0) == "Updated 2 apps."
    check updateAllMessage(0, 0) == "No apps were updated."
    check updateAllMessage(1, 1) == "Updated 1 app. 1 could not be updated."

  test "a stop reason comes first":
    check updateAllMessage(0, 0, "Could not reach GitHub.") ==
      "Could not reach GitHub. No apps were updated."

  test "update all summary names what was skipped":
    check updateAllMessage(3, 0, skipped = ["Krita", "GIMP"]) ==
      "Updated 3 apps. Skipped because running: Krita, GIMP. " &
      "Close them and press Update all again."
    check updateAllMessage(1, 0, cancelled = true) == "Cancelled. Updated 1 app."
    check updateAllMessage(0, 0, choices = ["A", "B"]) ==
      "No apps were updated. Needs a build choice: A, B."

  test "apps already up to date are named":
    check updateAllMessage(1, 0, upToDate = ["T3Code"]) ==
      "Updated 1 app. T3Code was already up to date."
    check updateAllMessage(0, 0, upToDate = ["A", "B"]) ==
      "No apps were updated. Already up to date: A, B."
    var ops: UpdateOps
    ops.following = proc (item: App, run: proc (item: App): Release {.closure.}): Release =
      run(item)
    ops.latest = proc (item: App, cancel: CancelToken): Release =
      releaseFor(item, if item.id == "first": "1.1.0" else: "1.0.0", "payload")
    ops.install = proc (item: App, release: Release, cancel: CancelToken, progress: Progress,
                        warnings: var seq[string]) = discard
    let versions = {"first": some("1.0.0"), "second": some("1.0.0")}.toTable
    let run = runUpdateAll(ops, pair, versions, nil, noProgress, ignoreStep, describe)
    check summaryMessage(summaryOf(run, []), pair) ==
      "Updated 1 app. Second was already up to date."

  test "an update that arrived during the run is named":
    check updateAllMessage(1, 0, arrived = ["T3Code"]) ==
      "Updated 1 app. T3Code's update arrived meanwhile; press Update all again."
    check updateAllMessage(1, 0, arrived = ["A", "B"]) ==
      "Updated 1 app. Updates arrived meanwhile: A, B; press Update all again."

  test "only apps outside the run's list count as arriving during it":
    let apps = @[example("ran", "Ran"), example("late", "Late"), example("pick", "Pick"),
                 example("chosen", "Chosen"), example("current", "Current"),
                 example("held", "Held")]
    var rows: seq[RowItem]
    var inputs: Table[string, StatusInputs]
    for item in apps:
      var target = item
      target.holdUpdates = item.id == "held"
      var known = StatusInputs(installed: installedAt("1.0.0"))
      if item.id in ["pick", "chosen"]:
        known.info = some(ReleaseInfo(checkedAt: 1000.0,
          stable: some(ReleaseOption(version: "2.0.0", buildRequired: true))))
      else:
        known.release = found(target, if item.id == "current": "1.0.0" else: "2.0.0")
      inputs[target.id] = known
      rows.add RowItem(app: target, installed: known.installed, status: known.status(target))
    var ops: UpdateOps
    ops.following = proc (item: App, run: proc (item: App): Release {.closure.}): Release =
      run(item)
    ops.latest = proc (item: App, cancel: CancelToken): Release =
      releaseFor(item, "2.0.0", "payload")
    ops.install = proc (item: App, release: Release, cancel: CancelToken, progress: Progress,
                        warnings: var seq[string]) = discard
    let run = runUpdateAll(ops, [apps[0]], {"ran": some("1.0.0")}.toTable, nil, noProgress,
                           ignoreStep, describe)
    # "ran" still shows an update here, as after a failure: it was in the list.
    var summary = summaryOf(run, ["chosen"])
    summary.noteArrivals(rows, inputs)
    check summary.arrived == @["late"]
    check summary.choices == @["chosen", "pick"]
    check summaryMessage(summary, apps) == "Updated 1 app. " &
      "Needs a build choice: Chosen, Pick. " &
      "Late's update arrived meanwhile; press Update all again."

  test "update all names a failed app and goes on with the rest":
    let run = runPair(proc (): ref Exception = newException(ValueError, "unexpected reply"))
    let summary = summaryOf(run, [])
    check summaryMessage(summary, pair) == "Updated 1 app. 1 could not be updated."
    check summary.errorList(pair) == "First: unexpected reply"
    check summary.skippedApps(pair).len == 0
    check UpdateFailedTitle == "Some apps couldn't be updated"

  test "update all skips a running app and goes on with the rest":
    let run = runPair(proc (): ref Exception =
      let error = newException(AppRunning, "First is running. Close it first.")
      error.appId = "first"
      error)
    let summary = summaryOf(run, [])
    check summaryMessage(summary, pair) == "Updated 1 app. Skipped because running: " &
      "First. Close it and press Update all again."
    check summary.skippedApps(pair) == @[pair[0]]
    check summary.errors.len == 0

  test "a file system failure is worded in the list of failed apps":
    let run = runPair(proc (): ref Exception = osError(ENOSPC, "/nowhere/apps/file.part"))
    check summaryOf(run, []).errorList(pair).startsWith(
      "First: There is not enough free disk space in /nowhere/apps.")

  test "apps left for a build choice are named once":
    let summary = summaryOf(UpdateRun(), ["second", "second"])
    check summary.choices == @["second"]
    check summaryMessage(summary, pair) ==
      "No apps were updated. Needs a build choice: Second."

  test "after-install warnings follow the line":
    check withWarnings("Done.", []) == "Done."
    check withWarnings("Done.", ["It failed."]) == "Done. It failed."
    check withWarnings("Done.", ["a", "b"]) == "Done. 2 after-install commands failed."

proc by(names: openArray[string]): seq[App] =
  names.mapIt(example(it.toLowerAscii, it))

suite "reports that ask several things":
  test "nothing more is shown once the app quits during a dialog":
    var shown: seq[string]
    var quitting = false
    proc stopped() {.closure.} = shown.add("stopped")
    proc skipped() {.closure.} =
      shown.add("skipped")
      quitting = true  # asked to quit while this one was up
    proc errors() {.closure.} = shown.add("errors")
    proc gone(): bool {.closure.} = quitting
    let steps: array[3, proc()] = [stopped, skipped, errors]
    runInTurn(steps, gone)
    check shown == @["stopped", "skipped"]

  test "a held result waits for the dialog, and one with its own holds back the next":
    var held = @["first", "second"]
    var shown: seq[string]
    var dialog = true
    proc blocked(): bool {.closure.} = dialog
    proc show(item: string) {.closure.} =
      shown.add item
      dialog = item == "first"
    showWaiting(held, blocked, show)
    check shown.len == 0
    check held.len == 2
    dialog = false
    showWaiting(held, blocked, show)
    check shown == @["first"]
    check held == @["second"]
    dialog = false
    showWaiting(held, blocked, show)
    check shown == @["first", "second"]
    check held.len == 0

suite "sort a-z":
  test "sort alphabetically asks first and keeps pinned apps on top":
    let prompt = sortPrompt()
    check prompt.title == "Sort the library A–Z?"
    check prompt.text == "This replaces your own order. Pinned apps stay on top."
    check prompt.buttons == @["Replace my order", "Cancel"]
    check prompt.defaultButton == 1
    let apps = by(["delta", "Alpha", "charlie", "Bravo"])
    let order = alphabeticalOrder(apps)
    check order == @["alpha", "bravo", "charlie", "delta"]
    check orderApps(apps, ["charlie"].toHashSet, order).mapIt(it.id) ==
      @["charlie", "alpha", "bravo", "delta"]

  test "library options are disabled with fewer than two apps":
    check not canSort(0, false)
    check not canSort(1, false)
    check canSort(2, false)
    check not canSort(2, true)
    check sortTip(false) == "Sort A–Z. To set your own order, drag rows by their handle."
    check sortTip(true) == "Wait for the current task to finish, or cancel it."

suite "pins":
  test "pinning past the limit says so":
    var pinned: HashSet[string]
    check togglePinned(pinned, "a", limit = 1)
    check not togglePinned(pinned, "b", limit = 1)
    check pinned == ["a"].toHashSet
    check pinLimitNote(1) == "You can pin up to 1 apps."
    check pinLimitNote() == "You can pin up to 100 apps."
    check togglePinned(pinned, "a", limit = 1)  # unpinning is never refused
    check pinned.len == 0

  test "a refused pin is explained beside the switch":
    var pinned: HashSet[string]
    check not togglePinned(pinned, "a", limit = 0)
    check "limit" in PinRefusedHint
    check PinHint == "Show first in the library"

suite "the retired sort box":
  # Catalog order; "echo" and "alpha" are installed and "echo" has an update.
  let apps = by(["delta", "alpha", "charlie", "echo", "bravo"])
  var inputs: Table[string, StatusInputs]
  inputs["alpha"] = StatusInputs(installed: installedAt("1.0.0"),
                                 release: found(apps[1], "1.0.0"))
  inputs["echo"] = StatusInputs(installed: installedAt("1.0.0"),
                                release: found(apps[3], "1.1.0"))
  let names = @["alpha", "bravo", "charlie", "delta", "echo"]

  test "a legacy sort choice becomes the order it showed":
    for (mode, order) in [
        ("name", names),
        ("installed", @["alpha", "echo", "bravo", "charlie", "delta"]),
        ("updates", @["echo", "alpha", "bravo", "charlie", "delta"]),
        ("added", apps.mapIt(it.id)),
        ("custom", names)]:
      var settings = parseQtIni("[library]\nsort=" & mode & "\n")
      check migrateLegacySort(settings, apps, inputs)
      check not settings.contains("library/sort")
      check customOrder(settings) == order
      check orderApps(apps, initHashSet[string](), customOrder(settings))
        .mapIt(it.id) == order

  test "a held app does not count as an update":
    var held = apps
    held[3].holdUpdates = true
    var settings = parseQtIni("[library]\nsort=updates\n")
    check migrateLegacySort(settings, held, inputs)
    check customOrder(settings) == @["alpha", "echo", "bravo", "charlie", "delta"]

  test "an existing order is kept, and nothing happens without apps or a choice":
    var settings = parseQtIni("[library]\nsort=installed\n")
    check not migrateLegacySort(settings, newSeq[App](), inputs)
    check settings.contains("library/sort")
    settings.setCustomOrder(["bravo", "delta"])
    check migrateLegacySort(settings, apps, inputs)
    check customOrder(settings) == @["bravo", "delta"]
    check not settings.contains("library/sort")
    check not migrateLegacySort(settings, apps, inputs)

fake.stopFake()
