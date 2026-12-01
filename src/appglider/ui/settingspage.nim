## AppGlider Settings page (Phase 3).
## Left secondary navigation (General, Updates, Catalogs, Storage, About) paired
## with immediate-apply setting panels and a custom-painted Space Used chart.

import std/[algorithm, math, strutils]
import nimvcl
import ../version
import ./[theme, tokens]

const
  PagePad = 22'f32
  NavWidth = 160'f32
  ColumnGap = 16'f32
  PanelGap = 16'f32
  CardPad = 18'f32
  CardRadius = 10'f32
  NavItemRadius = 8'f32
  NavItemH = 36'f32
  NavItemGap = 4'f32
  BtnH = 32'f32
  SegH = 32'f32
  ScrollbarReserve = 16'f32
  MaxPanelWidth = 720'f32

  SectionNames = ["General", "Updates", "Catalogs", "Storage", "About"]
  ThemeItems = @["System", "Light", "Dark"]
  AccentItems = @["Blue", "Green", "Amber", "Teal"]
  IntervalItems = @["Off", "1h", "6h", "24h"]
  IntervalHours = [0, 1, 6, 24]

type
  SpaceEntry* = object
    name*: string
    activeBytes*, prevBytes*: int64

  SettingsCallbacks* = object
    onThemeChanged*: proc (themeName, accentName: string)
    onCloseToTrayChanged*: proc (on: bool)
    onNotifyUpdatesChanged*: proc (on: bool)
    onCheckIntervalChanged*: proc (hours: int)
    onImportCatalog*: proc ()
    onExportCatalog*: proc ()
    onChooseInstallFolder*: proc ()
    onCheckSelfUpdate*: proc ()

  SettingsCard = ref object of Panel
    fillCol: Color
    borderCol: Color
    dividerYs: seq[float32]

  SettingsNavList = ref object of Control
    appTheme: AppTheme
    activeIdx: int
    hotIdx: int
    onSelect: proc (idx: int)

  SpaceUsedPanel = ref object of Control
    appTheme: AppTheme
    entries: seq[SpaceEntry]

  SettingsPageView* = ref object of Panel
    callbacks*: SettingsCallbacks
    appTheme: AppTheme
    loading: bool
    activeSection: int

    titleLbl: Label
    navList: SettingsNavList
    contentScroll: ScrollBox

    # Section 0: General
    generalCard: SettingsCard
    generalHeading: Label
    themeTitleLbl, themeHintLbl: Label
    themeSeg: SegmentedControl
    accentTitleLbl, accentHintLbl: Label
    accentSeg: SegmentedControl
    trayTitleLbl, trayHintLbl: Label
    traySwitch: ToggleSwitch

    # Section 1: Updates
    updatesCard: SettingsCard
    updatesHeading: Label
    notifyTitleLbl, notifyHintLbl: Label
    notifySwitch: ToggleSwitch
    intervalTitleLbl, intervalHintLbl: Label
    intervalSeg: SegmentedControl

    # Section 2: Catalogs
    catalogsCard: SettingsCard
    catalogsHeading: Label
    importTitleLbl, importHintLbl: Label
    importBtn: Button
    exportTitleLbl, exportHintLbl: Label
    exportBtn: Button

    # Section 3: Storage
    storageFolderCard: SettingsCard
    storageHeading: Label
    folderTitleLbl, folderHintLbl: Label
    chooseFolderBtn: Button
    spacePanel: SpaceUsedPanel

    # Section 4: About
    aboutCard: SettingsCard
    aboutHeading: Label
    aboutVersionLbl, aboutHintLbl: Label
    checkSelfBtn: Button

# ------------------------------------------------------------------ helpers

proc blendedBg(fgHex, bgHex: string, alpha: float): Color =
  parseColor(blend(fgHex, bgHex, alpha))

proc formatBytes(bytes: int64): string =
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

proc drawStripedAccentRect(c: Canvas, rect: RectF, at: AppTheme, radius = 3'f32) =
  ## Paints a kept-copy bar segment using diagonal accent stripes over a light
  ## accent tint, so it differs from solid accent by pattern as well as shade.
  if rect.w <= 0.5'f32 or rect.h <= 0.5'f32: return
  let baseCol = blendedBg(at.accentFill.toHex, at.tokens.surface, 0.22)
  let stripeCol = blendedBg(at.accentFill.toHex, at.tokens.surface, 0.78)
  c.fillRoundRect(rect, radius, baseCol)
  c.pushClip(rect)
  let step = 6'f32
  var x = rect.x - rect.h - 2'f32
  while x < rect.right + 2'f32:
    c.line(x, rect.bottom + 1'f32, x + rect.h + 2'f32, rect.y - 1'f32, stripeCol, 2'f32)
    x += step
  c.popClip()

proc drawSplitSpaceBar(c: Canvas, x, y, maxW, h: float32,
                       activeBytes, prevBytes, scaleMax: int64, at: AppTheme) =
  ## Draws a split active (solid accent) + kept-copy (striped accent) bar with
  ## no background track behind it.
  let total = max(activeBytes, 0'i64) + max(prevBytes, 0'i64)
  if total <= 0 or scaleMax <= 0 or maxW <= 0: return
  let barW = max(4'f32, maxW * float32(float(total) / float(scaleMax)))
  let radius = min(h / 2'f32, 4'f32)

  if activeBytes > 0 and prevBytes > 0:
    let gap = 2'f32
    let usable = max(barW - gap, 2'f32)
    let activeFrac = float(activeBytes) / float(total)
    let aw = clamp(usable * float32(activeFrac), 2'f32, max(usable - 2'f32, 2'f32))
    let pw = max(usable - aw, 2'f32)
    c.fillRoundRect(rectF(x, y, aw, h), radius, at.accentFill)
    drawStripedAccentRect(c, rectF(x + aw + gap, y, pw, h), at, radius)
  elif activeBytes > 0:
    c.fillRoundRect(rectF(x, y, barW, h), radius, at.accentFill)
  else:
    drawStripedAccentRect(c, rectF(x, y, barW, h), at, radius)

# ------------------------------------------------------------- SettingsCard

method paint*(p: SettingsCard, c: Canvas) =
  let r = p.clientRect
  c.fillRoundRect(r, CardRadius, p.fillCol)
  if p.borderCol.a > 0:
    c.strokeRoundRect(r, CardRadius, p.borderCol, 1'f32)
  for dy in p.dividerYs:
    c.fillRect(rectF(CardPad, dy, max(r.w - CardPad * 2, 0'f32), 1'f32), p.borderCol)
  procCall paint(Control(p), c)

proc newSettingsCard(parent: Container): SettingsCard =
  new result
  result.initPanel(parent)
  result.borderStyle = pbNone
  result.placeControl(parent, 0, 0, 300, 100)

# ---------------------------------------------------------- SettingsNavList

proc navRect(n: SettingsNavList, idx: int): RectF =
  rectF(0, float32(idx) * (NavItemH + NavItemGap), n.width, NavItemH)

proc hitNav(n: SettingsNavList, x, y: float32): int =
  let pt = pointF(x, y)
  for i in 0 ..< SectionNames.len:
    if n.navRect(i).contains(pt):
      return i
  -1

method canFocus*(n: SettingsNavList): bool = n.isVisible and n.isEnabled

method doMouseMove*(n: SettingsNavList, shift: ShiftState, x, y: float32) =
  let hit = n.hitNav(x, y)
  if hit != n.hotIdx:
    n.hotIdx = hit
    n.cursor = if hit >= 0: crHand else: crDefault
    n.invalidate()
  procCall doMouseMove(Control(n), shift, x, y)

method doMouseLeave*(n: SettingsNavList) =
  if n.hotIdx != -1:
    n.hotIdx = -1
    n.cursor = crDefault
    n.invalidate()
  procCall doMouseLeave(Control(n))

method doMouseUp*(n: SettingsNavList, button: MouseButton, shift: ShiftState,
                  x, y: float32) =
  if button == mbLeft:
    let hit = n.hitNav(x, y)
    if hit >= 0 and n.onSelect != nil:
      n.onSelect(hit)
  procCall doMouseUp(Control(n), button, shift, x, y)

method doKeyDown*(n: SettingsNavList, key: var Key, shift: ShiftState) =
  procCall doKeyDown(Control(n), key, shift)
  if shift * {ssCtrl, ssAlt, ssSuper} != {}: return
  var next = n.activeIdx
  case key
  of keyUp:
    key = Key(0)
    next = max(0, n.activeIdx - 1)
  of keyDown:
    key = Key(0)
    next = min(SectionNames.high, n.activeIdx + 1)
  of keyHome:
    key = Key(0)
    next = 0
  of keyEnd:
    key = Key(0)
    next = SectionNames.high
  else:
    return
  if next != n.activeIdx and n.onSelect != nil:
    n.onSelect(next)

method paint*(n: SettingsNavList, c: Canvas) =
  let at = n.appTheme
  let normalFont = font(DefaultFamily, 14'f32)
  let boldFont = font(DefaultFamily, 14'f32, {fsBold})
  for i, label in SectionNames:
    let ir = n.navRect(i)
    let active = i == n.activeIdx
    let hovered = i == n.hotIdx
    if active:
      let fill = blendedBg(at.accentFill.toHex, at.tokens.bg, 0.14)
      c.fillRoundRect(ir, NavItemRadius, fill)
    elif hovered:
      c.fillRoundRect(ir, NavItemRadius, at.surface2)
    let fg = if active: at.accentText else: at.text
    c.textRect(label, if active: boldFont else: normalFont,
               rectF(ir.x + 12'f32, ir.y, max(ir.w - 24'f32, 0'f32), ir.h),
               fg, taLeft, vaCenter)
    if active and n.focused:
      c.strokeRoundRect(ir, NavItemRadius, at.accentText, 2'f32)
  procCall paint(Control(n), c)

proc newSettingsNavList(parent: Container): SettingsNavList =
  new result
  result.initControl(parent)
  result.tabStop = true
  result.hotIdx = -1
  result.setBounds(0, 0, NavWidth,
                   float32(SectionNames.len) * (NavItemH + NavItemGap))
  result.placeControl(parent, 0, 0, NavWidth,
                      float32(SectionNames.len) * (NavItemH + NavItemGap))

# ----------------------------------------------------------- SpaceUsedPanel

const
  SpaceHeaderH = 22'f32
  SpaceSummaryBarH = 12'f32
  SpaceLegendH = 20'f32
  SpaceRowH = 40'f32

proc computeSpaceHeight(p: SpaceUsedPanel): float32 =
  var h = CardPad + SpaceHeaderH + 12'f32 + SpaceSummaryBarH + 10'f32 +
          SpaceLegendH + 16'f32
  if p.entries.len == 0:
    h += 28'f32
  else:
    h += float32(p.entries.len) * SpaceRowH
  h + CardPad

method paint*(p: SpaceUsedPanel, c: Canvas) =
  let at = p.appTheme
  let r = p.clientRect
  c.fillRoundRect(r, CardRadius, at.surface)
  c.strokeRoundRect(r, CardRadius, at.line, 1'f32)

  let innerW = max(r.w - CardPad * 2, 100'f32)
  var y = CardPad

  var totalActive = 0'i64
  var totalPrev = 0'i64
  var maxAppTotal = 0'i64
  for e in p.entries:
    let a = max(e.activeBytes, 0'i64)
    let pr = max(e.prevBytes, 0'i64)
    totalActive += a
    totalPrev += pr
    maxAppTotal = max(maxAppTotal, a + pr)
  let grandTotal = totalActive + totalPrev

  # Header: SPACE USED + total size
  let headFont = font(DefaultFamily, 13'f32, {fsBold})
  let totalFont = font(DefaultFamily, 14'f32, {fsBold})
  c.textRect("SPACE USED", headFont, rectF(CardPad, y, innerW * 0.55'f32, SpaceHeaderH),
             at.muted, taLeft, vaCenter)
  c.textRect(formatBytes(grandTotal), totalFont,
             rectF(CardPad + innerW * 0.55'f32, y, innerW * 0.45'f32, SpaceHeaderH),
             at.text, taRight, vaCenter)
  y += SpaceHeaderH + 12'f32

  # Summary split bar (no track behind bar)
  if grandTotal > 0:
    drawSplitSpaceBar(c, CardPad, y, innerW, SpaceSummaryBarH,
                      totalActive, totalPrev, grandTotal, at)
  y += SpaceSummaryBarH + 10'f32

  # Legend
  let legFont = font(DefaultFamily, 12'f32)
  let swatchSz = 10'f32
  let swatchY = y + (SpaceLegendH - swatchSz) / 2'f32
  c.fillRoundRect(rectF(CardPad, swatchY, swatchSz, swatchSz), 2'f32, at.accentFill)
  let inUseText = "In use · " & formatBytes(totalActive)
  let inUseW = ceil(c.measureText(inUseText, legFont).w) + 6'f32
  c.textRect(inUseText, legFont,
             rectF(CardPad + swatchSz + 6'f32, y, inUseW, SpaceLegendH),
             at.muted, taLeft, vaCenter)

  let secondX = CardPad + swatchSz + 6'f32 + inUseW + 14'f32
  if secondX + 80'f32 < r.w - CardPad:
    drawStripedAccentRect(c, rectF(secondX, swatchY, swatchSz, swatchSz), at, 2'f32)
    let keptText = "Kept for roll back · " & formatBytes(totalPrev)
    c.textRect(keptText, legFont,
               rectF(secondX + swatchSz + 6'f32, y,
                     max(r.w - CardPad - (secondX + swatchSz + 6'f32), 40'f32), SpaceLegendH),
               at.muted, taLeft, vaCenter)
  y += SpaceLegendH + 8'f32

  # Divider
  c.fillRect(rectF(CardPad, y, innerW, 1'f32), at.line)
  y += 10'f32

  # Per-app bars (largest first)
  if p.entries.len == 0:
    let emptyFont = font(DefaultFamily, 13'f32)
    c.textRect("No installed apps yet.", emptyFont,
               rectF(CardPad, y, innerW, 24'f32), at.faint, taLeft, vaCenter)
  else:
    let nameFont = font(DefaultFamily, 13'f32)
    let sizeFont = font(DefaultFamily, 12'f32)
    for e in p.entries:
      let a = max(e.activeBytes, 0'i64)
      let pr = max(e.prevBytes, 0'i64)
      let appTotal = a + pr
      let sizeText =
        if pr > 0: formatBytes(appTotal) & " (" & formatBytes(pr) & " kept)"
        else: formatBytes(appTotal)
      let sizeW = min(innerW * 0.55'f32, ceil(c.measureText(sizeText, sizeFont).w) + 8'f32)
      let nameW = max(innerW - sizeW - 8'f32, 60'f32)
      c.textRect(e.name, nameFont, rectF(CardPad, y, nameW, 18'f32),
                 at.text, taLeft, vaCenter)
      c.textRect(sizeText, sizeFont, rectF(CardPad + nameW + 8'f32, y, sizeW, 18'f32),
                 at.faint, taRight, vaCenter)
      if appTotal > 0 and maxAppTotal > 0:
        drawSplitSpaceBar(c, CardPad, y + 22'f32, innerW, 8'f32,
                          a, pr, maxAppTotal, at)
      y += SpaceRowH

  procCall paint(Control(p), c)

proc newSpaceUsedPanel(parent: Container): SpaceUsedPanel =
  new result
  result.initControl(parent)
  result.setBounds(0, 0, 300, 140)
  result.placeControl(parent, 0, 0, 300, 140)

# ------------------------------------------------------------------- layout

proc layoutSettingRow(titleLbl, hintLbl: Label, ctrl: Control,
                      ctrlW, ctrlH, innerW, y: float32): float32 =
  ## Positions a setting row (bold label + one-line hint on left, control on
  ## right, stacking gracefully when narrow) and returns the next Y coordinate.
  const rowPadY = 12'f32
  let stack = innerW < ctrlW + 170'f32
  if stack:
    titleLbl.setBounds(CardPad, y + rowPadY, innerW, 18'f32)
    hintLbl.setBounds(CardPad, y + rowPadY + 20'f32, innerW, 16'f32)
    ctrl.setBounds(CardPad, y + rowPadY + 42'f32, min(ctrlW, innerW), ctrlH)
    result = y + rowPadY + 42'f32 + ctrlH + rowPadY
  else:
    let textW = max(innerW - ctrlW - 14'f32, 100'f32)
    let rowH = max(40'f32, ctrlH)
    titleLbl.setBounds(CardPad, y + rowPadY, textW, 18'f32)
    hintLbl.setBounds(CardPad, y + rowPadY + 20'f32, textW, 16'f32)
    let cx = CardPad + innerW - ctrlW
    let cy = y + rowPadY + (rowH - ctrlH) / 2'f32
    ctrl.setBounds(cx, cy, ctrlW, ctrlH)
    result = y + rowPadY + rowH + rowPadY

proc relayoutContent(v: SettingsPageView) =
  if v.titleLbl == nil: return
  let totalW = max(v.width, 400'f32)
  let totalH = max(v.height, 260'f32)

  # Page title
  v.titleLbl.setBounds(PagePad, PagePad, totalW - PagePad * 2, 28'f32)

  let bodyTop = PagePad + 28'f32 + PanelGap
  let bodyH = max(totalH - bodyTop - PagePad, 120'f32)

  # Left secondary nav list
  let navH = float32(SectionNames.len) * (NavItemH + NavItemGap)
  v.navList.setBounds(PagePad, bodyTop, NavWidth, min(navH, bodyH))

  # Right scroll area
  let scrollX = PagePad + NavWidth + ColumnGap
  let scrollW = max(totalW - scrollX - PagePad, 240'f32)
  v.contentScroll.setBounds(scrollX, bodyTop, scrollW, bodyH)

  let cardW = min(max(scrollW - ScrollbarReserve, 220'f32), MaxPanelWidth)
  let innerW = max(cardW - CardPad * 2, 160'f32)

  # Visibility per active section
  v.generalCard.visible = v.activeSection == 0
  v.updatesCard.visible = v.activeSection == 1
  v.catalogsCard.visible = v.activeSection == 2
  v.storageFolderCard.visible = v.activeSection == 3
  v.spacePanel.visible = v.activeSection == 3
  v.aboutCard.visible = v.activeSection == 4

  var contentH = 0'f32

  case v.activeSection
  of 0:
    # General
    v.generalCard.dividerYs.setLen(0)
    var y = CardPad
    v.generalHeading.setBounds(CardPad, y, innerW, 18'f32)
    y += 18'f32 + 6'f32

    y = layoutSettingRow(v.themeTitleLbl, v.themeHintLbl, v.themeSeg,
                         198'f32, SegH, innerW, y)
    v.generalCard.dividerYs.add y
    y += 1'f32

    y = layoutSettingRow(v.accentTitleLbl, v.accentHintLbl, v.accentSeg,
                         224'f32, SegH, innerW, y)
    v.generalCard.dividerYs.add y
    y += 1'f32

    y = layoutSettingRow(v.trayTitleLbl, v.trayHintLbl, v.traySwitch,
                         SwitchTrackW, SwitchTrackH + 4'f32, innerW, y)
    y += 6'f32
    v.generalCard.setBounds(0, 0, cardW, y)
    contentH = y + PanelGap

  of 1:
    # Updates
    v.updatesCard.dividerYs.setLen(0)
    var y = CardPad
    v.updatesHeading.setBounds(CardPad, y, innerW, 18'f32)
    y += 18'f32 + 6'f32

    y = layoutSettingRow(v.notifyTitleLbl, v.notifyHintLbl, v.notifySwitch,
                         SwitchTrackW, SwitchTrackH + 4'f32, innerW, y)
    v.updatesCard.dividerYs.add y
    y += 1'f32

    y = layoutSettingRow(v.intervalTitleLbl, v.intervalHintLbl, v.intervalSeg,
                         196'f32, SegH, innerW, y)
    y += 6'f32
    v.updatesCard.setBounds(0, 0, cardW, y)
    contentH = y + PanelGap

  of 2:
    # Catalogs
    v.catalogsCard.dividerYs.setLen(0)
    var y = CardPad
    v.catalogsHeading.setBounds(CardPad, y, innerW, 18'f32)
    y += 18'f32 + 6'f32

    y = layoutSettingRow(v.importTitleLbl, v.importHintLbl, v.importBtn,
                         140'f32, BtnH, innerW, y)
    v.catalogsCard.dividerYs.add y
    y += 1'f32

    y = layoutSettingRow(v.exportTitleLbl, v.exportHintLbl, v.exportBtn,
                         140'f32, BtnH, innerW, y)
    y += 6'f32
    v.catalogsCard.setBounds(0, 0, cardW, y)
    contentH = y + PanelGap

  of 3:
    # Storage: Install folder card + Space used custom-painted panel
    v.storageFolderCard.dividerYs.setLen(0)
    var y = CardPad
    v.storageHeading.setBounds(CardPad, y, innerW, 18'f32)
    y += 18'f32 + 6'f32

    y = layoutSettingRow(v.folderTitleLbl, v.folderHintLbl, v.chooseFolderBtn,
                         138'f32, BtnH, innerW, y)
    y += 6'f32
    v.storageFolderCard.setBounds(0, 0, cardW, y)

    let spaceY = y + PanelGap
    let spaceH = v.spacePanel.computeSpaceHeight()
    v.spacePanel.setBounds(0, spaceY, cardW, spaceH)
    contentH = spaceY + spaceH + PanelGap

  else:
    # About
    v.aboutCard.dividerYs.setLen(0)
    var y = CardPad
    v.aboutHeading.setBounds(CardPad, y, innerW, 18'f32)
    y += 18'f32 + 6'f32

    y = layoutSettingRow(v.aboutVersionLbl, v.aboutHintLbl, v.checkSelfBtn,
                         116'f32, BtnH, innerW, y)
    y += 6'f32
    v.aboutCard.setBounds(0, 0, cardW, y)
    contentH = y + PanelGap

  v.contentScroll.setContentSize(cardW, contentH)

method doResize*(v: SettingsPageView) =
  procCall doResize(Panel(v))
  v.relayoutContent()

# ------------------------------------------------------------------ styling

proc styleCard(card: SettingsCard, heading: Label, at: AppTheme) =
  card.fillCol = at.surface
  card.borderCol = at.line
  card.color = at.surface
  heading.font = font(DefaultFamily, 13'f32, {fsBold})
  heading.fontColor = at.muted

proc styleRowLabels(titleLbl, hintLbl: Label, at: AppTheme) =
  titleLbl.font = font(DefaultFamily, 14'f32, {fsBold})
  titleLbl.fontColor = at.text
  hintLbl.font = font(DefaultFamily, 12'f32)
  hintLbl.fontColor = at.faint

proc styleNormalButton(b: Button, at: AppTheme) =
  b.color = at.surface2
  b.font = font(DefaultFamily, 13'f32)
  b.fontColor = at.text

proc applyTheme*(v: SettingsPageView, at: AppTheme) =
  ## Applies `AppTheme` colours and typography to all Settings controls.
  v.appTheme = at
  v.color = at.bg
  v.contentScroll.color = at.bg

  v.titleLbl.font = font(DefaultFamily, 20'f32, {fsBold})
  v.titleLbl.fontColor = at.text

  v.navList.appTheme = at
  v.spacePanel.appTheme = at

  # General
  styleCard(v.generalCard, v.generalHeading, at)
  styleRowLabels(v.themeTitleLbl, v.themeHintLbl, at)
  styleRowLabels(v.accentTitleLbl, v.accentHintLbl, at)
  styleRowLabels(v.trayTitleLbl, v.trayHintLbl, at)
  v.themeSeg.font = font(DefaultFamily, 13'f32)
  v.accentSeg.font = font(DefaultFamily, 13'f32)

  # Updates
  styleCard(v.updatesCard, v.updatesHeading, at)
  styleRowLabels(v.notifyTitleLbl, v.notifyHintLbl, at)
  styleRowLabels(v.intervalTitleLbl, v.intervalHintLbl, at)
  v.intervalSeg.font = font(DefaultFamily, 13'f32)

  # Catalogs
  styleCard(v.catalogsCard, v.catalogsHeading, at)
  styleRowLabels(v.importTitleLbl, v.importHintLbl, at)
  styleRowLabels(v.exportTitleLbl, v.exportHintLbl, at)
  styleNormalButton(v.importBtn, at)
  styleNormalButton(v.exportBtn, at)

  # Storage
  styleCard(v.storageFolderCard, v.storageHeading, at)
  styleRowLabels(v.folderTitleLbl, v.folderHintLbl, at)
  styleNormalButton(v.chooseFolderBtn, at)

  # About
  styleCard(v.aboutCard, v.aboutHeading, at)
  styleRowLabels(v.aboutVersionLbl, v.aboutHintLbl, at)
  styleNormalButton(v.checkSelfBtn, at)

  v.invalidate()

# ------------------------------------------------------------- public state

proc setSection*(v: SettingsPageView, idx: int) =
  ## Switches the active Settings section (0=General, 1=Updates, 2=Catalogs,
  ## 3=Storage, 4=About).
  let clamped = clamp(idx, 0, SectionNames.high)
  v.activeSection = clamped
  v.navList.activeIdx = clamped
  v.contentScroll.scrollTo(0, 0)
  v.relayoutContent()
  v.navList.invalidate()
  v.invalidate()

proc themeIndexFor(name: string): int =
  for i, item in ThemeItems:
    if cmpIgnoreCase(item, name.strip()) == 0:
      return i
  0

proc accentIndexFor(name: string): int =
  let trimmed = name.strip()
  if cmpIgnoreCase(trimmed, "Clay") == 0:
    return 2 # Amber
  for i, item in AccentItems:
    if cmpIgnoreCase(item, trimmed) == 0:
      return i
  0

proc intervalIndexFor(hours: int): int =
  if hours <= 0: 0
  elif hours <= 3: 1
  elif hours <= 12: 2
  else: 3

proc loadSettings*(v: SettingsPageView, themeName, accentName: string,
                   closeToTray, notifyUpdates: bool, checkIntervalHours: int,
                   installFolder: string, spaceEntries: seq[SpaceEntry],
                   aboutHint: string) =
  ## Populates all Settings controls without firing change callbacks.
  v.loading = true
  defer: v.loading = false

  v.themeSeg.itemIndex = themeIndexFor(themeName)
  v.accentSeg.itemIndex = accentIndexFor(accentName)
  v.traySwitch.checked = closeToTray

  v.notifySwitch.checked = notifyUpdates
  v.intervalSeg.itemIndex = intervalIndexFor(checkIntervalHours)

  v.folderHintLbl.caption =
    if installFolder.strip().len > 0: installFolder.strip()
    else: "Default Applications folder"

  var sortedEntries = spaceEntries
  sortedEntries.sort(proc (a, b: SpaceEntry): int =
    let ta = max(a.activeBytes, 0'i64) + max(a.prevBytes, 0'i64)
    let tb = max(b.activeBytes, 0'i64) + max(b.prevBytes, 0'i64)
    if ta != tb: cmp(tb, ta)
    else: cmpIgnoreCase(a.name, b.name))
  v.spacePanel.entries = sortedEntries

  v.aboutVersionLbl.caption = "AppGlider " & appVersion
  v.aboutHintLbl.caption =
    if aboutHint.strip().len > 0: aboutHint.strip()
    else: "Not checked yet"

  v.relayoutContent()
  v.spacePanel.invalidate()
  v.invalidate()

# ------------------------------------------------------------- construction

proc emitThemeChanged(v: SettingsPageView) =
  if v.loading or v.callbacks.onThemeChanged == nil: return
  let tIdx = clamp(v.themeSeg.itemIndex, 0, ThemeItems.high)
  let aIdx = clamp(v.accentSeg.itemIndex, 0, AccentItems.high)
  v.callbacks.onThemeChanged(ThemeItems[tIdx], AccentItems[aIdx])

proc initSettingsPageView*(v: SettingsPageView, owner: Component = nil) =
  v.initPanel(owner)
  v.borderStyle = pbNone

  v.titleLbl = newLabel(v, "Settings", 0, 0, 200, 28)
  v.titleLbl.layout = vaCenter

  v.navList = newSettingsNavList(v)

  v.contentScroll = newScrollBox(v, 0, 0, 300, 300)
  v.contentScroll.hScrollMode = sbmNever
  v.contentScroll.vScrollMode = sbmAuto
  v.contentScroll.autoContentSize = false

  # Section 0: General
  v.generalCard = newSettingsCard(v.contentScroll)
  v.generalHeading = newLabel(v.generalCard, "GENERAL", 0, 0, 180, 18)
  v.themeTitleLbl = newLabel(v.generalCard, "Theme", 0, 0, 140, 18)
  v.themeHintLbl = newLabel(v.generalCard, "Follow the desktop or pick Light or Dark.", 0, 0, 220, 16)
  v.themeSeg = newSegmentedControl(v.generalCard, ThemeItems, 0, 0, 0, 198, SegH)

  v.accentTitleLbl = newLabel(v.generalCard, "Accent", 0, 0, 140, 18)
  v.accentHintLbl = newLabel(v.generalCard, "Highlight colour for buttons and active items.", 0, 0, 220, 16)
  v.accentSeg = newSegmentedControl(v.generalCard, AccentItems, 0, 0, 0, 224, SegH)

  v.trayTitleLbl = newLabel(v.generalCard, "Close to tray", 0, 0, 160, 18)
  v.trayHintLbl = newLabel(v.generalCard, "Keep AppGlider running in the system tray when closed.", 0, 0, 260, 16)
  v.traySwitch = newToggleSwitch(v.generalCard, "", true, 0, 0, SwitchTrackW, SwitchTrackH + 4)

  # Section 1: Updates
  v.updatesCard = newSettingsCard(v.contentScroll)
  v.updatesHeading = newLabel(v.updatesCard, "UPDATES", 0, 0, 180, 18)
  v.notifyTitleLbl = newLabel(v.updatesCard, "Desktop notifications", 0, 0, 180, 18)
  v.notifyHintLbl = newLabel(v.updatesCard, "Notify when app updates are ready to install.", 0, 0, 260, 16)
  v.notifySwitch = newToggleSwitch(v.updatesCard, "", false, 0, 0, SwitchTrackW, SwitchTrackH + 4)

  v.intervalTitleLbl = newLabel(v.updatesCard, "Check interval", 0, 0, 180, 18)
  v.intervalHintLbl = newLabel(v.updatesCard, "How often to check GitHub for new releases.", 0, 0, 240, 16)
  v.intervalSeg = newSegmentedControl(v.updatesCard, IntervalItems, 2, 0, 0, 196, SegH)

  # Section 2: Catalogs
  v.catalogsCard = newSettingsCard(v.contentScroll)
  v.catalogsHeading = newLabel(v.catalogsCard, "CATALOGS", 0, 0, 180, 18)
  v.importTitleLbl = newLabel(v.catalogsCard, "Import catalog", 0, 0, 180, 18)
  v.importHintLbl = newLabel(v.catalogsCard, "Add apps from a .toml catalog file.", 0, 0, 240, 16)
  v.importBtn = newButton(v.catalogsCard, "Import .toml…", 0, 0, 140, BtnH)

  v.exportTitleLbl = newLabel(v.catalogsCard, "Export catalog", 0, 0, 180, 18)
  v.exportHintLbl = newLabel(v.catalogsCard, "Save your library as a .toml catalog file.", 0, 0, 240, 16)
  v.exportBtn = newButton(v.catalogsCard, "Export .toml…", 0, 0, 140, BtnH)

  # Section 3: Storage
  v.storageFolderCard = newSettingsCard(v.contentScroll)
  v.storageHeading = newLabel(v.storageFolderCard, "STORAGE", 0, 0, 180, 18)
  v.folderTitleLbl = newLabel(v.storageFolderCard, "Install folder", 0, 0, 180, 18)
  v.folderHintLbl = newLabel(v.storageFolderCard, "", 0, 0, 240, 16)
  v.chooseFolderBtn = newButton(v.storageFolderCard, "Choose folder…", 0, 0, 138, BtnH)
  v.spacePanel = newSpaceUsedPanel(v.contentScroll)

  # Section 4: About
  v.aboutCard = newSettingsCard(v.contentScroll)
  v.aboutHeading = newLabel(v.aboutCard, "ABOUT", 0, 0, 180, 18)
  v.aboutVersionLbl = newLabel(v.aboutCard, "AppGlider " & appVersion, 0, 0, 200, 18)
  v.aboutHintLbl = newLabel(v.aboutCard, "Not checked yet", 0, 0, 240, 16)
  v.checkSelfBtn = newButton(v.aboutCard, "Check now", 0, 0, 116, BtnH)

  # Wire immediate-apply callbacks
  let view = v
  v.navList.onSelect = proc (idx: int) =
    view.setSection(idx)

  v.themeSeg.onChange = proc (_: Control) =
    view.emitThemeChanged()

  v.accentSeg.onChange = proc (_: Control) =
    view.emitThemeChanged()

  v.traySwitch.onChange = proc (_: Control) =
    if not view.loading and view.callbacks.onCloseToTrayChanged != nil:
      view.callbacks.onCloseToTrayChanged(view.traySwitch.checked)

  v.notifySwitch.onChange = proc (_: Control) =
    if not view.loading and view.callbacks.onNotifyUpdatesChanged != nil:
      view.callbacks.onNotifyUpdatesChanged(view.notifySwitch.checked)

  v.intervalSeg.onChange = proc (_: Control) =
    if not view.loading and view.callbacks.onCheckIntervalChanged != nil:
      let idx = clamp(view.intervalSeg.itemIndex, 0, IntervalHours.high)
      view.callbacks.onCheckIntervalChanged(IntervalHours[idx])

  v.importBtn.onClick = proc (_: Control) =
    if view.callbacks.onImportCatalog != nil:
      view.callbacks.onImportCatalog()

  v.exportBtn.onClick = proc (_: Control) =
    if view.callbacks.onExportCatalog != nil:
      view.callbacks.onExportCatalog()

  v.chooseFolderBtn.onClick = proc (_: Control) =
    if view.callbacks.onChooseInstallFolder != nil:
      view.callbacks.onChooseInstallFolder()

  v.checkSelfBtn.onClick = proc (_: Control) =
    if view.callbacks.onCheckSelfUpdate != nil:
      view.callbacks.onCheckSelfUpdate()

  v.applyTheme(buildAppTheme("Dark", "Blue"))
  v.setSection(0)

proc newSettingsPageView*(parent: Container = nil): SettingsPageView {.discardable.} =
  new result
  result.initSettingsPageView(parent)
  result.placeControl(parent, 0, 0, -1, -1)
