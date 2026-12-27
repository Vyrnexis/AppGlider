## The library page's title with its All / Installed pills.

import std/math
import ./toolkit
import ./[appstatus, hotspots, metrics, theme, viewlogic]

type
  FilterChangeEvent* = proc(filter: LibraryFilter)

  FilterHeader* = ref object of HotspotControl
    ## Its spots are the filters.
    appTheme*: AppTheme
    title*: string
    showPills*: bool
    filter*: LibraryFilter
    allCount*: int
    installedCount*: int
    onFilterChange*: FilterChangeEvent

proc initFilterHeader*(h: FilterHeader, owner: Component = nil) =
  h.initHotspotControl(owner)
  h.tabStop = true
  h.title = "Library"
  h.showPills = true
  h.filter = lfAll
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

method spotAt*(h: FilterHeader, x, y: float32): int =
  if not h.showPills: return NoSpot
  let (_, allR, instR) = h.pillRects()
  let pt = pointF(x, y)
  if allR.contains(pt): lfAll.ord
  elif instR.contains(pt): lfInstalled.ord
  else: NoSpot

method pressSpot*(h: FilterHeader, spot: int) = h.selectFilter(LibraryFilter(spot))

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
    for (lf, rect, lbl) in [(lfAll, allR, allLbl), (lfInstalled, instR, instLbl)]:
      let active = h.filter == lf
      if active:
        c.fillRoundRect(rect, 6'f32, at.raised)
      elif h.hotSpot == lf.ord:
        c.fillRoundRect(rect, 6'f32, at.surface2)
      c.textRect(lbl, if active: pillBold else: pillFont, rect,
                 if active: at.text else: at.muted, taCenter, vaCenter)
      if active and h.focusVisible:
        drawFocusRing(c, rect, h.theme, 6'f32)

method canFocus*(h: FilterHeader): bool = h.isVisible and h.isEnabled and h.showPills

method doKeyDown*(h: FilterHeader, key: var Key, shift: ShiftState) =
  procCall doKeyDown(Control(h), key, shift)
  if key == Key(0) or not h.showPills: return
  if key in [keyLeft, keyRight, keySpace, keyEnter]:
    h.selectFilter(if h.filter == lfAll: lfInstalled else: lfAll)
    key = Key(0)
