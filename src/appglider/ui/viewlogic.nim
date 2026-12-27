## Rules the window follows that need no widgets: row order and filters, menus and
## buttons, the tray, the App page's sources and a few size and label helpers.
## Pure Nim with no SDL or nimvcl dependencies so it can be tested headless.

import std/[math, options, os, sets, strutils, tables]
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
  ## The installed version a row shows, or a dash for an app that is not installed or
  ## whose file reports no version.
  if item.installed.isSome and item.installed.get.version.get("").len > 0:
    versionText(item.installed.get.version)
  else: "—"

proc rowVersionTooltip*(item: RowItem): string =
  ## What the row's version says when pointed at.
  if item.installed.isNone: return "Not installed"
  let installed = item.installed.get
  if installed.version.get("").len == 0:
    result = "Version not reported by the file\n"
  result.add "Installed with AppGlider\n" & installed.path
  if installed.prerelease:
    result.add "\nPreview version"

# ----------------------------------------------------------------- welcome

const
  WelcomeTitle* = "Welcome to AppGlider"
  WelcomeText* = "Install and keep AppImage apps from GitHub up to date in one place."
  WelcomeAddLabel* = "Add your first app"
  WelcomeImportLabel* = "Import a catalog file…"
  WelcomeImportTip* = "A catalog is a plain-text list of repositories you can read before adding it."
  WelcomeExampleTip* = "Add the ArtCraft apps and SolidCraft, a ready-made example list."

type
  ToolbarState* = object
    ## Which of the toolbar's controls have something to act on.
    search*, searchEnabled*, filters*, sort*, check*: bool

proc welcomeShown*(appCount: int): bool =
  ## The first-run panel stands in for the list while the library is empty.
  appCount == 0

proc welcomeExampleLabel*(count: int): string =
  ## The example button, saying how many apps the bundled list adds when it can be read.
  if count > 0: "Try an example list (adds " & $count & " creative apps: painting, 3D, CAD)"
  else: "Try an example list"

proc toolbarState*(appCount, shownRows: int, onUpdates: bool, query: string): ToolbarState =
  ## Nothing to search, filter or sort in an empty library or an empty Updates view.
  let welcome = welcomeShown(appCount)
  ToolbarState(
    search: not welcome,
    searchEnabled: not welcome and (not onUpdates or shownRows > 0 or query.strip().len > 0),
    filters: not welcome and not onUpdates,
    sort: not welcome and not onUpdates,
    check: not welcome)

proc checkButtonHint*(checking: bool, installedApps: int): string =
  ## Check for updates stays available with nothing installed: it then checks AppGlider.
  if checking: "Checking for updates…"
  elif installedApps == 0: "No apps are installed yet, so this checks only AppGlider itself"
  else: "Check for updates"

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
    rmDetails, rmLaunch, rmForceClose, rmOpenRepo, rmPin, rmSeparator,
    rmMoveUp, rmMoveDown, rmHold, rmRollback, rmRemoval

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
  if row.installed.isSome and row.running:
    result.add (rmForceClose, "Force close")
  if not row.app.manual:
    result.add (rmOpenRepo, "Open repository")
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

proc offeredRelease*(inputs: StatusInputs, app: App): Option[Release] =
  ## The release the App page describes: the known one, else the channel's choice.
  if inputs.release.isSome:
    return inputs.release
  if inputs.info.isSome:
    let ch = inputs.info.get.choice(app.includePrereleases)
    if ch.isSome:
      return ch.get.release
  none(Release)

proc releaseNotesMarkdown*(inputs: StatusInputs, app: App): string =
  ## The notes the App page shows, those of the offered release.
  let release = offeredRelease(inputs, app)
  if release.isSome: release.get.notes.strip() else: ""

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

const
  MinWindowWidth* = 860
  MinWindowHeight* = 560
  PreferredWidth* = 1040
  PreferredHeight* = 816

proc savedWindowSize*(text: string): Option[tuple[width, height: int]] =
  ## The window size saved as "width,height", kept within usable limits.
  if text.len > 0:
    let parts = text.split(',')
    if parts.len == 2:
      try:
        let rw = clamp(parseInt(parts[0].strip()), MinWindowWidth, 3840)
        let rh = clamp(parseInt(parts[1].strip()), MinWindowHeight, 2160)
        return some((rw, rh))
      except ValueError:
        discard
  none(tuple[width, height: int])

proc fitSize*(width, height, availableWidth, availableHeight: int): tuple[width, height: int] =
  ## Limits a preferred window size to 90% of the screen's usable area.
  (min(width, availableWidth * 9 div 10), min(height, availableHeight * 9 div 10))

proc startWindowSize*(saved: string,
                      screen = none(tuple[width, height: int])): tuple[width, height: int] =
  ## The size the window opens with: the saved one kept within the screen's usable area,
  ## else the preferred one limited to it. The minimum size wins over a smaller screen.
  let area = screen.get((1920, 1080))
  let kept = savedWindowSize(saved)
  let wanted =
    if kept.isSome: (width: min(kept.get.width, area.width),
                     height: min(kept.get.height, area.height))
    else: fitSize(PreferredWidth, PreferredHeight, area.width, area.height)
  (max(wanted.width, MinWindowWidth), max(wanted.height, MinWindowHeight))

proc startWindowGeometry*(savedRect: string, savedMaximized: bool,
                          screen = none(tuple[width, height: int])):
    tuple[width, height: int, maximized: bool] =
  ## The normal restore size and maximized state the window opens with. A legacy
  ## full-screen size saved before maximized state was recorded promotes to maximized
  ## with a default restore size.
  let area = screen.get((1920, 1080))
  let kept = savedWindowSize(savedRect)
  let legacyFull = not savedMaximized and screen.isSome and kept.isSome and
    kept.get.width >= area.width and kept.get.height >= area.height
  let maximized = savedMaximized or legacyFull
  let normalSize =
    if legacyFull: startWindowSize("", screen)
    else: startWindowSize(savedRect, screen)
  (width: normalSize.width, height: normalSize.height, maximized: maximized)

proc windowSizeText*(width, height: float32): Option[string] =
  ## What to save for the window's size, or none for a size below the minimum.
  if width >= MinWindowWidth and height >= MinWindowHeight:
    some($int(width) & "," & $int(height))
  else:
    none(string)

proc parseUiScale*(raw: string): Option[float32] =
  ## The interface zoom asked for by APPGLIDER_SCALE: a number, kept within 0.5 to 3.
  ## None for an empty, unreadable, non-finite or non-positive value.
  let text = raw.strip()
  if text.len == 0:
    return none(float32)
  var value: float
  try:
    value = parseFloat(text)
  except ValueError:
    return none(float32)
  if value.classify notin {fcNormal, fcSubnormal} or value <= 0:
    return none(float32)
  some(float32(clamp(value, 0.5, 3.0)))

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

proc releasesPage*(url: string): string =
  ## The page the banner opens: the offered release's, else the list of releases.
  if url.len > 0: url
  else: "https://github.com/" & SelfUpdateRepo & "/releases"
