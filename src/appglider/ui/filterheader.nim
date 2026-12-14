## The library page's title with its All / Installed pills.

import std/math
import nimvcl
import ./[appstatus, metrics, theme, viewlogic]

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
  pillLabels(h.allCount, h.installedCount)

proc pillRects*(h: FilterHeader): tuple[track, allR, instR: RectF] =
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

proc selectFilter*(h: FilterHeader, filter: LibraryFilter) =
  ## Picks a pill as a click on it does; nothing when it is already picked.
  if h.filter == filter: return
  h.filter = filter
  h.invalidate()
  if h.onFilterChange != nil: h.onFilterChange(filter)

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
    if allR.contains(pt):
      h.selectFilter(lfAll)
    elif instR.contains(pt):
      h.selectFilter(lfInstalled)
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

method canFocus*(h: FilterHeader): bool = h.isVisible and h.isEnabled and h.showPills

method doKeyDown*(h: FilterHeader, key: var Key, shift: ShiftState) =
  procCall doKeyDown(Control(h), key, shift)
  if key == Key(0) or not h.showPills: return
  if key in [keyLeft, keyRight, keySpace, keyEnter]:
    h.filter = if h.filter == lfAll: lfInstalled else: lfAll
    h.invalidate()
    if h.onFilterChange != nil:
      h.onFilterChange(h.filter)
    key = Key(0)
