## AppGlider main window and pages (Library, Updates, App details, Add app, Settings).
## Uses nimvcl's `form` macro with owner-drawn Sidebar, SelfUpdateBanner,
## UpdatesBanner and LibraryList, embedded Phase 3 views, desktop integration
## (TrayIcon + D-Bus Notifier), and background work delivered via `runOnUi`.

import std/[algorithm, locks, math, monotimes, options, os, sets, strtabs, strutils, tables, times]
from sdl3 import openURL
from std/posix import nil
import nimvcl
import ../version
import ../core/[cancel, catalog, catalogfile, preferences, qtini, storage]
import ../github/[assets, download, http, icons, releaseinfo, status]
import ../install/[appimage, hooks, launchoptions, library, manual, place, processes,
                   records, selfupdate, shortcuts, updateall]
import ./[addpage, appstatus, notes, settingspage, theme, tokens]
import ./apppage except CardRadius, ButtonRadius

const
  SidebarWidth* = 210'f32
  RowHeight* = 60'f32
  IconSize* = 40'f32
  IconRadius* = 9'f32
  CardRadius* = 10'f32
  ButtonRadius* = 8'f32
  ChipRadius* = 12'f32
  PrimaryBtnW* = 84'f32
  PrimaryBtnH* = 30'f32
  OverflowBtnW* = 30'f32
  OverflowBtnH* = 30'f32
  RunScanShownMs = 2_000  ## how often running apps are looked up while the window is shown
  RunScanHiddenMs = 5_000  ## the same while it is hidden to the tray
  LaunchGraceSeconds = 10.0
    ## how long a fresh launch counts as running before a scan sees it (terminal apps
    ## start through the desktop, so their AppImage appears a little later)

type
  NavPage* = enum
    npLibrary
    npUpdates
    npAddApp
    npSettings

  ActiveView* = enum
    avLibrary
    avApp
    avAdd
    avSettings

  CheckResultMsg = object
    appId: string
    info: Option[ReleaseInfo]
    release: Option[Release]
    error: string
    done: bool
    offline: bool
    githubLabel: string
    checkedAt: float

  RefreshJob = object
    lib: Library
    apps: seq[App]
    cancel: CancelToken
    force: bool

  RepoLookupJob = object
    lib: Library
    app: App
    cancel: CancelToken

  RunningScanJob = object
    lib: Library
    apps: seq[App]
    gen: int

  RunningScanMsg = object
    gen: int
    ids: HashSet[string]
    failed: bool

  CatalogFetchJob = object
    lib: Library
    url: string
    source: string
    cancel: CancelToken

  CatalogFetchResultMsg = object
    source: string
    parsed: ParsedCatalog
    error: string

  IconFetchJob = object
    lib: Library
    app: App
    apps: seq[App]
    interactive: bool
    batch: bool
    cancel: CancelToken

  IconFetchResultMsg = object
    appId: string
    appName: string
    interactive: bool
    batch: bool
    batchDone: bool
    batchFound: int
    batchTotal: int
    candidates: seq[IconCandidate]
    error: string

  RepoLookupResultMsg = object
    repo: string
    name: string
    version: string
    description: string
    iconCandidates: seq[IconCandidate]
    error: string

  SelfUpdateJob = object
    lib: Library
    cancel: CancelToken

  SelfDownloadJob = object
    lib: Library
    image: string
    tag: string
    cancel: CancelToken

  SelfDownloadResultMsg = object
    done: bool
    progress: Option[int]
    downloaded: Option[Downloaded]
    error: string
    cancelled: bool

  SelfUpdateResultMsg = object
    tag: string
    failed: bool
    checkedAt: float

  WorkKind = enum
    wkInstall
    wkUpdateAll
    wkProbeBuild
    wkRollback
    wkUninstall
    wkForceClose
    wkRemoveRepo
    wkForgetMissing
    wkAddFile
    wkReplaceFile
    wkMoveSelf

  WorkJob = object
    kind: WorkKind
    lib: Library
    app: App
    isUpdate: bool
    cachedRelease: Option[Release]
    apps: seq[App]
    versions: Table[string, Option[string]]
    cancel: CancelToken
    source: string  ## wkAddFile, wkReplaceFile, wkMoveSelf: the file to copy
    folder: string  ## wkMoveSelf: where it goes
    version: string  ## wkAddFile, wkReplaceFile
    icon: Option[string]  ## wkAddFile
    identify: bool  ## wkAddFile: read the details from the copy

  WorkResultMsg = object
    kind: WorkKind
    done: bool
    stepDone: bool
    appId: string
    appName: string
    isUpdate: bool
    working: string
    progress: Option[int]
    transferDetail: string
    installed: Option[Installed]
    release: Option[Release]
    warnings: seq[string]
    error: string
    cancelled: bool
    buildChoices: seq[tuple[pattern, name: string]]
    updatedCount: int
    skippedRunningCount: int
    errorCount: int
    firstError: string
    firstWarning: string
    stopped: string
    multiBuildChoices: seq[tuple[appId: string, choices: seq[tuple[pattern, name: string]]]]
    manual: bool  ## the action's app was added from a file
    note: string  ## the action's extra note (uninstall, add file)
    path: string  ## wkMoveSelf: the placed copy
    source: string  ## wkMoveSelf: the AppImage that was copied
    iconApplied: bool  ## wkInstall: the AppImage's own icon was saved
    findIcon: bool  ## wkInstall: still the default icon, look for one on GitHub

  InspectJob = object
    path: string
    gen: int
    cancel: CancelToken

  InspectResultMsg = object
    gen: int
    path: string
    name: string
    version: string
    sizeText: string
    note: string
    icon: Option[string]
    identify: bool  ## the details came from the file name, not from inside the file
    error: string

  DesktopDbJob = object
    lib: Library
    cancel: CancelToken

  DesktopDbMsg = object
    done: bool

  StartupJob = object
    lib: Library
    cancel: CancelToken

# --------------------------------------------------------- small draw helpers

proc blendedBg(fgHex, bgHex: string, alpha: float): Color =
  parseColor(blend(fgHex, bgHex, alpha))

proc stateColorHex(at: AppTheme, state: string): string =
  case state
  of "ok": at.tokens.ok
  of "update", "build": at.tokens.warn
  of "held": at.tokens.held
  of "failed", "missing": at.tokens.danger
  of "busy", "preview": at.accentText.toHex
  else: at.tokens.muted

proc stateColor(at: AppTheme, state: string): Color =
  case state
  of "ok": at.ok
  of "update", "build": at.warn
  of "held": at.held
  of "failed", "missing": at.danger
  of "busy", "preview": at.accentText
  else: at.muted

proc primaryButtonLabel(mode: string): string =
  case mode
  of "update": "Update"
  of "build": "Choose build"
  of "launch": "Launch"
  of "install": "Install"
  of "reinstall": "Reinstall"
  of "replace": "Replace…"
  of "cancel": "Cancel"
  else: "Launch"

proc appInitial(name: string): string =
  for ch in name:
    if ch in {'A'..'Z', 'a'..'z', '0'..'9'}:
      return $ch.toUpperAscii
  if name.len > 0: $name[0] else: "A"

proc badgePaletteColor(at: AppTheme, appId: string): string =
  const darkPalette = ["#8fb3ff", "#6fcf97", "#f0b860", "#c7a6ff", "#4fc8c8", "#ff8a8a"]
  const lightPalette = ["#3563d8", "#1f8a4c", "#9a6512", "#7044c4", "#0f7c80", "#b22b2b"]
  var h = 0'u32
  for ch in appId:
    h = h * 31'u32 + uint32(ord(ch))
  let idx = int(h mod uint32(darkPalette.len))
  if at.dark: darkPalette[idx] else: lightPalette[idx]

# --------------------------------------------------------------- SidebarView

type
  SidebarNavEvent* = proc(page: NavPage)

  SidebarView* = ref object of Control
    appTheme*: AppTheme
    brandIcon*: Image
    versionText*: string
    activePage*: NavPage
    totalCount*: int
    updatesBadge*: int
    checkedText*: string
    githubText*: string
    githubAlert*: bool
    hotItem: int  # -1 none, 0 Library, 1 Updates, 2 Add app, 3 Settings
    hotGithub: bool
    onNavigate*: SidebarNavEvent
    onGithubStatusClick*: NotifyEvent

proc initSidebarView*(s: SidebarView, owner: Component = nil) =
  s.initControl(owner)
  s.hotItem = -1
  s.versionText = versionText(appVersion)
  s.checkedText = "Not checked yet"
  s.githubText = "GitHub status"
  s.setBounds(0, 0, SidebarWidth, 400)

proc newSidebarView*(parent: Container = nil, left = 0'f32, top = 0'f32,
                     width = -1'f32, height = -1'f32): SidebarView {.discardable.} =
  new result
  result.initSidebarView(parent)
  result.placeControl(parent, left, top, width, height)

proc navItemRect(s: SidebarView, idx: int): RectF =
  const padX = 12'f32
  const itemH = 38'f32
  const gap = 4'f32
  let w = max(s.width - padX * 2, 40'f32)
  case idx
  of 0: rectF(padX, 74, w, itemH)
  of 1: rectF(padX, 74 + (itemH + gap), w, itemH)
  of 2: rectF(padX, 74 + (itemH + gap) * 2, w, itemH)
  of 3: rectF(padX, max(210'f32, s.height - 108'f32), w, itemH)
  else: rectF(0, 0, 0, 0)

proc hitNavItem(s: SidebarView, x, y: float32): int =
  let pt = pointF(x, y)
  for i in 0 .. 3:
    if s.navItemRect(i).contains(pt):
      return i
  -1

proc githubStatusRect(s: SidebarView): RectF =
  let divY = max(258'f32, s.height - 60'f32)
  rectF(12, divY + 26, max(s.width - 24, 40'f32), 22)

method doMouseMove*(s: SidebarView, shift: ShiftState, x, y: float32) =
  let hit = s.hitNavItem(x, y)
  let ghHot = s.githubStatusRect().contains(pointF(x, y))
  if hit != s.hotItem or ghHot != s.hotGithub:
    s.hotItem = hit
    s.hotGithub = ghHot
    s.cursor = if hit >= 0 or ghHot: crHand else: crDefault
    s.invalidate()
  procCall doMouseMove(Control(s), shift, x, y)

method doMouseLeave*(s: SidebarView) =
  if s.hotItem != -1 or s.hotGithub:
    s.hotItem = -1
    s.hotGithub = false
    s.cursor = crDefault
    s.invalidate()
  procCall doMouseLeave(Control(s))

method doMouseUp*(s: SidebarView, button: MouseButton, shift: ShiftState, x, y: float32) =
  if button == mbLeft:
    let hit = s.hitNavItem(x, y)
    if hit >= 0 and s.onNavigate != nil:
      let page =
        case hit
        of 0: npLibrary
        of 1: npUpdates
        of 2: npAddApp
        else: npSettings
      s.onNavigate(page)
    elif s.githubStatusRect().contains(pointF(x, y)) and s.onGithubStatusClick != nil:
      s.onGithubStatusClick(s)
  procCall doMouseUp(Control(s), button, shift, x, y)

proc drawSidebarIcon(c: Canvas, idx: int, cx, cy: float32, col: Color) =
  ## Draws crisp 14x14 geometric vector icons mathematically centered on (cx, cy).
  const sw = 1.6'f32
  case idx
  of 0:
    # Library: 2x2 rounded grid
    const s = 5.2'f32
    const g = 2.4'f32
    let x0 = cx - s - g / 2
    let y0 = cy - s - g / 2
    let x1 = cx + g / 2
    let y1 = cy + g / 2
    c.strokeRoundRect(rectF(x0, y0, s, s), 1.5'f32, col, sw)
    c.strokeRoundRect(rectF(x1, y0, s, s), 1.5'f32, col, sw)
    c.strokeRoundRect(rectF(x0, y1, s, s), 1.5'f32, col, sw)
    c.strokeRoundRect(rectF(x1, y1, s, s), 1.5'f32, col, sw)
  of 1:
    # Updates: downward arrow into a clean tray bar
    c.line(cx, cy - 6.0'f32, cx, cy + 2.4'f32, col, sw)
    c.line(cx - 3.6'f32, cy - 1.0'f32, cx, cy + 2.6'f32, col, sw)
    c.line(cx + 3.6'f32, cy - 1.0'f32, cx, cy + 2.6'f32, col, sw)
    c.line(cx - 5.5'f32, cy + 5.8'f32, cx + 5.5'f32, cy + 5.8'f32, col, sw)
  of 2:
    # Add app: rounded square with centered '+'
    c.strokeRoundRect(rectF(cx - 6.5'f32, cy - 6.5'f32, 13.0'f32, 13.0'f32), 3.2'f32, col, sw)
    c.line(cx - 3.2'f32, cy, cx + 3.2'f32, cy, col, sw)
    c.line(cx, cy - 3.2'f32, cx, cy + 3.2'f32, col, sw)
  else:
    # Settings: centered 8-tooth geometric gear
    const rRing = 4.6'f32
    const rInner = 2.1'f32
    const rToothIn = 4.9'f32
    const rToothOut = 6.9'f32
    for i in 0 .. 7:
      let ang = float32(i) * (PI.float32 / 4.0'f32)
      let dx = cos(ang)
      let dy = sin(ang)
      c.line(cx + dx * rToothIn, cy + dy * rToothIn,
             cx + dx * rToothOut, cy + dy * rToothOut, col, 2.0'f32)
    c.strokeEllipse(rectF(cx - rRing, cy - rRing, rRing * 2, rRing * 2), col, 1.8'f32)
    c.strokeEllipse(rectF(cx - rInner, cy - rInner, rInner * 2, rInner * 2), col, 1.3'f32)

method paint*(s: SidebarView, c: Canvas) =
  let at = s.appTheme
  let r = s.clientRect
  c.fillRect(r, at.surface)
  # Right 1 px divider
  c.fillRect(rectF(r.w - 1, 0, 1, r.h), at.line)

  # Top brand header: AppGlider icon + "AppGlider" bold 16 px + version
  if s.brandIcon != nil:
    c.drawImage(s.brandIcon, rectF(18, 17, 26, 26))
  else:
    let gx = 20'f32
    let gy = 23'f32
    c.fillPolygon([
      pointF(gx, gy + 15),
      pointF(gx + 15, gy + 15),
      pointF(gx + 15, gy),
    ], at.accentFill)
  let brandFont = font(DefaultFamily, 16'f32, {fsBold})
  c.textRect("AppGlider", brandFont, rectF(50, 13, r.w - 62, 22), at.text, taLeft, vaCenter)
  if s.versionText.len > 0:
    let verFont = font(DefaultFamily, 11'f32)
    c.textRect(s.versionText, verFont, rectF(50, 34, r.w - 62, 16), at.accentText, taLeft, vaCenter)

  # Nav items
  let navFont = font(DefaultFamily, 14'f32)
  let navBold = font(DefaultFamily, 14'f32, {fsBold})
  let countFont = font(DefaultFamily, 12'f32)
  let badgeFont = font(DefaultFamily, 12'f32, {fsBold})

  let items = [
    (idx: 0, page: npLibrary, label: "Library"),
    (idx: 1, page: npUpdates, label: "Updates"),
    (idx: 2, page: npAddApp, label: "Add app"),
    (idx: 3, page: npSettings, label: "Settings"),
  ]

  for it in items:
    let ir = s.navItemRect(it.idx)
    let active = s.activePage == it.page
    let hovered = s.hotItem == it.idx
    if active:
      let fill = blendedBg(at.accentFill.toHex, at.tokens.surface, 0.14)
      c.fillRoundRect(ir, ButtonRadius, fill)
    elif hovered:
      c.fillRoundRect(ir, ButtonRadius, at.surface2)

    let fg = if active: at.accentText else: at.text
    let iconCol = if active: at.accentText else: at.muted
    drawSidebarIcon(c, it.idx, ir.x + 19'f32, ir.y + ir.h / 2'f32, iconCol)
    c.textRect(it.label, if active: navBold else: navFont,
               rectF(ir.x + 36, ir.y, ir.w - 74, ir.h), fg, taLeft, vaCenter)

    if it.idx == 0 and s.totalCount > 0:
      let cCol = if active: at.accentText else: at.faint
      c.textRect($s.totalCount, countFont, rectF(ir.right - 38, ir.y, 28, ir.h),
                 cCol, taRight, vaCenter)
    elif it.idx == 1 and s.updatesBadge > 0:
      let badgeTxt = $s.updatesBadge
      let bw = max(22'f32, ceil(c.measureText(badgeTxt, badgeFont).w) + 12'f32)
      let bh = 20'f32
      let br = rectF(ir.right - bw - 8, ir.y + (ir.h - bh) / 2, bw, bh)
      let bBg = blendedBg(at.tokens.warn, at.tokens.surface, 0.16)
      c.fillRoundRect(br, bh / 2, bBg)
      c.textRect(badgeTxt, badgeFont, br, at.warn, taCenter, vaCenter)

  # Bottom divider & status block
  let divY = max(258'f32, r.h - 60'f32)
  c.fillRect(rectF(14, divY, r.w - 28, 1), at.line)
  let statusFont = font(DefaultFamily, 12'f32)
  c.textRect(s.checkedText, statusFont, rectF(18, divY + 10, r.w - 32, 18),
             at.faint, taLeft, vaCenter)
  let ghCol =
    if s.githubAlert: at.danger
    elif s.hotGithub: at.muted
    else: at.faint
  c.textRect(s.githubText, statusFont, rectF(18, divY + 29, r.w - 32, 18),
             ghCol, taLeft, vaCenter)

# ------------------------------------------------------------- FilterHeader

type
  FilterChangeEvent* = proc(filter: LibraryFilter)

  FilterHeader* = ref object of Control
    appTheme*: AppTheme
    title*: string
    showPills*: bool
    filter*: LibraryFilter
    allCount*: int
    installedCount*: int
    hotPill: int  # -1 none, 0 All, 1 Installed
    onFilterChange*: FilterChangeEvent

proc initFilterHeader*(h: FilterHeader, owner: Component = nil) =
  h.initControl(owner)
  h.title = "Library"
  h.showPills = true
  h.filter = lfAll
  h.hotPill = -1
  h.setBounds(0, 0, 290, 40)

proc newFilterHeader*(parent: Container = nil, left = 0'f32, top = 0'f32,
                      width = -1'f32, height = -1'f32): FilterHeader {.discardable.} =
  new result
  result.initFilterHeader(parent)
  result.placeControl(parent, left, top, width, height)

proc pillLabels(h: FilterHeader): tuple[allLbl, instLbl: string] =
  let a = if h.allCount > 0: "All " & $h.allCount else: "All"
  let i = if h.installedCount > 0: "Installed " & $h.installedCount else: "Installed"
  (a, i)

proc pillRects(h: FilterHeader): tuple[track, allR, instR: RectF] =
  let (allLbl, instLbl) = h.pillLabels()
  let x0 = 96'f32
  let y0 = 4'f32
  let ph = 32'f32
  let allW = max(46'f32, ceil(float32(allLbl.len) * 7.6'f32) + 20'f32)
  let instW = max(74'f32, ceil(float32(instLbl.len) * 7.6'f32) + 20'f32)
  let track = rectF(x0, y0, allW + instW + 8'f32, ph)
  let allR = rectF(x0 + 3, y0 + 3, allW, ph - 6)
  let instR = rectF(x0 + 5 + allW, y0 + 3, instW, ph - 6)
  (track, allR, instR)

method doMouseMove*(h: FilterHeader, shift: ShiftState, x, y: float32) =
  var hit = -1
  if h.showPills:
    let (_, allR, instR) = h.pillRects()
    let pt = pointF(x, y)
    if allR.contains(pt): hit = 0
    elif instR.contains(pt): hit = 1
  if hit != h.hotPill:
    h.hotPill = hit
    h.cursor = if hit >= 0: crHand else: crDefault
    h.invalidate()
  procCall doMouseMove(Control(h), shift, x, y)

method doMouseLeave*(h: FilterHeader) =
  if h.hotPill != -1:
    h.hotPill = -1
    h.cursor = crDefault
    h.invalidate()
  procCall doMouseLeave(Control(h))

method doMouseUp*(h: FilterHeader, button: MouseButton, shift: ShiftState, x, y: float32) =
  if button == mbLeft and h.showPills:
    let (_, allR, instR) = h.pillRects()
    let pt = pointF(x, y)
    if allR.contains(pt) and h.filter != lfAll:
      h.filter = lfAll
      h.invalidate()
      if h.onFilterChange != nil: h.onFilterChange(lfAll)
    elif instR.contains(pt) and h.filter != lfInstalled:
      h.filter = lfInstalled
      h.invalidate()
      if h.onFilterChange != nil: h.onFilterChange(lfInstalled)
  procCall doMouseUp(Control(h), button, shift, x, y)

method paint*(h: FilterHeader, c: Canvas) =
  let at = h.appTheme
  let titleFont = font(DefaultFamily, 20'f32, {fsBold})
  c.textRect(h.title, titleFont, rectF(0, 0, 94, h.height), at.text, taLeft, vaCenter)
  if h.showPills:
    let (track, allR, instR) = h.pillRects()
    let (allLbl, instLbl) = h.pillLabels()
    c.fillRoundRect(track, ButtonRadius, at.surface)
    c.strokeRoundRect(track, ButtonRadius, at.line, 1)
    let pillFont = font(DefaultFamily, 13'f32)
    let pillBold = font(DefaultFamily, 13'f32, {fsBold})
    for (idx, lf, rect, lbl) in [(0, lfAll, allR, allLbl), (1, lfInstalled, instR, instLbl)]:
      let active = h.filter == lf
      if active:
        c.fillRoundRect(rect, 6'f32, at.raised)
      elif h.hotPill == idx:
        c.fillRoundRect(rect, 6'f32, at.surface2)
      c.textRect(lbl, if active: pillBold else: pillFont, rect,
                 if active: at.text else: at.muted, taCenter, vaCenter)

proc formatSizeBytes(bytes: int64): string =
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

proc computeSpaceEntries*(lib: Library): seq[SpaceEntry] =
  ## Computes active and kept-rollback byte sizes per installed app, sorted largest first.
  if lib == nil: return @[]
  var apps: seq[App]
  var scanned: OrderedTable[string, Installed]
  try:
    apps = lib.apps
    scanned = lib.scan()
  except CatchableError:
    return @[]
  for app in apps:
    if app.id notin scanned: continue
    let inst = scanned[app.id]
    var activeBytes = 0'i64
    try:
      if fileExists(inst.path):
        activeBytes = getFileSize(inst.path)
    except OSError:
      discard
    let prev = previousCopy(some(inst))
    let prevBytes = if prev.isSome: prev.get.size else: 0'i64
    if activeBytes > 0 or prevBytes > 0:
      result.add SpaceEntry(
        name: app.name,
        activeBytes: activeBytes,
        prevBytes: prevBytes,
      )
  result.sort(proc(a, b: SpaceEntry): int =
    let ta = a.activeBytes + a.prevBytes
    let tb = b.activeBytes + b.prevBytes
    if ta != tb: cmp(tb, ta)
    else: cmpIgnoreCase(a.name, b.name))

# ------------------------------------------------------- settings helpers

proc checkedFolder(text: string): tuple[folder, problem: string] =
  ## A folder entry expanded, or the reason it cannot be used.
  for c in text:
    if c < ' ' or c == '\x7f':
      return ("", "The path contains control characters.")
  var folder = expandTilde(text.strip())
  if folder.len == 0 or not folder.isAbsolute:
    return ("", "Enter an absolute path or use Browse.")
  folder = normalizedPath(folder)
  if fileExists(folder):
    return ("", "The selected path is a file.")
  var parent = folder
  while not dirExists(parent) and not fileExists(parent) and
      parentDir(parent).len > 0 and parentDir(parent) != parent:
    parent = parentDir(parent)
  if posix.access(parent.cstring, posix.W_OK or posix.X_OK) != 0:
    return ("", "AppGlider can't write to " & folder & ".")
  (folder, "")

proc sharedFolderWarning(folder: string): string =
  ## Says when AppImageLauncher also looks after the chosen folder.
  let theirs = appimagelauncherFolder()
  if theirs.isNone or folder.len == 0: return ""
  try:
    let mine = resolved(expandTilde(folder))
    let other = resolved(theirs.get)
    if mine != other and not mine.startsWith(other & DirSep): return ""
  except OSError:
    return ""
  "AppImageLauncher manages " & theirs.get & " and may add its own menu entries " &
    "for apps installed there. A folder outside it is safer."

proc movableImageFolder(folder: string): string =
  ## Where the running AppImage sits when that is not the install folder, else "".
  let image = selfupdate.runningImage()
  if image.isNone or folder.len == 0: return ""
  let parent = parentDir(image.get)
  try:
    if resolved(parent) == resolved(expandTilde(folder)): return ""
  except OSError:
    discard
  parent

proc launcherCommand(): seq[string] =
  @[selfupdate.runningImage().get(getAppFilename())]

# ---------------------------------------------------------- SelfUpdateBanner

type
  SelfUpdateBanner* = ref object of Control
    appTheme*: AppTheme
    version*: string
    canSelfUpdate*: bool
    busyText*: string
    hotPart: int  # 0 none, 1 releases button, 2 dismiss
    onOpenReleases*: NotifyEvent
    onDismiss*: NotifyEvent

proc initSelfUpdateBanner*(b: SelfUpdateBanner, owner: Component = nil) =
  b.initControl(owner)
  b.setBounds(0, 0, 400, 48)

proc newSelfUpdateBanner*(parent: Container = nil, left = 0'f32, top = 0'f32,
                          width = -1'f32, height = -1'f32): SelfUpdateBanner {.discardable.} =
  new result
  result.initSelfUpdateBanner(parent)
  result.placeControl(parent, left, top, width, height)

proc selfBannerRects(b: SelfUpdateBanner): tuple[btn, dismiss: RectF] =
  let bh = 30'f32
  let by = floor((b.height - bh) / 2)
  let dismissW = 32'f32
  let dismissR = rectF(b.width - 10 - dismissW, by, dismissW, bh)
  let btnW = 158'f32
  let btnR = rectF(dismissR.x - 6 - btnW, by, btnW, bh)
  (btnR, dismissR)

method doMouseMove*(b: SelfUpdateBanner, shift: ShiftState, x, y: float32) =
  let (btnR, dismissR) = b.selfBannerRects()
  let pt = pointF(x, y)
  let hit =
    if btnR.contains(pt): 1
    elif dismissR.contains(pt): 2
    else: 0
  if hit != b.hotPart:
    b.hotPart = hit
    b.cursor = if hit > 0: crHand else: crDefault
    b.invalidate()
  procCall doMouseMove(Control(b), shift, x, y)

method doMouseLeave*(b: SelfUpdateBanner) =
  if b.hotPart != 0:
    b.hotPart = 0
    b.cursor = crDefault
    b.invalidate()
  procCall doMouseLeave(Control(b))

method doMouseUp*(b: SelfUpdateBanner, button: MouseButton, shift: ShiftState, x, y: float32) =
  if button == mbLeft:
    let (btnR, dismissR) = b.selfBannerRects()
    let pt = pointF(x, y)
    if btnR.contains(pt) and b.onOpenReleases != nil:
      b.onOpenReleases(b)
    elif dismissR.contains(pt) and b.onDismiss != nil:
      b.onDismiss(b)
  procCall doMouseUp(Control(b), button, shift, x, y)

method paint*(b: SelfUpdateBanner, c: Canvas) =
  let at = b.appTheme
  let r = b.clientRect
  let bgCol = blendedBg(at.accentFill.toHex, at.tokens.bg, 0.14)
  let borderCol = tint(at.accentText, 0.30)
  c.fillRoundRect(r, CardRadius, bgCol)
  c.strokeRoundRect(r, CardRadius, borderCol, 1)

  let (btnR, dismissR) = b.selfBannerRects()
  let msg = "AppGlider " & versionText(b.version) & " is available"
  let msgFont = font(DefaultFamily, 14'f32, {fsBold})
  c.textRect(msg, msgFont, rectF(16, 0, max(btnR.x - 24, 40'f32), r.h),
             at.accentText, taLeft, vaCenter)

  let btnFill = if b.hotPart == 1 and b.busyText.len == 0: at.raised else: at.surface2
  c.fillRoundRect(btnR, ButtonRadius, btnFill)
  c.strokeRoundRect(btnR, ButtonRadius, at.line, 1)
  let btnLabel =
    if b.busyText.len > 0: b.busyText
    elif b.canSelfUpdate: "Update & restart"
    else: "Releases on GitHub ↗"
  c.textRect(btnLabel, font(DefaultFamily, 13'f32, {fsBold}), btnR,
             at.text, taCenter, vaCenter)

  if b.hotPart == 2:
    c.fillRoundRect(dismissR, ButtonRadius, tint(at.accentText, 0.16))
  c.textRect("×", font(DefaultFamily, 16'f32), dismissR, at.muted, taCenter, vaCenter)

# ------------------------------------------------------------ UpdatesBanner

type
  UpdatesBanner* = ref object of Control
    appTheme*: AppTheme
    updateCount*: int
    showDismiss*: bool
    hotPart: int  # 0 none, 1 updateAll, 2 dismiss
    onUpdateAll*: NotifyEvent
    onDismiss*: NotifyEvent

proc initUpdatesBanner*(b: UpdatesBanner, owner: Component = nil) =
  b.initControl(owner)
  b.showDismiss = true
  b.setBounds(0, 0, 400, 48)

proc newUpdatesBanner*(parent: Container = nil, left = 0'f32, top = 0'f32,
                       width = -1'f32, height = -1'f32): UpdatesBanner {.discardable.} =
  new result
  result.initUpdatesBanner(parent)
  result.placeControl(parent, left, top, width, height)

proc bannerRects(b: UpdatesBanner): tuple[btn, dismiss: RectF] =
  let bh = 30'f32
  let by = floor((b.height - bh) / 2)
  let dismissW = if b.showDismiss: 32'f32 else: 0'f32
  let dismissR = if b.showDismiss: rectF(b.width - 10 - dismissW, by, dismissW, bh)
                 else: rectF(0, 0, 0, 0)
  let rightEdge = if b.showDismiss: dismissR.x - 6 else: b.width - 14
  let btnW = 98'f32
  let btnR = rectF(rightEdge - btnW, by, btnW, bh)
  (btnR, dismissR)

method doMouseMove*(b: UpdatesBanner, shift: ShiftState, x, y: float32) =
  let (btnR, dismissR) = b.bannerRects()
  let pt = pointF(x, y)
  let hit =
    if btnR.contains(pt): 1
    elif b.showDismiss and dismissR.contains(pt): 2
    else: 0
  if hit != b.hotPart:
    b.hotPart = hit
    b.cursor = if hit > 0: crHand else: crDefault
    b.invalidate()
  procCall doMouseMove(Control(b), shift, x, y)

method doMouseLeave*(b: UpdatesBanner) =
  if b.hotPart != 0:
    b.hotPart = 0
    b.cursor = crDefault
    b.invalidate()
  procCall doMouseLeave(Control(b))

method doMouseUp*(b: UpdatesBanner, button: MouseButton, shift: ShiftState, x, y: float32) =
  if button == mbLeft:
    let (btnR, dismissR) = b.bannerRects()
    let pt = pointF(x, y)
    if btnR.contains(pt) and b.onUpdateAll != nil:
      b.onUpdateAll(b)
    elif b.showDismiss and dismissR.contains(pt) and b.onDismiss != nil:
      b.onDismiss(b)
  procCall doMouseUp(Control(b), button, shift, x, y)

method paint*(b: UpdatesBanner, c: Canvas) =
  let at = b.appTheme
  let r = b.clientRect
  let bgCol = blendedBg(at.tokens.warn, at.tokens.bg, 0.14)
  let borderCol = tint(at.warn, 0.30)
  c.fillRoundRect(r, CardRadius, bgCol)
  c.strokeRoundRect(r, CardRadius, borderCol, 1)

  let (btnR, dismissR) = b.bannerRects()
  let msg = if b.updateCount == 1: "1 update ready." else: $b.updateCount & " updates ready."
  let msgFont = font(DefaultFamily, 14'f32, {fsBold})
  c.textRect(msg, msgFont, rectF(16, 0, max(btnR.x - 24, 40'f32), r.h),
             at.warn, taLeft, vaCenter)

  # "Update all" button
  let btnFill = if b.hotPart == 1: at.raised else: at.surface2
  c.fillRoundRect(btnR, ButtonRadius, btnFill)
  c.strokeRoundRect(btnR, ButtonRadius, at.line, 1)
  c.textRect("Update all", font(DefaultFamily, 13'f32, {fsBold}), btnR,
             at.text, taCenter, vaCenter)

  # Dismiss × button (hidden on Updates page)
  if b.showDismiss:
    if b.hotPart == 2:
      c.fillRoundRect(dismissR, ButtonRadius, tint(at.warn, 0.16))
    c.textRect("×", font(DefaultFamily, 16'f32), dismissR, at.muted, taCenter, vaCenter)

# -------------------------------------------------------------- NoticeBanner

type
  NoticeBanner* = ref object of Control
    appTheme*: AppTheme
    message*: string
    hotClose: bool
    onDismiss*: NotifyEvent

proc initNoticeBanner*(n: NoticeBanner, owner: Component = nil) =
  n.initControl(owner)
  n.setBounds(0, 0, 400, 36)

proc newNoticeBanner*(parent: Container = nil, left = 0'f32, top = 0'f32,
                      width = -1'f32, height = -1'f32): NoticeBanner {.discardable.} =
  new result
  result.initNoticeBanner(parent)
  result.placeControl(parent, left, top, width, height)

proc closeRect(n: NoticeBanner): RectF =
  rectF(n.width - 34, floor((n.height - 26) / 2), 26, 26)

method doMouseMove*(n: NoticeBanner, shift: ShiftState, x, y: float32) =
  let hot = n.closeRect.contains(pointF(x, y))
  if hot != n.hotClose:
    n.hotClose = hot
    n.cursor = if hot: crHand else: crDefault
    n.invalidate()
  procCall doMouseMove(Control(n), shift, x, y)

method doMouseLeave*(n: NoticeBanner) =
  if n.hotClose:
    n.hotClose = false
    n.cursor = crDefault
    n.invalidate()
  procCall doMouseLeave(Control(n))

method doMouseUp*(n: NoticeBanner, button: MouseButton, shift: ShiftState, x, y: float32) =
  if button == mbLeft and n.closeRect.contains(pointF(x, y)):
    if n.onDismiss != nil: n.onDismiss(n)
  procCall doMouseUp(Control(n), button, shift, x, y)

method paint*(n: NoticeBanner, c: Canvas) =
  let at = n.appTheme
  let r = n.clientRect
  let bg = blendedBg(at.accentFill.toHex, at.tokens.bg, 0.12)
  c.fillRoundRect(r, ButtonRadius, bg)
  c.strokeRoundRect(r, ButtonRadius, tint(at.accentText, 0.28), 1)
  let cr = n.closeRect
  c.textRect(n.message, font(DefaultFamily, 13'f32),
             rectF(14, 0, max(cr.x - 18, 40'f32), r.h), at.text, taLeft, vaCenter)
  if n.hotClose:
    c.fillRoundRect(cr, 6'f32, at.surface2)
  c.textRect("×", font(DefaultFamily, 15'f32), cr, at.muted, taCenter, vaCenter)

# --------------------------------------------------------------- LibraryList

type
  RowActionEvent* = proc(row: RowItem)
  RowOverflowEvent* = proc(row: RowItem, formX, formY: float32)
  RowReorderEvent* = proc(fromAppId, toAppId: string)

  RowHitKind = enum
    rhNone
    rhRow
    rhHandle
    rhPrimary
    rhOverflow

  LibraryList* = ref object of Container
    appTheme*: AppTheme
    rows*: seq[RowItem]
    reorderable*: bool
    emptyMessage*: string
    iconPathFn*: proc(app: App): string
    vScroll: ScrollBar
    scrollY: float32
    hoverRow: int
    hoverPart: RowHitKind
    selectedRow: int
    dragActive: bool
    dragFromIdx: int
    dragOverIdx: int
    iconCache: Table[string, Image]
    iconTried: HashSet[string]
    onPrimaryAction*: RowActionEvent
    onRowActivate*: RowActionEvent
    onOverflowClick*: RowOverflowEvent
    onReorder*: RowReorderEvent

proc syncScrollbar(l: LibraryList) =
  if l.vScroll == nil: return
  let contentH = float32(l.rows.len) * RowHeight
  let viewH = max(l.height - 2, 1'f32)
  let needBar = contentH > viewH + 0.5'f32
  l.vScroll.visible = needBar
  if needBar:
    l.vScroll.setRange(0, contentH, viewH)
    l.vScroll.smallChange = RowHeight / 2
    l.vScroll.largeChange = viewH
    l.scrollY = clamp(l.scrollY, 0'f32, max(0'f32, contentH - viewH))
    l.vScroll.position = l.scrollY
  else:
    l.scrollY = 0

proc initLibraryList*(l: LibraryList, owner: Component = nil) =
  l.initContainer(owner)
  l.tabStop = true
  l.hoverRow = -1
  l.selectedRow = -1
  l.dragFromIdx = -1
  l.dragOverIdx = -1
  l.emptyMessage = "Your library is empty."
  l.iconCache = initTable[string, Image]()
  l.iconTried = initHashSet[string]()
  l.setBounds(0, 0, 500, 300)
  l.vScroll = newScrollBar(l, sbVertical)
  l.vScroll.align = alRight
  l.vScroll.margins = spacing(0, 2, 2, 2)
  l.vScroll.visible = false
  let listRef = l
  l.vScroll.onChange = proc(sender: Control) =
    listRef.scrollY = listRef.vScroll.position
    listRef.invalidate()

proc newLibraryList*(parent: Container = nil, left = 0'f32, top = 0'f32,
                     width = -1'f32, height = -1'f32): LibraryList {.discardable.} =
  new result
  result.initLibraryList(parent)
  result.placeControl(parent, left, top, width, height)

proc setRows*(l: LibraryList, rows: seq[RowItem], reorderable: bool, emptyMsg: string) =
  l.rows = rows
  l.reorderable = reorderable
  l.emptyMessage = emptyMsg
  if l.selectedRow >= l.rows.len:
    l.selectedRow = if l.rows.len > 0: l.rows.high else: -1
  if l.hoverRow >= l.rows.len:
    l.hoverRow = -1
    l.hoverPart = rhNone
  l.syncScrollbar()
  l.invalidate()

proc updateRow*(l: LibraryList, row: RowItem) =
  ## Replaces the shown row of the same app, if it is shown, and repaints.
  for item in l.rows.mitems:
    if item.app.id == row.app.id:
      item = row
      l.invalidate()
      return

proc clearIconCache*(l: LibraryList) =
  l.iconCache.clear()
  l.iconTried.clear()

proc contentWidth(l: LibraryList): float32 =
  if l.vScroll != nil and l.vScroll.visible:
    max(l.width - l.vScroll.width - 4, 100'f32)
  else:
    l.width

proc rowGeometry(l: LibraryList, idx: int): tuple[rowR, handleR, primaryR, overflowR: RectF] =
  let cw = l.contentWidth
  let y = 1'f32 + float32(idx) * RowHeight - l.scrollY
  let rowR = rectF(1, y, max(cw - 2, 0'f32), RowHeight)
  let handleR = rectF(2, y + 4, 30, RowHeight - 8)
  let overflowR = rectF(cw - 14 - OverflowBtnW, y + floor((RowHeight - OverflowBtnH) / 2),
                        OverflowBtnW, OverflowBtnH)
  let btnW = if idx in 0 ..< l.rows.len and l.rows[idx].status.mode == "build": 96'f32
             else: PrimaryBtnW
  let primaryR = rectF(overflowR.x - 8 - btnW, y + floor((RowHeight - PrimaryBtnH) / 2),
                       btnW, PrimaryBtnH)
  (rowR, handleR, primaryR, overflowR)

proc hitTestRow(l: LibraryList, x, y: float32): tuple[idx: int, part: RowHitKind] =
  if x < 1 or x >= l.contentWidth - 1 or y < 1 or y >= l.height - 1:
    return (-1, rhNone)
  let idx = int(floor((y - 1 + l.scrollY) / RowHeight))
  if idx notin 0 ..< l.rows.len:
    return (-1, rhNone)
  let (_, handleR, primaryR, overflowR) = l.rowGeometry(idx)
  let pt = pointF(x, y)
  if overflowR.contains(pt): return (idx, rhOverflow)
  if primaryR.contains(pt): return (idx, rhPrimary)
  if l.reorderable and handleR.contains(pt): return (idx, rhHandle)
  (idx, rhRow)

proc ensureRowVisible(l: LibraryList, idx: int) =
  if idx notin 0 ..< l.rows.len: return
  let topY = float32(idx) * RowHeight
  let botY = topY + RowHeight
  let viewH = max(l.height - 2, 1'f32)
  if topY < l.scrollY:
    l.scrollY = topY
  elif botY > l.scrollY + viewH:
    l.scrollY = botY - viewH
  l.syncScrollbar()
  l.invalidate()

proc clearIconCache*(l: LibraryList, appId: string) =
  l.iconCache.del(appId)
  l.iconTried.excl(appId)
  l.invalidate()

proc loadAppIcon(l: LibraryList, app: App): Image =
  if app.id in l.iconCache:
    return l.iconCache[app.id]
  if app.id in l.iconTried:
    return nil
  l.iconTried.incl app.id
  if l.iconPathFn == nil:
    return nil
  let p = l.iconPathFn(app)
  if p.len == 0 or not fileExists(p):
    return nil
  try:
    let img = loadImageScaled(p, 80)
    l.iconCache[app.id] = img
    return img
  except CatchableError:
    return nil

method canFocus*(l: LibraryList): bool = l.isVisible and l.isEnabled

method doResize*(l: LibraryList) =
  procCall doResize(Container(l))
  l.syncScrollbar()

method doMouseMove*(l: LibraryList, shift: ShiftState, x, y: float32) =
  if l.dragActive and l.dragFromIdx in 0 ..< l.rows.len:
    # Auto-scroll gently near top/bottom while dragging
    if l.vScroll != nil and l.vScroll.canScroll:
      if y < 24'f32:
        l.vScroll.scrollBy(scWheel, -RowHeight * 0.4'f32)
      elif y > l.height - 24'f32:
        l.vScroll.scrollBy(scWheel, RowHeight * 0.4'f32)
    var target = clamp(int(floor((y - 1 + l.scrollY) / RowHeight)), 0, l.rows.high)
    # Keep pinned and unpinned sections separate
    let srcPinned = l.rows[l.dragFromIdx].pinned
    var sectionMin = 0
    var sectionMax = l.rows.high
    if srcPinned:
      sectionMax = l.dragFromIdx
      while sectionMax + 1 < l.rows.len and l.rows[sectionMax + 1].pinned:
        inc sectionMax
    else:
      sectionMin = l.dragFromIdx
      while sectionMin > 0 and not l.rows[sectionMin - 1].pinned:
        dec sectionMin
    target = clamp(target, sectionMin, sectionMax)
    if target != l.dragOverIdx:
      l.dragOverIdx = target
      l.invalidate()
    l.cursor = crHand
    procCall doMouseMove(Container(l), shift, x, y)
    return
  let (idx, part) = l.hitTestRow(x, y)
  if idx != l.hoverRow or part != l.hoverPart:
    l.hoverRow = idx
    l.hoverPart = part
    l.cursor =
      case part
      of rhPrimary, rhOverflow, rhHandle: crHand
      else: crDefault
    l.invalidate()
  procCall doMouseMove(Container(l), shift, x, y)

method doMouseLeave*(l: LibraryList) =
  if not l.dragActive and (l.hoverRow != -1 or l.hoverPart != rhNone):
    l.hoverRow = -1
    l.hoverPart = rhNone
    l.cursor = crDefault
    l.invalidate()
  procCall doMouseLeave(Container(l))

method doMouseWheel*(l: LibraryList, shift: ShiftState, dx, dy: float32, handled: var bool) =
  procCall doMouseWheel(Container(l), shift, dx, dy, handled)
  if handled or dy == 0: return
  if l.vScroll != nil and l.vScroll.canScroll:
    l.vScroll.scrollBy(scWheel, -dy * RowHeight * 1.5'f32)
    handled = true

method doMouseDown*(l: LibraryList, button: MouseButton, shift: ShiftState, x, y: float32) =
  if button == mbLeft:
    setFocus(l)
    let (idx, part) = l.hitTestRow(x, y)
    if idx != l.selectedRow:
      l.selectedRow = idx
      l.invalidate()
    if l.reorderable and part == rhHandle and idx in 0 ..< l.rows.len:
      l.dragActive = true
      l.dragFromIdx = idx
      l.dragOverIdx = idx
      l.cursor = crHand
      l.invalidate()
  procCall doMouseDown(Container(l), button, shift, x, y)

method doMouseUp*(l: LibraryList, button: MouseButton, shift: ShiftState, x, y: float32) =
  if button == mbLeft and l.dragActive:
    let fromIdx = l.dragFromIdx
    let toIdx = l.dragOverIdx
    l.dragActive = false
    l.dragFromIdx = -1
    l.dragOverIdx = -1
    l.invalidate()
    if fromIdx != toIdx and fromIdx in 0 ..< l.rows.len and toIdx in 0 ..< l.rows.len and
        l.onReorder != nil:
      l.onReorder(l.rows[fromIdx].app.id, l.rows[toIdx].app.id)
    procCall doMouseUp(Container(l), button, shift, x, y)
    return
  if button == mbLeft:
    let (idx, part) = l.hitTestRow(x, y)
    if idx in 0 ..< l.rows.len:
      let row = l.rows[idx]
      case part
      of rhPrimary:
        if row.status.text != Waiting and l.onPrimaryAction != nil:
          l.onPrimaryAction(row)
      of rhOverflow:
        if l.onOverflowClick != nil:
          let (_, _, _, overflowR) = l.rowGeometry(idx)
          let formPt = l.clientToForm(pointF(overflowR.right, overflowR.bottom + 2))
          l.onOverflowClick(row, formPt.x, formPt.y)
      of rhRow:
        if l.onRowActivate != nil:
          l.onRowActivate(row)
      else:
        discard
  procCall doMouseUp(Container(l), button, shift, x, y)

method doKeyDown*(l: LibraryList, key: var Key, shift: ShiftState) =
  procCall doKeyDown(Container(l), key, shift)
  if key == Key(0) or l.rows.len == 0: return
  if key == keyDown:
    if l.selectedRow < 0: l.selectedRow = 0
    elif l.selectedRow < l.rows.high: inc l.selectedRow
    l.ensureRowVisible(l.selectedRow)
    key = Key(0)
  elif key == keyUp:
    if l.selectedRow < 0: l.selectedRow = 0
    elif l.selectedRow > 0: dec l.selectedRow
    l.ensureRowVisible(l.selectedRow)
    key = Key(0)
  elif key == keyEnter or key == keySpace:
    if l.selectedRow in 0 ..< l.rows.len:
      let row = l.rows[l.selectedRow]
      if row.status.text != Waiting and l.onPrimaryAction != nil:
        l.onPrimaryAction(row)
      key = Key(0)

method paint*(l: LibraryList, c: Canvas) =
  let at = l.appTheme
  let r = l.clientRect
  # Outer rounded surface card
  c.fillRoundRect(r, CardRadius, at.surface)

  let cw = l.contentWidth
  let inner = rectF(1, 1, max(cw - 2, 0'f32), max(r.h - 2, 0'f32))
  c.pushClip(inner)

  if l.rows.len == 0:
    c.textRect(l.emptyMessage, font(DefaultFamily, 14'f32), inner, at.muted, taCenter, vaCenter)
    c.popClip()
    c.strokeRoundRect(r, CardRadius, at.line, 1)
    return

  let nameFont = font(DefaultFamily, 14'f32, {fsBold})
  let subFont = font(DefaultFamily, 12'f32)
  let verFont = font(DefaultFamily, 13'f32)
  let chipFont = font(DefaultFamily, 12'f32)
  let btnFont = font(DefaultFamily, 13'f32, {fsBold})
  let btnSmallFont = font(DefaultFamily, 12'f32, {fsBold})
  let initFont = font(DefaultFamily, 17'f32, {fsBold})

  let firstVis = max(0, int(floor(l.scrollY / RowHeight)))
  let lastVis = min(l.rows.high, int(ceil((l.scrollY + inner.h) / RowHeight)))

  for idx in firstVis .. lastVis:
    let row = l.rows[idx]
    let (rowR, handleR, primaryR, overflowR) = l.rowGeometry(idx)
    let isHovered = idx == l.hoverRow
    let isSelected = idx == l.selectedRow and l.focusVisible

    # Row background: calm hover surface; keyboard focus shows a subtle outline only
    let rowHoverCol = if at.dark: mix(at.surface, at.raised, 0.65'f32) else: at.surface2
    let rowBgHex =
      if isHovered: rowHoverCol.toHex
      else: at.tokens.surface
    if isHovered:
      let hoverR = rectF(rowR.x + 1, rowR.y + 1, max(rowR.w - 2, 0'f32), max(rowR.h - 3, 0'f32))
      c.fillRoundRect(hoverR, CardRadius - 2, rowHoverCol)
    if isSelected:
      c.strokeRoundRect(rowR.inflate(-2), 6, at.accentText, 1.5)

    # Bottom 1 px divider
    if idx < l.rows.high or rowR.bottom < r.h - 2:
      c.fillRect(rectF(rowR.x, rowR.bottom - 1, rowR.w, 1), at.line)

    # 6-dot drag handle (hidden while keeping space when not reorderable)
    if l.reorderable:
      let dotCol = if isHovered and l.hoverPart == rhHandle: at.text
                   elif isHovered: at.muted
                   else: at.faint
      let dx0 = 14'f32
      let dy0 = rowR.y + 22
      for ry in 0 .. 2:
        for rx in 0 .. 1:
          c.fillEllipse(rectF(dx0 + float32(rx) * 5, dy0 + float32(ry) * 6, 2.5, 2.5), dotCol)

    # 40x40 rounded app icon or monogram badge
    let iconR = rectF(34, rowR.y + floor((RowHeight - IconSize) / 2), IconSize, IconSize)
    let img = l.loadAppIcon(row.app)
    if img != nil:
      c.fillRoundRect(iconR, IconRadius, at.surface2)
      c.drawImage(img, iconR.inflate(-2))
    else:
      let badgeHex = badgePaletteColor(at, row.app.id)
      let badgeBg = blendedBg(badgeHex, rowBgHex, 0.16)
      let badgeFg = parseColor(badgeHex)
      c.fillRoundRect(iconR, IconRadius, badgeBg)
      c.strokeRoundRect(iconR, IconRadius, tint(badgeFg, 0.28), 1)
      c.textRect(appInitial(row.app.name), initFont, iconR, badgeFg, taCenter, vaCenter)

    # Overflow "⋯" button
    if isHovered and l.hoverPart == rhOverflow:
      c.fillRoundRect(overflowR, ButtonRadius, at.raised)
    let dotY = overflowR.y + overflowR.h / 2 - 1.5
    let dotCx = overflowR.x + overflowR.w / 2
    let ovCol = if isHovered and l.hoverPart == rhOverflow: at.text else: at.muted
    for off in [-5'f32, 0'f32, 5'f32]:
      c.fillEllipse(rectF(dotCx + off - 1.5, dotY, 3, 3), ovCol)

    # Primary button
    let isAccentBtn = row.status.mode in ["update", "build"]
    let isDisabled = row.status.text == Waiting
    let btnHot = isHovered and l.hoverPart == rhPrimary and not isDisabled
    let btnLabel = primaryButtonLabel(row.status.mode)
    if isAccentBtn and not isDisabled:
      let fill = if btnHot: mix(at.accentFill, at.onAccent, 0.12'f32) else: at.accentFill
      c.fillRoundRect(primaryR, ButtonRadius, fill)
      let f = if row.status.mode == "build": btnSmallFont else: btnFont
      c.textRect(btnLabel, f, primaryR, at.onAccent, taCenter, vaCenter)
    else:
      let fill = if btnHot: at.raised else: at.surface2
      c.fillRoundRect(primaryR, ButtonRadius, fill)
      c.strokeRoundRect(primaryR, ButtonRadius, at.line, 1)
      c.textRect(btnLabel, btnFont, primaryR,
                 if isDisabled: at.faint else: at.text, taCenter, vaCenter)

    # Status chip pill
    let chipTxt = row.status.text
    let chipColorHex = stateColorHex(at, row.status.state)
    let chipFg = stateColor(at, row.status.state)
    let chipBg = blendedBg(chipColorHex, rowBgHex, 0.14)
    let measuredChipW = ceil(c.measureText(chipTxt, chipFont).w) + 20'f32
    let chipMaxW = if row.status.state == "busy": 260'f32 else: 180'f32
    let chipW = min(max(measuredChipW, 74'f32), chipMaxW)
    let chipH = 24'f32
    let chipR = rectF(primaryR.x - 12 - chipW, rowR.y + floor((RowHeight - chipH) / 2),
                      chipW, chipH)
    c.fillRoundRect(chipR, ChipRadius, chipBg)
    c.textRect(chipTxt, chipFont, chipR.inflate(-6, 0), chipFg, taCenter, vaCenter)

    # Installed version
    let verTxt = if row.installed.isSome: versionText(row.installed.get.version) else: "—"
    let verW = 104'f32
    let verR = rectF(chipR.x - 12 - verW, rowR.y, verW, RowHeight)
    c.textRect(verTxt, verFont, verR, at.muted, taRight, vaCenter)

    # Name (+ gold ★ when pinned) and 1-line muted subtitle
    let textX = iconR.right + 12
    let textW = max(verR.x - 12 - textX, 60'f32)
    let nameRect = rectF(textX, rowR.y + 11, textW, 20)
    if row.pinned:
      let starW = 18'f32
      let nw = min(ceil(c.measureText(row.app.name, nameFont).w), max(textW - starW, 20'f32))
      c.textRect(row.app.name, nameFont, rectF(textX, nameRect.y, nw + 2, nameRect.h),
                 at.text, taLeft, vaCenter)
      c.textRect("★", font(DefaultFamily, 13'f32),
                 rectF(textX + nw + 4, nameRect.y, starW, nameRect.h),
                 at.pin, taLeft, vaCenter)
    else:
      c.textRect(row.app.name, nameFont, nameRect, at.text, taLeft, vaCenter)

    let subText =
      if row.app.manual: ManualDescription
      elif row.app.description.len > 0: row.app.description
      else: row.app.repo
    c.textRect(subText, subFont, rectF(textX, rowR.y + 32, textW, 18),
               at.faint, taLeft, vaCenter)

  if l.dragActive and l.dragFromIdx in 0 ..< l.rows.len and l.dragOverIdx in 0 ..< l.rows.len:
    let (srcR, _, _, _) = l.rowGeometry(l.dragFromIdx)
    let dragR = rectF(srcR.x + 1, srcR.y + 1, max(srcR.w - 2, 0'f32), max(srcR.h - 3, 0'f32))
    c.fillRoundRect(dragR, CardRadius - 2, tint(at.raised, 0.45))
    if l.dragOverIdx != l.dragFromIdx:
      let (dstR, _, _, _) = l.rowGeometry(l.dragOverIdx)
      let lineY = if l.dragOverIdx > l.dragFromIdx: dstR.bottom - 1 else: dstR.y + 1
      c.fillRect(rectF(dstR.x + 8, lineY - 1, max(dstR.w - 16, 0'f32), 2), at.accentFill)
      c.fillEllipse(rectF(dstR.x + 5, lineY - 3, 6, 6), at.accentFill)

  c.popClip()
  c.strokeRoundRect(r, CardRadius, at.line, 1)
  if l.focusVisible:
    drawFocusRing(c, r, l.theme)

# ------------------------------------------------------------- RefreshButton

type
  RefreshButton* = ref object of Button

proc initRefreshButton*(b: RefreshButton, owner: Component = nil) =
  b.initButton(owner)
  b.setBounds(0, 0, 36, 34)

proc newRefreshButton*(parent: Container = nil, left = 0'f32, top = 0'f32,
                       width = -1'f32, height = -1'f32): RefreshButton {.discardable.} =
  new result
  result.initRefreshButton(parent)
  result.placeControl(parent, left, top, width, height)

method paint*(b: RefreshButton, c: Canvas) =
  procCall paint(Button(b), c)
  let t = b.theme
  let col = if b.isEnabled: t.text else: t.textDisabled
  let cx = b.width / 2
  let cy = b.height / 2
  let rad = 6.5'f32
  const steps = 16
  let startAng = -0.35'f32
  let endAng = 4.55'f32
  for i in 0 ..< steps:
    let a0 = startAng + (endAng - startAng) * float32(i) / float32(steps)
    let a1 = startAng + (endAng - startAng) * float32(i + 1) / float32(steps)
    c.line(cx + cos(a0) * rad, cy + sin(a0) * rad,
           cx + cos(a1) * rad, cy + sin(a1) * rad, col, 1.7'f32)
  let ax = cx + cos(startAng) * rad
  let ay = cy + sin(startAng) * rad
  c.fillPolygon([
    pointF(ax + 1.5, ay + 2.5),
    pointF(ax + 2.5, ay - 3.5),
    pointF(ax - 3.5, ay - 0.5),
  ], col)

# --------------------------------------------------------------- MainWindow

form MainWindow:
  caption = "AppGlider"
  width = 1040
  height = 680
  constraints.minWidth = 860
  constraints.minHeight = 560

  var appTheme: AppTheme
  var lib: Library
  var settingsPath: string
  var settings: QtIni
  var activePage: NavPage = npLibrary
  var activeView: ActiveView = avLibrary
  var activeFilter: LibraryFilter = lfAll
  var openAppId: string
  var notesKey: string  ## app id and source of the notes last parsed for the app page
  var notesDoc: RichDocument
  var notesTrunc: bool
  var allApps: seq[App]
  var allRows: seq[RowItem]
  var pinnedIds: HashSet[string]
  var customOrderIds: seq[string]
  var demoRunning: HashSet[string]  ## shown as running in demo mode, never cleared
  var scannedRunning: HashSet[string]  ## installed apps the last scan found running
  var launchedAt: Table[string, MonoTime]  ## when each recent launch from here started
  var runScanThread: Thread[RunningScanJob]
  var runScanStarted: bool = false
  var runScanGen: int = 0
  var runScanAgain: bool = false
  var runScanTimer: Timer
  var statusMap: Table[string, StatusInputs]
  var progressMap: Table[string, Option[int]]
  var transferMap: Table[string, string]
  var buildChoicesCache: Table[string, seq[tuple[pattern, name: string]]]
  var bannerDismissed: bool = false
  var selfUpdateVersion: string
  var selfUpdateUrl: string
  var selfUpdateReadyPath: string
  var selfUpdateReadyVersion: string
  var selfUpdateDismissed: bool = false
  var selfUpdateState: SelfUpdate
  var selfUpdateHint: string = "Not checked yet"
  var checking: bool = false
  var checkCancel: CancelToken = nil
  var checkThread: Thread[RefreshJob]
  var checkThreadStarted: bool = false
  var lookupCancel: CancelToken = nil
  var lookupThread: Thread[RepoLookupJob]
  var lookupThreadStarted: bool = false
  var catalogCancel: CancelToken = nil
  var catalogThread: Thread[CatalogFetchJob]
  var catalogThreadStarted: bool = false
  var inspectCancel: CancelToken = nil
  var inspectThread: Thread[InspectJob]
  var inspectStarted: bool = false
  var inspectGen: int = 0
  var inspectPending: string  ## a file picked while another was still being read
  var startupCancel: CancelToken = nil
  var startupThread: Thread[StartupJob]
  var startupStarted: bool = false
  var desktopDbCancel: CancelToken = nil
  var desktopDbThread: Thread[DesktopDbJob]
  var desktopDbStarted: bool = false
  var desktopDbAgain: bool = false
  var iconCancel: CancelToken = nil
  var iconThread: Thread[IconFetchJob]
  var iconThreadStarted: bool = false
  var iconCandidatesCache: Table[string, seq[IconCandidate]]
  var iconCandidateIdx: Table[string, int]
  var pickedLocalIcon: Option[string]
  var pickedIdentify: bool = false  ## the picked file's details came from its name only
  var selfCheckCancel: CancelToken = nil
  var selfCheckThread: Thread[SelfUpdateJob]
  var selfCheckThreadStarted: bool = false
  var selfDownloadCancel: CancelToken = nil
  var selfDownloadThread: Thread[SelfDownloadJob]
  var selfDownloadThreadStarted: bool = false
  var selfUpdating: bool = false
  var workingAppId: string
  var updatingAll: bool = false
  var actionRunning: bool = false  ## a library action (uninstall, roll back…) on the work slot
  var workCancel: CancelToken = nil
  var workThread: Thread[WorkJob]
  var workThreadStarted: bool = false
  var rowMenu: PopupMenu
  var buildChoiceMenu: PopupMenu
  var trayIcon: TrayIcon
  var trayAppsMenu: TrayMenuItem
  var trayCheckItem: TrayMenuItem
  var trayUpdateItem: TrayMenuItem
  var trayIconPath: string
  var trayUpdateIconPath: string
  var trayHasUpdates: bool = false
  var trayAppsKey: seq[string]  ## id|name|update|path of each installed row in the tray menu
  var notifier: Notifier
  var dbusTimer: Timer
  var checkTimer: Timer
  var startupTimer: Timer
  var lastCheckTime: float = 0.0
  var quitting: bool = false

  SidebarView sidebar:
    align = alLeft
    width = SidebarWidth

  Panel mainArea:
    align = alClient
    borderStyle = pbNone

    Panel libraryPanel:
      align = alClient
      borderStyle = pbNone
      padding = spacing(22)

      Panel toolbarPanel:
        align = alTop
        height = 40
        borderStyle = pbNone
        margins = spacing(0, 0, 0, 14)

        FilterHeader headerBar:
          left = 0
          top = 0
          width = 240
          height = 40

        Edit searchEdit:
          placeholder = "Search apps…"
          width = 200
          height = 34

        Button sortBtn:
          caption = "Sort A–Z"
          width = 86
          height = 34

        RefreshButton refreshBtn:
          caption = ""
          hint = "Check for updates"
          width = 36
          height = 34

      SelfUpdateBanner selfUpdateBanner:
        align = alTop
        height = 48
        margins = spacing(0, 0, 0, 12)
        visible = false

      UpdatesBanner updatesBanner:
        align = alTop
        height = 48
        margins = spacing(0, 0, 0, 12)
        visible = false

      NoticeBanner noticeBanner:
        align = alTop
        height = 36
        margins = spacing(0, 0, 0, 12)
        visible = false

      LibraryList libraryList:
        align = alClient

    AppPageView appPage:
      align = alClient
      visible = false

    AddPageView addPage:
      align = alClient
      visible = false

    SettingsPageView settingsPage:
      align = alClient
      visible = false

  proc layoutToolbar(self: MainWindow) =
    let tw = self.toolbarPanel.width
    let y = 3'f32
    let refW = 36'f32
    let sortW = 86'f32
    let gap = 8'f32
    let rightEnd = max(tw, 360'f32)
    let refX = rightEnd - refW
    let sortX = refX - gap - sortW
    let searchW = clamp(rightEnd - 296'f32 - sortW - refW - gap * 3, 130'f32, 240'f32)
    let searchX = sortX - gap - searchW
    self.refreshBtn.setBounds(refX, y, refW, 34)
    self.sortBtn.setBounds(sortX, y, sortW, 34)
    self.searchEdit.setBounds(searchX, y, searchW, 34)
    self.headerBar.setBounds(0, 0, max(searchX - gap, 280'f32), 40)

  proc showNotice(self: MainWindow, msg: string) =
    self.noticeBanner.message = msg
    self.noticeBanner.visible = true
    self.noticeBanner.invalidate()

  proc hideNotice(self: MainWindow) =
    self.noticeBanner.visible = false

  proc setActiveView(self: MainWindow, view: ActiveView) =
    self.activeView = view
    self.libraryPanel.visible = view == avLibrary
    self.appPage.visible = view == avApp
    self.addPage.visible = view == avAdd
    self.settingsPage.visible = view == avSettings
    self.mainArea.relayoutAll()
    self.mainArea.invalidate()

  proc applyAppTheme*(self: MainWindow, at: AppTheme) =
    self.appTheme = at
    let nt = toNimvclTheme(at)
    Application.theme = nt
    self.theme = nt
    self.color = at.bg
    self.mainArea.color = at.bg
    self.libraryPanel.color = at.bg
    self.toolbarPanel.color = at.bg
    self.sidebar.appTheme = at
    self.headerBar.appTheme = at
    self.selfUpdateBanner.appTheme = at
    self.updatesBanner.appTheme = at
    self.noticeBanner.appTheme = at
    self.libraryList.appTheme = at
    self.appPage.applyTheme(at)
    self.addPage.applyTheme(at)
    self.settingsPage.applyTheme(at)
    self.invalidate()

  proc saveSettingsSafe(self: MainWindow) =
    if self.settingsPath.len > 0:
      try:
        self.settings.save(self.settingsPath)
      except CatchableError:
        discard

  proc syncSelfUpdateBanner(self: MainWindow) =
    let showSelf = self.selfUpdateVersion.len > 0 and not self.selfUpdateDismissed
    let img = selfupdate.runningImage()
    self.selfUpdateBanner.version = self.selfUpdateVersion
    self.selfUpdateBanner.canSelfUpdate =
      self.selfUpdateReadyPath.len > 0 or (img.isSome and selfupdate.canReplace(img.get))
    self.selfUpdateBanner.visible = showSelf
    self.selfUpdateBanner.invalidate()

  proc refreshSettingsPage(self: MainWindow) =
    let (themeName, accentName) = appearanceChoice(self.settings)
    let defaultFolder = if self.lib != nil: self.lib.appsDir else: ""
    let folder = installFolder(self.settings, defaultFolder)
    var autostart = false
    if self.lib != nil:
      try:
        autostart = self.lib.shortcuts.autostartEnabled
      except CatchableError:
        discard
    let commands = preferences.installCommands(self.settings)
    self.settingsPage.loadSettings(SettingsState(
      themeName: themeName,
      accentName: accentName,
      closeToTray: closeToTray(self.settings),
      trayAvailable: self.trayIcon == nil or self.trayIcon.available,
      autostart: autostart,
      notifyUpdates: notifyUpdates(self.settings),
      checkIntervalHours: checkIntervalHours(self.settings),
      beforeCommand: commands.before,
      afterCommand: commands.after,
      installFolder: folder,
      folderWarning: sharedFolderWarning(folder),
      moveFrom: movableImageFolder(folder),
      spaceEntries: computeSpaceEntries(self.lib),
      freeBytes: if folder.len > 0: driveFreeSpace(expandTilde(folder))
                 else: none(int64),
      aboutHint: self.selfUpdateHint,
    ))

  proc findRowById(self: MainWindow, appId: string): Option[RowItem] =
    for row in self.allRows:
      if row.app.id == appId:
        return some(row)
    none(RowItem)

  proc syncOpenAppPage(self: MainWindow) =
    if self.activeView != avApp or self.openAppId.len == 0:
      return
    let rowOpt = self.findRowById(self.openAppId)
    if rowOpt.isNone:
      self.openAppId = ""
      self.setActiveView(avLibrary)
      return
    let row = rowOpt.get
    let app = row.app
    let inp = self.statusMap.getOrDefault(app.id)
    var markdown = ""
    if inp.release.isSome and inp.release.get.notes.len > 0:
      markdown = inp.release.get.notes
    elif inp.info.isSome:
      let ch = inp.info.get.choice(app.includePrereleases)
      if ch.isSome and ch.get.release.isSome:
        markdown = ch.get.release.get.notes
    # The page clips the full notes itself; "more" means more lines than the preview has.
    # They are parsed again only when they change, not on every refresh or progress tick.
    let notesKey = app.id & "\0" & markdown
    let notesChanged = notesKey != self.notesKey
    if notesChanged:
      let (doc, capped) = releaseNotesDoc(markdown, expanded = true)
      self.notesKey = notesKey
      self.notesDoc = doc
      self.notesTrunc = capped or
        (doc.blocks.len > 0 and doc.plainText.countLines > NotesPreviewLines)
    let notesDoc = self.notesDoc
    let notesTrunc = self.notesTrunc
    var launchOpts = LaunchOptions()
    if self.lib != nil:
      try:
        launchOpts = self.lib.launchOptions(app.id)
      except CatchableError:
        discard
    let prev = previousCopy(row.installed)
    let prevVer = if prev.isSome: prev.get.version else: ""
    var latestVer = ""
    if inp.release.isSome:
      latestVer = inp.release.get.version
    elif inp.info.isSome:
      let ch = inp.info.get.choice(app.includePrereleases)
      if ch.isSome:
        latestVer = ch.get.version
    let iconPath = if self.lib != nil: self.lib.iconPath(app) else: ""
    let backLabel = if self.activePage == npUpdates: "Updates" else: "Library"
    self.appPage.showApp(
      row,
      notesDoc,
      notesTrunc,
      launchOpts,
      iconPath,
      backLabel = backLabel,
      prevVersion = prevVer,
      latestVersion = latestVer,
      notesChanged = notesChanged,
    )

  proc launchApp(self: MainWindow, row: RowItem)
  proc startRunningScan(self: MainWindow, fromTimer = false)

  proc syncTrayMenu(self: MainWindow) =
    if self.trayIcon == nil or not self.trayIcon.available:
      return
    let updCount = updatesCount(self.allRows)
    let tip =
      if updCount > 0: "AppGlider · Updates: " & $updCount
      else: "AppGlider"
    self.trayIcon.setTooltip(tip)

    let wantUpdIcon = updCount > 0 or self.selfUpdateVersion.len > 0
    if wantUpdIcon != self.trayHasUpdates:
      self.trayHasUpdates = wantUpdIcon
      if wantUpdIcon and self.trayUpdateIconPath.len > 0 and fileExists(self.trayUpdateIconPath):
        self.trayIcon.setIcon(self.trayUpdateIconPath)
      elif self.trayIconPath.len > 0:
        self.trayIcon.setIcon(self.trayIconPath)

    if self.trayCheckItem != nil:
      self.trayCheckItem.setCaption(
        if self.checking: "Checking for updates…" else: "Check for updates")
      self.trayCheckItem.setEnabled(not self.checking)

    let busy = self.updatingAll or self.workingAppId.len > 0 or self.actionRunning
    if self.trayUpdateItem != nil:
      let updLabel = if updCount > 0: "Update all (" & $updCount & ")" else: "Update all"
      self.trayUpdateItem.setCaption(updLabel)
      self.trayUpdateItem.setEnabled(updCount > 0 and not busy)

    if self.trayAppsMenu != nil:
      # Cheap key first: icon lookups read files, so they run only when the menu changes.
      # Icon changes clear `trayAppsKey` to force a rebuild.
      var key: seq[string]
      var installedRows: seq[RowItem]
      for r in self.allRows:
        if r.installed.isSome:
          installedRows.add r
          let hasUpd = r.status.mode == "update"
          key.add r.app.id & "|" & r.app.name & "|" & (if hasUpd: "1" else: "0") & "|" &
                  r.installed.get.path
      if key != self.trayAppsKey:
        self.trayAppsKey = key
        self.trayIcon.clearChildren(self.trayAppsMenu)
        self.trayAppsMenu.setEnabled(installedRows.len > 0)
        let win = self
        for r in installedRows:
          let itemRow = r
          let label =
            if r.status.mode == "update": r.app.name & " · update available"
            else: r.app.name
          let ico = if self.lib != nil: self.lib.iconPath(r.app) else: ""
          discard self.trayIcon.addItem(self.trayAppsMenu, label, proc() =
            win.launchApp(itemRow), iconPath = ico)

  proc buildRow(self: MainWindow, app: App): RowItem =
    ## One library row from the current status, progress and running state.
    let inputs = self.statusMap.getOrDefault(app.id)
    let isRun = app.id in self.demoRunning or
                (inputs.installed.isSome and app.id in self.scannedRunning)
    var st = appStatus(
      app,
      inputs.installed,
      inputs.release,
      inputs.error,
      inputs.info,
      inputs.refreshing,
      inputs.refreshError,
      inputs.working,
      inputs.missing,
      running = isRun,
      progress = self.progressMap.getOrDefault(app.id),
    )
    if st.state == "busy":
      let td = self.transferMap.getOrDefault(app.id)
      if td.len > 0:
        st.text &= " · " & td
    let hasPrev = previousCopy(inputs.installed).isSome
    RowItem(
      app: app,
      installed: inputs.installed,
      status: st,
      pinned: app.id in self.pinnedIds,
      running: isRun,
      hasPrevious: hasPrev,
    )

  proc rebuildRows(self: MainWindow) =
    let ordered = orderApps(self.allApps, self.pinnedIds, self.customOrderIds)
    var rows: seq[RowItem]
    for app in ordered:
      rows.add self.buildRow(app)
    self.allRows = rows

    let updCount = updatesCount(self.allRows)
    self.sidebar.totalCount = self.allRows.len
    self.sidebar.updatesBadge = updCount
    self.sidebar.activePage = self.activePage
    self.sidebar.invalidate()
    self.syncTrayMenu()

    let onUpdates = self.activePage == npUpdates
    var instCount = 0
    for r in self.allRows:
      if r.installed.isSome or r.status.state == "missing":
        inc instCount
    self.headerBar.title = if onUpdates: "Updates" else: "Library"
    self.headerBar.showPills = not onUpdates
    self.headerBar.filter = self.activeFilter
    self.headerBar.allCount = self.allRows.len
    self.headerBar.installedCount = instCount
    self.headerBar.invalidate()

    self.syncSelfUpdateBanner()

    let showBanner = updCount > 0 and (onUpdates or not self.bannerDismissed)
    self.updatesBanner.updateCount = updCount
    self.updatesBanner.showDismiss = not onUpdates
    self.updatesBanner.visible = showBanner
    self.updatesBanner.invalidate()

    let effectiveFilter = if onUpdates: lfUpdates else: self.activeFilter
    let query = self.searchEdit.text
    let visibleRows = filterRows(self.allRows, effectiveFilter, query)
    let reorderOk = canReorder(effectiveFilter, query)
    let emptyMsg =
      if query.strip().len > 0:
        "No apps match \"" & query.strip() & "\"."
      elif onUpdates:
        "All installed apps are up to date."
      elif self.allRows.len == 0:
        "Your library is empty. Add a GitHub repository to get started."
      else:
        "No installed apps yet."
    self.libraryList.setRows(visibleRows, reorderOk, emptyMsg)
    self.syncOpenAppPage()

  proc refreshRow(self: MainWindow, appId: string) =
    ## Repaints one app's row after a change that only touches that row (such as download
    ## progress). Rebuilds everything when the change could move the row in or out of the
    ## current filter or change the counts.
    var idx = -1
    for i, r in self.allRows:
      if r.app.id == appId:
        idx = i
        break
    if idx < 0:
      self.rebuildRows()
      return
    let old = self.allRows[idx]
    let row = self.buildRow(old.app)
    let filter = if self.activePage == npUpdates: lfUpdates else: self.activeFilter
    let query = self.searchEdit.text
    if row.status.state != old.status.state or row.status.mode != old.status.mode or
        row.installed.isSome != old.installed.isSome or row.running != old.running or
        filterRows([row], filter, query).len != filterRows([old], filter, query).len:
      self.rebuildRows()
      return
    self.allRows[idx] = row
    self.libraryList.updateRow(row)
    if self.activeView == avApp and self.openAppId == appId:
      self.syncOpenAppPage()

  proc loadFromLibrary(self: MainWindow) =
    if self.lib == nil: return
    try:
      self.allApps = self.lib.apps
    except CatchableError as e:
      self.showNotice(e.msg)
      self.allApps = @[]
    var recs = initOrderedTable[string, Installed]()
    try:
      recs = self.lib.records
    except CatchableError as e:
      self.showNotice(e.msg)
    let scanned = self.lib.scan(recs)
    let missingRecs = self.lib.missing(recs)
    let client = self.lib.client()
    for app in self.allApps:
      var inp = self.statusMap.getOrDefault(app.id)
      inp.installed = if app.id in scanned: some(scanned[app.id]) else: none(Installed)
      inp.missing = if app.id in missingRecs: some(missingRecs[app.id]) else: none(Installed)
      if not app.manual:
        if inp.info.isSome and inp.info.get.buildVariant != app.buildVariant:
          inp.info = none(ReleaseInfo)
        if inp.info.isNone:
          let cached = client.cachedInfo(app, self.lib.cacheDir)
          if cached.isSome:
            inp.info = cached
        if inp.info.isSome:
          let ch = inp.info.get.choice(app.includePrereleases)
          if ch.isSome:
            inp.release = ch.get.release
            inp.error = ch.get.error
          else:
            inp.release = none(Release)
            inp.error = ""
      self.statusMap[app.id] = inp
    self.rebuildRows()

  proc setSidebarStatus*(self: MainWindow, checkedText, githubText: string, alert = false) =
    self.sidebar.checkedText = checkedText
    self.sidebar.githubText = githubText
    self.sidebar.githubAlert = alert
    self.sidebar.invalidate()

  proc openAppPage*(self: MainWindow, app: App) =
    ## Opens the App details page for `app` while keeping Library or Updates active in the sidebar.
    self.openAppId = app.id
    if self.activePage notin {npLibrary, npUpdates}:
      self.activePage = npLibrary
      self.sidebar.activePage = npLibrary
      self.sidebar.invalidate()
    self.setActiveView(avApp)
    self.syncOpenAppPage()

  proc launchApp(self: MainWindow, row: RowItem) =
    if self.lib != nil and row.installed.isSome:
      try:
        discard self.lib.launch(row.app, row.installed.get)
        self.scannedRunning.incl row.app.id
        self.launchedAt[row.app.id] = getMonoTime()
        self.rebuildRows()
        self.startRunningScan()
      except CatchableError as e:
        let hint = fuseExplanation(e.msg)
        if hint.isSome:
          self.showNotice(hint.get)
        else:
          let tail = logTail(self.lib.dataDir / "logs" / (row.app.id & ".log"))
          let logHint = fuseExplanation(tail)
          self.showNotice(if logHint.isSome: logHint.get else: e.msg)
    else:
      self.showNotice("Cannot launch " & row.app.name & ".")

  proc togglePin(self: MainWindow, appId: string) =
    if appId in self.pinnedIds:
      self.pinnedIds.excl appId
    else:
      self.pinnedIds.incl appId
    setPinnedApps(self.settings, self.pinnedIds)
    self.saveSettingsSafe()
    self.rebuildRows()

  proc moveApp(self: MainWindow, appId: string, delta: int) =
    let ordered = orderApps(self.allApps, self.pinnedIds, self.customOrderIds)
    var ids: seq[string]
    for a in ordered: ids.add a.id
    let pos = ids.find(appId)
    if pos < 0: return
    let target = pos + delta
    if target notin 0 ..< ids.len: return
    # Keep pinned and unpinned sections separate
    if (ids[pos] in self.pinnedIds) != (ids[target] in self.pinnedIds): return
    swap(ids[pos], ids[target])
    self.customOrderIds = ids
    setCustomOrder(self.settings, self.customOrderIds)
    self.saveSettingsSafe()
    self.rebuildRows()

  proc reorderApp(self: MainWindow, fromId, toId: string) =
    if fromId == toId: return
    let ordered = orderApps(self.allApps, self.pinnedIds, self.customOrderIds)
    var ids: seq[string]
    for a in ordered: ids.add a.id
    let fromPos = ids.find(fromId)
    let toPos = ids.find(toId)
    if fromPos < 0 or toPos < 0 or fromPos == toPos: return
    if (ids[fromPos] in self.pinnedIds) != (ids[toPos] in self.pinnedIds): return
    let moved = ids[fromPos]
    ids.delete(fromPos)
    ids.insert(moved, toPos)
    self.customOrderIds = ids
    setCustomOrder(self.settings, self.customOrderIds)
    self.saveSettingsSafe()
    self.rebuildRows()

  proc toggleHold(self: MainWindow, row: RowItem) =
    if self.lib == nil: return
    try:
      self.lib.setUpdateHold(row.app.id, not row.app.holdUpdates)
      self.loadFromLibrary()
      let verb = if not row.app.holdUpdates: "Held updates for " else: "Resumed updates for "
      self.showNotice(verb & row.app.name & ".")
    except CatchableError as e:
      self.showNotice(e.msg)

  init:
    let win = self
    self.toolbarPanel.onResize = proc(_: Control) =
      win.layoutToolbar()

    self.sidebar.onNavigate = proc(page: NavPage) =
      case page
      of npLibrary:
        win.activePage = npLibrary
        if win.activeFilter == lfUpdates:
          win.activeFilter = lfAll
        win.hideNotice()
        win.setActiveView(avLibrary)
        win.rebuildRows()
      of npUpdates:
        win.activePage = npUpdates
        win.hideNotice()
        win.setActiveView(avLibrary)
        win.rebuildRows()
      of npAddApp:
        win.activePage = npAddApp
        win.sidebar.activePage = npAddApp
        win.sidebar.invalidate()
        addpage.reset(win.addPage)
        win.setActiveView(avAdd)
      of npSettings:
        win.activePage = npSettings
        win.sidebar.activePage = npSettings
        win.sidebar.invalidate()
        win.refreshSettingsPage()
        win.setActiveView(avSettings)

    self.headerBar.onFilterChange = proc(f: LibraryFilter) =
      win.activeFilter = f
      win.rebuildRows()

    self.searchEdit.onChange = proc(_: Control) =
      win.rebuildRows()

    self.sortBtn.onClick = proc(_: Control) =
      win.customOrderIds.setLen(0)
      setCustomOrder(win.settings, win.customOrderIds)
      win.saveSettingsSafe()
      win.rebuildRows()
      win.showNotice("Sorted library A–Z.")

    self.selfUpdateBanner.onDismiss = proc(_: Control) =
      win.selfUpdateDismissed = true
      win.syncSelfUpdateBanner()

    self.updatesBanner.onDismiss = proc(_: Control) =
      win.bannerDismissed = true
      win.rebuildRows()

    self.noticeBanner.onDismiss = proc(_: Control) =
      win.hideNotice()

    self.libraryList.onRowActivate = proc(row: RowItem) =
      win.openAppPage(row.app)

    self.onShow = proc(_: Control) =
      if win.win != nil:
        win.win.setMinSize(860, 560)
        if win.sidebar.brandIcon != nil:
          win.win.setIcon(win.sidebar.brandIcon)
      win.layoutToolbar()

# ------------------------------------------------ background workers & wiring

var gActiveWindow: MainWindow

proc onRunningScan(msg: RunningScanMsg) {.nimcall.} =
  let win = gActiveWindow
  # A result whose thread `stopBackgroundWork` already joined, or that a newer scan replaced.
  if win == nil or not win.runScanStarted or msg.gen != win.runScanGen: return
  joinThread(win.runScanThread)  # the worker has posted its last message and is returning
  win.runScanStarted = false
  if not msg.failed:
    var ids = msg.ids
    let now = getMonoTime()
    var expired: seq[string]
    for appId, at in win.launchedAt:
      if appId in ids or (now - at).inMilliseconds > int64(LaunchGraceSeconds * 1000):
        expired.add appId
      else:
        ids.incl appId
    for appId in expired:
      win.launchedAt.del appId
    if ids != win.scannedRunning:
      win.scannedRunning = ids
      win.rebuildRows()
  if win.runScanAgain:
    win.runScanAgain = false
    win.startRunningScan()

proc runningScanWorker(job: RunningScanJob) {.thread.} =
  var msg = RunningScanMsg(gen: job.gen)
  {.cast(gcsafe).}:
    try:
      msg.ids = job.lib.runningApps(job.apps)
    except CatchableError:
      msg.failed = true
  runOnUi(msg, onRunningScan)

proc startRunningScan(self: MainWindow, fromTimer = false) =
  ## Looks up which installed apps are running on a worker; `onRunningScan` applies the
  ## result. A timer tick while a scan runs is skipped; any other request runs once the
  ## current scan is done.
  let win = self
  if win.lib == nil or win.quitting: return
  if win.runScanStarted:
    if not fromTimer: win.runScanAgain = true
    return
  var apps: seq[App]
  for r in win.allRows:
    if r.installed.isSome and r.app.id notin win.demoRunning:
      apps.add r.app
  if apps.len == 0:
    win.lib.reapProcesses()  # a launch of an app uninstalled since may still need reaping
    win.launchedAt.clear()
    if win.scannedRunning.len > 0:
      win.scannedRunning.clear()
      win.rebuildRows()
    return
  inc win.runScanGen
  createThread(win.runScanThread, runningScanWorker,
               RunningScanJob(lib: win.lib, apps: apps, gen: win.runScanGen))
  win.runScanStarted = true

proc takeMovesNote(win: MainWindow): string =
  ## A sentence for each repository that moved on GitHub since the last note, or "".
  if win.lib == nil: return ""
  var parts: seq[string]
  for (name, _, newRepo) in win.lib.takeMoves():
    parts.add name & " moved to " & newRepo & " on GitHub; AppGlider now uses the new address."
  parts.join(" ")

proc withMovesNote(win: MainWindow, message: string): string =
  ## `message`, followed by any repository move not reported yet.
  let moved = win.takeMovesNote()
  if moved.len == 0: message
  elif message.len == 0: moved
  else: message & " " & moved

proc onCheckResult(msg: CheckResultMsg) {.nimcall.} =
  let win = gActiveWindow
  if win == nil: return
  if msg.done:
    win.checking = false
    win.refreshBtn.enabled = true
    win.lastCheckTime = if msg.checkedAt > 0: msg.checkedAt else: epochTime()
    let checkedTxt =
      if msg.checkedAt > 0:
        "Checked " & fromUnixFloat(msg.checkedAt).local.format("HH:mm")
      else:
        win.sidebar.checkedText
    let ghTxt =
      if msg.offline: "GitHub: offline"
      elif msg.githubLabel.len > 0: msg.githubLabel
      else: win.sidebar.githubText
    win.setSidebarStatus(checkedTxt, ghTxt, alert = msg.offline)
    let moved = win.takeMovesNote()
    if moved.len > 0:
      win.loadFromLibrary()  # a moved app now has its new address
      win.showNotice(moved)
    else:
      win.rebuildRows()
    if win.notifier != nil and notifyUpdates(win.settings):
      var waiting = initOrderedTable[string, string]()
      for r in win.allRows:
        if r.status.mode == "update":
          let inp = win.statusMap.getOrDefault(r.app.id)
          let wv = waitingVersion(r.app, r.installed, inp.release, inp.info)
          waiting[r.app.id] = wv.get("update")
      if waiting.len > 0:
        let prev = notifiedVersions(win.settings)
        var anyNew = false
        for id, ver in waiting:
          if prev.getOrDefault(id) != ver:
            anyNew = true
            break
        if anyNew:
          setNotifiedVersions(win.settings, waiting)
          win.saveSettingsSafe()
          let summary =
            if waiting.len == 1: "1 AppImage update available"
            else: $waiting.len & " AppImage updates available"
          discard win.notifier.notify(
            summary,
            "Open AppGlider to review and install updates.",
            @[NotifyAction(id: "updates", label: "View updates")],
          )
    return

  var inp = win.statusMap.getOrDefault(msg.appId)
  inp.refreshing = false
  if msg.info.isSome:
    inp.info = msg.info
    inp.release = msg.release
    inp.error = msg.error
    inp.refreshError = ""
  elif msg.error.len > 0:
    inp.refreshError = msg.error
  win.statusMap[msg.appId] = inp
  win.rebuildRows()

type
  ParallelCheckState = object
    lock: Lock
    nextIdx: int
    anyOffline: bool
    lastChecked: float
    job: RefreshJob

proc checkOneApp(lib: Library, app: App, cancel: CancelToken, force: bool,
                 anyOffline: var bool, lastChecked: var float): bool =
  ## Checks a single app; returns false if cancelled and the loop should stop.
  if cancel.isCancelled:
    return false
  if app.manual:
    return true
  try:
    let info = lib.followingMoves(app, proc (cur: App): ReleaseInfo =
      lib.discoverReleases(cur, cancel, force = force, cheap = true))
    let ch = info.choice(app.includePrereleases)
    let rel = if ch.isSome: ch.get.release else: none(Release)
    let err = if ch.isSome: ch.get.error else: ""
    lastChecked = max(lastChecked, info.checkedAt)
    runOnUi(CheckResultMsg(
      appId: app.id,
      info: some(info),
      release: rel,
      error: err,
    ), onCheckResult)
  except Cancelled:
    return false
  except Unreachable as e:
    anyOffline = true
    runOnUi(CheckResultMsg(
      appId: app.id,
      error: e.msg,
      offline: true,
    ), onCheckResult)
  except CatchableError as e:
    runOnUi(CheckResultMsg(
      appId: app.id,
      error: e.msg,
    ), onCheckResult)
  true

proc parallelCheckWorker(statePtr: ptr ParallelCheckState) {.thread.} =
  {.cast(gcsafe).}:
    while true:
      if statePtr[].job.cancel.isCancelled:
        break
      var idx = -1
      withLock statePtr[].lock:
        if statePtr[].nextIdx < statePtr[].job.apps.len:
          idx = statePtr[].nextIdx
          inc statePtr[].nextIdx
      if idx < 0:
        break
      var offline = false
      var checked = 0.0
      let keepGoing = checkOneApp(
        statePtr[].job.lib,
        statePtr[].job.apps[idx],
        statePtr[].job.cancel,
        statePtr[].job.force,
        offline,
        checked,
      )
      withLock statePtr[].lock:
        if offline: statePtr[].anyOffline = true
        if checked > statePtr[].lastChecked: statePtr[].lastChecked = checked
      if not keepGoing:
        break

proc refreshWorker(job: RefreshJob) {.thread.} =
  var anyOffline = false
  var lastChecked = 0.0
  {.cast(gcsafe).}:
    let client = job.lib.client()
    let useParallel = job.apps.len > 1 and client != nil and client.status.quotaPlentiful()
    if useParallel:
      var state = ParallelCheckState(job: job)
      initLock(state.lock)
      let workerCount = min(4, job.apps.len)
      var workers = newSeq[Thread[ptr ParallelCheckState]](workerCount)
      for i in 0 ..< workerCount:
        createThread(workers[i], parallelCheckWorker, addr state)
      for i in 0 ..< workerCount:
        joinThread(workers[i])
      deinitLock(state.lock)
      anyOffline = state.anyOffline
      lastChecked = state.lastChecked
    else:
      for app in job.apps:
        if not checkOneApp(job.lib, app, job.cancel, job.force, anyOffline, lastChecked):
          break

    let desc = client.status.describe(
      client.retryUntil("api.github.com"),
      client.retryUntil("github.com"),
    )
    runOnUi(CheckResultMsg(
      done: true,
      offline: anyOffline,
      githubLabel: desc.label,
      checkedAt: if lastChecked > 0: lastChecked else: epochTime(),
    ), onCheckResult)

proc onRepoLookupResult(msg: RepoLookupResultMsg) {.nimcall.} =
  let win = gActiveWindow
  if win == nil: return
  win.addPage.showRepoLookup(msg.repo, msg.name, msg.version, msg.description,
                             msg.error, msg.iconCandidates)

proc repoLookupWorker(job: RepoLookupJob) {.thread.} =
  {.cast(gcsafe).}:
    try:
      let info = job.lib.discoverReleases(job.app, job.cancel, force = false, cheap = false)
      let ch =
        if info.stable.isSome: info.stable
        elif info.preview.isSome: info.preview
        else: info.newerStable
      var ver = ""
      if ch.isSome:
        ver = versionText(ch.get.version)
      var foundIcons: seq[IconCandidate]
      if job.lib.client() != nil:
        try:
          foundIcons = icons.discoverIcons(job.lib.client(), job.app, job.cancel)
        except Cancelled:
          return
        except CatchableError:
          discard
      runOnUi(RepoLookupResultMsg(
        repo: job.app.repo,
        name: job.app.name,
        version: ver,
        description: job.app.description,
        iconCandidates: foundIcons,
      ), onRepoLookupResult)
    except Cancelled:
      discard  # a newer lookup replaced this one, or the window is closing
    except CatchableError as e:
      runOnUi(RepoLookupResultMsg(
        repo: job.app.repo,
        name: job.app.name,
        error: e.msg,
      ), onRepoLookupResult)

proc startRepoLookup(win: MainWindow, address, customName: string) =
  var app: App
  try:
    let nameOpt = if customName.strip().len > 0: some(customName.strip()) else: none(string)
    app = customApp(address, nameOpt)
  except ValueError as e:
    win.addPage.showRepoLookup("", "", "", "", error = e.msg)
    return
  if isOwnRepo(app.repo):
    win.addPage.showRepoLookup("", "", "", "", error = OwnRepoNote)
    return
  if win.lib == nil:
    win.addPage.showRepoLookup(app.repo, app.name, "", app.description)
    return
  if win.lookupCancel != nil:
    win.lookupCancel.cancel()
  if win.lookupThreadStarted:
    joinThread(win.lookupThread)
    win.lookupThreadStarted = false
  if win.lookupCancel != nil:
    free(win.lookupCancel)
  win.lookupCancel = newCancelToken()
  createThread(win.lookupThread, repoLookupWorker,
               RepoLookupJob(lib: win.lib, app: app, cancel: win.lookupCancel))
  win.lookupThreadStarted = true

proc onSelfUpdateResult(msg: SelfUpdateResultMsg) {.nimcall.} =
  let win = gActiveWindow
  if win == nil: return
  win.selfUpdateState = SelfUpdate(
    checkedAt: msg.checkedAt,
    tag: msg.tag,
    failed: msg.failed,
  )
  win.selfUpdateHint = win.selfUpdateState.hint(
    selfupdate.runningImage(),
    ready = if win.selfUpdateReadyPath.len > 0: win.selfUpdateReadyVersion else: "")
  let newer = win.selfUpdateState.version()
  if newer.len > 0:
    win.selfUpdateVersion = newer
    win.selfUpdateUrl = win.selfUpdateState.url()
    win.selfUpdateDismissed = false
  win.syncSelfUpdateBanner()
  if win.activeView == avSettings:
    win.refreshSettingsPage()

proc selfUpdateWorker(job: SelfUpdateJob) {.thread.} =
  {.cast(gcsafe).}:
    let now = epochTime()
    try:
      let tagOpt = selfupdate.check(job.lib.client(), job.cancel)
      runOnUi(SelfUpdateResultMsg(
        tag: tagOpt.get(""),
        failed: false,
        checkedAt: now,
      ), onSelfUpdateResult)
    except Cancelled:
      discard
    except CatchableError:
      runOnUi(SelfUpdateResultMsg(
        tag: "",
        failed: true,
        checkedAt: now,
      ), onSelfUpdateResult)

proc startSelfUpdateCheck(win: MainWindow) =
  if win.lib == nil: return
  if win.selfCheckCancel != nil:
    win.selfCheckCancel.cancel()
  if win.selfCheckThreadStarted:
    joinThread(win.selfCheckThread)
    win.selfCheckThreadStarted = false
  if win.selfCheckCancel != nil:
    free(win.selfCheckCancel)
  win.selfCheckCancel = newCancelToken()
  win.selfUpdateHint = "Checking for updates…"
  if win.activeView == avSettings:
    win.refreshSettingsPage()
  createThread(win.selfCheckThread, selfUpdateWorker,
               SelfUpdateJob(lib: win.lib, cancel: win.selfCheckCancel))
  win.selfCheckThreadStarted = true

proc startSelfUpdateDownload*(win: MainWindow)
proc stopBackgroundWork*(win: MainWindow)
proc workBusy(win: MainWindow): bool

proc updateSelfShortcuts(win: MainWindow, targetPath: string): seq[string] =
  ## Updates AppGlider's launcher shortcut and autostart entry (if enabled) to
  ## point at `targetPath`, returning any non-fatal warning messages.
  let shortcuts = win.lib.shortcuts
  try:
    discard shortcuts.createLauncherShortcut([targetPath])
  except CatchableError as e:
    result.add "The menu shortcut was not updated: " & e.msg
  try:
    if shortcuts.autostartEnabled:
      discard shortcuts.enableAutostart([targetPath])
  except CatchableError as e:
    result.add "The login entry was not updated: " & e.msg

proc restartIntoImage(win: MainWindow, targetPath: string) =
  ## Spawns `targetPath` with `--after-update` in a clean environment and exits
  ## this instance. Raises on spawn failure so callers can report context.
  var environment: seq[(string, string)]
  for key, value in cleanEnvironment().pairs:
    environment.add (key, value)
  discard spawnProcess(@[targetPath, AfterUpdateFlag], environment,
                       parentDir(targetPath), "/dev/null")
  win.quitting = true
  win.stopBackgroundWork()
  Application.terminate()

proc onSelfDownloadResult(msg: SelfDownloadResultMsg) {.nimcall.} =
  let win = gActiveWindow
  if win == nil: return
  if not msg.done:
    win.selfUpdateBanner.busyText =
      if msg.progress.isSome: "Updating… " & $msg.progress.get & "%"
      else: "Updating…"
    win.selfUpdateBanner.invalidate()
    return
  win.selfUpdating = false
  win.selfUpdateBanner.busyText = ""
  win.selfUpdateBanner.invalidate()
  if msg.cancelled:
    win.showNotice("AppGlider update cancelled.")
    return
  if msg.error.len > 0:
    win.showNotice("AppGlider update failed: " & msg.error)
    return
  if msg.downloaded.isSome and win.lib != nil:
    let done = msg.downloaded.get
    selfupdate.record(win.settings, done, win.settingsPath)
    discard win.updateSelfShortcuts(done.new)
    try:
      win.restartIntoImage(done.new)
    except CatchableError as e:
      win.showNotice("Downloaded AppGlider " & done.version &
                     ", but could not restart: " & e.msg)

proc selfDownloadWorker(job: SelfDownloadJob) {.thread.} =
  {.cast(gcsafe).}:
    var lastPct = -1
    var lastReport = getMonoTime()
    let progressCb: Progress = proc (message: string, received, total: int64) {.closure, gcsafe.} =
      if total > 0:
        let pct = int(clamp((received * 100) div total, 0'i64, 100'i64))
        let now = getMonoTime()
        let elapsed = float((now - lastReport).inNanoseconds) / 1e9
        if pct != lastPct and (pct == 100 or elapsed >= 0.1):
          lastPct = pct
          lastReport = now
          runOnUi(SelfDownloadResultMsg(
            done: false,
            progress: some(pct),
          ), onSelfDownloadResult)
    try:
      let res = selfupdate.downloadUpdate(
        job.lib.client(), job.image, job.tag, job.lib.cacheDir, job.cancel, progressCb)
      runOnUi(SelfDownloadResultMsg(
        done: true,
        downloaded: some(res),
      ), onSelfDownloadResult)
    except Cancelled:
      runOnUi(SelfDownloadResultMsg(done: true, cancelled: true), onSelfDownloadResult)
    except CatchableError as e:
      runOnUi(SelfDownloadResultMsg(done: true, error: e.msg), onSelfDownloadResult)

proc startSelfUpdateDownload*(win: MainWindow) =
  if win.selfUpdating or win.lib == nil: return
  if win.selfUpdateReadyPath.len > 0 and fileExists(win.selfUpdateReadyPath):
    try:
      win.restartIntoImage(win.selfUpdateReadyPath)
    except CatchableError as e:
      win.showNotice("Could not restart into updated AppGlider: " & e.msg)
    return
  let img = selfupdate.runningImage()
  if img.isNone or not selfupdate.canReplace(img.get) or win.selfUpdateState.tag.len == 0:
    let target =
      if win.selfUpdateUrl.len > 0: win.selfUpdateUrl
      else: "https://github.com/" & SelfUpdateRepo & "/releases"
    if isSafeWebUrl(target):
      discard openURL(target.cstring)
    return
  if win.workBusy:
    win.showNotice("Wait for the current install or update to finish first.")
    return
  if win.selfDownloadThreadStarted:
    joinThread(win.selfDownloadThread)
    win.selfDownloadThreadStarted = false
  if win.selfDownloadCancel != nil:
    free(win.selfDownloadCancel)
  win.selfDownloadCancel = newCancelToken()
  win.selfUpdating = true
  win.selfUpdateBanner.busyText = "Updating…"
  win.selfUpdateBanner.invalidate()
  createThread(win.selfDownloadThread, selfDownloadWorker, SelfDownloadJob(
    lib: win.lib,
    image: img.get,
    tag: win.selfUpdateState.tag,
    cancel: win.selfDownloadCancel,
  ))
  win.selfDownloadThreadStarted = true

proc startAppInstall*(win: MainWindow, app: App, isUpdate: bool)
proc showPage*(win: MainWindow, page: string, settingsSection = 0)
proc applyAppIconPng(win: MainWindow, app: App, png: Option[string])
proc startIconDiscovery(win: MainWindow, app: App, interactive = false)
proc openBuildChoicePicker(win: MainWindow, app: App,
                           choices: seq[tuple[pattern, name: string]],
                           autoInstall = true, isUpdate = false)

proc unpin(win: MainWindow, appId: string) =
  ## Drops a pin left behind by an app that is no longer in the library.
  if appId in win.pinnedIds:
    win.pinnedIds.excl appId
    setPinnedApps(win.settings, win.pinnedIds)
    win.saveSettingsSafe()

proc leaveAppPage(win: MainWindow, appId: string) =
  ## Goes back to the list when the app page shows an app that left the library.
  if win.openAppId == appId:
    win.openAppId = ""
    if win.activeView == avApp:
      win.setActiveView(avLibrary)

proc finishAction(win: MainWindow, msg: WorkResultMsg) =
  ## Reports a roll back, uninstall, force close, removal or forgotten copy.
  if msg.error.len > 0:
    if msg.kind == wkForceClose:
      win.startRunningScan()  # it may have closed some of its processes
    else:
      win.loadFromLibrary()  # a failed step can still have changed the library
    win.showNotice(msg.error)
    return
  case msg.kind
  of wkRollback:
    win.loadFromLibrary()
    win.showNotice("Rolled back " & msg.appName & ".")
  of wkForceClose:
    win.launchedAt.del msg.appId
    win.startRunningScan()
    win.showNotice("Closed " & msg.appName & ".")
  of wkUninstall:
    win.launchedAt.del msg.appId
    if msg.manual:  # an app added from a file leaves the library with its file
      win.unpin(msg.appId)
      win.leaveAppPage(msg.appId)
    win.loadFromLibrary()
    win.startRunningScan()
    win.showNotice("Uninstalled " & msg.appName & "." &
                   (if msg.note.len > 0: " " & msg.note else: ""))
  of wkRemoveRepo:
    win.unpin(msg.appId)
    win.leaveAppPage(msg.appId)
    win.loadFromLibrary()
    win.showNotice("Removed " & msg.appName & " from library.")
  of wkForgetMissing:
    if msg.manual:
      win.unpin(msg.appId)
      win.leaveAppPage(msg.appId)
    win.loadFromLibrary()
    win.showNotice("Forgot missing copy of " & msg.appName & ".")
  else:
    discard

proc onWorkResult(msg: WorkResultMsg) {.nimcall.} =
  let win = gActiveWindow
  if win == nil: return
  case msg.kind
  of wkRollback, wkUninstall, wkForceClose, wkRemoveRepo, wkForgetMissing:
    win.actionRunning = false
    win.finishAction(msg)

  of wkAddFile:
    win.actionRunning = false
    if msg.error.len > 0:
      if win.activeView == avAdd:
        win.addPage.showPickedFile("", "", "", "", "", error = msg.error)
      else:
        win.showNotice(msg.error)
      return
    win.pickedLocalIcon = none(string)
    win.pickedIdentify = false
    win.loadFromLibrary()
    if win.activeView == avAdd:
      win.activePage = npLibrary
      win.setActiveView(avLibrary)
      win.rebuildRows()
    win.showNotice("Added " & msg.appName & " to library." &
                   (if msg.note.len > 0: " " & msg.note else: ""))

  of wkReplaceFile:
    win.actionRunning = false
    if msg.error.len > 0:
      win.showNotice(msg.error)
      return
    win.loadFromLibrary()
    win.showNotice("Replaced " & msg.appName & ".")

  of wkMoveSelf:
    win.actionRunning = false
    if msg.error.len > 0:
      showMessage("Couldn't move AppGlider: " & msg.error)
      return
    try:
      selfupdate.recordMove(win.settings, msg.source, msg.path, win.settingsPath)
      let problems = win.updateSelfShortcuts(msg.path)
      if problems.len > 0:
        showMessage(problems.join(" "))
      win.restartIntoImage(msg.path)
    except CatchableError as e:
      showMessage("Couldn't move AppGlider: " & e.msg)

  of wkInstall:
    if not msg.done:
      win.progressMap[msg.appId] = msg.progress
      if msg.transferDetail.len > 0:
        win.transferMap[msg.appId] = msg.transferDetail
      else:
        win.transferMap.del(msg.appId)
      win.refreshRow(msg.appId)
      return
    win.workingAppId = ""
    win.progressMap.del(msg.appId)
    win.transferMap.del(msg.appId)
    if msg.appId in win.statusMap:
      var inp = win.statusMap[msg.appId]
      inp.working = ""
      if msg.release.isSome:
        inp.release = msg.release
      win.statusMap[msg.appId] = inp
    if msg.buildChoices.len > 0:
      win.buildChoicesCache[msg.appId] = msg.buildChoices
      win.loadFromLibrary()  # the repository may have moved while its builds were read
      let rowOpt = win.findRowById(msg.appId)
      if rowOpt.isSome:
        win.openBuildChoicePicker(rowOpt.get.app, msg.buildChoices,
                                  autoInstall = true, isUpdate = msg.isUpdate)
      else:
        win.showNotice(msg.error)
      return
    if msg.cancelled:
      win.loadFromLibrary()
      win.showNotice("Cancelled " & msg.appName & ".")
      return
    if msg.error.len > 0:
      win.loadFromLibrary()
      win.showNotice(msg.error)
      return
    if msg.iconApplied:
      win.libraryList.clearIconCache(msg.appId)
      win.appPage.clearIconCache()
      win.trayAppsKey.setLen(0)
    win.loadFromLibrary()
    # The worker saved the AppImage's own icon when it has one; otherwise look on GitHub.
    if msg.findIcon and win.lib != nil:
      let rowOpt = win.findRowById(msg.appId)
      if rowOpt.isSome and not rowOpt.get.app.manual:
        win.startIconDiscovery(rowOpt.get.app, interactive = false)
    let verb = if msg.isUpdate: "Updated " else: "Installed "
    let verTxt = if msg.release.isSome: " to " & versionText(msg.release.get.version) else: ""
    var note = verb & msg.appName & verTxt & "."
    if msg.warnings.len > 0:
      note &= " " & msg.warnings[0]
    win.showNotice(win.withMovesNote(note))

  of wkProbeBuild:
    win.workingAppId = ""
    win.progressMap.del(msg.appId)
    if msg.appId in win.statusMap:
      var inp = win.statusMap[msg.appId]
      inp.working = ""
      win.statusMap[msg.appId] = inp
    if msg.buildChoices.len > 0:
      win.buildChoicesCache[msg.appId] = msg.buildChoices
      win.loadFromLibrary()  # the repository may have moved while its builds were read
      let rowOpt = win.findRowById(msg.appId)
      if rowOpt.isSome:
        win.openBuildChoicePicker(rowOpt.get.app, msg.buildChoices,
                                  autoInstall = true, isUpdate = msg.isUpdate)
      else:
        win.showNotice(msg.error)
      return
    if msg.cancelled:
      win.rebuildRows()
      win.showNotice("Cancelled " & msg.appName & ".")
      return
    if msg.error.len > 0:
      win.rebuildRows()
      win.showNotice(msg.error)
      return
    if msg.release.isSome:
      var inp = win.statusMap.getOrDefault(msg.appId)
      inp.release = msg.release
      inp.error = ""
      win.statusMap[msg.appId] = inp
      let moved = win.takeMovesNote()
      if moved.len > 0:
        win.loadFromLibrary()
        win.showNotice(moved)
      else:
        win.rebuildRows()
      let rowOpt = win.findRowById(msg.appId)
      if rowOpt.isSome:
        win.startAppInstall(rowOpt.get.app, isUpdate = msg.isUpdate)

  of wkUpdateAll:
    if not msg.done:
      if msg.stepDone:
        win.progressMap.del(msg.appId)
        win.transferMap.del(msg.appId)
        var inp = win.statusMap.getOrDefault(msg.appId)
        inp.working = ""
        if msg.release.isSome:
          inp.release = msg.release
        if msg.error.len > 0:
          inp.error = msg.error
        win.statusMap[msg.appId] = inp
        win.rebuildRows()
      else:
        var inp = win.statusMap.getOrDefault(msg.appId)
        inp.working = if msg.working.len > 0: msg.working else: "Updating"
        win.statusMap[msg.appId] = inp
        win.progressMap[msg.appId] = msg.progress
        if msg.transferDetail.len > 0:
          win.transferMap[msg.appId] = msg.transferDetail
        else:
          win.transferMap.del(msg.appId)
        win.refreshRow(msg.appId)
      return
    win.updatingAll = false
    win.workingAppId = ""
    win.progressMap.clear()
    win.transferMap.clear()
    for inp in win.statusMap.mvalues:
      inp.working = ""
    for item in msg.multiBuildChoices:
      win.buildChoicesCache[item.appId] = item.choices
    win.loadFromLibrary()
    var parts: seq[string]
    if msg.updatedCount > 0:
      parts.add("Updated " & $msg.updatedCount &
                (if msg.updatedCount == 1: " app." else: " apps."))
    if msg.skippedRunningCount > 0:
      parts.add("Skipped " & $msg.skippedRunningCount &
                (if msg.skippedRunningCount == 1: " running app." else: " running apps."))
    if msg.multiBuildChoices.len > 0:
      parts.add($msg.multiBuildChoices.len &
                (if msg.multiBuildChoices.len == 1: " app needs a build choice."
                 else: " apps need a build choice."))
    if msg.errorCount > 0:
      if msg.errorCount == 1 and msg.firstError.len > 0:
        parts.add(msg.firstError)
      else:
        parts.add($msg.errorCount & " updates failed.")
    if msg.stopped.len > 0:
      parts.add(msg.stopped)
    if msg.cancelled:
      parts.add("Update all cancelled.")
    if msg.firstWarning.len > 0:
      parts.add(msg.firstWarning)
    if parts.len == 0:
      parts.add("All apps are up to date.")
    win.showNotice(win.withMovesNote(parts.join(" ")))

proc workWorker(job: WorkJob) {.thread.} =
  {.cast(gcsafe).}:
    case job.kind
    of wkInstall:
      var lastPct = -1
      var startTime = getMonoTime()
      var lastReport = startTime
      var reported = false
      let appId = job.app.id
      let progressCb: Progress = proc (message: string, done, total: int64) {.closure, gcsafe.} =
        if total > 0:
          let pct = int(clamp((done * 100) div total, 0'i64, 100'i64))
          let now = getMonoTime()
          let elapsed = float((now - lastReport).inNanoseconds) / 1e9
          if pct != lastPct and (not reported or pct == 100 or elapsed >= 0.12):
            lastPct = pct
            lastReport = now
            reported = true
            let totalElapsed = float((now - startTime).inNanoseconds) / 1e9
            let detail =
              if totalElapsed >= 0.4 and done > 0 and pct < 100:
                formatTransferInfo(float(done) / totalElapsed, max(0'i64, total - done))
              else:
                ""
            runOnUi(WorkResultMsg(
              kind: wkInstall,
              done: false,
              appId: appId,
              progress: some(pct),
              transferDetail: detail,
            ), onWorkResult)
      try:
        var activeApp = job.app
        let rel =
          if job.cachedRelease.isSome:
            job.cachedRelease.get
          else:
            job.lib.followingMoves(job.app, proc (cur: App): Release =
              activeApp = cur
              job.lib.latestRelease(cur, job.cancel))
        var warnings: seq[string]
        var inst = job.lib.install(activeApp, rel, job.cancel, progressCb, warnings)
        discard job.lib.client().rememberRelease(activeApp, rel, job.lib.cacheDir)
        # Still the default icon: use the AppImage's own (no GitHub requests); when it has
        # none, the window looks on GitHub.
        var iconApplied = false
        var findIcon = false
        try:
          if job.lib.usesDefaultIcon(activeApp):
            var extracted = none(string)
            try:
              extracted = place.describeAppImage(inst.path, job.cancel).icon
            except Cancelled:
              raise  # the install is done; skip the icon, including the search for one
            except CatchableError:
              discard
            if extracted.isSome:
              job.lib.setIcon(activeApp, extracted, cancel = job.cancel)
              iconApplied = true
            else:
              findIcon = true
        except CatchableError:
          discard
        runOnUi(WorkResultMsg(
          kind: wkInstall,
          done: true,
          appId: job.app.id,
          appName: activeApp.name,
          isUpdate: job.isUpdate,
          installed: some(move inst),  # moved, never shared: Installed holds a JsonNode
          release: some(rel),
          warnings: warnings,
          iconApplied: iconApplied,
          findIcon: findIcon,
        ), onWorkResult)
      except Cancelled:
        runOnUi(WorkResultMsg(
          kind: wkInstall,
          done: true,
          appId: job.app.id,
          appName: job.app.name,
          isUpdate: job.isUpdate,
          cancelled: true,
        ), onWorkResult)
      except BuildChoiceRequired as e:
        runOnUi(WorkResultMsg(
          kind: wkInstall,
          done: true,
          appId: job.app.id,
          appName: job.app.name,
          isUpdate: job.isUpdate,
          buildChoices: e.choices,
          error: e.msg,
        ), onWorkResult)
      except CatchableError as e:
        runOnUi(WorkResultMsg(
          kind: wkInstall,
          done: true,
          appId: job.app.id,
          appName: job.app.name,
          isUpdate: job.isUpdate,
          error: e.msg,
        ), onWorkResult)

    of wkProbeBuild:
      try:
        var activeApp = job.app
        let rel = job.lib.followingMoves(job.app, proc (cur: App): Release =
          activeApp = cur
          job.lib.latestRelease(cur, job.cancel))
        runOnUi(WorkResultMsg(
          kind: wkProbeBuild,
          done: true,
          appId: job.app.id,
          appName: activeApp.name,
          isUpdate: job.isUpdate,
          release: some(rel),
        ), onWorkResult)
      except Cancelled:
        runOnUi(WorkResultMsg(
          kind: wkProbeBuild,
          done: true,
          appId: job.app.id,
          appName: job.app.name,
          isUpdate: job.isUpdate,
          cancelled: true,
        ), onWorkResult)
      except BuildChoiceRequired as e:
        runOnUi(WorkResultMsg(
          kind: wkProbeBuild,
          done: true,
          appId: job.app.id,
          appName: job.app.name,
          isUpdate: job.isUpdate,
          buildChoices: e.choices,
          error: e.msg,
        ), onWorkResult)
      except CatchableError as e:
        runOnUi(WorkResultMsg(
          kind: wkProbeBuild,
          done: true,
          appId: job.app.id,
          appName: job.app.name,
          isUpdate: job.isUpdate,
          error: e.msg,
        ), onWorkResult)

    of wkUpdateAll:
      var activeIdx = 0
      var lastAppId = ""
      var lastPct = -2
      var appStartTime = getMonoTime()
      var lastReport = appStartTime
      let targetApps = job.apps
      let progressCb: Progress = proc (message: string, done, total: int64) {.closure, gcsafe.} =
        if activeIdx >= targetApps.len: return
        let appId = targetApps[activeIdx].id
        let now = getMonoTime()
        if appId != lastAppId:
          appStartTime = now
        let pctOpt =
          if total > 0: some(int(clamp((done * 100) div total, 0'i64, 100'i64)))
          else: none(int)
        let pctKey = if pctOpt.isSome: pctOpt.get else: -1
        let elapsed = float((now - lastReport).inNanoseconds) / 1e9
        if appId != lastAppId or (pctKey != lastPct and (pctKey == 100 or pctKey < 0 or elapsed >= 0.12)):
          lastAppId = appId
          lastPct = pctKey
          lastReport = now
          let totalElapsed = float((now - appStartTime).inNanoseconds) / 1e9
          let detail =
            if totalElapsed >= 0.4 and done > 0 and total > 0 and pctKey < 100:
              formatTransferInfo(float(done) / totalElapsed, max(0'i64, total - done))
            else:
              ""
          runOnUi(WorkResultMsg(
            kind: wkUpdateAll,
            done: false,
            stepDone: false,
            appId: appId,
            working: "Updating",
            progress: pctOpt,
            transferDetail: detail,
          ), onWorkResult)
      let stepCb: Step = proc (appId: string, releases: OrderedTable[string, Release],
                               errors: OrderedTable[string, string]) =
        inc activeIdx
        let relOpt = if appId in releases: some(releases[appId]) else: none(Release)
        let errStr = errors.getOrDefault(appId)
        runOnUi(WorkResultMsg(
          kind: wkUpdateAll,
          done: false,
          stepDone: true,
          appId: appId,
          release: relOpt,
          error: errStr,
        ), onWorkResult)
      let describeCb: Describe = proc (err: ref Exception): string =
        if err != nil and err.msg.len > 0: err.msg else: "Update failed."
      let run = updateall.runUpdateAll(
        job.lib, job.apps, job.versions, job.cancel, progressCb, stepCb, describeCb)
      var firstErr = ""
      for _, e in run.errors:
        firstErr = e
        break
      var firstWarn = ""
      for _, w in run.warnings:
        firstWarn = w
        break
      var multiChoices: seq[tuple[appId: string, choices: seq[tuple[pattern, name: string]]]]
      for aid, bc in run.buildChoices:
        if bc != nil and bc.choices.len > 0:
          multiChoices.add (appId: aid, choices: bc.choices)
      runOnUi(WorkResultMsg(
        kind: wkUpdateAll,
        done: true,
        updatedCount: run.updated.len,
        skippedRunningCount: run.skippedRunning.len,
        errorCount: run.errors.len,
        firstError: firstErr,
        firstWarning: firstWarn,
        stopped: run.stopped,
        cancelled: run.cancelled,
        multiBuildChoices: multiChoices,
      ), onWorkResult)

    of wkRollback, wkUninstall, wkForceClose, wkRemoveRepo, wkForgetMissing:
      var msg = WorkResultMsg(kind: job.kind, done: true, appId: job.app.id,
                              appName: job.app.name, manual: job.app.manual)
      try:
        case job.kind
        of wkRollback:
          job.lib.rollback(job.app, job.cancel)
        of wkUninstall:
          msg.note =
            if job.app.manual: manual.removeFileApp(job.lib, job.app)
            else: job.lib.remove(job.app)
        of wkForceClose:
          discard job.lib.forceClose(job.app)
        of wkRemoveRepo:
          job.lib.removeRepository(job.app.id)
        of wkForgetMissing:
          job.lib.forgetMissing(job.app.id)
          if job.app.manual:
            try: job.lib.removeRepository(job.app.id)
            except CatchableError: discard
        else:
          discard
      except CatchableError as e:
        msg.error = e.msg
      runOnUi(msg, onWorkResult)

    of wkAddFile:
      var msg = WorkResultMsg(kind: wkAddFile, done: true, appId: job.app.id,
                              appName: job.app.name, manual: true)
      try:
        msg.note = manual.addFile(job.lib, job.app, job.source, job.version, job.icon,
                                  job.cancel, identify = job.identify)
      except CatchableError as e:
        msg.error = e.msg
      runOnUi(msg, onWorkResult)

    of wkReplaceFile:
      var msg = WorkResultMsg(kind: wkReplaceFile, done: true, appId: job.app.id,
                              appName: job.app.name, manual: job.app.manual)
      try:
        manual.replaceFile(job.lib, job.app, job.source, job.version, job.cancel)
      except CatchableError as e:
        msg.error = e.msg
      runOnUi(msg, onWorkResult)

    of wkMoveSelf:
      var msg = WorkResultMsg(kind: wkMoveSelf, done: true, source: job.source)
      try:
        let target = job.folder / extractFilename(job.source)
        if fileExists(target) and not selfupdate.sameFile(target, job.source) and
            replaceable(target) and processes.running(target):
          raise newException(ValueError,
            "The copy of AppGlider in " & job.folder & " is running. Close it first.")
        msg.path = placeAppImage(job.source, job.folder, job.cancel, replace = true)
      except CatchableError as e:
        msg.error = e.msg
      runOnUi(msg, onWorkResult)

proc workSlotProblem(win: MainWindow): string =
  ## Why the work slot cannot take a new job now, or "".
  if win.lib == nil: "Library is not available."
  elif win.workBusy: "Wait for the current task to finish, then try again."
  else: ""

proc prepareWorkSlot(win: MainWindow): bool =
  let problem = win.workSlotProblem()
  if problem.len > 0:
    win.showNotice(problem)
    return false
  if win.workThreadStarted:
    joinThread(win.workThread)
    win.workThreadStarted = false
  if win.workCancel != nil:
    free(win.workCancel)
    win.workCancel = nil
  win.workCancel = newCancelToken()
  true

proc startWork(win: MainWindow, job: sink WorkJob) =
  createThread(win.workThread, workWorker, job)
  win.workThreadStarted = true

proc startAction(win: MainWindow, kind: WorkKind, app: App) =
  ## Rolls back, uninstalls, force closes, removes `app` or forgets its missing copy on the
  ## work slot; `onWorkResult` reports it. The row menu and the app page both start here.
  if not win.prepareWorkSlot(): return
  win.actionRunning = true
  win.startWork(WorkJob(kind: kind, lib: win.lib, app: app, cancel: win.workCancel))

proc promptReplaceFile(win: MainWindow, app: App) =
  if win.lib == nil: return
  let dlg = newOpenDialog(win)
  dlg.title = "Replace AppImage for " & app.name
  dlg.filters = @[("AppImage files", "AppImage;appimage"), ("All files", "*")]
  let targetApp = app
  dlg.execute(proc(ok: bool, files: seq[string]) =
    if not ok or files.len == 0: return
    let src = files[0]
    if not win.prepareWorkSlot(): return
    win.actionRunning = true
    win.startWork(WorkJob(
      kind: wkReplaceFile,
      lib: win.lib,
      app: targetApp,
      source: src,
      version: place.versionFromName(extractFilename(src)),
      cancel: win.workCancel,
    )))

proc startAppInstall*(win: MainWindow, app: App, isUpdate: bool) =
  ## Downloads and installs/updates `app` on a background thread with live progress.
  if not win.prepareWorkSlot(): return
  win.workingAppId = app.id
  var inp = win.statusMap.getOrDefault(app.id)
  inp.working = if isUpdate: "Updating" else: "Installing"
  win.statusMap[app.id] = inp
  win.progressMap[app.id] = none(int)
  win.rebuildRows()

  var cachedRel = none(Release)
  if inp.release.isSome:
    if isUpdate:
      if inp.installed.isSome and inp.release.get.newerThan(inp.installed.get.version):
        cachedRel = inp.release
    elif inp.info.isSome and inp.info.get.fresh():
      cachedRel = inp.release

  let job = WorkJob(
    kind: wkInstall,
    lib: win.lib,
    app: app,
    isUpdate: isUpdate,
    cachedRelease: cachedRel,
    cancel: win.workCancel,
  )
  createThread(win.workThread, workWorker, job)
  win.workThreadStarted = true

proc startBuildProbe(win: MainWindow, app: App, isUpdate: bool) =
  if not win.prepareWorkSlot(): return
  win.workingAppId = app.id
  var inp = win.statusMap.getOrDefault(app.id)
  inp.working = "Checking builds"
  win.statusMap[app.id] = inp
  win.progressMap[app.id] = none(int)
  win.rebuildRows()

  let job = WorkJob(
    kind: wkProbeBuild,
    lib: win.lib,
    app: app,
    isUpdate: isUpdate,
    cancel: win.workCancel,
  )
  createThread(win.workThread, workWorker, job)
  win.workThreadStarted = true

proc startUpdateAll*(win: MainWindow) =
  ## Runs `updateall.runUpdateAll` on a background thread for eligible installed apps.
  if not win.prepareWorkSlot(): return
  var targets: seq[App]
  var versions = initTable[string, Option[string]]()
  for row in win.allRows:
    if row.installed.isSome and not row.app.manual and not row.app.holdUpdates and
        row.status.mode == "update":
      targets.add row.app
      versions[row.app.id] = row.installed.get.version
  if targets.len == 0:
    for row in win.allRows:
      if row.installed.isSome and not row.app.manual and not row.app.holdUpdates:
        targets.add row.app
        versions[row.app.id] = row.installed.get.version
  if targets.len == 0:
    free(win.workCancel)
    win.workCancel = nil
    win.showNotice("No installed apps to update.")
    return

  win.updatingAll = true
  for app in targets:
    var inp = win.statusMap.getOrDefault(app.id)
    inp.working = Waiting
    win.statusMap[app.id] = inp
    win.progressMap.del(app.id)
  win.rebuildRows()

  let job = WorkJob(
    kind: wkUpdateAll,
    lib: win.lib,
    apps: targets,
    versions: versions,
    cancel: win.workCancel,
  )
  createThread(win.workThread, workWorker, job)
  win.workThreadStarted = true

proc openBuildChoicePicker(win: MainWindow, app: App,
                           choices: seq[tuple[pattern, name: string]],
                           autoInstall = true, isUpdate = false) =
  if win.lib == nil or choices.len == 0: return
  if win.buildChoiceMenu == nil:
    win.buildChoiceMenu = newPopupMenu(win)
  win.buildChoiceMenu.items.clear()

  let targetWin = win
  let targetApp = app
  let shouldInstall = autoInstall
  let updateFlag = isUpdate
  for ch in choices:
    let pattern = ch.pattern
    let fileName = ch.name
    let lbl = variantLabel(pattern)
    let caption = if lbl.len > 0: lbl & " (" & fileName & ")" else: fileName
    win.buildChoiceMenu.addItem(caption, proc(_: MenuItem) =
      try:
        targetWin.lib.setBuildVariant(targetApp.id, pattern)
        targetWin.buildChoicesCache.del(targetApp.id)
        if targetApp.id in targetWin.statusMap:
          var inp = targetWin.statusMap[targetApp.id]
          inp.info = none(ReleaseInfo)
          inp.release = none(Release)
          inp.error = ""
          targetWin.statusMap[targetApp.id] = inp
        targetWin.loadFromLibrary()
        let chosenName = if lbl.len > 0: lbl else: pattern
        targetWin.showNotice("Selected build \"" & chosenName & "\" for " & targetApp.name & ".")
        if shouldInstall:
          let rowOpt = targetWin.findRowById(targetApp.id)
          if rowOpt.isSome:
            targetWin.startAppInstall(rowOpt.get.app, isUpdate = updateFlag)
      except CatchableError as e:
        targetWin.showNotice(e.msg))

  let px = max(24'f32, min(win.width - 280'f32, win.width * 0.42'f32))
  let py = max(80'f32, min(win.height - 200'f32, win.height * 0.32'f32))
  discard win.buildChoiceMenu.popup(win, px, py)

proc handlePrimaryAction(win: MainWindow, row: RowItem) =
  case row.status.mode
  of "launch":
    win.launchApp(row)
  of "update":
    win.startAppInstall(row.app, isUpdate = true)
  of "install", "reinstall":
    win.startAppInstall(row.app, isUpdate = false)
  of "build":
    let cached = win.buildChoicesCache.getOrDefault(row.app.id)
    if cached.len > 0:
      win.openBuildChoicePicker(row.app, cached, autoInstall = true,
                                isUpdate = row.installed.isSome)
    else:
      win.startBuildProbe(row.app, isUpdate = row.installed.isSome)
  of "replace":
    win.promptReplaceFile(row.app)
  of "cancel":
    if win.workCancel != nil:
      win.workCancel.cancel()
      win.showNotice("Cancelling " & row.app.name & "…")
    else:
      if row.app.id in win.statusMap:
        var inp = win.statusMap[row.app.id]
        inp.working = ""
        win.statusMap[row.app.id] = inp
      win.progressMap.del(row.app.id)
      win.rebuildRows()
  else:
    discard

proc openRowOverflowMenu(win: MainWindow, row: RowItem, formX, formY: float32) =
  if win.rowMenu == nil:
    win.rowMenu = newPopupMenu(win)
  win.rowMenu.items.clear()

  let targetWin = win
  let r = row
  win.rowMenu.addItem("Open details", proc(_: MenuItem) =
    targetWin.openAppPage(r.app))
  if r.installed.isSome:
    win.rowMenu.addItem("Launch", proc(_: MenuItem) =
      targetWin.launchApp(r))
  win.rowMenu.addItem(
    if r.pinned: "Unpin" else: "Pin to top",
    proc(_: MenuItem) = targetWin.togglePin(r.app.id))

  let effectiveFilter = if win.activePage == npUpdates: lfUpdates else: win.activeFilter
  if canReorder(effectiveFilter, win.searchEdit.text):
    win.rowMenu.addItem("Move up", proc(_: MenuItem) = targetWin.moveApp(r.app.id, -1))
    win.rowMenu.addItem("Move down", proc(_: MenuItem) = targetWin.moveApp(r.app.id, 1))

  if r.installed.isSome and not r.app.manual:
    win.rowMenu.addItem(
      if r.app.holdUpdates: "Resume updates" else: "Hold updates",
      proc(_: MenuItem) = targetWin.toggleHold(r))

  if r.hasPrevious:
    win.rowMenu.addItem("Roll back", proc(_: MenuItem) =
      targetWin.startAction(wkRollback, r.app))

  # The same removal the app page offers: Uninstall | Forget missing copy | Remove from library
  win.rowMenu.addSeparator()
  if r.installed.isSome:
    win.rowMenu.addItem("Uninstall", proc(_: MenuItem) =
      targetWin.startAction(wkUninstall, r.app))
  elif r.status.state == "missing":
    win.rowMenu.addItem("Forget missing copy", proc(_: MenuItem) =
      targetWin.startAction(wkForgetMissing, r.app))
  else:
    win.rowMenu.addItem("Remove from library", proc(_: MenuItem) =
      targetWin.startAction(wkRemoveRepo, r.app))

  discard win.rowMenu.popup(win, max(8'f32, formX - 160), formY)

proc startRefresh*(win: MainWindow, force = true) =
  ## Spawns a background thread to check installed apps for releases (with cheap ETag/page
  ## lookups) and delivers results via `runOnUi`.
  if win.checking or win.lib == nil: return
  if force:
    win.startSelfUpdateCheck()
  # Only installs whose file is there: a missing or foreign copy has nothing to update.
  let installedRecs =
    try: win.lib.scan(win.lib.records())
    except CatchableError: initOrderedTable[string, Installed]()
  var toCheck: seq[App]
  for app in win.allApps:
    if not app.manual and app.id in installedRecs:
      toCheck.add app
  if toCheck.len == 0:
    win.lastCheckTime = epochTime()
    if force:
      let checkedTxt = "Checked " & fromUnixFloat(win.lastCheckTime).local.format("HH:mm")
      win.setSidebarStatus(checkedTxt, win.sidebar.githubText)
    return

  if win.checkThreadStarted:
    joinThread(win.checkThread)
    win.checkThreadStarted = false
  if win.checkCancel != nil:
    free(win.checkCancel)
  win.checkCancel = newCancelToken()
  win.checking = true
  win.refreshBtn.enabled = false
  win.sidebar.checkedText = "Checking…"
  win.sidebar.invalidate()

  for app in toCheck:
    var inp = win.statusMap.getOrDefault(app.id)
    inp.refreshing = true
    inp.refreshError = ""
    win.statusMap[app.id] = inp
  win.rebuildRows()

  let job = RefreshJob(lib: win.lib, apps: toCheck, cancel: win.checkCancel, force: force)
  createThread(win.checkThread, refreshWorker, job)
  win.checkThreadStarted = true

proc stopBackgroundWork*(win: MainWindow) =
  # Cancel every job first, so no join below waits on another job's network or copy.
  for token in [win.workCancel, win.checkCancel, win.lookupCancel, win.catalogCancel,
                win.iconCancel, win.selfCheckCancel, win.selfDownloadCancel,
                win.startupCancel, win.inspectCancel, win.desktopDbCancel]:
    if token != nil:
      token.cancel()
  if win.runScanTimer != nil:
    win.runScanTimer.free()
    win.runScanTimer = nil
  win.runScanAgain = false
  if win.runScanStarted:
    joinThread(win.runScanThread)
    win.runScanStarted = false
  if win.workThreadStarted:
    joinThread(win.workThread)
    win.workThreadStarted = false
  if win.workCancel != nil:
    free(win.workCancel)
    win.workCancel = nil
  win.workingAppId = ""
  win.updatingAll = false
  win.actionRunning = false
  if win.checkThreadStarted:
    joinThread(win.checkThread)
    win.checkThreadStarted = false
  if win.checkCancel != nil:
    free(win.checkCancel)
    win.checkCancel = nil
  if win.lookupThreadStarted:
    joinThread(win.lookupThread)
    win.lookupThreadStarted = false
  if win.lookupCancel != nil:
    free(win.lookupCancel)
    win.lookupCancel = nil
  if win.catalogThreadStarted:
    joinThread(win.catalogThread)
    win.catalogThreadStarted = false
  if win.catalogCancel != nil:
    free(win.catalogCancel)
    win.catalogCancel = nil
  if win.iconThreadStarted:
    joinThread(win.iconThread)
    win.iconThreadStarted = false
  if win.iconCancel != nil:
    free(win.iconCancel)
    win.iconCancel = nil
  if win.selfCheckThreadStarted:
    joinThread(win.selfCheckThread)
    win.selfCheckThreadStarted = false
  if win.selfCheckCancel != nil:
    free(win.selfCheckCancel)
    win.selfCheckCancel = nil
  if win.selfDownloadThreadStarted:
    joinThread(win.selfDownloadThread)
    win.selfDownloadThreadStarted = false
  if win.selfDownloadCancel != nil:
    free(win.selfDownloadCancel)
    win.selfDownloadCancel = nil
  win.selfUpdating = false
  win.inspectPending = ""
  if win.inspectStarted:
    joinThread(win.inspectThread)
    win.inspectStarted = false
  if win.inspectCancel != nil:
    free(win.inspectCancel)
    win.inspectCancel = nil
  if win.startupStarted:
    joinThread(win.startupThread)
    win.startupStarted = false
  if win.startupCancel != nil:
    free(win.startupCancel)
    win.startupCancel = nil
  win.desktopDbAgain = false
  if win.desktopDbStarted:
    joinThread(win.desktopDbThread)
    win.desktopDbStarted = false
  if win.desktopDbCancel != nil:
    free(win.desktopDbCancel)
    win.desktopDbCancel = nil
  if win.dbusTimer != nil:
    win.dbusTimer.free()
    win.dbusTimer = nil
  if win.checkTimer != nil:
    win.checkTimer.free()
    win.checkTimer = nil
  if win.startupTimer != nil:
    win.startupTimer.free()
    win.startupTimer = nil
  if win.notifier != nil:
    win.notifier.close()
    win.notifier = nil
  if win.trayIcon != nil:
    win.trayIcon.destroy()
    win.trayIcon = nil
  if gActiveWindow == win:
    gActiveWindow = nil

proc workBusy(win: MainWindow): bool =
  win.workingAppId.len > 0 or win.updatingAll or win.actionRunning

proc startDesktopDbRefresh(win: MainWindow)

proc onDesktopDbDone(msg: DesktopDbMsg) {.nimcall.} =
  let win = gActiveWindow
  if win == nil or not win.desktopDbStarted: return
  joinThread(win.desktopDbThread)  # the worker has posted this and is returning
  win.desktopDbStarted = false
  free(win.desktopDbCancel)
  win.desktopDbCancel = nil
  if win.desktopDbAgain:
    win.desktopDbAgain = false
    win.startDesktopDbRefresh()

proc desktopDbWorker(job: DesktopDbJob) {.thread.} =
  {.cast(gcsafe).}:
    try:
      job.lib.updateDesktopDatabase(job.cancel)
    except CatchableError:
      discard
  runOnUi(DesktopDbMsg(done: true), onDesktopDbDone)

proc startDesktopDbRefresh(win: MainWindow) =
  ## Refreshes the desktop menu's cache on a worker. A request while one runs repeats it
  ## once that is done, since that run may have read the files before this change.
  if win.lib == nil or win.quitting: return
  if win.desktopDbStarted:
    win.desktopDbAgain = true
    return
  win.desktopDbCancel = newCancelToken()
  createThread(win.desktopDbThread, desktopDbWorker,
               DesktopDbJob(lib: win.lib, cancel: win.desktopDbCancel))
  win.desktopDbStarted = true

proc applyAppIconPng(win: MainWindow, app: App, png: Option[string]) =
  if win.lib == nil: return
  win.lib.setIcon(app, png, refreshDatabase = false)
  win.libraryList.clearIconCache(app.id)
  win.appPage.clearIconCache()
  win.trayAppsKey.setLen(0)
  win.rebuildRows()
  win.startDesktopDbRefresh()

proc onIconFetchResult(msg: IconFetchResultMsg) {.nimcall.} =
  let win = gActiveWindow
  if win == nil or win.lib == nil: return
  if msg.batch and msg.batchDone:
    win.settingsPage.showCatalogNote(
      if msg.batchFound == 0:
        "No additional icons were found on GitHub for the " & $msg.batchTotal &
        (if msg.batchTotal == 1: " app checked." else: " apps checked.")
      else:
        "Fetched icons for " & $msg.batchFound & " of " & $msg.batchTotal &
        (if msg.batchTotal == 1: " app." else: " apps."))
    return
  if msg.error.len > 0:
    if msg.interactive:
      win.showNotice("Could not find an icon for " & msg.appName & ": " & msg.error)
    return
  if msg.candidates.len == 0:
    if msg.interactive:
      win.showNotice("No icon found in " & msg.appName & "'s GitHub repository. Use Choose file… instead.")
    return
  win.iconCandidatesCache[msg.appId] = msg.candidates
  win.iconCandidateIdx[msg.appId] = 0
  let rowOpt = win.findRowById(msg.appId)
  if rowOpt.isNone: return
  try:
    win.applyAppIconPng(rowOpt.get.app, some(msg.candidates[0].png))
    if msg.interactive:
      var note = "Updated icon for " & msg.appName & " (" & msg.candidates[0].name & ")."
      if msg.candidates.len > 1:
        note.add " Click Find on GitHub again to try icon 2 of " & $msg.candidates.len & "."
      win.showNotice(note)
  except CatchableError as e:
    if msg.interactive:
      win.showNotice("Could not save icon: " & e.msg)

proc iconFetchWorker(job: IconFetchJob) {.thread.} =
  {.cast(gcsafe).}:
    if job.batch:
      var foundCount = 0
      var checkedCount = 0
      let client = if job.lib != nil: job.lib.client() else: nil
      if client != nil:
        for app in job.apps:
          if job.cancel.isCancelled: break
          if client.status.quotaLow(): break
          try:
            let found = icons.discoverIcons(client, app, job.cancel)
            inc checkedCount
            if found.len > 0:
              inc foundCount
              runOnUi(IconFetchResultMsg(
                appId: app.id, appName: app.name, batch: true,
                candidates: found,
              ), onIconFetchResult)
          except Cancelled:
            break
          except CatchableError:
            inc checkedCount
      runOnUi(IconFetchResultMsg(
        batch: true, batchDone: true,
        batchFound: foundCount, batchTotal: checkedCount,
      ), onIconFetchResult)
      return
    try:
      if job.lib == nil or job.lib.client() == nil:
        runOnUi(IconFetchResultMsg(
          appId: job.app.id, appName: job.app.name, interactive: job.interactive,
          error: "Network client is not available.",
        ), onIconFetchResult)
        return
      let found = icons.discoverIcons(job.lib.client(), job.app, job.cancel)
      runOnUi(IconFetchResultMsg(
        appId: job.app.id, appName: job.app.name, interactive: job.interactive,
        candidates: found,
      ), onIconFetchResult)
    except Cancelled:
      discard
    except CatchableError as e:
      runOnUi(IconFetchResultMsg(
        appId: job.app.id, appName: job.app.name, interactive: job.interactive,
        error: e.msg,
      ), onIconFetchResult)

proc startBatchIconFetch(win: MainWindow) =
  if win.lib == nil: return
  var missing: seq[App]
  for app in win.allApps:
    if not app.manual:
      if win.lib.usesDefaultIcon(app):
        missing.add app
  if missing.len == 0:
    win.settingsPage.showCatalogNote("Every GitHub app in your library already has an icon.")
    return
  win.settingsPage.showCatalogNote(
    "Fetching icons for " & $missing.len &
    (if missing.len == 1: " app…" else: " apps…"))
  if win.iconCancel != nil:
    win.iconCancel.cancel()
  if win.iconThreadStarted:
    joinThread(win.iconThread)
    win.iconThreadStarted = false
  if win.iconCancel != nil:
    free(win.iconCancel)
  win.iconCancel = newCancelToken()
  createThread(win.iconThread, iconFetchWorker, IconFetchJob(
    lib: win.lib, apps: missing, batch: true, cancel: win.iconCancel))
  win.iconThreadStarted = true

proc startIconDiscovery(win: MainWindow, app: App, interactive = false) =
  if win.lib == nil or app.manual: return
  if interactive and app.id in win.iconCandidatesCache:
    let list = win.iconCandidatesCache[app.id]
    if list.len > 1:
      let nextIdx = (win.iconCandidateIdx.getOrDefault(app.id) + 1) mod list.len
      win.iconCandidateIdx[app.id] = nextIdx
      try:
        win.applyAppIconPng(app, some(list[nextIdx].png))
        win.showNotice("Icon " & $(nextIdx + 1) & " of " & $list.len &
                       " (" & list[nextIdx].name & ") for " & app.name & ".")
      except CatchableError as e:
        win.showNotice("Could not save icon: " & e.msg)
      return
  if interactive:
    win.showNotice("Looking for " & app.name & "'s icon on GitHub…")
  if win.iconCancel != nil:
    win.iconCancel.cancel()
  if win.iconThreadStarted:
    joinThread(win.iconThread)
    win.iconThreadStarted = false
  if win.iconCancel != nil:
    free(win.iconCancel)
  win.iconCancel = newCancelToken()
  createThread(win.iconThread, iconFetchWorker, IconFetchJob(
    lib: win.lib, app: app, interactive: interactive, cancel: win.iconCancel))
  win.iconThreadStarted = true

proc importEntries(win: MainWindow, parsed: ParsedCatalog, source: string) =
  let added = win.lib.importCatalog(parsed.entries).new.len
  win.loadFromLibrary()
  win.refreshSettingsPage()
  win.settingsPage.showCatalogNote(
    if added == 0:
      "Nothing new in " & source & ": its apps are already in your library."
    else:
      "Added " & $added & (if added == 1: " app" else: " apps") & " from " &
        source & ". Open an app to choose its icon.")

proc confirmCatalogImport(win: MainWindow, parsed: ParsedCatalog, source: string) =
  ## Shows a preview summary of a parsed catalog before adding its new entries.
  if win.lib == nil: return
  var plan: ImportPlan
  try:
    plan = win.lib.planImport(parsed.entries)
  except CatchableError as e:
    win.settingsPage.showCatalogNote(
      "Cannot import " & source & ": " & e.msg, isError = true)
    return
  let newEntries = plan.new
  let already = plan.existing.len

  let title = if parsed.name.len > 0: parsed.name else: source
  if newEntries.len == 0:
    win.settingsPage.showCatalogNote(
      "Nothing new in " & title & ": all " & $already &
      (if already == 1: " app is" else: " apps are") & " already in your library.")
    return

  var lines: seq[string]
  lines.add title
  var summary = "Add " & $newEntries.len & (if newEntries.len == 1: " new app" else: " new apps")
  if already > 0:
    summary.add " (" & $already & " already in your library)"
  summary.add ":"
  lines.add ""
  lines.add summary
  let shown = min(newEntries.len, 12)
  for i in 0 ..< shown:
    let e = newEntries[i]
    lines.add "  • " & e.name & " (" & e.repo & ")"
  if newEntries.len > shown:
    lines.add "  … and " & $(newEntries.len - shown) & " more"
  if parsed.skipped.len > 0:
    lines.add ""
    lines.add "Skipped " & $parsed.skipped.len &
      (if parsed.skipped.len == 1: " invalid entry." else: " invalid entries.")

  if messageDlg(lines.join("\n"), mtConfirmation, {mbYes, mbNo},
                title = "Import catalog") == mrYes:
    win.importEntries(parsed, title)

proc onCatalogFetchResult(msg: CatalogFetchResultMsg) {.nimcall.} =
  let win = gActiveWindow
  if win == nil: return
  if msg.error.len > 0:
    win.settingsPage.showCatalogNote(
      "Cannot fetch " & msg.source & ": " & msg.error, isError = true)
  else:
    win.confirmCatalogImport(msg.parsed, msg.source)

proc catalogFetchWorker(job: CatalogFetchJob) {.thread.} =
  {.cast(gcsafe).}:
    try:
      if job.lib == nil or job.lib.client == nil:
        runOnUi(CatalogFetchResultMsg(
          source: job.source,
          error: "Network client is not available in demo mode.",
        ), onCatalogFetchResult)
        return
      let raw = job.lib.client.catalogBytes(job.url, job.cancel)
      let parsed = catalogfile.parse(raw)
      runOnUi(CatalogFetchResultMsg(
        source: job.source,
        parsed: parsed,
      ), onCatalogFetchResult)
    except Cancelled:
      discard  # a newer fetch replaced this one, or the window is closing
    except CatchableError as e:
      runOnUi(CatalogFetchResultMsg(
        source: job.source,
        error: e.msg,
      ), onCatalogFetchResult)

proc startImportFromAddress(win: MainWindow) =
  if win.lib == nil: return
  var text = ""
  if not inputQuery("Import catalog from GitHub",
                    "Paste a GitHub link to a .toml catalog file:", text):
    return
  let trimmed = text.strip()
  if trimmed.len == 0: return
  var rawUrl = ""
  try:
    rawUrl = catalogAddress(trimmed)
  except CatchableError as e:
    win.settingsPage.showCatalogNote(e.msg, isError = true)
    return
  let source = extractFilename(rawUrl)
  win.settingsPage.showCatalogNote("Fetching " & source & "…")
  if win.catalogCancel != nil:
    win.catalogCancel.cancel()
  if win.catalogThreadStarted:
    joinThread(win.catalogThread)
    win.catalogThreadStarted = false
  if win.catalogCancel != nil:
    free(win.catalogCancel)
  win.catalogCancel = newCancelToken()
  createThread(win.catalogThread, catalogFetchWorker,
               CatalogFetchJob(lib: win.lib, url: rawUrl, source: source,
                               cancel: win.catalogCancel))
  win.catalogThreadStarted = true

proc applyInstallCommand(win: MainWindow, kind: CommandKind,
                         text: string): CommandResult =
  var commands = preferences.installCommands(win.settings)
  let previous = if kind == ckBefore: commands.before else: commands.after
  result.text = text.strip()
  let problem = commandProblem(result.text)
  if problem.len > 0:
    let reason =
      if problem.startsWith("Check the quotes"): "check the quotes."
      else: problem
    result.problem = "Not saved: " & reason & " The previous command is still used."
    return
  if result.text == previous: return
  if kind == ckBefore: commands.before = result.text
  else: commands.after = result.text
  setInstallCommands(win.settings, commands)
  win.saveSettingsSafe()
  if win.lib != nil:
    win.lib.setInstallCommands(
      hooks.InstallCommands(before: commands.before, after: commands.after))
  result.changed = true

proc readersBusy(win: MainWindow): bool =
  ## An icon lookup, repository lookup or the startup sweep is still running.
  (win.iconThreadStarted and running(win.iconThread)) or
    (win.lookupThreadStarted and running(win.lookupThread)) or
    (win.startupStarted and running(win.startupThread))

proc pauseRunningScan(win: MainWindow) =
  ## Waits for a running-apps scan (a short /proc pass) and drops any repeat it asked for;
  ## `startRunningScan` resumes. Its late result is ignored, since its thread is joined.
  win.runScanAgain = false
  if win.runScanStarted:
    joinThread(win.runScanThread)
    win.runScanStarted = false

proc applyInstallFolder(win: MainWindow, text: string): string =
  ## Uses the entered folder if it is valid and exists; returns the problem if not.
  let current = installFolder(win.settings,
                              if win.lib != nil: win.lib.appsDir else: "")
  if text == current: return ""
  let (folder, problem) = checkedFolder(text)
  if problem.len > 0: return problem
  if folder != current:
    if not dirExists(folder):
      return "Not applied: that folder does not exist. Create it first, or use Browse."
    if win.workBusy:
      return "Wait for the current install or update to finish, then try again."
    if win.checking:
      return "Wait for the update check to finish, then try again."
    if win.readersBusy:
      return "Wait for the current task to finish, then try again."
    setInstallFolder(win.settings, folder)
    win.saveSettingsSafe()
    if win.lib != nil:
      # Workers read `appsDir`: none may run while it changes.
      win.pauseRunningScan()
      win.lib.appsDir = folder
      win.loadFromLibrary()
      win.startRunningScan()
  win.refreshSettingsPage()

proc moveSelf(win: MainWindow) =
  ## Copies the running AppImage into the install folder, then starts the copy,
  ## which removes the old file.
  let running = selfupdate.runningImage()
  if running.isNone or win.lib == nil: return
  if win.workBusy or win.checking:
    showMessage("Wait for the current task to finish, then try again.")
    return
  let image = running.get
  let folder = expandTilde(installFolder(win.settings, win.lib.appsDir))
  let target = folder / extractFilename(image)
  var question = "AppGlider copies itself to " & folder &
    " and restarts from the new copy. The old file, " & image & ", is then removed."
  if fileExists(target):
    question.add " The copy of " & extractFilename(image) &
      " already in that folder is replaced."
  if messageDlg(question, mtConfirmation, {mbYes, mbNo}, mbNo,
                "Move AppGlider here?") != mrYes:
    return
  # The copy runs on the work slot; `onWorkResult` restarts into it.
  if not win.prepareWorkSlot(): return
  win.actionRunning = true
  win.startWork(WorkJob(kind: wkMoveSelf, lib: win.lib, source: image, folder: folder,
                        cancel: win.workCancel))

proc inspectLocalAppImage(win: MainWindow, path: string)

proc onInspectResult(msg: InspectResultMsg) {.nimcall.} =
  let win = gActiveWindow
  # Only one read runs at a time, so this is its result, unless `stopBackgroundWork`
  # already joined it.
  if win == nil or not win.inspectStarted: return
  joinThread(win.inspectThread)  # the worker has posted this and is returning
  win.inspectStarted = false
  free(win.inspectCancel)
  win.inspectCancel = nil
  if win.inspectPending.len > 0:
    let next = win.inspectPending
    win.inspectPending = ""
    win.inspectLocalAppImage(next)
    return
  if msg.gen != win.inspectGen: return  # replaced by a later pick
  if msg.error.len > 0:
    win.addPage.showPickedFile("", "", "", "", "", error = msg.error)
    return
  win.pickedLocalIcon = msg.icon
  win.pickedIdentify = msg.identify
  win.addPage.showPickedFile(msg.path, msg.name, msg.version, msg.sizeText, msg.note)

proc inspectWorker(job: InspectJob) {.thread.} =
  var msg = InspectResultMsg(gen: job.gen, path: job.path)
  {.cast(gcsafe).}:
    let fname = extractFilename(job.path)
    try:
      msg.sizeText = formatSizeBytes(getFileSize(job.path))
    except OSError:
      discard
    try:
      let info = place.describeAppImage(job.path, job.cancel)
      msg.name = if info.name.len > 0: info.name else: place.nameFromFile(fname)
      msg.version = if info.version.len > 0: info.version else: place.versionFromName(fname)
      msg.icon = info.icon
      # Details from the file name only: the copy is read once it is in the library.
      msg.identify = info.note.len > 0
      msg.note =
        if info.note.len > 0: info.note
        else: "AppGlider will copy this file into your library."
    except Cancelled:
      return  # only quitting cancels a read, and `stopBackgroundWork` joins this thread
    except CatchableError as e:
      msg.error = e.msg
  runOnUi(msg, onInspectResult)

proc inspectLocalAppImage(win: MainWindow, path: string) =
  ## Reads a picked AppImage's details on a worker (it may unpack its icon);
  ## `onInspectResult` shows them. A pick while one is read waits for it.
  win.pickedLocalIcon = none(string)
  win.pickedIdentify = false
  inc win.inspectGen  # any result still on its way is for an earlier pick
  let fname = extractFilename(path)
  if not validFileName(fname):
    win.inspectPending = ""
    win.addPage.showPickedFile("", "", "", "", "",
      error = "Choose a file whose name ends in .AppImage.")
    return
  if win.inspectStarted:
    win.inspectPending = path
    return
  win.inspectCancel = newCancelToken()
  createThread(win.inspectThread, inspectWorker,
               InspectJob(path: path, gen: win.inspectGen, cancel: win.inspectCancel))
  win.inspectStarted = true

proc wirePageCallbacks(win: MainWindow) =
  win.appPage.callbacks = AppPageCallbacks(
    onBack: proc() =
      win.openAppId = ""
      win.setActiveView(avLibrary)
      win.rebuildRows(),
    onLaunch: proc(app: App) =
      let rowOpt = win.findRowById(app.id)
      if rowOpt.isSome:
        win.launchApp(rowOpt.get),
    onPrimaryAction: proc(app: App, mode: string) =
      let rowOpt = win.findRowById(app.id)
      if rowOpt.isSome:
        win.handlePrimaryAction(rowOpt.get),
    onSetChannel: proc(app: App, includePrereleases: bool) =
      if win.lib == nil: return
      try:
        win.lib.setReleasePreference(app.id, includePrereleases)
        win.loadFromLibrary()
      except CatchableError as e:
        win.showNotice(e.msg),
    onSetHold: proc(app: App, held: bool) =
      if win.lib == nil: return
      try:
        win.lib.setUpdateHold(app.id, held)
        win.loadFromLibrary()
      except CatchableError as e:
        win.showNotice(e.msg),
    onSetPin: proc(app: App, pinned: bool) =
      if pinned:
        win.pinnedIds.incl app.id
      else:
        win.pinnedIds.excl app.id
      setPinnedApps(win.settings, win.pinnedIds)
      win.saveSettingsSafe()
      win.rebuildRows(),
    onSetLaunchOptions: proc(app: App, argsText, envText: string) =
      if win.lib == nil: return
      try:
        let args = parseArguments(argsText)
        let env = parseEnvironment(envText)
        let options = LaunchOptions(arguments: args, environment: env)
        win.lib.setLaunchOptions(app.id, options, refreshDatabase = false)
        win.appPage.launchOptionsSaved(options)
        win.showNotice("Saved launch options for " & app.name & ".")
      except CatchableError as e:
        win.showNotice(e.msg),
    onReplaceFile: proc(app: App) =
      win.promptReplaceFile(app),
    onRollback: proc(app: App) =
      win.startAction(wkRollback, app),
    onForceClose: proc(app: App) =
      win.startAction(wkForceClose, app),
    onUninstall: proc(app: App) =
      win.startAction(wkUninstall, app),
    onRemoveFromLibrary: proc(app: App) =
      win.startAction(wkRemoveRepo, app),
    onForgetMissing: proc(app: App) =
      win.startAction(wkForgetMissing, app),
    onOpenUrl: proc(url: string) =
      if isSafeWebUrl(url):
        discard openURL(url.cstring),
    onFindIcon: proc(app: App) =
      win.startIconDiscovery(app, interactive = true),
    onChooseIcon: proc(app: App) =
      if win.lib == nil: return
      let targetApp = app
      let dlg = newOpenDialog(win)
      dlg.title = "Choose icon for " & targetApp.name
      dlg.filters = @[("Images", "png;svg;jpg;jpeg;webp;ico;bmp;gif"), ("All files", "*")]
      dlg.execute(proc(ok: bool, files: seq[string]) =
        if not ok or files.len == 0: return
        try:
          let png = icons.normaliseUserIcon(readFile(files[0]))
          win.applyAppIconPng(targetApp, some(png))
          win.showNotice("Updated icon for " & targetApp.name & ".")
        except CatchableError as e:
          win.showNotice("Could not use that image: " & e.msg)),
    onResetIcon: proc(app: App) =
      try:
        win.iconCandidatesCache.del(app.id)
        win.iconCandidateIdx.del(app.id)
        win.applyAppIconPng(app, none(string))
        win.showNotice("Reset icon for " & app.name & ".")
      except CatchableError as e:
        win.showNotice(e.msg),
  )

  proc handleDroppedFiles(win: MainWindow, files: seq[string]) =
    for path in files:
      let fname = extractFilename(path)
      if not validFileName(fname):
        continue
      win.showPage("add")
      win.bringToFront()
      let updInfo = readUpdateInfo(path)
      let repoOpt = githubRepoFromUpdateInfo(updInfo)
      if repoOpt.isSome and not isOwnRepo(repoOpt.get):
        let repo = repoOpt.get
        let question = "Found GitHub repository " & repo & " inside " & fname & ".\n\n" &
          "Track automatic updates from GitHub instead of adding as a local file?"
        if messageDlg(question, mtConfirmation, {mbYes, mbNo},
                      title = "AppImage dropped") == mrYes:
          win.addPage.prefillRepo(repo)
          return
      win.inspectLocalAppImage(path)
      return
    if files.len > 0:
      win.showNotice("Drop a .AppImage file to add it to AppGlider.")

  win.onDropFiles = proc(_: Form, files: seq[string]) =
    win.handleDroppedFiles(files)

  win.addPage.callbacks = AddPageCallbacks(
    onLookupRepo: proc(address, customName: string) =
      win.startRepoLookup(address, customName),
    onConfirmAddRepo: proc(repo, name, description: string, preview: bool,
                           iconPng: Option[string]) =
      if win.lib == nil: return
      try:
        let app = customApp(repo, some(name), includePrereleases = preview,
                            description = description)
        win.lib.addRepository(app)
        if iconPng.isSome:
          try:
            win.lib.setIcon(app, iconPng)
          except CatchableError:
            discard
        win.loadFromLibrary()
        win.activePage = npLibrary
        win.setActiveView(avLibrary)
        win.rebuildRows()
        win.showNotice("Added " & app.name & " to library.")
        if iconPng.isNone:
          if win.lib.usesDefaultIcon(app):
            win.startIconDiscovery(app, interactive = false)
      except CatchableError as e:
        win.addPage.showRepoLookup("", "", "", "", error = e.msg),
    onChooseRepoIcon: proc() =
      let dlg = newOpenDialog(win)
      dlg.title = "Choose icon"
      dlg.filters = @[("Images", "png;svg;jpg;jpeg;webp;ico;bmp;gif"), ("All files", "*")]
      dlg.execute(proc(ok: bool, files: seq[string]) =
        if not ok or files.len == 0: return
        try:
          let png = icons.normaliseUserIcon(readFile(files[0]))
          win.addPage.setCustomRepoIcon(extractFilename(files[0]), png)
        except CatchableError as e:
          win.showNotice("Could not use that image: " & e.msg)),
    onChooseLocalFile: proc() =
      let dlg = newOpenDialog(win)
      dlg.title = "Choose AppImage"
      dlg.filters = @[("AppImage files", "AppImage;appimage"), ("All files", "*")]
      dlg.execute(proc(ok: bool, files: seq[string]) =
        if not ok or files.len == 0: return
        win.inspectLocalAppImage(files[0])),
    onConfirmAddFile: proc(filePath, name, version: string) =
      if win.lib == nil: return
      # The copy and its checks run on the work slot; `onWorkResult` reports them.
      let problem = win.workSlotProblem()
      if problem.len > 0:
        win.showNotice(problem)  # the picked file stays, to confirm again
        return
      var app: App
      try:
        app = manualApp(name, extractFilename(filePath))
      except CatchableError as e:
        win.addPage.showPickedFile("", "", "", "", "", error = e.msg)
        return
      if not win.prepareWorkSlot(): return
      win.actionRunning = true
      win.startWork(WorkJob(
        kind: wkAddFile,
        lib: win.lib,
        app: app,
        source: filePath,
        version: version,
        icon: win.pickedLocalIcon,
        identify: win.pickedIdentify,
        cancel: win.workCancel,
      )),
  )

  win.settingsPage.callbacks = SettingsCallbacks(
    onThemeChanged: proc(themeName, accentName: string) =
      setAppearance(win.settings, themeName, accentName)
      win.saveSettingsSafe()
      let newTheme = buildAppTheme(themeName, accentName)
      win.applyAppTheme(newTheme),
    onCloseToTrayChanged: proc(on: bool) =
      setCloseToTray(win.settings, on)
      win.saveSettingsSafe()
      Application.stayAliveWhenHidden =
        on and win.trayIcon != nil and win.trayIcon.available,
    onAutostartChanged: proc(on: bool): string =
      if win.lib == nil: return "Library is not available."
      try:
        if on:
          discard win.lib.shortcuts.enableAutostart(launcherCommand())
        else:
          win.lib.shortcuts.disableAutostart()
      except CatchableError as e:
        return e.msg,
    onNotifyUpdatesChanged: proc(on: bool) =
      setNotifyUpdates(win.settings, on)
      win.saveSettingsSafe(),
    onCheckIntervalChanged: proc(hours: int) =
      setCheckIntervalHours(win.settings, hours)
      win.saveSettingsSafe()
      if win.checkTimer != nil:
        win.checkTimer.enabled = hours > 0,
    onApplyCommand: proc(kind: CommandKind, text: string): CommandResult =
      win.applyInstallCommand(kind, text),
    onImportCatalog: proc() =
      if win.lib == nil: return
      let dlg = newOpenDialog(win)
      dlg.title = "Import catalog"
      dlg.filters = @[("TOML catalogs", "toml"), ("All files", "*")]
      dlg.execute(proc(ok: bool, files: seq[string]) =
        if not ok or files.len == 0: return
        let name = extractFilename(files[0])
        try:
          win.confirmCatalogImport(catalogfile.read(files[0]), name)
        except CatchableError as e:
          win.settingsPage.showCatalogNote(
            "Cannot import " & name & ": " & e.msg, isError = true)),
    onImportFromAddress: proc() =
      win.startImportFromAddress(),
    onExampleCatalog: proc() =
      if win.lib == nil: return
      let name = extractFilename(ExampleCatalog)
      try:
        win.confirmCatalogImport(catalogfile.parse(ExampleCatalogText), name)
      except CatchableError as e:
        win.settingsPage.showCatalogNote(
          "Cannot import " & name & ": " & e.msg, isError = true),
    onFetchMissingIcons: proc() =
      win.startBatchIconFetch(),
    onExportCatalog: proc() =
      if win.lib == nil: return
      let dlg = newSaveDialog(win)
      dlg.title = "Export catalog"
      dlg.filters = @[("TOML catalogs", "toml"), ("All files", "*")]
      dlg.execute(proc(ok: bool, files: seq[string]) =
        if not ok or files.len == 0: return
        var dest = files[0]
        if not dest.toLowerAscii.endsWith(".toml"):
          dest &= ".toml"
        try:
          let entries = win.lib.exportEntries()
          atomicBytes(dest, catalogfile.render(entries, "My AppGlider catalog"))
          win.settingsPage.showCatalogNote(
            "Exported " & $entries.len & (if entries.len == 1: " app" else: " apps") &
            " to " & extractFilename(dest) & ".")
        except CatchableError as e:
          win.settingsPage.showCatalogNote(
            "Cannot export the catalog: " & e.msg, isError = true)),
    onChooseInstallFolder: proc() =
      let dlg = newSelectFolderDialog(win)
      dlg.title = "Choose AppImage folder"
      if win.lib != nil:
        dlg.initialDir = win.lib.appsDir
      dlg.execute(proc(ok: bool, files: seq[string]) =
        if not ok or files.len == 0: return
        win.settingsPage.setFolderText(files[0])),
    onApplyInstallFolder: proc(text: string): string =
      win.applyInstallFolder(text),
    onMoveSelf: proc() =
      win.moveSelf(),
    onOpenUrl: proc(url: string) =
      if isSafeWebUrl(url):
        discard openURL(url.cstring),
    onCheckSelfUpdate: proc() =
      win.startSelfUpdateCheck(),
  )

proc showPage*(win: MainWindow, page: string, settingsSection = 0) =
  ## Switches `win` directly to a named page (`library`, `updates`, `app`, `add`, `settings`).
  case page.strip().toLowerAscii
  of "library", "":
    win.activePage = npLibrary
    win.activeFilter = lfAll
    win.openAppId = ""
    win.setActiveView(avLibrary)
    win.rebuildRows()
  of "updates":
    win.activePage = npUpdates
    win.openAppId = ""
    win.setActiveView(avLibrary)
    win.rebuildRows()
  of "app":
    if win.allApps.len > 0:
      win.activePage = npLibrary
      win.openAppPage(win.allApps[0])
    else:
      win.showPage("library")
  of "add":
    win.activePage = npAddApp
    win.sidebar.activePage = npAddApp
    win.sidebar.invalidate()
    addpage.reset(win.addPage)
    win.setActiveView(avAdd)
  of "settings":
    win.activePage = npSettings
    win.sidebar.activePage = npSettings
    win.sidebar.invalidate()
    win.refreshSettingsPage()
    win.settingsPage.setSection(settingsSection)
    win.setActiveView(avSettings)
  else:
    win.showPage("library")

proc startupWorker(job: StartupJob) {.thread.} =
  {.cast(gcsafe).}:
    try:
      discard job.lib.shortcuts.refreshShortcutNames(job.cancel)
    except CatchableError:
      discard
    try:
      discard job.lib.cleanupStale(job.cancel)
    except CatchableError:
      discard

proc startStartupSweep(win: MainWindow) =
  ## Renames menu entries whose names clash and sweeps crash leftovers, once, on a worker;
  ## `stopBackgroundWork` cancels and joins it.
  if win.lib == nil or win.startupStarted or win.quitting: return
  win.startupCancel = newCancelToken()
  createThread(win.startupThread, startupWorker,
               StartupJob(lib: win.lib, cancel: win.startupCancel))
  win.startupStarted = true

proc setupDesktopIntegration*(win: MainWindow, iconPath: string) =
  ## Sets up the system tray icon, D-Bus desktop notifier + poll timer, and close-to-tray.
  let tray = newTrayIcon(win, tooltip = "AppGlider", iconPath = iconPath)
  tray.onClick = proc() =
    if win.visible:
      win.hide()
    else:
      win.bringToFront()
  win.trayUpdateItem = tray.addItem("Update all", proc() =
    win.bringToFront()
    win.showPage("updates")
    if win.updatesBanner.onUpdateAll != nil:
      win.updatesBanner.onUpdateAll(win.updatesBanner), enabled = false)
  tray.addItem("Open AppGlider", proc() =
    win.bringToFront())
  win.trayCheckItem = tray.addItem("Check for updates", proc() =
    win.startRefresh())
  win.trayAppsMenu = tray.addSubmenu("Installed apps", enabled = false)
  tray.addSeparator()
  tray.addItem("Quit AppGlider", proc() =
    win.quitting = true
    win.stopBackgroundWork()
    Application.terminate())
  tray.show()
  win.trayIcon = tray
  win.trayIconPath = iconPath
  let updIcon = parentDir(iconPath) / "appglider-update.png"
  if fileExists(updIcon):
    win.trayUpdateIconPath = updIcon
  win.trayAppsKey.setLen(0)
  win.syncTrayMenu()

  let notifier = newNotifier("AppGlider", iconPath)
  notifier.onAction = proc(notificationId: uint32, actionKey: string) =
    win.bringToFront()
    if actionKey == "updates":
      win.showPage("updates")
  win.notifier = notifier

  let timer = newTimer(win, interval = 250)
  timer.onTimer = proc(_: Timer) =
    if win.notifier != nil:
      win.notifier.poll()
  timer.enabled = true
  win.dbusTimer = timer

  let autoCheck = newTimer(win, interval = 60_000)
  autoCheck.onTimer = proc(_: Timer) =
    let hours = checkIntervalHours(win.settings)
    if hours <= 0 or win.checking or win.workBusy:
      return
    let intervalSec = float(hours * 3600)
    if win.lastCheckTime <= 0.0:
      win.lastCheckTime = epochTime()
      return
    if epochTime() - win.lastCheckTime >= intervalSec:
      win.startRefresh(force = false)
  autoCheck.enabled = checkIntervalHours(win.settings) > 0
  win.checkTimer = autoCheck

  # Running apps: looked up every few seconds, also while hidden (the tray menu launches
  # them), less often then.
  let runScan = newTimer(win, interval = if win.visible: RunScanShownMs else: RunScanHiddenMs)
  runScan.onTimer = proc(_: Timer) =
    win.startRunningScan(fromTimer = true)
  runScan.enabled = true
  win.runScanTimer = runScan
  let shownHandler = win.onShow
  win.onShow = proc(sender: Control) =
    if shownHandler != nil: shownHandler(sender)
    if win.runScanTimer != nil: win.runScanTimer.interval = RunScanShownMs
    win.startRunningScan()
  let hiddenHandler = win.onHide
  win.onHide = proc(sender: Control) =
    if hiddenHandler != nil: hiddenHandler(sender)
    if win.runScanTimer != nil: win.runScanTimer.interval = RunScanHiddenMs
  let activateHandler = win.onActivate
  win.onActivate = proc(sender: Control) =
    if activateHandler != nil: activateHandler(sender)
    win.startRunningScan()
  win.startRunningScan()

  # Run a non-forced startup check shortly after the window opens (reusing fresh cache).
  let startupCheck = newTimer(win, interval = 300)
  startupCheck.onTimer = proc(t: Timer) =
    t.enabled = false
    if win.lib == nil: return
    win.startStartupSweep()
    win.startSelfUpdateCheck()
    if checkIntervalHours(win.settings) > 0:
      win.startRefresh(force = false)
  startupCheck.enabled = true
  win.startupTimer = startupCheck

  let ready = selfupdate.readyUpdate(win.settings, settingsFile = win.settingsPath)
  if ready.isSome:
    win.selfUpdateReadyPath = ready.get.path
    win.selfUpdateReadyVersion = ready.get.version
    win.selfUpdateVersion = ready.get.version
    win.syncSelfUpdateBanner()

  Application.stayAliveWhenHidden = closeToTray(win.settings) and tray.available
  win.refreshSettingsPage()
  win.onClose = proc(sender: Form, action: var CloseAction) =
    if win.width >= 860 and win.height >= 560:
      win.settings.setStr("window/nim-rect", $int(win.width) & "," & $int(win.height))
      win.saveSettingsSafe()
    if closeToTray(win.settings) and tray.available and not win.quitting:
      action = caHide
    else:
      win.stopBackgroundWork()

proc configureMainWindow*(win: MainWindow, lib: Library, settings: QtIni,
                          settingsPath: string, appTheme: AppTheme) =
  ## Wires `lib`, `settings`, theme, icon lookup, page callbacks, and refresh handler onto `win`.
  gActiveWindow = win
  win.lib = lib
  win.settings = settings
  win.settingsPath = settingsPath
  win.pinnedIds = pinnedApps(settings)
  win.customOrderIds = customOrder(settings)
  let savedRect = settings.getStr("window/nim-rect")
  if savedRect.len > 0:
    let parts = savedRect.split(',')
    if parts.len == 2:
      try:
        let rw = clamp(parseInt(parts[0].strip()), 860, 3840)
        let rh = clamp(parseInt(parts[1].strip()), 560, 2160)
        win.width = float32(rw)
        win.height = float32(rh)
      except ValueError:
        discard
  win.libraryList.iconPathFn = proc(app: App): string =
    if win.lib != nil: win.lib.iconPath(app) else: ""
  if lib != nil and lib.defaultIcon.len > 0 and fileExists(lib.defaultIcon):
    try:
      win.sidebar.brandIcon = loadImageScaled(lib.defaultIcon, 52)
    except CatchableError:
      discard
  win.wirePageCallbacks()
  win.applyAppTheme(appTheme)
  win.loadFromLibrary()
  win.refreshSettingsPage()
  win.refreshBtn.onClick = proc(_: Control) =
    win.startRefresh(force = true)
  win.sidebar.onGithubStatusClick = proc(_: Control) =
    if win.lib != nil and win.lib.client != nil:
      let st = win.lib.client.requestStatus()
      discard messageDlg(st.details, mtInformation, {mbOK}, title = st.label)
    else:
      discard messageDlg("No GitHub requests have been made yet this session.",
                         mtInformation, {mbOK}, title = "GitHub status")
  win.updatesBanner.onUpdateAll = proc(_: Control) =
    win.startUpdateAll()
  win.selfUpdateBanner.onOpenReleases = proc(_: Control) =
    win.startSelfUpdateDownload()
  win.libraryList.onPrimaryAction = proc(row: RowItem) =
    win.handlePrimaryAction(row)
  win.libraryList.onOverflowClick = proc(row: RowItem, fx, fy: float32) =
    win.openRowOverflowMenu(row, fx, fy)
  win.libraryList.onReorder = proc(fromId, toId: string) =
    win.reorderApp(fromId, toId)
  win.onClose = proc(sender: Form, action: var CloseAction) =
    win.stopBackgroundWork()
