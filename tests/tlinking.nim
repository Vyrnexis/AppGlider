## Tests for install/linking: an app added from a file that starts following its repository.

import std/[json, options, os, sequtils, strutils, tables, unittest]
import appglider/core/catalog
import appglider/github/[assets, download, http, releaseinfo, versions]
import appglider/install/[hooks, launchoptions, library, linking, manual, records]
import appglider/ui/appstatus
import ./[fakegithub, libfixture]

var fake = startFake()

template raisesWith(exc: typedesc, part: string, body: untyped) =
  var raised = false
  try:
    body
  except exc as err:
    raised = true
    checkpoint err.msg
    check part in err.msg
  check raised

const repo = "maker/sketchpad"

suite "linking an app added from a file":
  setup:
    let e = newLibEnv(fake, stocked = false)
    let lib = e.lib
    var listing = newJArray()

    proc add(version: string, payload = "one"): App =
      ## Adds Sketchpad from a file whose contents are `payload`.
      let source = e.external / "Sketchpad.AppImage"
      writeFile(source, appimageBytes(payload))
      result = manualApp("My Sketchpad", "Sketchpad.AppImage")
      discard lib.addFile(result, source, version, none(string))

    proc publish(version: string, payload: string, prerelease = false, at = repo): Release =
      ## A release on GitHub, newest first in the listing; a stable one becomes "Latest".
      let data = appimageBytes(payload)
      result = releaseNamed(customApp(at), version,
                            "sketchpad-" & version & "-" & architecture() & ".AppImage",
                            data, prerelease)
      fake.serve(result, data)
      let item = releaseJson(result, prerelease)
      listing = %(@[item] & listing.elems)
      fake.route("api.github.com/repos/" & at & "/releases", reply(200, $listing))
      if not prerelease:
        fake.route("api.github.com/repos/" & at & "/releases/latest", reply(200, $item))

    proc record(app: App): Installed = lib.records[app.id]
    proc files(): seq[string] =
      for name in ["library.json", "repositories.json"]:
        result.add readFile(lib.dataDir / name)
  teardown:
    e.close()

  test "a published file is recognised and everything tied to the app stays":
    let app = add("", "old")
    discard publish("1.1.0", "old")
    let newest = publish("1.3.0", "new")
    lib.setLaunchOptions(app.id, LaunchOptions(arguments: @["--dark"]))
    let before = record(app)
    let found = lib.inspectLink(app, "https://github.com/Maker/Sketchpad/releases")
    check (found.match, found.version, found.latest.version) == (fmFound, "1.1.0", "1.3.0")
    check lib.apps[0].manual  # looking changes nothing
    let linked = lib.linkApp(found)
    check (linked.id, linked.name, linked.repo, linked.manual) ==
      (app.id, "My Sketchpad", repo, false)
    let again = e.reopened()
    check again.apps == @[linked]
    let now = again.records[app.id]
    check (now.path, now.version) == (before.path, some("1.1.0"))
    check again.launchOptions(app.id).arguments == @["--dark"]
    # From here it is an ordinary app: the update is offered, installs, and rolls back.
    let status = appStatus(linked, some(now), some(newest))
    check (status.mode, status.text) == ("update", "↑ v1.3.0")
    let updated = again.install(linked, newest, nil, noProgress)
    check (updated.version, updated.previous) == (some("1.3.0"), before.path)
    check previousCopy(some(updated)).get.version == "1.1.0"
    again.rollback(linked)
    check (again.records[app.id].path, again.records[app.id].version) ==
      (before.path, some("1.1.0"))
    discard again.remove(linked)
    check again.scan().len == 0
    check again.apps == @[linked]  # unlike a manual app, it can be installed again

  test "a file GitHub does not have can be linked, and keeps its version":
    let app = add("1.0.0", "from the website")
    discard publish("1.3.0", "new")
    let found = lib.inspectLink(app, repo)
    check (found.match, found.version) == (fmNone, "1.0.0")
    discard lib.linkApp(found)
    check record(app).version == some("1.0.0")

  test "an unknown version is shown as unknown and is offered the update":
    let app = add("", "from the website")
    let newest = publish("1.3.0", "new")
    let linked = lib.linkApp(lib.inspectLink(app, repo))
    check versionText(record(app).version) == "unknown"
    check appStatus(linked, some(record(app)), some(newest)).mode == "update"
    let updated = lib.install(linked, newest, nil, noProgress)
    check versionText(previousCopy(some(updated)).get.version) == "unknown"
    lib.rollback(linked)
    check versionText(record(app).version) == "unknown"

  test "a copy that says it is newer than every release is refused":
    let app = add("2026.4.0", "from the website")
    discard publish("1.3.0", "new")
    raisesWith(ValueError, "looks newer"):
      discard lib.inspectLink(app, repo)
    check lib.apps == @[app]

  test "a version cut short in the record is completed from the file name":
    let source = e.external / "Sketchpad-0.2.0-dev.26-x86_64.AppImage"
    writeFile(source, appimageBytes("from the website"))
    let app = manualApp("Sketchpad", extractFilename(source))
    discard lib.addFile(app, source, "0.2.0", none(string))  # as 2.2.0 read it
    let newest = publish("0.2.0-dev.28", "new", prerelease = true)
    let found = lib.inspectLink(app, repo)
    check (found.match, found.version) == (fmNone, "0.2.0-dev.26")
    let linked = lib.linkApp(found)
    check record(app).version == some("0.2.0-dev.26")
    check appStatus(linked, some(record(app)), some(newest)).mode == "update"

  test "a finished version of a project with only previews is not trusted":
    let app = add("0.2.0", "from the website")
    let newest = publish("0.2.0-dev.28", "new", prerelease = true)
    let found = lib.inspectLink(app, repo)
    check (found.match, found.version) == (fmNone, "")
    let linked = lib.linkApp(found)
    check appStatus(linked, some(record(app)), some(newest)).mode == "update"

  test "a file that leaves out the ending of the latest release's tag can be linked":
    let app = add("1.2.0", "from the website")
    discard publish("1.2.0-insider", "new")
    check lib.inspectLink(app, repo).version == ""

  test "a finished version newer than the previews is still refused":
    let app = add("0.3.0", "from the website")
    discard publish("0.2.0-dev.28", "new", prerelease = true)
    raisesWith(ValueError, "looks newer"):
      discard lib.inspectLink(app, repo)

  test "a wrong version in the file does not matter once the release is known":
    let app = add("2026.4.0", "same")
    discard publish("1.3.0", "same")
    let found = lib.inspectLink(app, repo)
    check (found.match, found.version) == (fmFound, "1.3.0")
    let linked = lib.linkApp(found)
    let newer = publish("1.4.0", "newer")
    let updated = lib.install(linked, newer, nil, noProgress)
    check previousCopy(some(updated)).get.version == "1.3.0"  # not its folder's 2026.4.0

  test "a published preview is recorded as one":
    let app = add("", "beta")
    discard publish("1.3.0", "new")
    discard publish("1.4.0-beta.1", "beta", prerelease = true)
    let found = lib.inspectLink(app, repo)
    check (found.version, found.prerelease) == ("1.4.0-beta.1", true)
    let linked = lib.linkApp(found)
    check not linked.includePrereleases
    check record(app).prerelease
    check e.reopened().apps == @[linked]

  test "a project with only previews follows the preview channel":
    let app = add("0.1.0", "old")
    discard publish("0.2.0-beta.1", "beta", prerelease = true)
    let linked = lib.linkApp(lib.inspectLink(app, repo))
    check linked.includePrereleases
    check e.reopened().apps == @[linked]

  test "repositories that cannot be used are refused":
    let app = add("1.0.0")
    raisesWith(ValueError, "GitHub repository"):
      discard lib.inspectLink(app, "https://example.com/app")
    raisesWith(ValueError, ""):
      discard lib.inspectLink(app, "Vyrnexis/AppGlider")
    fake.route("api.github.com/repos/maker/empty/releases/latest",
               reply(200, $(%*{"tag_name": "v1.0.0", "prerelease": false, "assets": []})))
    fake.route("api.github.com/repos/maker/empty/releases", reply(200, "[]"))
    raisesWith(ValueError, ""):
      discard lib.inspectLink(app, "maker/empty")
    lib.addRepository(customApp(repo, "Sketchpad"))
    raisesWith(ValueError, "added from a file"):
      discard lib.inspectLink(lib.apps[1], "maker/other")

  test "a library that changed since the lookup is left alone":
    let app = add("1.0.0")
    discard publish("1.3.0", "new")
    let found = lib.inspectLink(app, repo)
    writeFile(record(app).path, appimageBytes("changed since"))
    let before = files()
    raisesWith(ValueError, "Look it up again"):
      discard lib.linkApp(found)
    check files() == before
    # The repository was added in the meantime.
    let fresh = lib.inspectLink(app, repo)
    lib.addRepository(customApp(repo, "Sketchpad"))
    let added = files()
    raisesWith(ValueError, "Look it up again"):  # nobody agreed to lose the new entry
      discard lib.linkApp(fresh)
    check files() == added

  test "an entry for the project with nothing installed is replaced":
    let app = add("1.0.0")
    discard publish("1.3.0", "new")
    let entry = customApp(repo, "Sketchpad")
    lib.addRepository(entry)
    lib.addRepository(customApp("maker/other", "Other"))
    lib.setLaunchOptions(entry.id, LaunchOptions(arguments: @["--dark"]))
    let before = files()
    let found = lib.inspectLink(app, repo)
    check found.replaces.get.id == entry.id
    check files() == before  # looking changes nothing
    lib.failWith("linking", "disk full")
    raisesWith(OSError, "disk full"):
      discard lib.linkApp(found)
    lib.testHook = nil
    check files() == before
    let linked = lib.linkApp(found)
    check lib.apps.mapIt(it.name) == @["My Sketchpad", "Other"]
    check linked.repo == repo
    check lib.launchOptions(entry.id).arguments.len == 0
    check fileExists(record(app).path)

  test "an entry that was removed since the lookup does not stop the link":
    let app = add("1.0.0")
    discard publish("1.3.0", "new")
    let entry = customApp(repo, "Sketchpad")
    lib.addRepository(entry)
    let found = lib.inspectLink(app, repo)
    lib.removeRepository(entry.id)
    check not lib.linkApp(found).manual

  test "an installed copy from the project is never replaced":
    let app = add("1.0.0")
    let release = publish("1.3.0", "new")
    let entry = customApp(repo, "Sketchpad")
    lib.addRepository(entry)
    let found = lib.inspectLink(app, repo)
    discard lib.install(entry, release, nil, noProgress)  # after the lookup
    let before = files()
    raisesWith(ValueError, "already have Sketchpad installed"):
      discard lib.linkApp(found)
    raisesWith(ValueError, "already have Sketchpad installed"):
      discard lib.inspectLink(app, repo)
    check files() == before

  test "a failed save leaves a working manual app":
    let app = add("1.0.0")
    discard publish("1.3.0", "new")
    lib.setUpdateHold(app.id, true)
    let found = lib.inspectLink(app, repo)
    let before = files()
    lib.failWith("linking", "disk full")  # after the record was written
    raisesWith(OSError, "disk full"):
      discard lib.linkApp(found)
    lib.testHook = nil
    check files() == before
    check lib.owned(app, record(app).path).len > 0
    check lib.apps[0].holdUpdates
    discard lib.linkApp(found)  # and it can be tried again
    check not lib.apps[0].manual

  test "a link cut short leaves a manual app that still works, and can be finished":
    let app = add("1.0.0", "one")
    let newer = e.external / "Newer.AppImage"
    writeFile(newer, appimageBytes("two"))
    lib.replaceFile(app, newer, "1.1.0")
    discard publish("1.1.5", "two")
    let found = lib.inspectLink(app, repo)
    let catalog = lib.dataDir / "repositories.json"
    let apps = readFile(catalog)
    discard lib.linkApp(found)
    writeFile(catalog, apps)  # as if AppGlider stopped before the last save
    let again = e.reopened()
    let manual = again.apps[0]
    check manual.manual
    again.rollback(manual)
    again.rollback(manual)
    check again.records[app.id].version == some("1.1.5")
    let linked = again.linkApp(again.inspectLink(manual, repo))
    check not linked.manual
    discard again.remove(linked)

  test "rolling back to a kept file of unknown version still offers updates":
    let app = add("", "one")
    let newer = e.external / "Newer.AppImage"
    writeFile(newer, appimageBytes("two"))
    lib.replaceFile(app, newer, "1.1.0")
    check record(app).previousVersion == some("")
    let newest = publish("1.3.0", "new")
    let linked = lib.linkApp(lib.inspectLink(app, repo))
    lib.rollback(linked)
    check versionText(record(app).version) == "unknown"
    check appStatus(linked, some(record(app)), some(newest)).mode == "update"

  test "a file in a folder named by an old bug survives an update and a roll back":
    let app = add("1.0.0", "one")
    let old = record(app).path
    let folder = parentDir(parentDir(old)) / "1.0.0+a+b12345678"
    moveDir(parentDir(old), folder)
    var saved = lib.records
    saved[app.id].path = folder / extractFilename(old)
    lib.saveRecords(saved)
    let newest = publish("1.3.0", "new")
    let linked = lib.linkApp(lib.inspectLink(app, repo))
    discard lib.install(linked, newest, nil, noProgress)
    lib.rollback(linked)
    check e.reopened().records[app.id].version == some("1.0.0")

  test "a file chosen before the link cannot replace the linked app":
    let app = add("1.0.0", "one")
    discard publish("1.3.0", "new")
    let found = lib.inspectLink(app, repo)
    let before = record(app)
    let newer = e.external / "Newer.AppImage"
    writeFile(newer, appimageBytes("two"))
    lib.setInstallCommands(InstallCommands(before: "true"))  # reported once the file is copied
    let linkNow: Progress = proc (message: string, done, total: int64) =
      {.cast(gcsafe).}:
        if lib.apps[0].manual: discard lib.linkApp(found)
    raisesWith(ValueError, "The library changed"):
      lib.replaceFile(app, newer, "1.1.0", progress = linkNow)
    check record(app).path == before.path
