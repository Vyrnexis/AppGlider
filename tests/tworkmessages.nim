## The result sentences of tests/test_error_messages.py, test_gui.py,
## test_install_commands.py, test_moves.py, test_repositories.py,
## test_catalog_address.py and test_window_ux.py, and the updates banner and announced
## versions of test_gui.py and test_self_update.py, without a window. Test names are the
## Python ones in words.

import std/[options, os, sequtils, strutils, tables, unittest]
import appglider/core/[cancel, catalog, catalogfile, preferences, qtini]
import appglider/github/[assets, download, http, releaseinfo]
import appglider/install/[hooks, library, records, selfupdate, updateall]
import appglider/ui/[appstatus, notices]
import ./[fakegithub, helpers, libfixture]

var fake = startFake()

template withLib(e, body: untyped) =
  let e = newLibEnv(fake)
  try:
    body
  finally:
    e.close()

proc summary(run: UpdateRun): string =
  ## The window's line for a run, as it fills it in from the worker's result.
  var firstError, firstWarning: string
  for _, text in run.errors:
    firstError = text
    break
  for _, text in run.warnings:
    firstWarning = text
    break
  updateAllNotice(run.updated.len, run.skippedRunning.len, run.buildChoices.len,
                  run.errors.len, firstError, run.stopped, run.cancelled, firstWarning)

proc ignoreStep(id: string, releases: OrderedTable[string, Release],
                errors: OrderedTable[string, string]) = discard

proc describeText(error: ref Exception): string = error.msg

proc versionsOf(apps: openArray[App]): Table[string, Option[string]] =
  for item in apps: result[item.id] = some("1.0.0")

proc updateRow(id, version: string, held = false): (RowItem, StatusInputs) =
  let target = App(id: id, name: id, repo: "owner/" & id, holdUpdates: held)
  let inputs = StatusInputs(
    installed: some(Installed(path: "/apps/" & id, version: some("1.0.0"), managed: true)),
    release: some(initRelease(version, "a.AppImage", "https://github.com/owner/" & id,
                              1, "0".repeat(64))))
  (RowItem(app: target, installed: inputs.installed, status: inputs.status(target)), inputs)

proc waitingFor(pairs: openArray[(RowItem, StatusInputs)]): OrderedTable[string, string] =
  var rows: seq[RowItem]
  var inputs: Table[string, StatusInputs]
  for (row, known) in pairs:
    rows.add row
    inputs[row.app.id] = known
  waitingUpdates(rows, inputs)

suite "update all summary":
  test "plural and empty results":
    proc counts(updated, failed: int, firstError = ""): string =
      updateAllNotice(updated, 0, 0, failed, firstError, "", false, "")
    check counts(1, 0) == "Updated 1 app."
    check counts(2, 0) == "Updated 2 apps."
    check counts(0, 0) == "All apps are up to date."
    check counts(1, 1, "No space.") == "Updated 1 app. No space."
    check counts(1, 2, "No space.") == "Updated 1 app. 2 updates failed."

  test "update all counts only apps that were really updated":
    withLib e:
      discard e.install("1.0.0")
      var offered = releaseFor(app, "1.0.0", appimageBytes("1.0.0"))
      var ops = opsFor(e.lib)
      ops.latest = proc (item: App, cancel: CancelToken): Release = offered
      var run = runUpdateAll(ops, [app], versionsOf([app]), nil, noProgress, ignoreStep,
                             describeText)
      check summary(run) == "All apps are up to date."
      check e.lib.scan()[app.id].version == some("1.0.0")
      offered = releaseFor(app, "1.1.0", appimageBytes("1.1.0"))
      e.fake.serve(offered, appimageBytes("1.1.0"))
      run = runUpdateAll(ops, [app], versionsOf([app]), nil, noProgress, ignoreStep,
                         describeText)
      check summary(run) == "Updated 1 app."
      check e.lib.scan()[app.id].version == some("1.1.0")

  test "update all stops once on a rate limit":
    let apps = @[starter[0], starter[1], starter[2]]
    var asked: seq[string]
    var ops: UpdateOps
    ops.following = proc (item: App, run: proc (item: App): Release {.closure.}): Release =
      run(item)
    ops.latest = proc (item: App, cancel: CancelToken): Release =
      asked.add item.id
      if item.id == apps[1].id:
        raise newRateLimited("api.github.com", 1000.0 + 61, 1000.0)
      releaseFor(item, "1.1.0", "payload")
    ops.install = proc (item: App, release: Release, cancel: CancelToken, progress: Progress,
                        warnings: var seq[string]) = discard
    let run = runUpdateAll(ops, apps, versionsOf(apps), nil, noProgress, ignoreStep,
                           describeText)
    check asked == @[apps[0].id, apps[1].id]
    let text = summary(run)
    check text.count("request limit") == 1
    check "about 2 minutes" in text
    check "Updated 1 app." in text

suite "install commands":
  test "an after-install warning reaches the result line":
    withLib e:
      e.lib.setInstallCommands(
        hooks.InstallCommands(after: script(e.root, "fail.sh", "exit 3\n")))
      let data = appimageBytes("1.0.0")
      let release = releaseFor(app, "1.0.0", data)
      e.fake.serve(release, data)
      var warnings: seq[string]
      discard e.lib.install(app, release, nil, noProgress, warnings)
      let text = installNotice(false, app.name, some(release), warnings)
      check text.startsWith("Installed " & app.name & " to v1.0.0.")
      check "The after-install command failed" in text
      check "exit code 3" in text
      check e.lib.records[app.id].version == some("1.0.0")
      check installNotice(true, app.name, some(release), []) ==
        "Updated " & app.name & " to v1.0.0."

  test "update all continues after a before failure on one app":
    withLib e:
      let first = starter[0]
      let second = starter[1]
      for target in [first, second]:
        discard e.install("1.0.0", target.id & "-1.0.0", target = target)
      var offered: Table[string, Release]
      for target in [first, second]:
        let data = appimageBytes(target.id & "-1.1.0")
        offered[target.id] = releaseFor(target, "1.1.0", data)
        e.fake.serve(offered[target.id], data)
      e.lib.setInstallCommands(hooks.InstallCommands(before: script(
        e.root, "pick.sh",
        "case \"$APPGLIDER_APP_ID\" in " & first.id & ") exit 7;; esac\nexit 0\n")))
      var ops = opsFor(e.lib)
      ops.latest = proc (item: App, cancel: CancelToken): Release = offered[item.id]
      let apps = [first, second]
      let run = runUpdateAll(ops, apps, versionsOf(apps), nil, noProgress, ignoreStep,
                             describeText)
      check e.lib.scan()[second.id].version == some("1.1.0")
      check e.lib.scan()[first.id].version == some("1.0.0")
      let text = summary(run)
      check text.startsWith("Updated 1 app. ")
      check "exit code 7" in text

suite "moved repositories":
  test "installing a moved app records the new address and says so":
    withLib e:
      let old = customApp("emmertex/lightcraft-classic", "Chromaforge")
      const newRepo = "emmertex/chromaforge"
      e.lib.addRepository(old)
      let release = e.lib.followingMoves(old, proc (current: App): Release =
        if current.repo == old.repo:
          raise newRepositoryMoved(old.repo, newRepo)
        releaseFor(current, "26.44.1", appimageBytes("chromaforge")))
      let current = e.lib.apps.filterIt(it.id == old.id)[0]
      check current.repo == newRepo
      let data = appimageBytes("chromaforge")
      e.fake.serve(release, data)
      discard e.lib.install(current, release, nil, noProgress)
      check old.id in e.lib.scan()
      let text = joinNotes(installNotice(false, current.name, some(release), []),
                           movesNote(e.lib.takeMoves()))
      check "moved to emmertex/chromaforge on GitHub" in text
      check text.startsWith("Installed Chromaforge to v26.44.1.")
      check movesNote(e.lib.takeMoves()) == ""  # said once
      check joinNotes("Done.", "") == "Done."
      check joinNotes("", "Moved.") == "Moved."

suite "update notifications":
  test "notifications are opt in and sent once per new version":
    var settings = initQtIni()
    check not notifyUpdates(settings)  # off by default
    setNotifyUpdates(settings, true)
    var waiting = waitingFor([updateRow("one", "1.1.0")])
    check updateAnnouncement(waiting, notifiedVersions(settings)) ==
      some("1 AppImage update available")
    setNotifiedVersions(settings, waiting)
    check updateAnnouncement(waiting, notifiedVersions(settings)).isNone  # already told
    waiting = waitingFor([updateRow("one", "1.2.0")])
    check updateAnnouncement(waiting, notifiedVersions(settings)).isSome
    setNotifiedVersions(settings, waiting)
    check toSeq(notifiedVersions(settings).pairs) == @[("one", "1.2.0")]
    check updateAnnouncement(waitingFor([updateRow("one", "1.0.0")]),
                             notifiedVersions(settings)).isNone

  test "a held update is not announced":
    check waitingFor([updateRow("one", "1.1.0", held = true)]).len == 0
    check updateAnnouncement(waitingFor([updateRow("one", "1.1.0", held = true)]),
                             initOrderedTable[string, string]()).isNone

  test "several updates are combined into one message":
    var rows: seq[(RowItem, StatusInputs)]
    for i in 1 .. 5:
      rows.add updateRow("app" & $i, "2.0.0")
    let waiting = waitingFor(rows)
    check waiting.len == 5
    check updateAnnouncement(waiting, initOrderedTable[string, string]()) ==
      some("5 AppImage updates available")

suite "updates banner":
  proc banner(settings: QtIni, rows: openArray[(RowItem, StatusInputs)],
              onUpdates = false): bool =
    var items: seq[RowItem]
    var inputs: Table[string, StatusInputs]
    var count = 0
    for (row, known) in rows:
      items.add row
      inputs[row.app.id] = known
      if row.status.mode == "update": inc count
    updatesBannerShown(count, onUpdates, waitingVersions(items, inputs), settings)

  proc close(settings: var QtIni, rows: openArray[(RowItem, StatusInputs)]) =
    var items: seq[RowItem]
    var inputs: Table[string, StatusInputs]
    for (row, known) in rows:
      items.add row
      inputs[row.app.id] = known
    dismissUpdatesBanner(settings, waitingVersions(items, inputs))

  test "a closed updates banner returns only for something new":
    withTempRoot dir:
      var settings = initQtIni()
      var rows = @[updateRow("solidcraft", "1.1.0"), updateRow("photocraft", "1.4.0")]
      check banner(settings, rows)
      close(settings, rows)
      check not banner(settings, rows)
      check banner(settings, rows, onUpdates = true)  # where Update all lives, it stays
      rows.delete(1)  # one fewer update is nothing new
      check not banner(settings, rows)
      rows[0] = updateRow("solidcraft", "1.1.1")
      check banner(settings, rows)
      close(settings, rows)
      rows.add updateRow("gridcraft", "1.2.0")
      check banner(settings, rows)
      check toSeq(dismissedVersions(settings).pairs) == @[("solidcraft", "1.1.1")]
      rows.delete(1)
      settings.save(dir / "settings.ini")
      check not banner(loadQtIni(dir / "settings.ini"), rows)

  test "an app being updated is not new when its update is waiting again":
    var settings = initQtIni()
    var busy = updateRow("one", "1.1.0")
    busy[1].working = "Updating"
    busy[0].status = busy[1].status(busy[0].app)
    let other = updateRow("two", "1.1.0")
    close(settings, [busy, other])
    check not banner(settings, [updateRow("one", "1.1.0"), other])

  test "closing it keeps AppGlider's own closed version":
    var settings = initQtIni()
    setDismissedVersions(settings, {NotifyKey: "9.0.0", "gone": "1.0.0"}.toOrderedTable)
    close(settings, [updateRow("one", "1.1.0")])
    check dismissedVersions(settings) == {"one": "1.1.0", NotifyKey: "9.0.0"}.toOrderedTable

suite "announced versions":
  proc told(settings: var QtIni, rows: openArray[(RowItem, StatusInputs)],
            own = SelfUpdate()): Option[string] =
    takeAnnouncement(settings, waitingFor(rows), own).summary

  test "a version that goes away and comes back is announced again":
    var settings = initQtIni()
    setNotifyUpdates(settings, true)
    check told(settings, [updateRow("one", "1.2.0")]).isSome
    check told(settings, [updateRow("one", "1.2.0")]).isNone
    check told(settings, [updateRow("one", "1.0.0")]).isNone  # no longer waiting
    check notifiedVersions(settings).len == 0
    check told(settings, [updateRow("one", "1.2.0")]).isSome

  test "with notifications off the record still follows what waits":
    var settings = initQtIni()
    check told(settings, [updateRow("one", "1.2.0")]).isNone
    check toSeq(notifiedVersions(settings).pairs) == @[("one", "1.2.0")]
    check not takeAnnouncement(settings, waitingFor([updateRow("one", "1.2.0")]),
                               SelfUpdate()).changed

  test "an unchecked session keeps AppGlider's remembered announcement":
    var settings = initQtIni()
    setNotifiedVersions(settings, {NotifyKey: "9.0.0"}.toOrderedTable)
    discard told(settings, [])
    check toSeq(notifiedVersions(settings).pairs) == @[(NotifyKey, "9.0.0")]
    discard told(settings, [], SelfUpdate(checkedAt: 1.0))  # checked: nothing waits
    check notifiedVersions(settings).len == 0

  test "an app being updated is still waiting":
    var settings = initQtIni()
    setNotifyUpdates(settings, true)
    check told(settings, [updateRow("one", "1.2.0")]).isSome
    var busy = updateRow("one", "1.2.0")
    busy[1].working = "Updating"
    busy[0].status = busy[1].status(busy[0].app)
    check told(settings, [busy]).isNone
    check told(settings, [updateRow("one", "1.2.0")]).isNone

suite "catalog import":
  test "import previews then adds only the new entries":
    withLib e:
      let parsed = catalogfile.parse(
        "format = 1\nname = \"Tools\"\n[[app]]\nrepo = \"owner/one\"\nname = \"One\"\n" &
        "description = \"First tool\"\n[[app]]\nrepo = \"https://evil.test/x/y\"\n" &
        "[[app]]\nrepo = \"" & starter[0].repo & "\"\nextra = 1\n")
      let before = e.lib.apps
      let plan = e.lib.planImport(parsed.entries)
      let question = catalogQuestion("Tools", parsed, plan)
      check question.startsWith("Tools\n")
      check "Add 1 new app (1 already in your library):" in question
      check "• One (owner/one)" in question
      check "Skipped 1 invalid entry." in question
      check e.lib.apps == before  # only previewing adds nothing
      let added = e.lib.importCatalog(parsed.entries).new.len
      check e.lib.apps[before.len .. ^1].mapIt(it.repo) == @["owner/one"]
      check "Added 1 app from Tools." in catalogAddedNote(added, "Tools")

  test "import reports unusable files without changing the library":
    withLib e:
      let before = e.lib.apps
      for text in ["format = 2", "not toml [", "name = 'no format'", ""]:
        let path = e.root / "catalog.toml"
        if text.len > 0: writeFile(path, text)
        else: removeFile(path)  # a missing file
        var note = ""
        try:
          discard catalogfile.read(path)
        except CatchableError as err:
          note = cannotImportNote("catalog.toml", err.msg)
        check note.startsWith("Cannot import catalog.toml: ")
      check e.lib.apps == before

  test "a preview with nothing new adds nothing":
    withLib e:
      let parsed = catalogfile.parse(
        "format = 1\n[[app]]\nrepo = \"" & starter[0].repo & "\"\n")
      let plan = e.lib.planImport(parsed.entries)
      check plan.new.len == 0
      check nothingNewNote("catalog.toml", plan.existing.len) ==
        "Nothing new in catalog.toml: all 1 app is already in your library."

  test "the example catalog previews then adds the example apps":
    let e = newLibEnv(fake, stocked = false)
    defer: e.close()
    let parsed = catalogfile.parse(ExampleCatalogText)
    var plan = e.lib.planImport(parsed.entries)
    check "ArtCraft apps and SolidCraft" in catalogQuestion(parsed.name, parsed, plan)
    check "… and 2 more" in catalogQuestion(parsed.name, parsed, plan)
    let added = e.lib.importCatalog(parsed.entries).new.len
    check e.lib.apps.len == 14
    check "Added 14 apps from artcraft.toml" in catalogAddedNote(added, "artcraft.toml")
    plan = e.lib.planImport(parsed.entries)  # everything is already there
    check plan.new.len == 0
    check "all 14 apps are already in your library" in
      nothingNewNote(parsed.name, plan.existing.len)

const
  address = "github.com/owner/repo/blob/main/apps.toml"
  raw = "https://raw.githubusercontent.com/owner/repo/main/apps.toml"
  rawKey = "raw.githubusercontent.com/owner/repo/main/apps.toml"
  shared = "format = 1\nname = \"Shared\"\n[[app]]\nrepo = \"someone/newapp\"\n"

proc fetched(e: LibEnv): tuple[parsed: Option[ParsedCatalog], note: string] =
  ## What the fetch worker hands back for `address`.
  try:
    (some(catalogfile.parse(e.client.catalogBytes(catalogAddress(address)))), "")
  except CatchableError as err:
    (none(ParsedCatalog), cannotFetchNote("apps.toml", err.msg))

suite "catalog address":
  test "an address downloads, previews and adds the apps":
    withLib e:
      check catalogAddress(address) == raw
      e.fake.route(rawKey, reply(200, shared))
      let before = e.lib.apps.len
      let got = e.fetched
      check got.note == ""
      let added = e.lib.importCatalog(got.parsed.get.entries).new.len
      check "Added 1 app from Shared." in catalogAddedNote(added, got.parsed.get.name)
      check e.lib.apps.len == before + 1

  test "an invalid address is an error and makes no request":
    withLib e:
      expect(ValueError):
        discard catalogAddress("https://example.com/apps.toml")
      check e.fake.requests.len == 0

  test "a missing file shows the error":
    withLib e:
      e.fake.route(rawKey, reply(404))
      check e.fetched.note == "Cannot fetch apps.toml: No catalog file was found there."

  test "a file that is not a catalog shows the error":
    withLib e:
      e.fake.route(rawKey, reply(200, "not = [valid"))
      let got = e.fetched
      check got.parsed.isNone
      check got.note.startsWith("Cannot fetch apps.toml: ")

suite "download failures":
  test "a bad checksum says what was kept":
    withLib e:
      let data = appimageBytes()
      var bad = releaseFor(app, "1.0.0", data)
      bad.sha256 = "0".repeat(64)
      e.fake.serve(bad, data)
      for (installed, tail) in [(true, "Your current version was kept."), (false, "Nothing")]:
        var message = ""
        try:
          e.client.download(bad, e.root / "file", nil, noProgress,
                            versionInstalled = installed)
        except ValueError as err:
          message = err.msg
        check "did not match the checksum the project published" in message
        check tail in message
