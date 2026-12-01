## AppGlider main window and pages (Library, Updates, App details, Add app, Settings).
## Uses nimvcl's `form` macro with owner-drawn Sidebar, SelfUpdateBanner,
## UpdatesBanner and LibraryList, embedded Phase 3 views, desktop integration
## (TrayIcon + D-Bus Notifier), and background work delivered via `runOnUi`.

import std/[algorithm, math, options, os, sets, strutils, tables, times]
from sdl3 import openURL
import nimvcl
import ../core/[cancel, catalog, catalogfile, preferences, qtini]
import ../github/[assets, http, releaseinfo, status]
import ../install/[launchoptions, library, manual, place, records, selfupdate]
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

  RepoLookupJob = object
    lib: Library
    app: App

  RepoLookupResultMsg = object
    repo: string
    name: string
    version: string
    description: string
    error: string

  SelfUpdateJob = object
    lib: Library
    cancel: CancelToken

  SelfUpdateResultMsg = object
    tag: string
    failed: bool
    checkedAt: float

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
    activePage*: NavPage
    totalCount*: int
    updatesBadge*: int
    checkedText*: string
    githubText*: string
    githubAlert*: bool
    hotItem: int  # -1 none, 0 Library, 1 Updates, 2 Add app, 3 Settings
    onNavigate*: SidebarNavEvent

proc initSidebarView*(s: SidebarView, owner: Component = nil) =
  s.initControl(owner)
  s.hotItem = -1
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

method doMouseMove*(s: SidebarView, shift: ShiftState, x, y: float32) =
  let hit = s.hitNavItem(x, y)
  if hit != s.hotItem:
    s.hotItem = hit
    s.cursor = if hit >= 0: crHand else: crDefault
    s.invalidate()
  procCall doMouseMove(Control(s), shift, x, y)

method doMouseLeave*(s: SidebarView) =
  if s.hotItem != -1:
    s.hotItem = -1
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
  procCall doMouseUp(Control(s), button, shift, x, y)

method paint*(s: SidebarView, c: Canvas) =
  let at = s.appTheme
  let r = s.clientRect
  c.fillRect(r, at.surface)
  # Right 1 px divider
  c.fillRect(rectF(r.w - 1, 0, 1, r.h), at.line)

  # Top brand header: AppGlider icon + "AppGlider" bold 16 px
  if s.brandIcon != nil:
    c.drawImage(s.brandIcon, rectF(18, 19, 26, 26))
  else:
    let gx = 20'f32
    let gy = 25'f32
    c.fillPolygon([
      pointF(gx, gy + 15),
      pointF(gx + 15, gy + 15),
      pointF(gx + 15, gy),
    ], at.accentFill)
  let brandFont = font(DefaultFamily, 16'f32, {fsBold})
  c.textRect("AppGlider", brandFont, rectF(50, 18, r.w - 62, 28), at.text, taLeft, vaCenter)

  # Nav items
  let navFont = font(DefaultFamily, 14'f32)
  let navBold = font(DefaultFamily, 14'f32, {fsBold})
  let countFont = font(DefaultFamily, 12'f32)
  let badgeFont = font(DefaultFamily, 12'f32, {fsBold})

  let items = [
    (idx: 0, page: npLibrary, glyph: "▣", label: "Library"),
    (idx: 1, page: npUpdates, glyph: "↓", label: "Updates"),
    (idx: 2, page: npAddApp, glyph: "+", label: "Add app"),
    (idx: 3, page: npSettings, glyph: "⚙", label: "Settings"),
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
    let glyphCol = if active: at.accentText else: at.muted
    c.textRect(it.glyph, navFont, rectF(ir.x + 10, ir.y, 18, ir.h), glyphCol, taCenter, vaCenter)
    c.textRect(it.label, if active: navBold else: navFont,
               rectF(ir.x + 34, ir.y, ir.w - 72, ir.h), fg, taLeft, vaCenter)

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
  let ghCol = if s.githubAlert: at.danger else: at.faint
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
    hotPill: int  # -1 none, 0 All, 1 Installed
    onFilterChange*: FilterChangeEvent

proc initFilterHeader*(h: FilterHeader, owner: Component = nil) =
  h.initControl(owner)
  h.title = "Library"
  h.showPills = true
  h.filter = lfAll
  h.hotPill = -1
  h.setBounds(0, 0, 260, 40)

proc newFilterHeader*(parent: Container = nil, left = 0'f32, top = 0'f32,
                      width = -1'f32, height = -1'f32): FilterHeader {.discardable.} =
  new result
  result.initFilterHeader(parent)
  result.placeControl(parent, left, top, width, height)

proc pillRects(h: FilterHeader): tuple[track, allR, instR: RectF] =
  let x0 = 96'f32
  let y0 = 4'f32
  let ph = 32'f32
  let track = rectF(x0, y0, 128, ph)
  let allR = rectF(x0 + 3, y0 + 3, 46, ph - 6)
  let instR = rectF(x0 + 51, y0 + 3, 74, ph - 6)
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
    c.fillRoundRect(track, ButtonRadius, at.surface)
    c.strokeRoundRect(track, ButtonRadius, at.line, 1)
    let pillFont = font(DefaultFamily, 13'f32)
    let pillBold = font(DefaultFamily, 13'f32, {fsBold})
    for (idx, lf, rect, lbl) in [(0, lfAll, allR, "All"), (1, lfInstalled, instR, "Installed")]:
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

# ---------------------------------------------------------- SelfUpdateBanner

type
  SelfUpdateBanner* = ref object of Control
    appTheme*: AppTheme
    version*: string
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

  let btnFill = if b.hotPart == 1: at.raised else: at.surface2
  c.fillRoundRect(btnR, ButtonRadius, btnFill)
  c.strokeRoundRect(btnR, ButtonRadius, at.line, 1)
  c.textRect("Releases on GitHub ↗", font(DefaultFamily, 13'f32, {fsBold}), btnR,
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
    iconCache: Table[string, Image]
    iconTried: HashSet[string]
    onPrimaryAction*: RowActionEvent
    onRowActivate*: RowActionEvent
    onOverflowClick*: RowOverflowEvent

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
  let handleR = rectF(10, y + 16, 16, 28)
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
    let img = loadImage(p)
    l.iconCache[app.id] = img
    return img
  except CatchableError:
    return nil

method canFocus*(l: LibraryList): bool = l.isVisible and l.isEnabled

method doResize*(l: LibraryList) =
  procCall doResize(Container(l))
  l.syncScrollbar()

method doMouseMove*(l: LibraryList, shift: ShiftState, x, y: float32) =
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
  if l.hoverRow != -1 or l.hoverPart != rhNone:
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
    let (idx, _) = l.hitTestRow(x, y)
    if idx != l.selectedRow:
      l.selectedRow = idx
      l.invalidate()
  procCall doMouseDown(Container(l), button, shift, x, y)

method doMouseUp*(l: LibraryList, button: MouseButton, shift: ShiftState, x, y: float32) =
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
  c.strokeRoundRect(r, CardRadius, at.line, 1)

  let cw = l.contentWidth
  let inner = rectF(1, 1, max(cw - 2, 0'f32), max(r.h - 2, 0'f32))
  c.pushClip(inner)

  if l.rows.len == 0:
    c.textRect(l.emptyMessage, font(DefaultFamily, 14'f32), inner, at.muted, taCenter, vaCenter)
    c.popClip()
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
    let isSelected = idx == l.selectedRow and l.focused

    # Row background
    let rowBgHex =
      if isHovered: at.tokens.surface2
      else: at.tokens.surface
    if isHovered:
      c.fillRect(rowR, at.surface2)
    if isSelected:
      c.fillRect(rowR, tint(at.accentFill, 0.10))
      c.fillRect(rectF(rowR.x, rowR.y + 6, 3, rowR.h - 12), at.accentFill)

    # Bottom 1 px divider
    if idx < l.rows.high or rowR.bottom < r.h - 2:
      c.fillRect(rectF(rowR.x, rowR.bottom - 1, rowR.w, 1), at.line)

    # 6-dot drag handle (hidden while keeping space when not reorderable)
    if l.reorderable:
      let dotCol = if isHovered or (isHovered and l.hoverPart == rhHandle): at.muted else: at.faint
      let dx0 = handleR.x + 4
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
    let chipW = min(max(measuredChipW, 74'f32), 180'f32)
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

  c.popClip()
  if l.focused:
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

# ----------------------------------------- Safe wrappers for init-time resize

type
  SafeAddPageView = ref object of AddPageView
    initialized: bool

  SafeSettingsPageView = ref object of SettingsPageView
    initialized: bool

method doResize*(v: SafeAddPageView) =
  if not v.initialized:
    procCall doResize(ScrollBox(v))
    return
  procCall doResize(AddPageView(v))

proc newSafeAddPageView(parent: Container = nil): SafeAddPageView {.discardable.} =
  new result
  result.initAddPageView(parent)
  result.initialized = true
  result.placeControl(parent, 0, 0, -1, -1)

method doResize*(v: SafeSettingsPageView) =
  if not v.initialized:
    procCall doResize(Panel(v))
    return
  procCall doResize(SettingsPageView(v))

proc newSafeSettingsPageView(parent: Container = nil): SafeSettingsPageView {.discardable.} =
  new result
  result.initSettingsPageView(parent)
  result.initialized = true
  result.placeControl(parent, 0, 0, -1, -1)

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
  var allApps: seq[App]
  var allRows: seq[RowItem]
  var pinnedIds: HashSet[string]
  var customOrderIds: seq[string]
  var runningIds: HashSet[string]
  var statusMap: Table[string, StatusInputs]
  var bannerDismissed: bool = false
  var selfUpdateVersion: string
  var selfUpdateUrl: string
  var selfUpdateDismissed: bool = false
  var selfUpdateState: SelfUpdate
  var selfUpdateHint: string = "Not checked yet"
  var checking: bool = false
  var checkCancel: CancelToken = nil
  var checkThread: Thread[RefreshJob]
  var checkThreadStarted: bool = false
  var lookupThread: Thread[RepoLookupJob]
  var lookupThreadStarted: bool = false
  var selfCheckCancel: CancelToken = nil
  var selfCheckThread: Thread[SelfUpdateJob]
  var selfCheckThreadStarted: bool = false
  var rowMenu: PopupMenu
  var trayIcon: TrayIcon
  var notifier: Notifier
  var dbusTimer: Timer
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

    SafeAddPageView addPage:
      align = alClient
      visible = false

    SafeSettingsPageView settingsPage:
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
    let searchW = clamp(rightEnd - 244'f32 - sortW - refW - gap * 3, 140'f32, 240'f32)
    let searchX = sortX - gap - searchW
    self.refreshBtn.setBounds(refX, y, refW, 34)
    self.sortBtn.setBounds(sortX, y, sortW, 34)
    self.searchEdit.setBounds(searchX, y, searchW, 34)
    self.headerBar.setBounds(0, 0, max(searchX - gap, 180'f32), 40)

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
    self.selfUpdateBanner.version = self.selfUpdateVersion
    self.selfUpdateBanner.visible = showSelf
    self.selfUpdateBanner.invalidate()

  proc refreshSettingsPage(self: MainWindow) =
    let (themeName, accentName) = appearanceChoice(self.settings)
    let defaultFolder = if self.lib != nil: self.lib.appsDir else: ""
    let folder = installFolder(self.settings, defaultFolder)
    let spaces = computeSpaceEntries(self.lib)
    self.settingsPage.loadSettings(
      themeName = themeName,
      accentName = accentName,
      closeToTray = closeToTray(self.settings),
      notifyUpdates = notifyUpdates(self.settings),
      checkIntervalHours = checkIntervalHours(self.settings),
      installFolder = folder,
      spaceEntries = spaces,
      aboutHint = self.selfUpdateHint,
    )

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
    let (notesDoc, notesTrunc) = releaseNotesDoc(markdown, expanded = false)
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
    )

  proc rebuildRows(self: MainWindow) =
    let ordered = orderApps(self.allApps, self.pinnedIds, self.customOrderIds)
    var rows: seq[RowItem]
    for app in ordered:
      let inputs = self.statusMap.getOrDefault(app.id)
      let isRun = app.id in self.runningIds or
                  (self.lib != nil and inputs.installed.isSome and self.lib.appRunning(app))
      let st = inputs.status(app, running = isRun)
      let hasPrev = previousCopy(inputs.installed).isSome
      rows.add RowItem(
        app: app,
        installed: inputs.installed,
        status: st,
        pinned: app.id in self.pinnedIds,
        running: isRun,
        hasPrevious: hasPrev,
      )
    self.allRows = rows

    let updCount = updatesCount(self.allRows)
    self.sidebar.totalCount = self.allRows.len
    self.sidebar.updatesBadge = updCount
    self.sidebar.activePage = self.activePage
    self.sidebar.invalidate()

    let onUpdates = self.activePage == npUpdates
    self.headerBar.title = if onUpdates: "Updates" else: "Library"
    self.headerBar.showPills = not onUpdates
    self.headerBar.filter = self.activeFilter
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

  proc promptReplaceFile(self: MainWindow, app: App) =
    if self.lib == nil: return
    let dlg = newOpenDialog(self)
    dlg.title = "Replace AppImage for " & app.name
    dlg.filters = @[("AppImage files", "AppImage;appimage"), ("All files", "*")]
    let win = self
    let targetApp = app
    dlg.execute(proc(ok: bool, files: seq[string]) =
      if not ok or files.len == 0: return
      let src = files[0]
      let ver = place.versionFromName(extractFilename(src))
      try:
        manual.replaceFile(win.lib, targetApp, src, ver)
        win.loadFromLibrary()
        win.showNotice("Replaced " & targetApp.name & ".")
      except CatchableError as e:
        win.showNotice(e.msg))

  proc handlePrimaryAction(self: MainWindow, row: RowItem) =
    case row.status.mode
    of "launch":
      if self.lib != nil and row.installed.isSome:
        try:
          discard self.lib.launch(row.app, row.installed.get)
          self.runningIds.incl row.app.id
          self.rebuildRows()
          self.showNotice("Launched " & row.app.name & ".")
        except CatchableError as e:
          self.showNotice(e.msg)
      else:
        self.showNotice("Cannot launch " & row.app.name & ".")
    of "update":
      self.showNotice("Updating " & row.app.name & " is coming in the next phase.")
    of "install", "reinstall":
      self.showNotice("Installing " & row.app.name & " is coming in the next phase.")
    of "build":
      self.showNotice("Choosing a build for " & row.app.name & " is coming in the next phase.")
    of "replace":
      self.promptReplaceFile(row.app)
    of "cancel":
      self.showNotice("Cancelled " & row.app.name & ".")
    else:
      discard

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

  proc toggleHold(self: MainWindow, row: RowItem) =
    if self.lib == nil: return
    try:
      self.lib.setUpdateHold(row.app.id, not row.app.holdUpdates)
      self.loadFromLibrary()
      let verb = if not row.app.holdUpdates: "Held updates for " else: "Resumed updates for "
      self.showNotice(verb & row.app.name & ".")
    except CatchableError as e:
      self.showNotice(e.msg)

  proc openRowOverflowMenu(self: MainWindow, row: RowItem, formX, formY: float32) =
    if self.rowMenu == nil:
      self.rowMenu = newPopupMenu(self)
    self.rowMenu.items.clear()

    let win = self
    let r = row
    self.rowMenu.addItem("Open details", proc(_: MenuItem) =
      win.openAppPage(r.app))
    if r.installed.isSome:
      self.rowMenu.addItem("Launch", proc(_: MenuItem) =
        win.handlePrimaryAction(r))
    self.rowMenu.addItem(
      if r.pinned: "Unpin" else: "Pin to top",
      proc(_: MenuItem) = win.togglePin(r.app.id))

    let effectiveFilter = if self.activePage == npUpdates: lfUpdates else: self.activeFilter
    if canReorder(effectiveFilter, self.searchEdit.text):
      self.rowMenu.addItem("Move up", proc(_: MenuItem) = win.moveApp(r.app.id, -1))
      self.rowMenu.addItem("Move down", proc(_: MenuItem) = win.moveApp(r.app.id, 1))

    if r.installed.isSome and not r.app.manual:
      self.rowMenu.addItem(
        if r.app.holdUpdates: "Resume updates" else: "Hold updates",
        proc(_: MenuItem) = win.toggleHold(r))

    if r.hasPrevious:
      self.rowMenu.addItem("Roll back", proc(_: MenuItem) =
        if win.lib != nil:
          try:
            win.lib.rollback(r.app)
            win.loadFromLibrary()
            win.showNotice("Rolled back " & r.app.name & ".")
          except CatchableError as e:
            win.showNotice(e.msg))

    self.rowMenu.addSeparator()
    if r.installed.isSome:
      self.rowMenu.addItem("Uninstall", proc(_: MenuItem) =
        if win.lib != nil:
          try:
            let note =
              if r.app.manual: manual.removeFileApp(win.lib, r.app)
              else: win.lib.remove(r.app)
            win.loadFromLibrary()
            win.showNotice("Uninstalled " & r.app.name & "." &
                           (if note.len > 0: " " & note else: ""))
          except CatchableError as e:
            win.showNotice(e.msg))
    else:
      self.rowMenu.addItem("Remove from library", proc(_: MenuItem) =
        if win.lib != nil:
          try:
            win.lib.removeRepository(r.app.id)
            win.loadFromLibrary()
            win.showNotice("Removed " & r.app.name & " from library.")
          except CatchableError as e:
            win.showNotice(e.msg))

    discard self.rowMenu.popup(self, max(8'f32, formX - 160), formY)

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

    self.selfUpdateBanner.onOpenReleases = proc(_: Control) =
      let target =
        if win.selfUpdateUrl.len > 0: win.selfUpdateUrl
        else: "https://github.com/" & SelfUpdateRepo & "/releases"
      if isSafeWebUrl(target):
        discard openURL(target.cstring)

    self.selfUpdateBanner.onDismiss = proc(_: Control) =
      win.selfUpdateDismissed = true
      win.syncSelfUpdateBanner()

    self.updatesBanner.onUpdateAll = proc(_: Control) =
      win.showNotice("Update all is coming in the next phase.")

    self.updatesBanner.onDismiss = proc(_: Control) =
      win.bannerDismissed = true
      win.rebuildRows()

    self.noticeBanner.onDismiss = proc(_: Control) =
      win.hideNotice()

    self.libraryList.onPrimaryAction = proc(row: RowItem) =
      win.handlePrimaryAction(row)

    self.libraryList.onRowActivate = proc(row: RowItem) =
      win.openAppPage(row.app)

    self.libraryList.onOverflowClick = proc(row: RowItem, fx, fy: float32) =
      win.openRowOverflowMenu(row, fx, fy)

    self.onShow = proc(_: Control) =
      if win.win != nil:
        win.win.setMinSize(860, 560)
        if win.sidebar.brandIcon != nil:
          win.win.setIcon(win.sidebar.brandIcon)
      win.layoutToolbar()

# ------------------------------------------------ background workers & wiring

var gActiveWindow: MainWindow

proc onCheckResult(msg: CheckResultMsg) {.nimcall.} =
  let win = gActiveWindow
  if win == nil: return
  if msg.done:
    win.checking = false
    win.refreshBtn.enabled = true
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
    win.rebuildRows()
    if win.notifier != nil and notifyUpdates(win.settings):
      let updCount = updatesCount(win.allRows)
      if updCount > 0:
        let summary =
          if updCount == 1: "1 AppImage update available"
          else: $updCount & " AppImage updates available"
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

proc refreshWorker(job: RefreshJob) {.thread.} =
  var anyOffline = false
  var lastChecked = 0.0
  {.cast(gcsafe).}:
    for app in job.apps:
      if job.cancel.isCancelled:
        break
      if app.manual:
        continue
      try:
        let info = job.lib.discoverReleases(app, job.cancel, force = true, cheap = false)
        let ch = info.choice(app.includePrereleases)
        let rel = if ch.isSome: ch.get.release else: none(Release)
        let err = if ch.isSome: ch.get.error else: ""
        lastChecked = info.checkedAt
        runOnUi(CheckResultMsg(
          appId: app.id,
          info: some(info),
          release: rel,
          error: err,
        ), onCheckResult)
      except Cancelled:
        break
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

    let client = job.lib.client()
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
  win.addPage.showRepoLookup(msg.repo, msg.name, msg.version, msg.description, msg.error)

proc repoLookupWorker(job: RepoLookupJob) {.thread.} =
  {.cast(gcsafe).}:
    try:
      let info = job.lib.discoverReleases(job.app, nil, force = false, cheap = false)
      let ch =
        if info.stable.isSome: info.stable
        elif info.preview.isSome: info.preview
        else: info.newerStable
      var ver = ""
      if ch.isSome:
        ver = versionText(ch.get.version)
      runOnUi(RepoLookupResultMsg(
        repo: job.app.repo,
        name: job.app.name,
        version: ver,
        description: job.app.description,
      ), onRepoLookupResult)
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
  if win.lookupThreadStarted:
    joinThread(win.lookupThread)
    win.lookupThreadStarted = false
  createThread(win.lookupThread, repoLookupWorker, RepoLookupJob(lib: win.lib, app: app))
  win.lookupThreadStarted = true

proc onSelfUpdateResult(msg: SelfUpdateResultMsg) {.nimcall.} =
  let win = gActiveWindow
  if win == nil: return
  win.selfUpdateState = SelfUpdate(
    checkedAt: msg.checkedAt,
    tag: msg.tag,
    failed: msg.failed,
  )
  win.selfUpdateHint = win.selfUpdateState.hint(selfupdate.runningImage())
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

proc startRefresh*(win: MainWindow) =
  ## Spawns a background thread to check for releases and delivers results via `runOnUi`.
  if win.checking or win.lib == nil: return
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

  var toCheck: seq[App]
  for app in win.allApps:
    if not app.manual:
      toCheck.add app
      var inp = win.statusMap.getOrDefault(app.id)
      inp.refreshing = true
      inp.refreshError = ""
      win.statusMap[app.id] = inp
  win.rebuildRows()

  let job = RefreshJob(lib: win.lib, apps: toCheck, cancel: win.checkCancel)
  createThread(win.checkThread, refreshWorker, job)
  win.checkThreadStarted = true

proc stopBackgroundWork*(win: MainWindow) =
  if win.checkCancel != nil:
    win.checkCancel.cancel()
  if win.checkThreadStarted:
    joinThread(win.checkThread)
    win.checkThreadStarted = false
  if win.checkCancel != nil:
    free(win.checkCancel)
    win.checkCancel = nil
  if win.lookupThreadStarted:
    joinThread(win.lookupThread)
    win.lookupThreadStarted = false
  if win.selfCheckCancel != nil:
    win.selfCheckCancel.cancel()
  if win.selfCheckThreadStarted:
    joinThread(win.selfCheckThread)
    win.selfCheckThreadStarted = false
  if win.selfCheckCancel != nil:
    free(win.selfCheckCancel)
    win.selfCheckCancel = nil
  if win.dbusTimer != nil:
    win.dbusTimer.free()
    win.dbusTimer = nil
  if win.notifier != nil:
    win.notifier.close()
    win.notifier = nil
  if win.trayIcon != nil:
    win.trayIcon.destroy()
    win.trayIcon = nil
  if gActiveWindow == win:
    gActiveWindow = nil

proc wirePageCallbacks(win: MainWindow) =
  win.appPage.callbacks = AppPageCallbacks(
    onBack: proc() =
      win.openAppId = ""
      win.setActiveView(avLibrary)
      win.rebuildRows(),
    onLaunch: proc(app: App) =
      let rowOpt = win.findRowById(app.id)
      if rowOpt.isSome and win.lib != nil and rowOpt.get.installed.isSome:
        try:
          discard win.lib.launch(app, rowOpt.get.installed.get)
          win.runningIds.incl app.id
          win.rebuildRows()
          win.showNotice("Launched " & app.name & ".")
        except CatchableError as e:
          win.showNotice(e.msg),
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
        win.lib.setLaunchOptions(
          app.id,
          LaunchOptions(arguments: args, environment: env),
          refreshDatabase = false,
        )
        win.showNotice("Saved launch options for " & app.name & ".")
      except CatchableError as e:
        win.showNotice(e.msg),
    onReplaceFile: proc(app: App) =
      win.promptReplaceFile(app),
    onRollback: proc(app: App) =
      if win.lib == nil: return
      try:
        win.lib.rollback(app)
        win.loadFromLibrary()
        win.showNotice("Rolled back " & app.name & ".")
      except CatchableError as e:
        win.showNotice(e.msg),
    onForceClose: proc(app: App) =
      if win.lib == nil: return
      try:
        discard win.lib.forceClose(app)
        win.runningIds.excl app.id
        win.rebuildRows()
        win.showNotice("Closed " & app.name & ".")
      except CatchableError as e:
        win.showNotice(e.msg),
    onUninstall: proc(app: App) =
      if win.lib == nil: return
      try:
        let note =
          if app.manual: manual.removeFileApp(win.lib, app)
          else: win.lib.remove(app)
        win.runningIds.excl app.id
        win.loadFromLibrary()
        if app.manual:
          win.openAppId = ""
          win.setActiveView(avLibrary)
        win.showNotice("Uninstalled " & app.name & "." &
                       (if note.len > 0: " " & note else: ""))
      except CatchableError as e:
        win.showNotice(e.msg),
    onRemoveFromLibrary: proc(app: App) =
      if win.lib == nil: return
      try:
        win.lib.removeRepository(app.id)
        win.pinnedIds.excl app.id
        setPinnedApps(win.settings, win.pinnedIds)
        win.saveSettingsSafe()
        win.openAppId = ""
        win.loadFromLibrary()
        win.setActiveView(avLibrary)
        win.showNotice("Removed " & app.name & " from library.")
      except CatchableError as e:
        win.showNotice(e.msg),
    onForgetMissing: proc(app: App) =
      if win.lib == nil: return
      try:
        win.lib.forgetMissing(app.id)
        if app.manual:
          try: win.lib.removeRepository(app.id)
          except CatchableError: discard
          win.openAppId = ""
          win.setActiveView(avLibrary)
        win.loadFromLibrary()
        win.showNotice("Forgot missing copy of " & app.name & ".")
      except CatchableError as e:
        win.showNotice(e.msg),
    onOpenUrl: proc(url: string) =
      if isSafeWebUrl(url):
        discard openURL(url.cstring),
  )

  win.addPage.callbacks = AddPageCallbacks(
    onLookupRepo: proc(address, customName: string) =
      win.startRepoLookup(address, customName),
    onConfirmAddRepo: proc(repo, name, description: string, preview: bool) =
      if win.lib == nil: return
      try:
        let app = customApp(repo, some(name), includePrereleases = preview,
                            description = description)
        win.lib.addRepository(app)
        win.loadFromLibrary()
        win.activePage = npLibrary
        win.setActiveView(avLibrary)
        win.rebuildRows()
        win.showNotice("Added " & app.name & " to library.")
      except CatchableError as e:
        win.addPage.showRepoLookup("", "", "", "", error = e.msg),
    onChooseLocalFile: proc() =
      let dlg = newOpenDialog(win)
      dlg.title = "Choose AppImage"
      dlg.filters = @[("AppImage files", "AppImage;appimage"), ("All files", "*")]
      dlg.execute(proc(ok: bool, files: seq[string]) =
        if not ok or files.len == 0: return
        let path = files[0]
        let fname = extractFilename(path)
        if not validFileName(fname):
          win.addPage.showPickedFile("", "", "", "", "",
            error = "Choose a file whose name ends in .AppImage.")
          return
        var sizeText = ""
        try:
          sizeText = formatSizeBytes(getFileSize(path))
        except OSError:
          discard
        let name = place.nameFromFile(fname)
        let ver = place.versionFromName(fname)
        win.addPage.showPickedFile(
          path, name, ver, sizeText,
          "AppGlider will copy this file into your library.",
        )),
    onConfirmAddFile: proc(filePath, name, version: string) =
      if win.lib == nil: return
      try:
        let fname = extractFilename(filePath)
        let app = manualApp(name, fname)
        let warn = manual.addFile(win.lib, app, filePath, version, none(string))
        win.loadFromLibrary()
        win.activePage = npLibrary
        win.setActiveView(avLibrary)
        win.rebuildRows()
        win.showNotice("Added " & app.name & " to library." &
                       (if warn.len > 0: " " & warn else: ""))
      except CatchableError as e:
        win.addPage.showPickedFile("", "", "", "", "", error = e.msg),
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
      Application.stayAliveWhenHidden = on,
    onNotifyUpdatesChanged: proc(on: bool) =
      setNotifyUpdates(win.settings, on)
      win.saveSettingsSafe(),
    onCheckIntervalChanged: proc(hours: int) =
      setCheckIntervalHours(win.settings, hours)
      win.saveSettingsSafe(),
    onImportCatalog: proc() =
      if win.lib == nil: return
      let dlg = newOpenDialog(win)
      dlg.title = "Import catalog"
      dlg.filters = @[("TOML catalogs", "toml"), ("All files", "*")]
      dlg.execute(proc(ok: bool, files: seq[string]) =
        if not ok or files.len == 0: return
        try:
          let parsed = catalogfile.read(files[0])
          let plan = win.lib.importCatalog(parsed.entries)
          win.loadFromLibrary()
          win.refreshSettingsPage()
          win.showNotice("Imported " & $plan.new.len & " app(s) from " &
                         extractFilename(files[0]) & ".")
        except CatchableError as e:
          win.showNotice(e.msg)),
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
          writeFile(dest, catalogfile.render(entries))
          win.showNotice("Exported " & $entries.len & " app(s) to " &
                         extractFilename(dest) & ".")
        except CatchableError as e:
          win.showNotice(e.msg)),
    onChooseInstallFolder: proc() =
      let dlg = newSelectFolderDialog(win)
      dlg.title = "Choose install folder"
      if win.lib != nil:
        dlg.initialDir = win.lib.appsDir
      dlg.execute(proc(ok: bool, files: seq[string]) =
        if not ok or files.len == 0: return
        setInstallFolder(win.settings, files[0])
        win.saveSettingsSafe()
        win.refreshSettingsPage()),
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

proc setupDesktopIntegration*(win: MainWindow, iconPath: string) =
  ## Sets up the system tray icon, D-Bus desktop notifier + poll timer, and close-to-tray.
  let tray = newTrayIcon(win, tooltip = "AppGlider", iconPath = iconPath)
  tray.addItem("Open AppGlider", proc() =
    win.bringToFront())
  tray.addItem("Check for updates", proc() =
    win.startRefresh())
  tray.addItem("Update all", proc() =
    win.bringToFront()
    win.showPage("updates")
    if win.updatesBanner.onUpdateAll != nil:
      win.updatesBanner.onUpdateAll(win.updatesBanner))
  tray.addSeparator()
  tray.addItem("Quit", proc() =
    win.quitting = true
    win.stopBackgroundWork()
    Application.terminate())
  tray.show()
  win.trayIcon = tray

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

  Application.stayAliveWhenHidden = closeToTray(win.settings)
  win.onClose = proc(sender: Form, action: var CloseAction) =
    if closeToTray(win.settings) and not win.quitting:
      # Work around nimvcl Form.close() terminating the main form on caHide
      # even when Application.stayAliveWhenHidden is true.
      win.hide()
      action = caNone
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
  win.libraryList.iconPathFn = proc(app: App): string =
    if win.lib != nil: win.lib.iconPath(app) else: ""
  if lib != nil and lib.defaultIcon.len > 0 and fileExists(lib.defaultIcon):
    try:
      win.sidebar.brandIcon = loadImage(lib.defaultIcon)
    except CatchableError:
      discard
  win.wirePageCallbacks()
  win.applyAppTheme(appTheme)
  win.loadFromLibrary()
  win.refreshSettingsPage()
  win.refreshBtn.onClick = proc(_: Control) =
    win.startRefresh()
  win.onClose = proc(sender: Form, action: var CloseAction) =
    win.stopBackgroundWork()
