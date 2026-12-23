## What an app's row and App page say about it: one status, worked out in one place,
## plus pure library-list view-model helpers (ordering, filtering, counts).
## Pure Nim with no SDL or nimvcl dependencies so it can be tested headless.

import std/[algorithm, options, sets, strutils, tables, times]
import ../core/catalog
import ../github/[assets, http, releaseinfo, versions]
import ../install/records

const
  Waiting* = "Waiting"
    ## The `working` state of an app that Update all has not reached yet.
  ManualText* = "◇ Manual"
  RunningText* = "▶ Running"
  QuietTexts* = ["✓ Up to date", "Only previews", "Not checked", ManualText]
    ## Chips that say nothing needing action: a running app shows "Running" in their place.

type
  AppStatus* = object
    ## The primary action (`mode`) and the status chip (`state`, `text`, `tooltip`).
    mode*, state*, text*, tooltip*: string
    buildRequired*: bool

  StatusInputs* = object
    ## What the window knows about one app, as its status, row and page take it.
    installed*: Option[Installed]
    release*: Option[Release]
    error*: string
    info*: Option[ReleaseInfo]
    refreshing*: bool
    refreshError*: string
    working*: string
    missing*: Option[Installed]

  LibraryFilter* = enum
    lfAll
    lfInstalled
    lfUpdates

  RowItem* = object
    app*: App
    installed*: Option[Installed]
    status*: AppStatus
    pinned*: bool
    running*: bool
    hasPrevious*: bool

proc versionText*(version: string): string =
  ## Show a version with a leading v when it starts with a digit.
  if version.len == 0 or version == UnknownVersion or version.startsWith(UnknownVersion & "+"):
    return "unknown"
  if version[0] in {'0' .. '9'}: "v" & version else: version

proc versionText*(version: Option[string]): string =
  ## Show an optional version with a leading v when it starts with a digit.
  if version.isNone or version.get.len == 0:
    return "unknown"
  versionText(version.get)

proc busyText*(working: string, progress: Option[int]): string =
  ## "Updating…", or "Updating… 43%" once the work reports how far it has come.
  if progress.isNone:
    return working & "…"
  working & "… " & $max(0, min(100, progress.get)) & "%"

proc formatTransferInfo*(bytesPerSec: float, remainingBytes: int64): string =
  ## Formats live download speed and optional ETA, e.g. "14.2 MB/s · 4s".
  if bytesPerSec <= 0.0:
    return ""
  let speed =
    if bytesPerSec >= 1024.0 * 1024.0:
      formatFloat(bytesPerSec / (1024.0 * 1024.0), ffDecimal, 1) & " MB/s"
    elif bytesPerSec >= 1024.0:
      $(int(bytesPerSec / 1024.0)) & " KB/s"
    else:
      $(int(bytesPerSec)) & " B/s"
  if remainingBytes <= 0:
    return speed
  let secs = int(float(remainingBytes) / bytesPerSec + 0.5)
  if secs <= 0:
    return speed
  let eta =
    if secs < 60: $secs & "s"
    elif secs < 3600: $(secs div 60) & "m " & $(secs mod 60) & "s"
    else: $(secs div 3600) & "h " & $((secs mod 3600) div 60) & "m"
  speed & " · " & eta

proc manualStatus*(installed: Option[Installed], working: string,
                   missing: Option[Installed], running = false,
                   progress = none(int)): AppStatus =
  ## An app added from a file has no releases: it is launched, replaced or removed.
  if working.len > 0:
    return AppStatus(mode: "cancel", state: "busy", text: busyText(working, progress),
                     tooltip: "", buildRequired: false)
  if installed.isSome:
    let tooltip = "Added from a file\nAppGlider cannot check it for updates"
    if running:
      return AppStatus(mode: "launch", state: "busy", text: RunningText,
                       tooltip: "Running now\n" & tooltip, buildRequired: false)
    return AppStatus(mode: "launch", state: "none", text: ManualText,
                     tooltip: tooltip, buildRequired: false)
  if missing.isSome:
    let tooltip = "The AppImage is no longer at " & missing.get.path &
      "\nChoose a file to replace it"
    return AppStatus(mode: "replace", state: "missing", text: "⚠ File missing",
                     tooltip: tooltip, buildRequired: false)
  AppStatus(mode: "replace", state: "none", text: "Not installed",
            tooltip: "", buildRequired: false)

proc waitingVersion*(app: App, installed: Option[Installed],
                     release: Option[Release],
                     info: Option[ReleaseInfo]): Option[string] =
  ## The newer version there is for an installed app, held or not: the known release, or
  ## one that needs a build choice before it can be installed.
  if installed.isNone:
    return none(string)
  if release.isSome and release.get.newerThan(installed.get.version):
    return some(release.get.version)
  let ch = if info.isSome: info.get.choice(app.includePrereleases) else: none(ReleaseOption)
  if ch.isSome and ch.get.buildRequired and
      versionKey(ch.get.version) > versionKey(installed.get.version.get("")):
    return some(ch.get.version)
  none(string)

proc appStatus*(app: App, installed: Option[Installed], release: Option[Release],
                error = "", info = none(ReleaseInfo), refreshing = false,
                refreshError = "", working = "", missing = none(Installed),
                running = false, progress = none(int)): AppStatus =
  ## Computes the primary action and status chip for one app.
  ## `missing` is AppGlider's record of an installation whose file has since gone.
  ## `running` says the installed copy is running now; `progress` is the percentage
  ## of the current work, shown in the busy chip when known.
  if app.manual:
    return manualStatus(installed, working, missing, running, progress)

  let held = installed.isSome and app.holdUpdates
  let newer = installed.isSome and release.isSome and
    release.get.newerThan(installed.get.version) and not held
  let ch = if info.isSome: info.get.choice(app.includePrereleases) else: none(ReleaseOption)
  let buildRequired = ch.isSome and ch.get.buildRequired and not held
  let pending = if held: waitingVersion(app, installed, release, info).get("") else: ""
  let waiting = installed.isSome and installed.get.prerelease and
    not app.includePrereleases and (info.isSome or release.isSome) and not newer and
    (release.isNone or some(release.get.version) != installed.get.version)

  let mode =
    if working.len > 0 and working != Waiting: "cancel"
    elif installed.isSome and buildRequired: "build"
    elif newer: "update"
    elif installed.isSome: "launch"
    elif missing.isSome: "reinstall"
    else: "install"

  # Offline is not a failed check: the row keeps what was known before.
  let effectiveError = if refreshError.len > 0: refreshError else: error
  let offline = effectiveError == unreachableText
  let stamp =
    if info.isSome: fromUnixFloat(info.get.checkedAt).local.format("dd MMM, HH:mm")
    else: ""

  var details: seq[string]
  var state, text: string

  if working == Waiting:
    state = "none"
    text = "Waiting"
    details.add "Waiting its turn in Update all"
  elif working.len > 0:
    state = "busy"
    text = busyText(working, progress)
  elif mode == "build":
    state = "build"
    text = "Choose build"
    details.add "Choose a build before updating"
  elif mode == "update" and release.isSome:
    state = "update"
    text = "↑ " & versionText(release.get.version)
    details.add "Update available: " & versionText(release.get.version)
  elif held and installed.isSome:
    state = "held"
    text = if pending.len > 0: "‖ Held · " & versionText(pending) & " out" else: "‖ Held"
    details.add(
      if pending.len > 0:
        "Held at " & versionText(installed.get.version) & " · " & versionText(pending) & " available"
      else:
        "Held at " & versionText(installed.get.version)
    )
  elif missing.isSome and installed.isNone:
    state = "missing"
    text = "⚠ File missing"
    details.add "The AppImage is no longer at " & missing.get.path
    details.add "Reinstall it, or forget the missing copy from its page"
  elif refreshing:
    state = "none"
    text = "Checking…"
    details.add "Checking for updates…"
  elif installed.isSome and not offline and
      (refreshError.len > 0 or (error.len > 0 and release.isNone)):
    state = "failed"
    text = "Check failed"
  elif waiting:
    state = "preview"
    text = "Waiting for stable"
    details.add "Waiting for a newer stable release"
  elif installed.isSome and installed.get.prerelease:
    state = "preview"
    text = "Preview channel"
    details.add "A preview version, which may be less reliable."
  elif installed.isSome and (release.isSome or ch.isSome):
    state = "ok"
    text = "✓ Up to date"
  elif installed.isSome and info.isSome and info.get.stable.isNone:
    state = "none"
    text = "Only previews"
    details.add "Only previews are available; enable previews to use them."
  elif installed.isSome:
    state = "none"
    text = "Not checked"
  else:
    state = "none"
    text = "Not installed"

  if release.isSome and state != "busy":
    if release.get.prerelease:
      details.add versionText(release.get.version) & " is a pre-release."
    elif release.get.isLatest:
      details.add versionText(release.get.version) & " is GitHub's latest release."

  if ch.isSome and ch.get.skippedVersion.len > 0 and state != "busy":
    details.add versionText(ch.get.skippedVersion) & " has no Linux AppImage."

  if offline:
    details.add "Offline: could not reach GitHub. Showing what was known before."
  elif effectiveError.len > 0:
    details.add effectiveError

  if installed.isNone:
    details.add "Release checked when installing"
  elif stamp.len > 0:
    details.add "Last checked " & stamp &
      (if info.isSome and not info.get.fresh(): " · check needed" else: "")
  else:
    details.add "Release information not checked"

  if running and installed.isSome and working.len == 0:
    if text in QuietTexts:
      var quiet = text
      quiet.removePrefix("✓ ")
      details.insert("Running now · " & quiet, 0)
      state = "busy"
      text = RunningText
    else:
      details.insert("Running now", 0)

  AppStatus(
    mode: mode,
    state: state,
    text: text,
    tooltip: details.join("\n"),
    buildRequired: buildRequired,
  )

proc status*(inputs: StatusInputs, app: App, running = false): AppStatus =
  appStatus(
    app,
    inputs.installed,
    inputs.release,
    inputs.error,
    inputs.info,
    inputs.refreshing,
    inputs.refreshError,
    inputs.working,
    inputs.missing,
    running,
  )

# ------------------------------------------------------- library view model

proc orderApps*(apps: openArray[App], pinned: HashSet[string],
                customOrder: openArray[string]): seq[App] =
  ## Orders apps with pinned apps on top, then custom order for apps that have
  ## a place, then A–Z case-insensitive by name for apps without a place.
  var place = initTable[string, int]()
  for i, id in customOrder:
    if id notin place:
      place[id] = i
  result = @apps
  result.sort(proc (a, b: App): int =
    let pa = if a.id in pinned: 0 else: 1
    let pb = if b.id in pinned: 0 else: 1
    result = cmp(pa, pb)
    if result != 0: return
    let hasA = a.id in place
    let hasB = b.id in place
    result = cmp(if hasA: 0 else: 1, if hasB: 0 else: 1)
    if result != 0: return
    if hasA:
      result = cmp(place[a.id], place[b.id])
      if result != 0: return
    result = cmp(a.name.toLowerAscii, b.name.toLowerAscii)
    if result != 0: return
    result = cmp(a.id, b.id)
  )

proc filterRows*(rows: openArray[RowItem], filter: LibraryFilter,
                 query: string): seq[RowItem] =
  ## Filters library rows by tab/filter and case-insensitive search query.
  let needle = query.strip().toLowerAscii
  for row in rows:
    case filter
    of lfAll:
      discard
    of lfInstalled:
      if row.installed.isNone and row.status.state != "missing":
        continue
    of lfUpdates:
      # A row being worked on stays; one that only runs is not an update.
      let isUpdating = row.status.state == "busy" and row.installed.isSome and
        row.status.text != RunningText
      if row.status.mode notin ["update", "build"] and
          row.status.state != "update" and not isUpdating:
        continue
    if needle.len > 0:
      if needle notin row.app.name.toLowerAscii and
          needle notin row.app.description.toLowerAscii and
          needle notin row.app.repo.toLowerAscii and
          needle notin row.app.file.toLowerAscii:
        continue
    result.add row

proc canReorder*(filter: LibraryFilter, query: string): bool =
  ## Reordering is allowed in All or Installed when no search query is active,
  ## never in Updates.
  filter in {lfAll, lfInstalled} and query.strip().len == 0

proc updatesCount*(rows: openArray[RowItem]): int =
  ## Count of rows whose primary action is an available update.
  for row in rows:
    if row.status.mode == "update":
      inc result
