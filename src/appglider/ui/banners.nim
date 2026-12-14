## The library page's self-update, updates and notice banners.

import std/[math, strutils]
import nimvcl
import ./[drawhelpers, metrics, selfrules, theme, tokens]

# ---------------------------------------------------------- SelfUpdateBanner

const
  SelfButtonW = 158'f32
  NotesLinkW = 104'f32
  CloseSelfTip* = "Hide until a newer AppGlider is out"

type
  SelfUpdateBanner* = ref object of Control
    appTheme*: AppTheme
    version*: string
    canSelfUpdate*: bool
    activity*: proc(): SelfActivity  ## what runs now; nil reads as nothing
    hotPart: int  # 0 none, 1 button, 2 dismiss, 3 notes link
    onOpenReleases*: NotifyEvent  ## the main button
    onOpenNotes*: NotifyEvent
    onDismiss*: NotifyEvent

proc initSelfUpdateBanner*(b: SelfUpdateBanner, owner: Component = nil) =
  b.initControl(owner)
  b.setBounds(0, 0, 400, 48)

proc newSelfUpdateBanner*(parent: Container = nil, left = 0'f32, top = 0'f32,
                          width = -1'f32, height = -1'f32): SelfUpdateBanner {.discardable.} =
  new result
  result.initSelfUpdateBanner(parent)
  result.placeControl(parent, left, top, width, height)

proc view(b: SelfUpdateBanner): SelfBannerView =
  var now: SelfActivity
  if b.activity != nil:
    now = b.activity()
  selfBannerView(b.version, now, b.canSelfUpdate)

proc currentView*(b: SelfUpdateBanner): SelfBannerView =
  ## What the banner shows right now.
  b.view

proc selfBannerRects*(b: SelfUpdateBanner,
                     notes: bool): tuple[notes, btn, dismiss: RectF] =
  let bh = 30'f32
  let by = floor((b.height - bh) / 2)
  let dismissW = 32'f32
  let dismissR = rectF(b.width - 10 - dismissW, by, dismissW, bh)
  let btnR = rectF(dismissR.x - 8 - SelfButtonW, by, SelfButtonW, bh)
  let notesR = if notes: rectF(btnR.x - 8 - NotesLinkW, by, NotesLinkW, bh)
               else: rectF(0, 0, 0, 0)
  (notesR, btnR, dismissR)

proc partAt(b: SelfUpdateBanner, v: SelfBannerView, x, y: float32): int =
  let r = b.selfBannerRects(v.notes)
  let pt = pointF(x, y)
  if r.btn.contains(pt): 1
  elif r.dismiss.contains(pt): 2
  elif v.notes and r.notes.contains(pt): 3
  else: 0

method doMouseMove*(b: SelfUpdateBanner, shift: ShiftState, x, y: float32) =
  let v = b.view
  let hit = b.partAt(v, x, y)
  b.hint =
    case hit
    of 1: v.tip
    of 2: CloseSelfTip
    else: ""
  if hit != b.hotPart:
    b.hotPart = hit
    b.cursor = if hit > 0 and (hit != 1 or v.enabled): crHand else: crDefault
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
    # A button that cannot act still reports the press, so the window can say why.
    case b.partAt(b.view, x, y)
    of 1:
      if b.onOpenReleases != nil: b.onOpenReleases(b)
    of 2:
      if b.onDismiss != nil: b.onDismiss(b)
    of 3:
      if b.onOpenNotes != nil: b.onOpenNotes(b)
    else: discard
  procCall doMouseUp(Control(b), button, shift, x, y)

method paint*(b: SelfUpdateBanner, c: Canvas) =
  let at = b.appTheme
  let r = b.clientRect
  let bgCol = blendedBg(at.accentFill.toHex, at.tokens.bg, 0.14)
  let borderCol = tint(at.accentText, 0.30)
  c.fillRoundRect(r, CardRadius, bgCol)
  c.strokeRoundRect(r, CardRadius, borderCol, 1)

  let v = b.view
  let rects = b.selfBannerRects(v.notes)

  # "AppGlider X" in bold, then the sentence, on two lines when the window is narrow.
  let leadFont = font(DefaultFamily, 14'f32, {fsBold})
  let textFont = font(DefaultFamily, 14'f32)
  let right = if v.notes: rects.notes.x else: rects.btn.x
  let textW = max(right - 24, 40'f32)
  let measure: TextWidth = proc(s: string): float32 = c.measureText(s, textFont).w
  let leadW = c.measureText(v.lead, leadFont).w
  let gap = c.measureText("a a", textFont).w - c.measureText("aa", textFont).w
  let (first, left) = firstLineWords(v.rest, textW - leadW - gap, measure)
  let second = if left.len > 0: wrapLines(left, textW, 1, measure) else: @[]
  let lineH = c.fontMetrics(textFont).lineHeight
  var y = floor((r.h - lineH * float32(1 + second.len)) / 2)
  c.textRect(v.lead, leadFont, rectF(16, y, textW, lineH), at.accentText, taLeft, vaCenter)
  if first.len > 0:
    c.textRect(first, textFont, rectF(16 + leadW + gap, y, max(textW - leadW - gap, 1'f32),
                                      lineH), at.accentText, taLeft, vaCenter)
  for line in second:
    y += lineH
    c.textRect(line, textFont, rectF(16, y, textW, lineH), at.accentText, taLeft, vaCenter)

  if v.notes:
    let style = if b.hotPart == 3: {fsUnderline} else: {}
    c.textRect("What's new ↗", font(DefaultFamily, 13'f32, style), rects.notes,
               at.accentText, taCenter, vaCenter)

  let btnFill = if b.hotPart == 1 and v.enabled: at.raised else: at.surface2
  c.fillRoundRect(rects.btn, ButtonRadius, btnFill)
  c.strokeRoundRect(rects.btn, ButtonRadius, at.line, 1)
  c.textRect(v.button, font(DefaultFamily, 13'f32, {fsBold}), rects.btn,
             if v.enabled: at.text else: at.faint, taCenter, vaCenter)

  if b.hotPart == 2:
    c.fillRoundRect(rects.dismiss, ButtonRadius, tint(at.accentText, 0.16))
  c.textRect("×", font(DefaultFamily, 16'f32), rects.dismiss, at.muted, taCenter, vaCenter)

# ------------------------------------------------------------ UpdatesBanner

type
  UpdatesBanner* = ref object of Control
    appTheme*: AppTheme
    text*: string  ## the summary; its first sentence is drawn bold
    actionLabel*: string  ## "Update all" or "Choose build"; "" hides the button
    busy*: bool  ## a task runs: the button waits
    showDismiss*: bool
    hotPart: int  # 0 none, 1 action, 2 dismiss
    onUpdateAll*: NotifyEvent  ## the main button, whatever it reads
    onDismiss*: NotifyEvent

proc initUpdatesBanner*(b: UpdatesBanner, owner: Component = nil) =
  b.initControl(owner)
  b.showDismiss = true
  b.actionLabel = "Update all"
  b.setBounds(0, 0, 400, 48)

proc newUpdatesBanner*(parent: Container = nil, left = 0'f32, top = 0'f32,
                       width = -1'f32, height = -1'f32): UpdatesBanner {.discardable.} =
  new result
  result.initUpdatesBanner(parent)
  result.placeControl(parent, left, top, width, height)

proc actionFont(): FontSpec = font(DefaultFamily, 13'f32, {fsBold})

proc bannerRects*(b: UpdatesBanner): tuple[btn, dismiss: RectF] =
  let bh = 30'f32
  let by = floor((b.height - bh) / 2)
  let dismissW = if b.showDismiss: 32'f32 else: 0'f32
  let dismissR = if b.showDismiss: rectF(b.width - 10 - dismissW, by, dismissW, bh)
                 else: rectF(0, 0, 0, 0)
  let rightEdge = if b.showDismiss: dismissR.x - 6 else: b.width - 14
  let btnW =
    if b.actionLabel.len == 0: 0'f32
    else: max(98'f32, ceil(b.textWidth(b.actionLabel, actionFont())) + 28)
  let btnR = rectF(rightEdge - btnW, by, btnW, bh)
  (btnR, dismissR)

proc summaryParts*(text: string): tuple[lead, rest: string] =
  ## The bold first sentence of the summary and what follows it.
  let at = text.find(". ")
  if at < 0: (text, "") else: (text[0 .. at], text[at + 2 .. ^1])

method doMouseMove*(b: UpdatesBanner, shift: ShiftState, x, y: float32) =
  let (btnR, dismissR) = b.bannerRects()
  let pt = pointF(x, y)
  let hit =
    if b.actionLabel.len > 0 and btnR.contains(pt): 1
    elif b.showDismiss and dismissR.contains(pt): 2
    else: 0
  b.hint = if hit == 1 and b.busy: WaitTip else: ""
  if hit != b.hotPart:
    b.hotPart = hit
    b.cursor = if hit > 0 and (hit != 1 or not b.busy): crHand else: crDefault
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
    if b.actionLabel.len > 0 and btnR.contains(pt):
      if not b.busy and b.onUpdateAll != nil:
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

  # The count in bold, then the apps it names, on two lines when the window is narrow.
  let (lead, rest) = summaryParts(b.text)
  let leadFont = font(DefaultFamily, 14'f32, {fsBold})
  let textFont = font(DefaultFamily, 14'f32)
  let right = if b.actionLabel.len > 0: btnR.x else: r.w - 14
  let textW = max(right - 24, 40'f32)
  let measure: TextWidth = proc(s: string): float32 = c.measureText(s, textFont).w
  let leadW = c.measureText(lead, leadFont).w
  let gap = c.measureText("a a", textFont).w - c.measureText("aa", textFont).w
  let (first, left) = firstLineWords(rest, textW - leadW - gap, measure)
  let second = if left.len > 0: wrapLines(left, textW, 1, measure) else: @[]
  let lineH = c.fontMetrics(textFont).lineHeight
  var y = floor((r.h - lineH * float32(1 + second.len)) / 2)
  c.textRect(lead, leadFont, rectF(16, y, textW, lineH), at.text, taLeft, vaCenter)
  if first.len > 0:
    c.textRect(first, textFont, rectF(16 + leadW + gap, y, max(textW - leadW - gap, 1'f32),
                                      lineH), at.text, taLeft, vaCenter)
  for line in second:
    y += lineH
    c.textRect(line, textFont, rectF(16, y, textW, lineH), at.text, taLeft, vaCenter)

  if b.actionLabel.len > 0:
    let btnFill = if b.hotPart == 1 and not b.busy: at.raised else: at.surface2
    c.fillRoundRect(btnR, ButtonRadius, btnFill)
    c.strokeRoundRect(btnR, ButtonRadius, at.line, 1)
    c.textRect(b.actionLabel, actionFont(), btnR,
               if b.busy: at.faint else: at.text, taCenter, vaCenter)

  # Dismiss × button (hidden on Updates page)
  if b.showDismiss:
    if b.hotPart == 2:
      c.fillRoundRect(dismissR, ButtonRadius, tint(at.warn, 0.16))
    c.textRect("×", font(DefaultFamily, 16'f32), dismissR, at.muted, taCenter, vaCenter)

method canFocus*(b: UpdatesBanner): bool = b.isVisible and b.isEnabled

method doKeyDown*(b: UpdatesBanner, key: var Key, shift: ShiftState) =
  procCall doKeyDown(Control(b), key, shift)
  if key == Key(0): return
  if key in [keyEnter, keySpace] and b.actionLabel.len > 0 and not b.busy:
    if b.onUpdateAll != nil: b.onUpdateAll(b)
    key = Key(0)
  elif key == keyEscape and b.showDismiss:
    if b.onDismiss != nil: b.onDismiss(b)
    key = Key(0)

# -------------------------------------------------------------- NoticeBanner

const
  NoticeMinH = 36'f32
  NoticeMaxLines = 3
  NoticePadX = 14'f32
  NoticePadY = 9'f32

type
  NoticeBanner* = ref object of Control
    appTheme*: AppTheme
    fMessage: string
    hotClose: bool
    onDismiss*: NotifyEvent

proc initNoticeBanner*(n: NoticeBanner, owner: Component = nil) =
  n.initControl(owner)
  n.setBounds(0, 0, 400, NoticeMinH)

proc newNoticeBanner*(parent: Container = nil, left = 0'f32, top = 0'f32,
                      width = -1'f32, height = -1'f32): NoticeBanner {.discardable.} =
  new result
  result.initNoticeBanner(parent)
  result.placeControl(parent, left, top, width, height)

proc closeRect*(n: NoticeBanner): RectF =
  rectF(n.width - 34, floor((n.height - 26) / 2), 26, 26)

proc noticeFont(): FontSpec = font(DefaultFamily, 13'f32)

proc messageLines(n: NoticeBanner): seq[string] =
  let f = noticeFont()
  wrapLines(n.fMessage, max(n.width - 34 - 4 - NoticePadX, 40'f32), NoticeMaxLines,
            proc(s: string): float32 = n.textWidth(s, f))

proc fitHeight(n: NoticeBanner) =
  ## Grows to fit the message's lines.
  let lines = max(n.messageLines.len, 1)
  let wanted = max(NoticeMinH, float32(lines) * n.textHeight(noticeFont()) + NoticePadY * 2)
  if wanted != n.height:
    n.height = wanted

func message*(n: NoticeBanner): string = n.fMessage

proc `message=`*(n: NoticeBanner, text: string) =
  n.fMessage = text
  n.fitHeight()
  n.invalidate()

method doResize*(n: NoticeBanner) =
  n.fitHeight()
  procCall doResize(Control(n))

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
  let lines = n.messageLines
  let lineH = n.textHeight(noticeFont())
  var y = floor((r.h - lineH * float32(lines.len)) / 2)
  for line in lines:
    c.textRect(line, noticeFont(), rectF(NoticePadX, y, max(cr.x - NoticePadX - 4, 40'f32),
                                         lineH), at.text, taLeft, vaCenter)
    y += lineH
  if n.hotClose:
    c.fillRoundRect(cr, 6'f32, at.surface2)
  c.textRect("×", font(DefaultFamily, 15'f32), cr, at.muted, taCenter, vaCenter)
