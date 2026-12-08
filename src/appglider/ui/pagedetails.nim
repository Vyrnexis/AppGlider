## What the App page says in its What's new and Versions panels: the offered release's
## date and size, the installed, previous, stable and preview versions, and the notes
## under them. Pure Nim with no SDL or nimvcl dependencies so it can be tested headless.

import std/[math, options, strutils, times]
import ../core/catalog
import ../github/[assets, http, releaseinfo]
import ../install/[library, records]
import ./[appstatus, selfrules, viewlogic]

const
  PreReleaseBadge* = "Pre-release"
  LatestBadge* = "Latest"
  NoNotesText* = "No release notes were published."
  UncheckedMeta* = "Release notes appear after the releases have been checked."
  OfflineNote* = "Offline: could not reach GitHub. Showing what was known before."
  RestoreKeptHint* = "Restore the kept copy"

type
  ReleaseSummary* = object
    ## The head of the What's new panel.
    heading*, title*, badge*, meta*: string
    notesEmpty*: string  ## what stands in for notes the release does not have
    linkLabel*, url*: string

  VersionLine* = object
    ## One line of the Versions panel.
    shown*: bool
    text*, badge*, tooltip*: string

  VersionDetails* = object
    installed*, previous*, stable*, preview*: VersionLine
    checked*: string
    note*: string       ## a failed or offline check, or ""
    noteFailed*: bool
    missingNote*: string

  RollbackLink* = object
    ## Roll back on the Previous copy line.
    shown*, enabled*: bool
    hint*: string

# ------------------------------------------------------------------ helpers

proc formatDownloadSize*(size: int64): string =
  ## "84 MB" or "2.5 GB", in powers of a thousand, never "0 MB".
  if size >= 1_000_000_000:
    return formatFloat(size.float / 1e9, ffDecimal, 1) & " GB"
  var whole = size div 1_000_000
  let rest = size mod 1_000_000
  if rest > 500_000 or (rest == 500_000 and whole mod 2 == 1):
    inc whole
  $max(1'i64, whole) & " MB"

proc formatReleaseDate*(day: string): string =
  ## Turns an ISO date into 19 Oct 2026; an unreadable date is shown as it is.
  if day.len != 10 or day[4] != '-' or day[7] != '-': return day
  for i in [0, 1, 2, 3, 5, 6, 8, 9]:
    if day[i] notin Digits: return day
  let year = parseInt(day[0 .. 3])
  let month = parseInt(day[5 .. 6])
  let dom = parseInt(day[8 .. 9])
  if year < 1 or month notin 1 .. 12 or dom < 1 or
      dom > getDaysInMonth(Month(month), year):
    return day
  day[8 .. 9] & " " & ($Month(month))[0 .. 2] & " " & $year

proc releasePageUrl*(url: string): string =
  ## The release's page on GitHub, keeping the tag exactly as the download URL has it.
  const marker = "/releases/download/"
  let at = url.find(marker)
  if at < 0: return url
  let rest = url[at + marker.len .. ^1]
  let slash = rest.rfind('/')  # the file name has none, but the tag before it may
  url[0 ..< at] & "/releases/tag/" & (if slash < 0: rest else: rest[0 ..< slash])

proc checkedText*(checkedAt: Option[float], now = epochTime()): string =
  ## When the releases were last looked up.
  if checkedAt.isNone: return "Not checked"
  let moment = fromUnix(int64(floor(checkedAt.get))).local
  let today = fromUnix(int64(floor(now))).local
  if moment.year == today.year and moment.yearday == today.yearday:
    "Today " & moment.format("HH:mm")
  else:
    moment.format("dd MMM HH:mm")

proc releaseBadge*(prerelease, isLatest: bool): string =
  if prerelease: PreReleaseBadge
  elif isLatest: LatestBadge
  else: ""

# --------------------------------------------------------------- What's new

proc releaseSummary*(app: App, inputs: StatusInputs): ReleaseSummary =
  ## What the panel says about the release on offer, or that none is known yet.
  let offered = offeredRelease(inputs, app)
  if offered.isNone:
    return ReleaseSummary(
      heading: "WHAT'S NEW",
      meta: UncheckedMeta,
      linkLabel: "Releases on GitHub ↗",
      url: app.sourceUrl & "/releases")
  let release = offered.get
  var parts: seq[string]
  if release.published.len > 0:
    parts.add "Released " & formatReleaseDate(release.published)
  parts.add formatDownloadSize(release.size) & " download"
  parts.add(
    if release.sha256.len > 0: "checked with the published checksum"
    else: "no published checksum to check it against")
  ReleaseSummary(
    heading: "WHAT'S NEW IN " & release.version.toUpperAscii,
    title: app.name & " " & release.version,
    badge: releaseBadge(release.prerelease, release.isLatest),
    meta: parts.join(" · "),
    notesEmpty: if release.notes.strip().len == 0: NoNotesText else: "",
    linkLabel: "On GitHub ↗",
    url: releasePageUrl(release.url))

# ----------------------------------------------------------------- Versions

proc optionLine(option: Option[ReleaseOption], unchecked: bool): VersionLine =
  if option.isNone:
    return VersionLine(shown: true, text: if unchecked: "Not checked" else: "Unavailable")
  let found = option.get
  let tip =
    if found.error.len > 0: found.error
    elif found.skippedVersion.len > 0:
      versionText(found.skippedVersion) & " has no Linux AppImage."
    else: ""
  result = VersionLine(shown: true, text: versionText(found.version), tooltip: tip)
  if found.release.isNone:
    result.text.add " · unavailable"
  else:
    result.badge = releaseBadge(found.release.get.prerelease, found.release.get.isLatest)

proc versionDetails*(app: App, inputs: StatusInputs, previous: Option[PreviousCopy],
                     now = epochTime()): VersionDetails =
  ## The Versions panel of an app from a repository. `previous` is its kept copy.
  let info = inputs.info
  let release = inputs.release
  let missing = if inputs.installed.isNone: inputs.missing else: none(Installed)

  if inputs.installed.isSome:
    let item = inputs.installed.get
    let latest =
      if info.isSome and info.get.stable.isSome: info.get.stable.get.release
      else: release
    let isLatest = item.version.isSome and item.version.get.len > 0 and latest.isSome and
      item.version.get == latest.get.version and latest.get.isLatest
    result.installed = VersionLine(
      shown: true,
      text: versionText(item.version),
      badge: releaseBadge(item.prerelease, isLatest),
      tooltip: "Installed with AppGlider\n" & item.path)
  elif missing.isSome:
    result.installed = VersionLine(
      shown: true,
      text: versionText(missing.get.version) & " · file missing",
      tooltip: "No longer at\n" & missing.get.path)
  else:
    # "Installed: Not installed" says nothing the header chip does not.
    result.installed = VersionLine(text: "Not installed")

  if previous.isSome:
    let kept = previous.get
    result.previous = VersionLine(
      shown: true,
      text: versionText(kept.version) & " · " & formatDownloadSize(kept.size),
      badge: if kept.prerelease: PreReleaseBadge else: "",
      tooltip: kept.path)

  var stable, preview: Option[ReleaseOption]
  if info.isSome:
    stable = info.get.stable
    preview = info.get.preview
  elif release.isSome:
    let only = some(ReleaseOption(version: release.get.version, release: release))
    if release.get.prerelease: preview = only
    else: stable = only
  result.stable = optionLine(stable, info.isNone and release.isNone)
  if preview.isSome:
    result.preview = optionLine(preview, false)

  result.checked = checkedText(
    if info.isSome: some(info.get.checkedAt) else: none(float), now)
  let error = if inputs.refreshError.len > 0: inputs.refreshError else: inputs.error
  if error == unreachableText:
    result.note = OfflineNote  # being offline is not a failed check
  elif error.len > 0:
    result.note = error
    result.noteFailed = true
  elif info.isSome:
    let chosen = info.get.choice(app.includePrereleases)
    if chosen.isSome and chosen.get.skippedVersion.len > 0:
      result.note = versionText(chosen.get.skippedVersion) &
        " is out, but has no Linux AppImage."
  if missing.isSome:
    result.missingNote = "The file used to be at " & missing.get.path

proc rollbackLink*(item: RowItem, previous: Option[PreviousCopy]): RollbackLink =
  ## Roll back sits on the Previous copy line; an app added from a file has no Versions
  ## panel and keeps it in Manage instead.
  let managed = item.installed.isSome and item.installed.get.managed
  result.shown = managed and previous.isSome and not item.app.manual
  result.enabled = not isBusy(item.status)
  result.hint =
    if not result.enabled: WaitTip
    elif item.running: "Close " & item.app.name & " first, or use Force close."
    else: RestoreKeptHint
