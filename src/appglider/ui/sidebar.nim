## The main window's owner-drawn sidebar.

import std/math
import ./toolkit
import ../version
import ./[appstatus, drawhelpers, hotspots, metrics, theme, tokens]

const
  SidebarWidth* = 210'f32

type
  NavPage* = enum
    npLibrary
    npUpdates
    npAddApp
    npSettings

  SidebarNavEvent* = proc(page: NavPage)

  SidebarView* = ref object of HotspotControl
    ## Its spots are the pages in order, then the GitHub status.
    appTheme*: AppTheme
    brandIcon*, lightBrandIcon*: Image
    versionText*: string
    activePage*: NavPage
    totalCount*: int
    updatesBadge*: int
    checkedText*: string
    githubText*: string
    githubAlert*: bool
    githubPicked: bool  ## the keyboard is on the GitHub status, not on the shown page
    onNavigate*: SidebarNavEvent
    onGithubStatusClick*: NotifyEvent

const GithubSpot = NavPage.high.ord + 1

proc initSidebarView*(s: SidebarView, owner: Component = nil) =
  s.initHotspotControl(owner)
  s.tabStop = true
  s.versionText = versionText(appVersion)
  s.checkedText = "Not checked yet"
  s.githubText = "GitHub status"
  s.setBounds(0, 0, SidebarWidth, 400)

proc newSidebarView*(parent: Container = nil, left = 0'f32, top = 0'f32,
                     width = -1'f32, height = -1'f32): SidebarView {.discardable.} =
  new result
  result.initSidebarView(parent)
  result.placeControl(parent, left, top, width, height)

proc navItemRect*(s: SidebarView, idx: int): RectF =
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

proc statusTextRect*(s: SidebarView): RectF =
  ## Where `checkedText` is drawn.
  let divY = max(258'f32, s.height - 60'f32)
  rectF(18, divY + 10, max(s.width - 32, 40'f32), 18)

proc githubStatusRect*(s: SidebarView): RectF =
  let divY = max(258'f32, s.height - 60'f32)
  rectF(12, divY + 26, max(s.width - 24, 40'f32), 22)

method spotAt*(s: SidebarView, x, y: float32): int =
  let pt = pointF(x, y)
  for page in NavPage:
    if s.navItemRect(page.ord).contains(pt): return page.ord
  if s.githubText.len > 0 and s.githubStatusRect.contains(pt): GithubSpot else: NoSpot

method pressSpot*(s: SidebarView, spot: int) =
  s.githubPicked = spot == GithubSpot
  if spot == GithubSpot:
    if s.onGithubStatusClick != nil: s.onGithubStatusClick(s)
  elif s.onNavigate != nil:
    s.onNavigate(NavPage(spot))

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
  let logo = if not at.dark and s.lightBrandIcon != nil: s.lightBrandIcon else: s.brandIcon
  if logo != nil:
    c.drawImage(logo, rectF(18, 17, 26, 26))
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
    let hovered = s.hotSpot == it.idx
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
    elif s.hotSpot == GithubSpot: at.muted
    else: at.faint
  c.textRect(s.githubText, statusFont, rectF(18, divY + 29, r.w - 32, 18),
             ghCol, taLeft, vaCenter)
  if s.focusVisible:
    drawFocusRing(c, if s.githubPicked: s.githubStatusRect else: s.navItemRect(s.activePage.ord),
                  s.theme, ButtonRadius)

method canFocus*(s: SidebarView): bool = s.isVisible and s.isEnabled

method doKeyDown*(s: SidebarView, key: var Key, shift: ShiftState) =
  procCall doKeyDown(Control(s), key, shift)
  if key == Key(0) or shift * {ssCtrl, ssAlt, ssSuper} != {}: return
  let last = if s.githubText.len > 0: GithubSpot else: NavPage.high.ord
  let current = if s.githubPicked: GithubSpot else: s.activePage.ord
  var next = current
  case key
  of keyDown: next = if current >= last: 0 else: current + 1
  of keyUp: next = if current == 0: last else: current - 1
  of keyEnter, keySpace:
    if current == GithubSpot: s.pressSpot(GithubSpot)
  else: return
  key = Key(0)
  if next == current: return
  # Moving to a page opens it; the GitHub status waits for Enter, as it opens a dialog.
  s.githubPicked = next == GithubSpot
  if not s.githubPicked and next != s.activePage.ord:
    s.activePage = NavPage(next)
    if s.onNavigate != nil: s.onNavigate(s.activePage)
  s.invalidate()
