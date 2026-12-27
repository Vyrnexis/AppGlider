## The owner-drawn list of library rows.

import std/[math, os, sets, tables]
import ./toolkit
import ../core/catalog
import ./[appstatus, drawhelpers, metrics, theme, tokens, viewlogic]

const
  RowHeight* = 60'f32
  IconSize* = 40'f32
  IconRadius* = 9'f32
  ChipRadius* = 12'f32
  PrimaryBtnW* = 84'f32
  PrimaryBtnH* = 30'f32
  OverflowBtnW* = 30'f32
  OverflowBtnH* = 30'f32
  VersionW = 104'f32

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
    showAllBtn*: Button
    iconPathFn*: proc(app: App): string
    vScroll: ScrollBar
    scrollY: float32
    hoverRow: int
    hoverPart: RowHitKind
    selectedRow: int
    dragActive: bool
    dragFromIdx: int
    dragOverIdx: int
    pressedId: string  ## the row and part the button went down on
    pressedPart: RowHitKind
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
    l.vScroll.setRange(0, 0, viewH)
    l.vScroll.position = 0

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
  l.showAllBtn = newButton(l, "Show in All")
  l.showAllBtn.visible = false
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

proc cancelPress(l: LibraryList) =
  if l.dragActive: l.invalidate()
  l.dragActive = false
  l.dragFromIdx = -1
  l.dragOverIdx = -1
  l.pressedId = ""
  l.pressedPart = rhNone

func sameApp(l: LibraryList, rows: seq[RowItem], idx: int): bool =
  idx in 0 ..< l.rows.len and idx in 0 ..< rows.len and l.rows[idx].app.id == rows[idx].app.id

proc setRows*(l: LibraryList, rows: sink seq[RowItem], reorderable: bool, emptyMsg: string) =
  # A drag holds row numbers: a refresh that moves its rows would reorder the wrong app.
  if l.dragActive and not (l.sameApp(rows, l.dragFromIdx) and l.sameApp(rows, l.dragOverIdx)):
    l.cancelPress()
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

func selectedIndex*(l: LibraryList): int =
  ## The selected row, or -1.
  l.selectedRow

proc rowBounds*(l: LibraryList, idx: int): RectF =
  ## The part of row `idx` inside the list's viewport; empty when scrolled out of it.
  if idx notin 0 ..< l.rows.len: return rectF(0, 0, 0, 0)
  let rowR = l.rowGeometry(idx).rowR
  let top = max(rowR.y, 1'f32)
  let bottom = min(rowR.bottom, l.height - 1)
  if bottom <= top: rectF(0, 0, 0, 0)
  else: rectF(rowR.x, top, rowR.w, bottom - top)

proc activateApp*(l: LibraryList, appId: string) =
  ## Opens the row of `appId` as a click on it does, if it is still shown.
  for row in l.rows:
    if row.app.id == appId:
      if l.onRowActivate != nil: l.onRowActivate(row)
      return

proc chipWidth(status: AppStatus, textWidth: float32): float32 =
  let widest = if status.state == "busy": 260'f32 else: 180'f32
  min(max(ceil(textWidth) + 20'f32, 74'f32), widest)

proc chipRect(l: LibraryList, idx: int, chipW: float32): RectF =
  let (rowR, _, primaryR, _) = l.rowGeometry(idx)
  rectF(primaryR.x - 12 - chipW, rowR.y, chipW, RowHeight)

proc versionRect(l: LibraryList, idx: int, chipW: float32): RectF =
  let (rowR, _, primaryR, _) = l.rowGeometry(idx)
  rectF(primaryR.x - 12 - chipW - 12 - VersionW, rowR.y, VersionW, RowHeight)

proc rowHint(l: LibraryList, idx: int, x, y: float32): string =
  ## What the pointer's row says about its status chip or version, when over either.
  if idx notin 0 ..< l.rows.len or not l.canMeasure: return ""
  let status = l.rows[idx].status
  let chipW = chipWidth(status, l.measure(status.text, font(DefaultFamily, 12'f32)).w)
  let pt = pointF(x, y)
  if chipW > 0 and l.chipRect(idx, chipW).contains(pt):
    return status.tooltip
  if l.versionRect(idx, chipW).contains(pt):
    return rowVersionTooltip(l.rows[idx])
  ""

proc keyboardHint(l: LibraryList, idx: int): string =
  ## Both of the row's tips, for a row chosen with the arrow keys.
  if idx notin 0 ..< l.rows.len: return ""
  result = l.rows[idx].status.tooltip
  if result.len > 0: result.add "\n"
  result.add rowVersionTooltip(l.rows[idx])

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

method hasKeyboardHint*(l: LibraryList): bool = l.selectedRow in 0 ..< l.rows.len

method clippedHint*(l: LibraryList, local: PointF, keyboard: bool
                   ): tuple[text: string, anchor: RectF] =
  if l.dragActive: return ("", RectF())
  if keyboard: return (l.keyboardHint(l.selectedRow), l.rowBounds(l.selectedRow))
  (l.rowHint(l.hitTestRow(local.x, local.y).idx, local.x, local.y), RectF())

method doResize*(l: LibraryList) =
  procCall doResize(Container(l))
  if l.showAllBtn != nil:
    l.showAllBtn.setBounds((l.width - 120) / 2, l.height / 2 + 4, 120, 34)
  l.syncScrollbar()

method doMouseMove*(l: LibraryList, shift: ShiftState, x, y: float32) =
  if l.dragActive and l.dragFromIdx in 0 ..< l.rows.len:
    # Auto-scroll gently near top/bottom while dragging
    if l.vScroll != nil and l.vScroll.visible and l.vScroll.canScroll:
      if y < 24'f32:
        l.vScroll.scrollBy(scWheel, -RowHeight * 0.4'f32)
      elif y > l.height - 24'f32:
        l.vScroll.scrollBy(scWheel, RowHeight * 0.4'f32)
    var target = clamp(int(floor((y - 1 + l.scrollY) / RowHeight)), 0, l.rows.high)
    target = dragTarget(l.rows, l.dragFromIdx, target)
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
  if l.vScroll != nil and l.vScroll.visible and l.vScroll.canScroll:
    l.vScroll.scrollBy(scWheel, -dy * RowHeight * 1.5'f32)
    handled = true

method doMouseDown*(l: LibraryList, button: MouseButton, shift: ShiftState, x, y: float32) =
  if button == mbLeft:
    setFocus(l)
    let (idx, part) = l.hitTestRow(x, y)
    if idx != l.selectedRow:
      l.selectedRow = idx
      l.invalidate()
    l.pressedId = if idx in 0 ..< l.rows.len: l.rows[idx].app.id else: ""
    l.pressedPart = part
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
    l.cancelPress()
    if fromIdx != toIdx and fromIdx in 0 ..< l.rows.len and toIdx in 0 ..< l.rows.len and
        l.onReorder != nil:
      l.onReorder(l.rows[fromIdx].app.id, l.rows[toIdx].app.id)
    procCall doMouseUp(Container(l), button, shift, x, y)
    return
  if button == mbLeft:
    let (idx, part) = l.hitTestRow(x, y)
    let pressed = idx in 0 ..< l.rows.len and part == l.pressedPart and
      l.rows[idx].app.id == l.pressedId
    l.cancelPress()
    if pressed and l.isEnabled:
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

method captureLost*(l: LibraryList) =
  l.cancelPress()
  procCall captureLost(Container(l))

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
  elif key == keyF10 and ssShift in shift:
    if l.selectedRow in 0 ..< l.rows.len and l.onOverflowClick != nil:
      let (_, _, _, overflowR) = l.rowGeometry(l.selectedRow)
      let formPt = l.clientToForm(pointF(overflowR.right, overflowR.bottom + 2))
      l.onOverflowClick(l.rows[l.selectedRow], formPt.x, formPt.y)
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
    let messageRect = if l.showAllBtn.visible: inner.offset(0, -20) else: inner
    c.textRect(l.emptyMessage, font(DefaultFamily, 14'f32), messageRect, at.muted, taCenter, vaCenter)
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
    template row: untyped = l.rows[idx]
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
    let chipW = chipWidth(row.status, c.measureText(chipTxt, chipFont).w)
    let chipH = 24'f32
    let chipR = rectF(primaryR.x - 12 - chipW, rowR.y + floor((RowHeight - chipH) / 2),
                      chipW, chipH)
    c.fillRoundRect(chipR, ChipRadius, chipBg)
    c.textRect(chipTxt, chipFont, chipR.inflate(-6, 0), chipFg, taCenter, vaCenter)

    # Installed version
    let verTxt = rowVersionText(row)
    let verR = l.versionRect(idx, chipW)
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

    let subText = rowSubtitle(row.app)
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
