## The library page's self-update, updates and notice banners.

import std/[math, strutils]
import ./toolkit
import ./[drawhelpers, hotspots, metrics, selfrules, theme, tokens]

# ---------------------------------------------------------- SelfUpdateBanner

const
  SelfButtonW = 158'f32
  NotesLinkW = 104'f32
  CloseSelfTip* = "Hide until a newer AppGlider is out"

  # Spots of the self-update and updates banners.
  ActionSpot = 0
  DismissSpot = 1
  NotesSpot = 2

type
  SelfUpdateBanner* = ref object of HotspotControl
    appTheme*: AppTheme
    version*: string
    canSelfUpdate*: bool
    activity*: proc(): SelfActivity  ## what runs now; nil reads as nothing
    keySpot: int  ## what Enter presses
    onOpenReleases*: NotifyEvent  ## the main button
    onOpenNotes*: NotifyEvent
    onDismiss*: NotifyEvent

proc initSelfUpdateBanner*(b: SelfUpdateBanner, owner: Component = nil) =
  b.initHotspotControl(owner)
  b.tabStop = true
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

method spotAt*(b: SelfUpdateBanner, x, y: float32): int =
  let notes = b.view.notes
  let r = b.selfBannerRects(notes)
  let pt = pointF(x, y)
  if r.btn.contains(pt): ActionSpot
  elif r.dismiss.contains(pt): DismissSpot
  elif notes and r.notes.contains(pt): NotesSpot
  else: NoSpot

method spotUsable*(b: SelfUpdateBanner, spot: int): bool =
  spot != ActionSpot or b.view.enabled

method pressSpot*(b: SelfUpdateBanner, spot: int) =
  # A button that cannot act still reports the press, so the window can say why.
  case spot
  of ActionSpot:
    if b.onOpenReleases != nil: b.onOpenReleases(b)
  of DismissSpot:
    if b.onDismiss != nil: b.onDismiss(b)
  of NotesSpot:
    if b.onOpenNotes != nil: b.onOpenNotes(b)
  else: discard

method doMouseMove*(b: SelfUpdateBanner, shift: ShiftState, x, y: float32) =
  b.hint =
    case b.spotAt(x, y)
    of ActionSpot: b.view.tip
    of DismissSpot: CloseSelfTip
    else: ""
  procCall doMouseMove(HotspotControl(b), shift, x, y)

method canFocus*(b: SelfUpdateBanner): bool = b.isVisible and b.isEnabled

proc keyTarget(b: SelfUpdateBanner, v: SelfBannerView): int =
  ## The notes link can go while the keyboard is on it.
  if b.keySpot == NotesSpot and not v.notes: ActionSpot else: b.keySpot

method doKeyDown*(b: SelfUpdateBanner, key: var Key, shift: ShiftState) =
  procCall doKeyDown(Control(b), key, shift)
  if key == Key(0) or shift * {ssCtrl, ssAlt, ssSuper} != {}: return
  let v = b.view
  let spots = if v.notes: @[NotesSpot, ActionSpot, DismissSpot]
              else: @[ActionSpot, DismissSpot]
  let at = spots.find(b.keyTarget(v))
  case key
  of keyLeft: b.keySpot = spots[max(at - 1, 0)]
  of keyRight: b.keySpot = spots[min(at + 1, spots.high)]
  of keyEnter, keySpace: b.pressSpot(spots[at])
  of keyEscape: b.pressSpot(DismissSpot)
  else: return
  key = Key(0)
  b.invalidate()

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
    let style = if b.hotSpot == NotesSpot: {fsUnderline} else: {}
    c.textRect("What's new ↗", font(DefaultFamily, 13'f32, style), rects.notes,
               at.accentText, taCenter, vaCenter)

  let btnFill = if b.hotSpot == ActionSpot and v.enabled: at.raised else: at.surface2
  c.fillRoundRect(rects.btn, ButtonRadius, btnFill)
  c.strokeRoundRect(rects.btn, ButtonRadius, at.line, 1)
  c.textRect(v.button, font(DefaultFamily, 13'f32, {fsBold}), rects.btn,
             if v.enabled: at.text else: at.faint, taCenter, vaCenter)

  if b.hotSpot == DismissSpot:
    c.fillRoundRect(rects.dismiss, ButtonRadius, tint(at.accentText, 0.16))
  c.textRect("×", font(DefaultFamily, 16'f32), rects.dismiss, at.muted, taCenter, vaCenter)

  if b.focusVisible:
    let ring = case b.keyTarget(v)
      of NotesSpot: rects.notes
      of DismissSpot: rects.dismiss
      else: rects.btn
    drawFocusRing(c, ring, b.theme, ButtonRadius)

# ------------------------------------------------------------ UpdatesBanner

type
  UpdatesBanner* = ref object of HotspotControl
    appTheme*: AppTheme
    text*: string  ## the summary; its first sentence is drawn bold
    actionLabel*: string  ## "Update all" or "Choose build"; "" hides the button
    busy*: bool  ## a task runs: the button waits
    showDismiss*: bool
    onUpdateAll*: NotifyEvent  ## the main button, whatever it reads
    onDismiss*: NotifyEvent

proc initUpdatesBanner*(b: UpdatesBanner, owner: Component = nil) =
  b.initHotspotControl(owner)
  b.tabStop = true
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

method spotAt*(b: UpdatesBanner, x, y: float32): int =
  let (btnR, dismissR) = b.bannerRects()
  let pt = pointF(x, y)
  if b.actionLabel.len > 0 and btnR.contains(pt): ActionSpot
  elif b.showDismiss and dismissR.contains(pt): DismissSpot
  else: NoSpot

method spotUsable*(b: UpdatesBanner, spot: int): bool =
  spot != ActionSpot or not b.busy

method pressSpot*(b: UpdatesBanner, spot: int) =
  if spot == DismissSpot:
    if b.onDismiss != nil: b.onDismiss(b)
  elif not b.busy and b.onUpdateAll != nil:
    b.onUpdateAll(b)

method doMouseMove*(b: UpdatesBanner, shift: ShiftState, x, y: float32) =
  b.hint = if b.busy and b.spotAt(x, y) == ActionSpot: WaitTip else: ""
  procCall doMouseMove(HotspotControl(b), shift, x, y)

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
    let btnFill = if b.hotSpot == ActionSpot and not b.busy: at.raised else: at.surface2
    c.fillRoundRect(btnR, ButtonRadius, btnFill)
    c.strokeRoundRect(btnR, ButtonRadius, at.line, 1)
    c.textRect(b.actionLabel, actionFont(), btnR,
               if b.busy: at.faint else: at.text, taCenter, vaCenter)

  # Dismiss × button (hidden on Updates page)
  if b.showDismiss:
    if b.hotSpot == DismissSpot:
      c.fillRoundRect(dismissR, ButtonRadius, tint(at.warn, 0.16))
    c.textRect("×", font(DefaultFamily, 16'f32), dismissR, at.muted, taCenter, vaCenter)

  if b.focusVisible:
    drawFocusRing(c, if b.actionLabel.len > 0: btnR else: dismissR, b.theme, ButtonRadius)

method canFocus*(b: UpdatesBanner): bool =
  b.isVisible and b.isEnabled and (b.actionLabel.len > 0 or b.showDismiss)

method doKeyDown*(b: UpdatesBanner, key: var Key, shift: ShiftState) =
  procCall doKeyDown(Control(b), key, shift)
  if key in [keyEnter, keySpace]:
    b.pressSpot(if b.actionLabel.len > 0: ActionSpot else: DismissSpot)
    key = Key(0)
  elif key == keyEscape and b.showDismiss:
    b.pressSpot(DismissSpot)
    key = Key(0)

# -------------------------------------------------------------- NoticeBanner

const
  NoticeMinH = 36'f32
  NoticeMaxLines = 3
  NoticePadX = 14'f32
  NoticePadY = 9'f32

type
  NoticeBanner* = ref object of HotspotControl
    appTheme*: AppTheme
    fMessage: string
    onDismiss*: NotifyEvent

proc initNoticeBanner*(n: NoticeBanner, owner: Component = nil) =
  n.initHotspotControl(owner)
  n.tabStop = true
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

method spotAt*(n: NoticeBanner, x, y: float32): int =
  if n.closeRect.contains(pointF(x, y)): DismissSpot else: NoSpot

method pressSpot*(n: NoticeBanner, spot: int) =
  if n.onDismiss != nil: n.onDismiss(n)

method canFocus*(n: NoticeBanner): bool = n.isVisible and n.isEnabled

method doKeyDown*(n: NoticeBanner, key: var Key, shift: ShiftState) =
  procCall doKeyDown(Control(n), key, shift)
  if key in [keyEnter, keySpace, keyEscape]:
    key = Key(0)
    n.pressSpot(DismissSpot)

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
  if n.hotSpot == DismissSpot:
    c.fillRoundRect(cr, 6'f32, at.surface2)
  c.textRect("×", font(DefaultFamily, 15'f32), cr, at.muted, taCenter, vaCenter)
  if n.focusVisible: drawFocusRing(c, cr, n.theme, 6'f32)
