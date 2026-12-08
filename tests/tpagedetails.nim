## The App page's What's new and Versions panels (ui/pagedetails.nim), ported from the
## rules behind Python's test_app_page.py. Test names are the Python ones in words;
## widgets and clicks are not run.

import std/[options, os, strutils, tables, times, unittest]
import appglider/core/catalog
import appglider/github/[assets, http, releaseinfo]
import appglider/install/[library, records]
import appglider/ui/[appstatus, pagedetails, selfrules, viewlogic]
import ./[fakegithub, helpers, libfixture]

var fake = startFake()

template withLib(e, body: untyped) =
  let e = newLibEnv(fake)
  try:
    body
  finally:
    e.close()

proc release(version: string, prerelease = false, isLatest = true, notes = "",
             published = ""): Release =
  result = releaseFor(app, version, appimageBytes(), prerelease = prerelease)
  result.isLatest = isLatest
  result.notes = notes
  result.published = published

proc option(rel: Release): Option[ReleaseOption] =
  some(ReleaseOption(version: rel.version, release: some(rel)))

proc channels(checkedAt = epochTime()): ReleaseInfo =
  ReleaseInfo(stable: option(release("1.0.0")),
              preview: option(release("1.1.0-beta.1", prerelease = true, isLatest = false)),
              checkedAt: checkedAt)

proc repoApp(): App =
  result = app
  result.includePrereleases = false

proc inputsAfterScan(e: LibEnv): StatusInputs =
  let found = e.lib.scan()
  let gone = e.lib.missing()
  StatusInputs(
    installed: if app.id in found: some(found[app.id]) else: none(Installed),
    missing: if app.id in gone: some(gone[app.id]) else: none(Installed))

proc rowOf(target: App, inputs: StatusInputs, running = false): RowItem =
  RowItem(app: target, installed: inputs.installed, status: inputs.status(target, running),
          running: running)

proc clockAt(year: int, month: Month, day, hour, minute: int): float =
  dateTime(year, month, day, hour, minute, zone = local()).toTime.toUnixFloat

suite "app page versions":
  test "versions show the installed copy, the previous copy and their size":
    withLib e:
      discard e.install("1.0.0")
      discard e.install("1.1.0")
      let inputs = e.inputsAfterScan()
      let previous = previousCopy(inputs.installed)
      let details = versionDetails(repoApp(), inputs, previous)
      let size = getFileSize(inputs.installed.get.previous)
      check details.previous.shown
      check details.previous.text == "v1.0.0 · " & formatDownloadSize(size)
      check details.previous.tooltip == inputs.installed.get.previous
      check details.installed.text == "v1.1.0"
      check inputs.installed.get.path in details.installed.tooltip
      check details.checked == "Not checked"

  test "stable and preview versions and the check time come from the release info":
    var info = channels()
    var details = versionDetails(repoApp(), StatusInputs(info: some(info)),
                                 none(PreviousCopy))
    check details.stable.text == "v1.0.0"
    check details.stable.badge == LatestBadge
    check details.preview.shown
    check details.preview.text == "v1.1.0-beta.1"
    check details.preview.badge == PreReleaseBadge
    check details.checked.startsWith("Today ")
    info.preview = none(ReleaseOption)
    details = versionDetails(repoApp(), StatusInputs(info: some(info)), none(PreviousCopy))
    check not details.preview.shown

  test "a channel that was not checked, is missing or has no release says so":
    var details = versionDetails(repoApp(), StatusInputs(), none(PreviousCopy))
    check details.stable.text == "Not checked"
    check not details.preview.shown
    check not details.installed.shown
    check not details.previous.shown
    var info = channels()
    info.stable = none(ReleaseOption)
    info.preview = some(ReleaseOption(version: "2.0.0-rc.1", error: "No checksum."))
    details = versionDetails(repoApp(), StatusInputs(info: some(info)), none(PreviousCopy))
    check details.stable.text == "Unavailable"
    check details.preview.text == "v2.0.0-rc.1 · unavailable"
    check details.preview.tooltip == "No checksum."
    let only = StatusInputs(release: some(release("1.2.0-beta.1", prerelease = true,
                                                  isLatest = false)))
    details = versionDetails(repoApp(), only, none(PreviousCopy))
    check details.stable.text == "Unavailable"
    check details.preview.text == "v1.2.0-beta.1"

  test "an installed copy is marked latest only when it is the designated release":
    let installed = some(Installed(path: "/apps/Demo.AppImage", version: some("1.0.0"),
                                   managed: true))
    check versionDetails(repoApp(), StatusInputs(installed: installed,
                                                 info: some(channels())),
                         none(PreviousCopy)).installed.badge == LatestBadge
    check versionDetails(repoApp(), StatusInputs(installed: installed),
                         none(PreviousCopy)).installed.badge == ""
    var preview = installed
    preview.get.prerelease = true
    check versionDetails(repoApp(), StatusInputs(installed: preview),
                         none(PreviousCopy)).installed.badge == PreReleaseBadge

  test "failures note is red, offline is muted and a missing file shows its path":
    withLib e:
      discard e.install("1.0.0")
      var inputs = e.inputsAfterScan()
      inputs.error = "GitHub said no"
      var details = versionDetails(repoApp(), inputs, none(PreviousCopy))
      check details.note == "GitHub said no"
      check details.noteFailed
      inputs.error = unreachableText
      details = versionDetails(repoApp(), inputs, none(PreviousCopy))
      check details.note.startsWith("Offline")
      check not details.noteFailed
      let path = e.lib.scan()[app.id].path
      moveFile(path, path.parentDir / "moved.AppImage")
      inputs = e.inputsAfterScan()
      details = versionDetails(repoApp(), inputs, previousCopy(inputs.installed))
      check path in details.missingNote
      check details.installed.text == "v1.0.0 · file missing"
      check path in details.installed.tooltip
      check removalKind(rowOf(repoApp(), inputs)) == rakForgetMissing

  test "the check time names the day when it was not today":
    let now = clockAt(2026, mDec, 4, 15, 30)
    check checkedText(none(float), now) == "Not checked"
    check checkedText(some(clockAt(2026, mDec, 4, 9, 5)), now) == "Today 09:05"
    check checkedText(some(clockAt(2026, mJan, 5, 21, 56)), now) == "05 Jan 21:56"

suite "app page what's new":
  test "what's new shows the offered release with its date, size and link":
    let offered = release("1.4.0", notes = "## Changes\n\n- Faster import\n- Fixed a crash",
                          published = "2026-10-19")
    let summary = releaseSummary(repoApp(), StatusInputs(release: some(offered)))
    check summary.heading == "WHAT'S NEW IN 1.4.0"
    check summary.title == app.name & " 1.4.0"
    check summary.badge == LatestBadge
    check summary.meta == "Released 19 Oct 2026 · " & formatDownloadSize(offered.size) &
      " download · checked with the published checksum"
    check summary.notesEmpty == ""
    check summary.linkLabel == "On GitHub ↗"
    check summary.url == "https://github.com/" & app.repo & "/releases/tag/v1.4.0"

  test "missing notes say so and still link to the release":
    let summary = releaseSummary(repoApp(), StatusInputs(release: some(release("1.4.0"))))
    check summary.notesEmpty == "No release notes were published."
    check summary.url.endsWith("/releases/tag/v1.4.0")
    check "Released" notin summary.meta

  test "a release without a checksum says there is none to check":
    var offered = release("1.4.0")
    offered.sha256 = ""
    check releaseSummary(repoApp(), StatusInputs(release: some(offered))).meta.endsWith(
      "no published checksum to check it against")

  test "the channel's choice is offered when no release is held, else the releases page":
    let fromInfo = releaseSummary(repoApp(), StatusInputs(info: some(channels())))
    check fromInfo.title == app.name & " 1.0.0"
    var previews = repoApp()
    previews.includePrereleases = true
    check releaseSummary(previews, StatusInputs(info: some(channels()))).badge ==
      PreReleaseBadge
    let none = releaseSummary(repoApp(), StatusInputs())
    check none.heading == "WHAT'S NEW"
    check none.title == ""
    check none.meta == "Release notes appear after the releases have been checked."
    check none.linkLabel == "Releases on GitHub ↗"
    check none.url == repoApp().sourceUrl & "/releases"

  test "the helpers format dates, sizes, versions and links":
    check formatReleaseDate("2026-01-05") == "05 Jan 2026"
    check formatReleaseDate("garbage") == "garbage"
    check formatReleaseDate("2026-02-30") == "2026-02-30"
    check formatDownloadSize(84_400_000) == "84 MB"
    check formatDownloadSize(10) == "1 MB"
    check formatDownloadSize(2_500_000) == "2 MB"  # halves go to the even number
    check formatDownloadSize(2_500_000_000) == "2.5 GB"
    check versionText("1.2.3") == "v1.2.3"
    check versionText("nightly") == "nightly"
    const base = "https://github.com/o/r/releases/download/"
    check releasePageUrl(base & "studio-v0.6/App.AppImage") ==
      "https://github.com/o/r/releases/tag/studio-v0.6"
    check releasePageUrl(base & "v1%2B2/App.AppImage") ==
      "https://github.com/o/r/releases/tag/v1%2B2"
    check releasePageUrl(base & "studio/v0.6/App.AppImage") ==
      "https://github.com/o/r/releases/tag/studio/v0.6"

suite "app page roll back":
  test "roll back is a link on the previous copy line":
    withLib e:
      discard e.install("1.0.0")
      discard e.install("1.1.0")
      let inputs = e.inputsAfterScan()
      let previous = previousCopy(inputs.installed)
      var link = rollbackLink(rowOf(repoApp(), inputs), previous)
      check link.shown
      check link.enabled
      check link.hint == "Restore the kept copy"
      link = rollbackLink(rowOf(repoApp(), inputs, running = true), previous)
      check link.hint == "Close " & app.name & " first, or use Force close."
      check link.enabled
      var busy = inputs
      busy.working = "Updating"
      link = rollbackLink(rowOf(repoApp(), busy), previous)
      check not link.enabled
      check link.hint == WaitTip
      var fromFile = repoApp()
      fromFile.file = "App.AppImage"
      check not rollbackLink(rowOf(fromFile, inputs), previous).shown
      check not rollbackLink(rowOf(repoApp(), inputs), none(PreviousCopy)).shown

  test "skipped version without Linux AppImage shows a neutral note and tooltip":
    let rel = release("02.09.02.62", isLatest = false)
    let info = ReleaseInfo(
      stable: some(ReleaseOption(
        version: "02.09.02.62",
        release: some(rel),
        skippedVersion: "02.09.02.65",
      )),
      checkedAt: 1700000000.0,
    )
    let details = versionDetails(
      repoApp(),
      StatusInputs(release: some(rel), info: some(info)),
      none(PreviousCopy),
    )
    check details.stable.text == "v02.09.02.62"
    check details.stable.tooltip == "v02.09.02.65 has no Linux AppImage."
    check details.note == "v02.09.02.65 is out, but has no Linux AppImage."
    check not details.noteFailed
    # A real refresh error still takes precedence as a failed note
    let withErr = versionDetails(
      repoApp(),
      StatusInputs(release: some(rel), info: some(info), refreshError: "GitHub is busy."),
      none(PreviousCopy),
    )
    check withErr.note == "GitHub is busy."
    check withErr.noteFailed

fake.stopFake()
