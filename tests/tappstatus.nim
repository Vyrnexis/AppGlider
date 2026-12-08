## Unit tests for app status chips, priority rules and library view-model helpers.

import std/[options, sets, strutils, times, unittest]
import appglider/core/catalog
import appglider/github/[assets, http, releaseinfo]
import appglider/install/records
import appglider/ui/appstatus

proc makeApp(id = "github-owner__demo", name = "Demo", repo = "owner/demo",
             description = "A demo app", includePrereleases = false,
             holdUpdates = false): App =
  App(
    id: id,
    name: name,
    description: description,
    repo: repo,
    assetStem: "demo",
    includePrereleases: includePrereleases,
    holdUpdates: holdUpdates,
  )

proc makeManualApp(id = "file-0123456789ab", name = "LocalTool",
                   file = "LocalTool-1.0.AppImage"): App =
  App(id: id, name: name, file: file)

proc makeInstalled(version = some("1.0.0"), path = "/apps/Demo.AppImage",
                   prerelease = false, previous = ""): Installed =
  Installed(
    path: path,
    version: version,
    managed: true,
    prerelease: prerelease,
    previous: previous,
  )

proc makeRelease(version = "1.0.0", prerelease = false, isLatest = true): Release =
  initRelease(
    version = version,
    name = "Demo-" & version & "-x86_64.AppImage",
    url = "https://github.com/owner/demo/releases/download/v" & version &
      "/Demo-" & version & "-x86_64.AppImage",
    size = 1024,
    sha256 = "0".repeat(64),
    prerelease = prerelease,
    isLatest = isLatest,
  )

proc makeInfo(stable = none(ReleaseOption), preview = none(ReleaseOption),
              newerStable = none(ReleaseOption),
              checkedAt = epochTime()): ReleaseInfo =
  ReleaseInfo(
    stable: stable,
    preview: preview,
    newerStable: newerStable,
    checkedAt: checkedAt,
  )

suite "formatting helpers":
  test "versionText prefixes digits with v and handles empty/none":
    check versionText(none(string)) == "unknown"
    check versionText(some("")) == "unknown"
    check versionText("") == "unknown"
    check versionText(some("1.2.3")) == "v1.2.3"
    check versionText("0.9.7-beta.1") == "v0.9.7-beta.1"
    check versionText(some("v2.0.0")) == "v2.0.0"
    check versionText(some("nightly")) == "nightly"

  test "busyText formats with and without clamped progress":
    check busyText("Updating", none(int)) == "Updating…"
    check busyText("Installing", some(43)) == "Installing… 43%"
    check busyText("Updating", some(-10)) == "Updating… 0%"
    check busyText("Updating", some(150)) == "Updating… 100%"

suite "waitingVersion":
  test "returns newer release or build-required choice, none when not installed or not newer":
    let app = makeApp()
    let inst = some(makeInstalled(some("1.0.0")))
    let olderRel = some(makeRelease("1.0.0"))
    let newerRel = some(makeRelease("1.2.0"))
    check waitingVersion(app, none(Installed), newerRel, none(ReleaseInfo)).isNone
    check waitingVersion(app, inst, olderRel, none(ReleaseInfo)).isNone
    check waitingVersion(app, inst, newerRel, none(ReleaseInfo)) == some("1.2.0")

    let buildInfo = some(makeInfo(
      stable = some(ReleaseOption(version: "2.0.0", buildRequired: true, error: "choose"))
    ))
    check waitingVersion(app, inst, none(Release), buildInfo) == some("2.0.0")
    let sameBuildInfo = some(makeInfo(
      stable = some(ReleaseOption(version: "1.0.0", buildRequired: true, error: "choose"))
    ))
    check waitingVersion(app, inst, none(Release), sameBuildInfo).isNone

suite "appStatus priority ladder":
  test "busy with and without progress":
    let app = makeApp()
    let inst = some(makeInstalled())
    let s1 = appStatus(app, inst, some(makeRelease("2.0.0")), working = "Updating")
    check s1.mode == "cancel"
    check s1.state == "busy"
    check s1.text == "Updating…"

    let s2 = appStatus(app, inst, some(makeRelease("2.0.0")),
                       working = "Installing", progress = some(43))
    check s2.mode == "cancel"
    check s2.state == "busy"
    check s2.text == "Installing… 43%"
    check "latest release" notin s2.tooltip

  test "waiting in Update all keeps usual mode":
    let app = makeApp()
    let inst = some(makeInstalled(some("1.0.0")))
    let s = appStatus(app, inst, some(makeRelease("2.0.0")), working = Waiting)
    check s.mode == "update"
    check s.state == "none"
    check s.text == "Waiting"
    check "Waiting its turn in Update all" in s.tooltip

  test "update available":
    let app = makeApp()
    let inst = some(makeInstalled(some("1.0.0")))
    let rel = some(makeRelease("1.4.0", isLatest = true))
    let info = some(makeInfo(
      stable = some(ReleaseOption(version: "1.4.0", release: rel)),
      checkedAt = epochTime(),
    ))
    let s = appStatus(app, inst, rel, info = info)
    check s.mode == "update"
    check s.state == "update"
    check s.text == "↑ v1.4.0"
    check "Update available: v1.4.0" in s.tooltip
    check "v1.4.0 is GitHub's latest release." in s.tooltip
    check "Last checked " in s.tooltip
    check "check needed" notin s.tooltip

  test "choose build takes priority over update":
    let app = makeApp()
    let inst = some(makeInstalled(some("1.0.0")))
    let info = some(makeInfo(
      stable = some(ReleaseOption(version: "1.5.0", buildRequired: true, error: "Multiple"))
    ))
    let s = appStatus(app, inst, some(makeRelease("1.5.0")), info = info)
    check s.mode == "build"
    check s.state == "build"
    check s.text == "Choose build"
    check s.buildRequired
    check "Choose a build before updating" in s.tooltip

  test "held without and with pending update":
    let app = makeApp(holdUpdates = true)
    let inst = some(makeInstalled(some("1.0.0")))
    let same = appStatus(app, inst, some(makeRelease("1.0.0")))
    check same.mode == "launch"
    check same.state == "held"
    check same.text == "‖ Held"
    check "Held at v1.0.0" in same.tooltip
    check "available" notin same.tooltip

    let withNewer = appStatus(app, inst, some(makeRelease("2.3.0")))
    check withNewer.mode == "launch"
    check withNewer.state == "held"
    check withNewer.text == "‖ Held · v2.3.0 out"
    check "Held at v1.0.0 · v2.3.0 available" in withNewer.tooltip
    check not withNewer.buildRequired

    let buildInfo = some(makeInfo(
      stable = some(ReleaseOption(version: "2.4.0", buildRequired: true, error: "choose"))
    ))
    let withBuild = appStatus(app, inst, none(Release), info = buildInfo)
    check withBuild.mode == "launch"
    check withBuild.state == "held"
    check withBuild.text == "‖ Held · v2.4.0 out"
    check not withBuild.buildRequired

  test "missing file":
    let app = makeApp()
    let miss = some(makeInstalled(path = "/apps/Gone.AppImage"))
    let s = appStatus(app, none(Installed), none(Release), missing = miss)
    check s.mode == "reinstall"
    check s.state == "missing"
    check s.text == "⚠ File missing"
    check "/apps/Gone.AppImage" in s.tooltip
    check "Reinstall it, or forget the missing copy from its page" in s.tooltip

  test "refreshing":
    let app = makeApp()
    let inst = some(makeInstalled())
    let s = appStatus(app, inst, none(Release), refreshing = true)
    check s.mode == "launch"
    check s.state == "none"
    check s.text == "Checking…"
    check "Checking for updates…" in s.tooltip

  test "check failed on refreshError or error without release":
    let app = makeApp()
    let inst = some(makeInstalled())
    let s1 = appStatus(app, inst, some(makeRelease("1.0.0")), refreshError = "HTTP 500")
    check s1.mode == "launch"
    check s1.state == "failed"
    check s1.text == "Check failed"
    check "HTTP 500" in s1.tooltip

    let s2 = appStatus(app, inst, none(Release), error = "Rate limited")
    check s2.state == "failed"
    check s2.text == "Check failed"
    check "Rate limited" in s2.tooltip

    # When release is present and only `error` (not `refreshError`) is set, not failed
    let s3 = appStatus(app, inst, some(makeRelease("1.0.0")), error = "minor note")
    check s3.state == "ok"
    check s3.text == "✓ Up to date"

  test "offline keeps last known chip and adds offline detail":
    let app = makeApp()
    let inst = some(makeInstalled(some("1.0.0")))
    let rel = some(makeRelease("1.0.0"))
    let s = appStatus(app, inst, rel, refreshError = unreachableText)
    check s.mode == "launch"
    check s.state == "ok"
    check s.text == "✓ Up to date"
    check "Offline: could not reach GitHub. Showing what was known before." in s.tooltip

    let sUnchecked = appStatus(app, inst, none(Release), error = unreachableText)
    check sUnchecked.state == "none"
    check sUnchecked.text == "Not checked"
    check "Offline: could not reach GitHub. Showing what was known before." in sUnchecked.tooltip

  test "waiting for stable vs preview channel":
    let stableApp = makeApp(includePrereleases = false)
    let previewInst = some(makeInstalled(some("2.0.0-rc.1"), prerelease = true))
    let stableRel = some(makeRelease("1.9.0", prerelease = false))
    let sWait = appStatus(stableApp, previewInst, stableRel)
    check sWait.mode == "launch"
    check sWait.state == "preview"
    check sWait.text == "Waiting for stable"
    check "Waiting for a newer stable release" in sWait.tooltip

    let previewApp = makeApp(includePrereleases = true)
    let previewRel = some(makeRelease("2.0.0-rc.1", prerelease = true, isLatest = false))
    let sPrev = appStatus(previewApp, previewInst, previewRel)
    check sPrev.mode == "launch"
    check sPrev.state == "preview"
    check sPrev.text == "Preview channel"
    check "A preview version, which may be less reliable." in sPrev.tooltip
    check "v2.0.0-rc.1 is a pre-release." in sPrev.tooltip

  test "up to date, only previews, not checked, not installed":
    let app = makeApp()
    let inst = some(makeInstalled(some("1.0.0")))
    let rel = some(makeRelease("1.0.0"))
    let sOk = appStatus(app, inst, rel)
    check sOk.mode == "launch"
    check sOk.state == "ok"
    check sOk.text == "✓ Up to date"

    let onlyPrevInfo = some(makeInfo(
      stable = none(ReleaseOption),
      preview = some(ReleaseOption(version: "1.1.0-beta.1")),
      checkedAt = epochTime() - 600.0,
    ))
    let sOnlyPrev = appStatus(app, inst, none(Release), info = onlyPrevInfo)
    check sOnlyPrev.mode == "launch"
    check sOnlyPrev.state == "none"
    check sOnlyPrev.text == "Only previews"
    check "Only previews are available; enable previews to use them." in sOnlyPrev.tooltip
    check " · check needed" in sOnlyPrev.tooltip

    let sNotChecked = appStatus(app, inst, none(Release))
    check sNotChecked.mode == "launch"
    check sNotChecked.state == "none"
    check sNotChecked.text == "Not checked"
    check "Release information not checked" in sNotChecked.tooltip

    let sNotInstalled = appStatus(app, none(Installed), none(Release))
    check sNotInstalled.mode == "install"
    check sNotInstalled.state == "none"
    check sNotInstalled.text == "Not installed"
    check "Release checked when installing" in sNotInstalled.tooltip

  test "manual app states: installed, running, missing, busy, not installed":
    let mApp = makeManualApp()
    let inst = some(makeInstalled(some("1.0.0")))
    let sInst = appStatus(mApp, inst, none(Release))
    check sInst.mode == "launch"
    check sInst.state == "none"
    check sInst.text == ManualText
    check "Added from a file" in sInst.tooltip

    let sRun = appStatus(mApp, inst, none(Release), running = true)
    check sRun.mode == "launch"
    check sRun.state == "busy"
    check sRun.text == RunningText
    check sRun.tooltip.startsWith("Running now\nAdded from a file")

    let miss = some(makeInstalled(path = "/apps/LocalTool.AppImage"))
    let sMiss = appStatus(mApp, none(Installed), none(Release), missing = miss)
    check sMiss.mode == "replace"
    check sMiss.state == "missing"
    check sMiss.text == "⚠ File missing"
    check "/apps/LocalTool.AppImage" in sMiss.tooltip

    let sBusy = appStatus(mApp, inst, none(Release), working = "Replacing", progress = some(50))
    check sBusy.mode == "cancel"
    check sBusy.state == "busy"
    check sBusy.text == "Replacing… 50%"

    let sNone = appStatus(mApp, none(Installed), none(Release))
    check sNone.mode == "replace"
    check sNone.state == "none"
    check sNone.text == "Not installed"

  test "running replaces quiet chips and prepends tooltip on non-quiet chips":
    let app = makeApp()
    let inst = some(makeInstalled(some("1.0.0")))

    # Quiet chip: Up to date -> Running, "✓ " stripped in tooltip
    let sQuiet = appStatus(app, inst, some(makeRelease("1.0.0")), running = true)
    check sQuiet.mode == "launch"
    check sQuiet.state == "busy"
    check sQuiet.text == RunningText
    check sQuiet.tooltip.startsWith("Running now · Up to date")

    # Quiet chip: Not checked -> Running
    let sQuietUnchecked = appStatus(app, inst, none(Release), running = true)
    check sQuietUnchecked.state == "busy"
    check sQuietUnchecked.text == RunningText
    check sQuietUnchecked.tooltip.startsWith("Running now · Not checked")

    # Non-quiet chip: Update available -> keeps update chip, prepends "Running now"
    let sUpdate = appStatus(app, inst, some(makeRelease("2.0.0")), running = true)
    check sUpdate.mode == "update"
    check sUpdate.state == "update"
    check sUpdate.text == "↑ v2.0.0"
    check sUpdate.tooltip.startsWith("Running now\nUpdate available: v2.0.0")

    # Busy overrides running
    let sBusy = appStatus(app, inst, some(makeRelease("2.0.0")), working = "Updating", running = true)
    check sBusy.text == "Updating…"
    check "Running now" notin sBusy.tooltip

  test "StatusInputs.status delegates to appStatus":
    let app = makeApp()
    let inputs = StatusInputs(
      installed: some(makeInstalled(some("1.0.0"))),
      release: some(makeRelease("1.2.0")),
    )
    let s = inputs.status(app, running = true)
    check s.mode == "update"
    check s.text == "↑ v1.2.0"
    check s.tooltip.startsWith("Running now\n")

  test "skipped version without Linux AppImage keeps Up to date chip and explains in tooltip":
    let app = makeApp()
    let inst = some(makeInstalled(some("02.09.02.62")))
    let rel = makeRelease("02.09.02.62", isLatest = false)
    let info = some(makeInfo(
      stable = some(ReleaseOption(
        version: "02.09.02.62",
        release: some(rel),
        skippedVersion: "02.09.02.65",
      )),
    ))
    let s = appStatus(app, inst, some(rel), info = info)
    check s.mode == "launch"
    check s.state == "ok"
    check s.text == "✓ Up to date"
    check "v02.09.02.65 has no Linux AppImage." in s.tooltip

suite "library view model helpers":
  test "orderApps places pinned first, then customOrder, then A-Z case-insensitive":
    let a = makeApp(id = "a", name = "zebra")
    let b = makeApp(id = "b", name = "Alpha")
    let c = makeApp(id = "c", name = "beta")
    let d = makeApp(id = "d", name = "Delta")
    let e = makeApp(id = "e", name = "charlie")
    let pinned = toHashSet(["d", "e"])
    let custom = @["a", "e"]

    let ordered = orderApps([a, b, c, d, e], pinned, custom)
    # Pinned: e (in customOrder), then d (not in customOrder, A-Z)
    # Unpinned: a (in customOrder), then b ("Alpha"), then c ("beta")
    check ordered.len == 5
    check ordered[0].id == "e"
    check ordered[1].id == "d"
    check ordered[2].id == "a"
    check ordered[3].id == "b"
    check ordered[4].id == "c"

  test "filterRows handles filter tabs and case-insensitive query across fields":
    let appUpd = makeApp(id = "u", name = "Updater", repo = "acme/updater",
                         description = "Keeps tools current")
    let appOk = makeApp(id = "o", name = "Editor", repo = "org/text-pad",
                        description = "Fast notepad")
    let appMiss = makeApp(id = "m", name = "MissingApp", repo = "org/missing",
                          description = "Was here")
    let appAvail = makeApp(id = "n", name = "NewTool", repo = "org/new",
                           description = "Not installed yet")
    let appManual = makeManualApp(id = "file-abcdef012345", name = "Local",
                                  file = "MySpecial-1.0.AppImage")
    let appBuild = makeApp(id = "b", name = "Builder", repo = "org/builder",
                           description = "Needs build choice")

    let rows = @[
      RowItem(app: appUpd, installed: some(makeInstalled()),
              status: AppStatus(mode: "update", state: "update", text: "↑ v2.0.0")),
      RowItem(app: appOk, installed: some(makeInstalled()),
              status: AppStatus(mode: "launch", state: "ok", text: "✓ Up to date")),
      RowItem(app: appMiss, installed: none(Installed),
              status: AppStatus(mode: "reinstall", state: "missing", text: "⚠ File missing")),
      RowItem(app: appAvail, installed: none(Installed),
              status: AppStatus(mode: "install", state: "none", text: "Not installed")),
      RowItem(app: appManual, installed: some(makeInstalled()),
              status: AppStatus(mode: "launch", state: "none", text: ManualText)),
      RowItem(app: appBuild, installed: some(makeInstalled()),
              status: AppStatus(mode: "build", state: "build", text: "Choose build",
                                buildRequired: true)),
    ]

    check filterRows(rows, lfAll, "").len == 6
    let instRows = filterRows(rows, lfInstalled, "")
    check instRows.len == 5  # installed + missing, excludes appAvail
    check filterRows(rows, lfUpdates, "").len == 2  # appUpd + appBuild

    # An installed app currently updating stays visible in the Updates tab until done
    var busyUpdRow = rows[0]
    busyUpdRow.installed = some(Installed(path: "/tmp/a.AppImage", version: some("1.0")))
    busyUpdRow.status = AppStatus(mode: "cancel", state: "busy", text: "Updating… 42%")
    check filterRows([busyUpdRow], lfUpdates, "").len == 1
    # An app that only runs, with nothing to update, is not on the Updates tab
    var runningRow = rows[1]
    runningRow.status = AppStatus(mode: "launch", state: "busy", text: RunningText)
    check filterRows([runningRow], lfUpdates, "").len == 0

    # Query matching by name, description, repo, file (case-insensitive)
    check filterRows(rows, lfAll, "  NOTEPAD ").len == 1
    check filterRows(rows, lfAll, "acme/UPDATER").len == 1
    check filterRows(rows, lfAll, "myspecial").len == 1
    check filterRows(rows, lfUpdates, "builder").len == 1
    check filterRows(rows, lfUpdates, "editor").len == 0

    check updatesCount(rows) == 1  # only mode == "update"

  test "canReorder only allows lfAll and lfInstalled with empty trimmed query":
    check canReorder(lfAll, "")
    check canReorder(lfAll, "   ")
    check canReorder(lfInstalled, "")
    check not canReorder(lfAll, "foo")
    check not canReorder(lfInstalled, "a")
    check not canReorder(lfUpdates, "")
    check not canReorder(lfUpdates, "foo")

  test "formatTransferInfo formats speed and ETA":
    check formatTransferInfo(0.0, 1000) == ""
    check formatTransferInfo(512.0, 0) == "512 B/s"
    check formatTransferInfo(256.0 * 1024.0, 512'i64 * 1024'i64) == "256 KB/s · 2s"
    check formatTransferInfo(10.0 * 1024.0 * 1024.0, 50'i64 * 1024'i64 * 1024'i64) == "10.0 MB/s · 5s"
    check formatTransferInfo(1024.0 * 1024.0, 75'i64 * 1024'i64 * 1024'i64) == "1.0 MB/s · 1m 15s"
