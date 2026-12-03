## Rules the window follows that need no widgets: row order and filters, menus and
## buttons, the tray, the App page's sources and a few size and label helpers.
## Pure Nim with no SDL or nimvcl dependencies so it can be tested headless.

import std/[options, os, sets, strutils, tables]
import ../core/[catalog, preferences, qtini]
import ../version
import ../github/[assets, releaseinfo]
import ../install/[place, records, selfupdate]
import ./appstatus

# ------------------------------------------------------- labels and badges

proc primaryButtonLabel*(mode: string): string =
  case mode
  of "update": "Update"
  of "build": "Choose build"
  of "launch": "Launch"
  of "install": "Install"
  of "reinstall": "Reinstall"
  of "replace": "Replace…"
  of "cancel": "Cancel"
  else: "Launch"

proc appInitial*(name: string): string =
  for ch in name:
    if ch in {'A'..'Z', 'a'..'z', '0'..'9'}:
      return $ch.toUpperAscii
  if name.len > 0: $name[0] else: "A"

proc badgeColorHex*(appId: string, dark: bool): string =
  const darkPalette = ["#8fb3ff", "#6fcf97", "#f0b860", "#c7a6ff", "#4fc8c8", "#ff8a8a"]
  const lightPalette = ["#3563d8", "#1f8a4c", "#9a6512", "#7044c4", "#0f7c80", "#b22b2b"]
  var h = 0'u32
  for ch in appId:
    h = h * 31'u32 + uint32(ord(ch))
  let idx = int(h mod uint32(darkPalette.len))
  if dark: darkPalette[idx] else: lightPalette[idx]

proc formatBytes*(bytes: int64): string =
  let b = max(bytes, 0'i64)
  if b < 1024:
    return $b & " B"
  let kb = float(b) / 1024.0
  if kb < 1024.0:
    return formatFloat(kb, ffDecimal, 1) & " KB"
  let mb = kb / 1024.0
  if mb < 1024.0:
    return formatFloat(mb, ffDecimal, 1) & " MB"
  let gb = mb / 1024.0
  formatFloat(gb, ffDecimal, 2) & " GB"

# ------------------------------------------------------------ library list

proc pillLabels*(allCount, installedCount: int): tuple[allLbl, instLbl: string] =
  let a = if allCount > 0: "All " & $allCount else: "All"
  let i = if installedCount > 0: "Installed " & $installedCount else: "Installed"
  (a, i)

proc installedCount*(rows: openArray[RowItem]): int =
  ## The count on the Installed pill: installed apps and those whose file went missing.
  for r in rows:
    if r.installed.isSome or r.status.state == "missing":
      inc result

proc emptyListMessage*(totalRows: int, onUpdates: bool, query: string): string =
  ## What the list says when no row passes the filter.
  if query.strip().len > 0:
    "No apps match \"" & query.strip() & "\"."
  elif onUpdates:
    "All installed apps are up to date."
  elif totalRows == 0:
    "Your library is empty. Add a GitHub repository to get started."
  else:
    "No installed apps yet."

proc rowSubtitle*(app: App): string =
  ## The muted line under an app's name.
  if app.manual: ManualDescription
  elif app.description.len > 0: app.description
  else: app.repo

proc rowVersionText*(item: RowItem): string =
  ## The installed version a row shows, or a dash for an app that is not installed.
  if item.installed.isSome: versionText(item.installed.get.version) else: "—"

proc movedOrder*(ids, shown: openArray[string], pinned: HashSet[string], appId: string,
                 delta: int): Option[seq[string]] =
  ## The order after Move up (`delta` -1) or Move down (+1) among the `shown` apps, or
  ## none when the app cannot move that way. It goes directly before the shown app above
  ## it, or directly after the one below; apps a filter hides keep their places.
  let source = shown.find(appId)
  let target = source + delta
  if source < 0 or target notin 0 ..< shown.len: return none(seq[string])
  let neighbour = shown[target]
  # Keep pinned and unpinned sections separate
  if (appId in pinned) != (neighbour in pinned): return none(seq[string])
  var moved = @ids
  let pos = moved.find(appId)
  if pos < 0 or neighbour notin moved: return none(seq[string])
  moved.delete(pos)
  let at = moved.find(neighbour)
  moved.insert(appId, if delta > 0: at + 1 else: at)
  some(moved)

proc reorderedOrder*(ids: openArray[string], pinned: HashSet[string],
                     fromId, toId: string): Option[seq[string]] =
  ## The order after dragging `fromId` onto `toId`'s place, or none when nothing moves.
  if fromId == toId: return none(seq[string])
  var order = @ids
  let fromPos = order.find(fromId)
  let toPos = order.find(toId)
  if fromPos < 0 or toPos < 0 or fromPos == toPos: return none(seq[string])
  if (order[fromPos] in pinned) != (order[toPos] in pinned): return none(seq[string])
  let moved = order[fromPos]
  order.delete(fromPos)
  order.insert(moved, toPos)
  some(order)

proc dragTarget*(rows: openArray[RowItem], fromIdx, target: int): int =
  ## The row a drag from `fromIdx` lands on when the pointer is over row `target`:
  ## a drag stays inside its pinned or unpinned section.
  let srcPinned = rows[fromIdx].pinned
  var sectionMin = 0
  var sectionMax = rows.high
  if srcPinned:
    sectionMax = fromIdx
    while sectionMax + 1 < rows.len and rows[sectionMax + 1].pinned:
      inc sectionMax
  else:
    sectionMin = fromIdx
    while sectionMin > 0 and not rows[sectionMin - 1].pinned:
      dec sectionMin
  clamp(target, sectionMin, sectionMax)

# ------------------------------------------------------ menus and app page

type
  RemoveActionKind* = enum
    rakNone
    rakUninstall
    rakForgetMissing
    rakRemoveFromLibrary

  RowMenuKind* = enum
    rmDetails, rmLaunch, rmPin, rmSeparator, rmMoveUp, rmMoveDown, rmHold, rmRollback,
    rmRemoval

  RowMenuEntry* = tuple[kind: RowMenuKind, caption: string]

  HeaderButtons* = object
    ## The App page's Launch button and the primary action beside it.
    showLaunch*, showPrimary*: bool
    launchEnabled*, primaryEnabled*, primaryAccent*: bool
    primaryLabel*: string

proc isBusy*(status: AppStatus): bool =
  status.mode == "cancel" or status.text == Waiting

proc removalKind*(item: RowItem): RemoveActionKind =
  ## The one way out an app offers in its state.
  if item.installed.isSome: rakUninstall
  elif item.status.state == "missing": rakForgetMissing
  else: rakRemoveFromLibrary

proc removalCaption*(kind: RemoveActionKind): string =
  case kind
  of rakUninstall: "Uninstall"
  of rakForgetMissing: "Forget missing copy"
  of rakRemoveFromLibrary: "Remove from library"
  of rakNone: ""

proc removalHint*(item: RowItem): string =
  ## What the App page says under the removal action.
  case removalKind(item)
  of rakUninstall:
    if item.running: "Close the app first or use Force close"
    elif item.app.manual: "Removes the AppImage and library entry"
    else: "Removes the installed AppImage"
  of rakForgetMissing:
    if item.app.manual: "Removes this app from the library"
    else: "Stops tracking the missing AppImage"
  of rakRemoveFromLibrary:
    "Removes this app from your list"
  of rakNone:
    ""

proc manualRollbackHint*(running: bool, previousVersion: string): string =
  ## The hint beside Manage's Roll back of an app added from a file.
  if running: "Close the app first or use Force close"
  else: "Restore " & versionText(previousVersion)

proc rowMenuEntries*(row: RowItem, reorderable: bool): seq[RowMenuEntry] =
  ## The row's overflow menu, top to bottom.
  result.add (rmDetails, "Open details")
  if row.installed.isSome:
    result.add (rmLaunch, "Launch")
  result.add (rmPin, if row.pinned: "Unpin" else: "Pin to top")
  if reorderable:
    result.add (rmMoveUp, "Move up")
    result.add (rmMoveDown, "Move down")
  if row.installed.isSome and not row.app.manual:
    result.add (rmHold, if row.app.holdUpdates: "Resume updates" else: "Hold updates")
  if row.hasPrevious:
    result.add (rmRollback, "Roll back")
  # The same removal the app page offers: Uninstall | Forget missing copy | Remove from library
  result.add (rmSeparator, "")
  result.add (rmRemoval, removalCaption(removalKind(row)))

proc headerButtons*(item: RowItem): HeaderButtons =
  let installed = item.installed.isSome
  let mode = item.status.mode
  let busy = isBusy(item.status)
  if installed and mode == "launch":
    result.showLaunch = true
  elif installed:
    result.showLaunch = true
    result.showPrimary = true
  else:
    result.showPrimary = true
  result.launchEnabled = not busy
  result.primaryLabel = primaryButtonLabel(mode)
  result.primaryAccent = mode == "update"
  result.primaryEnabled =
    if item.status.text == Waiting: false
    elif mode == "cancel": true
    else: not busy

proc releaseNotesMarkdown*(inputs: StatusInputs, app: App): string =
  ## The notes the App page shows: of the known release, else of the channel's choice.
  if inputs.release.isSome and inputs.release.get.notes.len > 0:
    return inputs.release.get.notes
  if inputs.info.isSome:
    let ch = inputs.info.get.choice(app.includePrereleases)
    if ch.isSome and ch.get.release.isSome:
      return ch.get.release.get.notes
  ""

proc latestKnownVersion*(inputs: StatusInputs, app: App): string =
  if inputs.release.isSome:
    return inputs.release.get.version
  if inputs.info.isSome:
    let ch = inputs.info.get.choice(app.includePrereleases)
    if ch.isSome:
      return ch.get.version
  ""

# -------------------------------------------------------------------- tray

proc trayTooltip*(updates: int): string =
  if updates > 0: "AppGlider · Updates: " & $updates
  else: "AppGlider"

proc trayWantsBadge*(updates: int, selfUpdateVersion: string): bool =
  updates > 0 or selfUpdateVersion.len > 0

proc trayCheckLabel*(checking: bool): string =
  if checking: "Checking for updates…" else: "Check for updates"

proc trayUpdateAllLabel*(updates: int): string =
  if updates > 0: "Update all (" & $updates & ")" else: "Update all"

proc trayUpdateAllEnabled*(updates: int, busy: bool): bool =
  updates > 0 and not busy

proc trayRows*(rows: openArray[RowItem]): seq[RowItem] =
  ## The rows the tray's Installed apps menu lists, in library order.
  for r in rows:
    if r.installed.isSome:
      result.add r

proc trayAppLabel*(row: RowItem): string =
  if row.status.mode == "update": row.app.name & " · update available"
  else: row.app.name

# ------------------------------------------------------ checks and updates

proc refreshTargets*(apps: openArray[App],
                     installed: OrderedTable[string, Installed]): seq[App] =
  ## The apps a check asks about: installed from a repository, with the file in place.
  for app in apps:
    if not app.manual and app.id in installed:
      result.add app

proc updateAllTargets*(rows: openArray[RowItem]): seq[RowItem] =
  ## The rows Update all works through: those showing an update, or when none does,
  ## every installed repository app that is not held.
  for row in rows:
    if row.installed.isSome and not row.app.manual and not row.app.holdUpdates and
        row.status.mode == "update":
      result.add row
  if result.len == 0:
    for row in rows:
      if row.installed.isSome and not row.app.manual and not row.app.holdUpdates:
        result.add row

proc cachedReleaseFor*(inputs: StatusInputs, isUpdate: bool): Option[Release] =
  ## The known release an install or update may use without asking GitHub again, or none.
  if inputs.release.isSome:
    if isUpdate:
      if inputs.installed.isSome and
          inputs.release.get.newerThan(inputs.installed.get.version):
        return inputs.release
    elif inputs.info.isSome and inputs.info.get.fresh():
      return inputs.release
  none(Release)

proc checkWorkerCount*(apps: int, plentiful: bool): int =
  ## Release checks overlap (up to four) only while GitHub's allowance is plentiful.
  if apps > 1 and plentiful: min(4, apps) else: 1

proc refreshedInputs*(previous: StatusInputs, app: App,
                      installed, missing: Option[Installed],
                      cached: proc (): Option[ReleaseInfo]): StatusInputs =
  ## What is known about `app` after a reload of the library. Release information already
  ## held is kept; `cached` is asked only when there is none.
  result = previous
  result.installed = installed
  result.missing = missing
  if not app.manual:
    if result.info.isSome and result.info.get.buildVariant != app.buildVariant:
      result.info = none(ReleaseInfo)
    if result.info.isNone:
      let saved = cached()
      if saved.isSome:
        result.info = saved
    if result.info.isSome:
      let ch = result.info.get.choice(app.includePrereleases)
      if ch.isSome:
        result.release = ch.get.release
        result.error = ch.get.error
      else:
        result.release = none(Release)
        result.error = ""

proc applyCheckResult*(inputs: var StatusInputs, info: Option[ReleaseInfo],
                       release: Option[Release], error: string) =
  ## Takes one app's check result; a failed check keeps what was known before.
  inputs.refreshing = false
  if info.isSome:
    inputs.info = info
    inputs.release = release
    inputs.error = error
    inputs.refreshError = ""
  elif error.len > 0:
    inputs.refreshError = error

# --------------------------------------------------------- add page, window

proc lookupApp*(address, customName: string): tuple[app: Option[App], error: string] =
  ## The app a repository lookup is for, or why none is made.
  var app: App
  try:
    let nameOpt = if customName.strip().len > 0: some(customName.strip()) else: none(string)
    app = customApp(address, nameOpt)
  except ValueError as e:
    return (none(App), e.msg)
  if isOwnRepo(app.repo):
    return (none(App), OwnRepoNote)
  (some(app), "")

proc pickedDetails*(path: string, info: FileDetails):
    tuple[name, version, note: string, identify: bool] =
  ## What the Add page shows for a picked AppImage, and whether its details are to be read
  ## again from the copy in the library.
  let fname = extractFilename(path)
  result.name = if info.name.len > 0: info.name else: place.nameFromFile(fname)
  result.version = if info.version.len > 0: info.version else: place.versionFromName(fname)
  # Details from the file name only: the copy is read once it is in the library.
  result.identify = info.note.len > 0
  result.note =
    if info.note.len > 0: info.note
    else: "AppGlider will copy this file into your library."

proc savedWindowSize*(text: string): Option[tuple[width, height: int]] =
  ## The window size saved as "width,height", kept within usable limits.
  if text.len > 0:
    let parts = text.split(',')
    if parts.len == 2:
      try:
        let rw = clamp(parseInt(parts[0].strip()), 860, 3840)
        let rh = clamp(parseInt(parts[1].strip()), 560, 2160)
        return some((rw, rh))
      except ValueError:
        discard
  none(tuple[width, height: int])

proc windowSizeText*(width, height: float32): Option[string] =
  ## What to save for the window's size, or none for a size below the minimum.
  if width >= 860 and height >= 560:
    some($int(width) & "," & $int(height))
  else:
    none(string)

# ------------------------------------------------------- self-update banner

type
  SelfCheck* = object
    ## The window's check of AppGlider itself: what the last answer left and what is asked.
    found*: SelfUpdate
    running*: bool
    explicit*: bool  ## the user asked for the running check, so its failure is shown

proc beginSelfCheck*(check: var SelfCheck, settings: var QtIni,
                     explicit: bool): tuple[start, reopened: bool] =
  ## Takes a request for a check. `start` says to run one: a running check is not
  ## repeated, but an explicit request for it stays on record. `reopened` says an explicit
  ## request forgot a closed banner, so the settings need saving.
  if explicit:
    check.explicit = true
    var dismissed = dismissedVersions(settings)
    if NotifyKey in dismissed:
      dismissed.del(NotifyKey)
      setDismissedVersions(settings, dismissed)
      result.reopened = true
  result.start = not check.running
  check.running = true

proc endSelfCheck*(check: var SelfCheck, tag: string, failed: bool, checkedAt: float) =
  ## Takes a check's answer. A failure shows only when the user asked, and keeps what was
  ## found before; a background failure changes nothing.
  if not failed:
    check.found = SelfUpdate(checkedAt: checkedAt, tag: tag)
  elif check.explicit:
    check.found.checkedAt = checkedAt
    check.found.failed = true
  check.running = false
  check.explicit = false

proc selfBannerVersion*(check: SelfCheck, readyVersion: string,
                        currentVersion = appVersion): string =
  ## The version the banner offers: a downloaded one, else the one the last check found,
  ## or "" when there is none.
  if readyVersion.len > 0: readyVersion
  else: check.found.version(currentVersion)

proc selfBannerShown*(check: SelfCheck, settings: QtIni, readyVersion: string,
                      currentVersion = appVersion): bool =
  ## Whether the banner shows: there is a version to offer and it was not closed for it.
  let version = selfBannerVersion(check, readyVersion, currentVersion)
  version.len > 0 and dismissedVersions(settings).getOrDefault(NotifyKey) != version

proc dismissSelfBanner*(check: SelfCheck, settings: var QtIni, readyVersion: string,
                        currentVersion = appVersion) =
  ## Closes the banner until a different version is offered or the user checks again.
  let version = selfBannerVersion(check, readyVersion, currentVersion)
  if version.len > 0:
    var dismissed = dismissedVersions(settings)
    dismissed[NotifyKey] = version
    setDismissedVersions(settings, dismissed)

proc selfUpdateInPlace*(readyPath: string, image: Option[string]): bool =
  ## Whether the banner's button updates AppGlider itself rather than opening a page.
  readyPath.len > 0 or (image.isSome and selfupdate.canReplace(image.get))

proc selfBannerButton*(busyText: string, canSelfUpdate: bool): string =
  if busyText.len > 0: busyText
  elif canSelfUpdate: "Update & restart"
  else: "Releases on GitHub ↗"

proc releasesPage*(url: string): string =
  ## The page the banner opens: the offered release's, else the list of releases.
  if url.len > 0: url
  else: "https://github.com/" & SelfUpdateRepo & "/releases"
