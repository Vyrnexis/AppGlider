## The library page's self-update, updates and notice banners.

import std/math
import nimvcl
import ./[appstatus, drawhelpers, metrics, theme, tokens]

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
