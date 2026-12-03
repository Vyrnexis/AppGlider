## AppGlider Settings page (Phase 3).
## Left secondary navigation (General, Updates, Catalogs, Storage, About) paired
## with immediate-apply setting panels and a custom-painted Space Used chart.

import std/[algorithm, math, options, strutils]
import nimvcl
import ../version
import ../core/preferences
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
  RowPadY = 12'f32
  FieldH = 32'f32
  SideBtnW = 86'f32
  Gap = 8'f32
  HeaderNoteW = 240'f32

  SectionNames = ["General", "Updates", "Catalogs", "Storage", "About"]
  ThemeItems = @["System", "Light", "Dark"]
  AccentItems = @["Blue", "Green", "Amber", "Teal"]
  GitHubUrl = "https://github.com/Vyrnexis/AppGlider"
  IssuesUrl = GitHubUrl & "/issues"
  WebsiteUrl = "https://appglider.org/"
  AboutText = "A home for your Linux AppImages.\nWritten in Nim with nimvcl."
  LicenceText = "Free software under GPL-3.0-or-later, with no warranty."
  SpaceHint = "Each app keeps one earlier version for roll back; updating replaces it."

type
  SpaceEntry* = object
    name*: string
    activeBytes*, prevBytes*: int64

  CommandKind* = enum
    ckBefore, ckAfter

  CommandResult* = object
    problem*: string  ## why the command was refused, "" when accepted
    text*: string     ## the command as saved
    changed*: bool

  SettingsState* = object
    themeName*, accentName*: string
    closeToTray*, trayAvailable*, autostart*, notifyUpdates*: bool
    checkIntervalHours*: int
    beforeCommand*, afterCommand*: string
    installFolder*: string
    folderWarning*: string
    moveFrom*: string  ## folder AppGlider runs from when it can be moved, else ""
    spaceEntries*: seq[SpaceEntry]
    freeBytes*: Option[int64]
    aboutHint*: string

  SettingsCallbacks* = object
    onThemeChanged*: proc (themeName, accentName: string)
    onCloseToTrayChanged*: proc (on: bool)
    onAutostartChanged*: proc (on: bool): string  ## returns "" or the problem
    onNotifyUpdatesChanged*: proc (on: bool)
    onCheckIntervalChanged*: proc (hours: int)
    onApplyCommand*: proc (kind: CommandKind, text: string): CommandResult
    onImportCatalog*: proc ()
    onImportFromAddress*: proc ()
    onExportCatalog*: proc ()
    onExampleCatalog*: proc ()
    onFetchMissingIcons*: proc ()
    onChooseInstallFolder*: proc ()
    onApplyInstallFolder*: proc (text: string): string  ## returns "" or the problem
    onMoveSelf*: proc ()
    onCheckSelfUpdate*: proc ()
    onOpenUrl*: proc (url: string)

  CommandField = object
    titleLbl, hintLbl, statusLbl: Label
    edit: Edit
    applyBtn: Button
    loaded: string  ## the saved command last shown
    isError: bool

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
    freeBytes: Option[int64]

  SettingsPageView* = ref object of Panel
    callbacks*: SettingsCallbacks
    appTheme: AppTheme
    loading: bool
    activeSection: int

    titleLbl, savedNoteLbl: Label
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
    autostartTitleLbl, autostartHintLbl, autostartErrorLbl: Label
    autostartSwitch: ToggleSwitch

    # Section 1: Updates
    updatesCard: SettingsCard
    updatesHeading: Label
    notifyTitleLbl, notifyHintLbl: Label
    notifySwitch: ToggleSwitch
    intervalTitleLbl, intervalHintLbl: Label
    intervalBox: ComboBox
    commandsCard: SettingsCard
    commandsHeading, commandsIntroLbl: Label
    commands: array[CommandKind, CommandField]

    # Section 2: Catalogs
    catalogsCard: SettingsCard
    catalogsHeading: Label
    importTitleLbl, importHintLbl: Label
    importBtn: Button
    addressTitleLbl, addressHintLbl: Label
    addressBtn: Button
    exportTitleLbl, exportHintLbl: Label
    exportBtn: Button
    exampleTitleLbl, exampleHintLbl: Label
    exampleBtn: Button
    fetchIconsTitleLbl, fetchIconsHintLbl: Label
    fetchIconsBtn: Button
    catalogNoteLbl: Label
    catalogNoteIsError: bool

    # Section 3: Storage
    storageFolderCard: SettingsCard
    storageHeading: Label
    folderTitleLbl, folderHintLbl: Label
    folderEdit: Edit
    chooseFolderBtn, applyFolderBtn: Button
    folderNoteLbl, folderErrorLbl, folderWarningLbl: Label
    loadedFolder: string
    moveTitleLbl, moveHintLbl: Label
    moveBtn: Button
    canMove: bool
    spacePanel: SpaceUsedPanel

    # Section 4: About
    aboutCard: SettingsCard
    aboutHeading: Label
    aboutVersionLbl, aboutHintLbl: Label
    checkSelfBtn: Button
    aboutTextLbl, licenceLbl: Label
    githubBtn, issuesBtn, websiteBtn: Button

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
  SpaceFooterH = 38'f32

proc computeSpaceHeight(p: SpaceUsedPanel): float32 =
  var h = CardPad + SpaceHeaderH + 12'f32 + SpaceSummaryBarH + 10'f32 +
          SpaceLegendH + 16'f32
  if p.entries.len == 0:
    h += 28'f32
  else:
    h += float32(p.entries.len) * SpaceRowH
  h + SpaceFooterH + CardPad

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
  c.textRect("SPACE USED", headFont, rectF(CardPad, y, innerW * 0.35'f32, SpaceHeaderH),
             at.muted, taLeft, vaCenter)
  var totalText = formatBytes(grandTotal)
  if p.freeBytes.isSome:
    totalText.add " · " & formatBytes(p.freeBytes.get) & " free"
  c.textRect(totalText, totalFont,
             rectF(CardPad + innerW * 0.35'f32, y, innerW * 0.65'f32, SpaceHeaderH),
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
    c.textRect("No apps installed yet.", emptyFont,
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

  c.textRect(SpaceHint, font(DefaultFamily, 12'f32),
             rectF(CardPad, r.h - CardPad - SpaceFooterH + 6'f32, innerW,
                   SpaceFooterH - 6'f32),
             at.faint, taLeft, vaTop, wrap = true)

  procCall paint(Control(p), c)

proc newSpaceUsedPanel(parent: Container): SpaceUsedPanel =
  new result
  result.initControl(parent)
  result.setBounds(0, 0, 300, 140)
  result.placeControl(parent, 0, 0, 300, 140)

# ------------------------------------------------------------------- layout

proc placeText(l: Label, x, y, w: float32): float32 =
  ## Places a wrapping label and returns its height. Before the window can
  ## measure text, a generous estimate is used.
  let size = if l.font.size > 0: l.font.size else: 13'f32
  var lines = 0
  for part in l.caption.split('\n'):
    lines += max(1, int(ceil(float32(part.len) * size * 0.52'f32 / w)))
  l.setBounds(x, y, w, ceil(float32(lines) * size * 1.4'f32))
  result = ceil(l.preferredSize.h)
  l.setBounds(x, y, w, result)

proc layoutSettingRow(titleLbl, hintLbl: Label, ctrl: Control,
                      ctrlW, ctrlH, innerW, y: float32): float32 =
  ## Positions a setting row (bold label + wrapping hint on the left, control on
  ## the right, stacking when narrow) and returns the next Y coordinate.
  let stack = innerW < ctrlW + 170'f32
  let textW = if stack: innerW else: max(innerW - ctrlW - 14'f32, 100'f32)
  titleLbl.setBounds(CardPad, y + RowPadY, textW, 18'f32)
  let hintH = placeText(hintLbl, CardPad, y + RowPadY + 20'f32, textW)
  let textH = 20'f32 + hintH
  if stack:
    let cy = y + RowPadY + textH + 8'f32
    ctrl.setBounds(CardPad, cy, min(ctrlW, innerW), ctrlH)
    result = cy + ctrlH + RowPadY
  else:
    let rowH = max(max(textH, 40'f32), ctrlH)
    ctrl.setBounds(CardPad + innerW - ctrlW, y + RowPadY + (rowH - ctrlH) / 2'f32,
                   ctrlW, ctrlH)
    result = y + RowPadY + rowH + RowPadY

proc layoutNote(l: Label, innerW, y: float32): float32 =
  ## An optional full-width message; takes no room while empty.
  l.visible = l.caption.len > 0
  if not l.visible: return y
  y + placeText(l, CardPad, y, innerW) + 8'f32

proc divide(card: SettingsCard, y: var float32) =
  card.dividerYs.add y
  y += 1'f32

proc startCard(card: SettingsCard, heading: Label, innerW: float32): float32 =
  card.dividerYs.setLen(0)
  heading.setBounds(CardPad, CardPad, innerW, 18'f32)
  CardPad + 24'f32

proc relayoutContent(v: SettingsPageView) =
  if v.titleLbl == nil or v.aboutCard == nil or v.issuesBtn == nil: return
  let totalW = max(v.width, 400'f32)
  let totalH = max(v.height, 260'f32)

  # Page title and the note beside it
  let noteW = min(HeaderNoteW, max(totalW - PagePad * 2 - 120'f32, 0'f32))
  v.titleLbl.setBounds(PagePad, PagePad, totalW - PagePad * 2 - noteW, 28'f32)
  v.savedNoteLbl.setBounds(totalW - PagePad - noteW, PagePad, noteW, 28'f32)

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
  v.commandsCard.visible = v.activeSection == 1
  v.catalogsCard.visible = v.activeSection == 2
  v.storageFolderCard.visible = v.activeSection == 3
  v.spacePanel.visible = v.activeSection == 3
  v.aboutCard.visible = v.activeSection == 4

  var contentH = 0'f32

  case v.activeSection
  of 0:
    # General
    var y = startCard(v.generalCard, v.generalHeading, innerW)
    y = layoutSettingRow(v.themeTitleLbl, v.themeHintLbl, v.themeSeg,
                         198'f32, SegH, innerW, y)
    divide(v.generalCard, y)
    y = layoutSettingRow(v.accentTitleLbl, v.accentHintLbl, v.accentSeg,
                         224'f32, SegH, innerW, y)
    divide(v.generalCard, y)
    y = layoutSettingRow(v.trayTitleLbl, v.trayHintLbl, v.traySwitch,
                         SwitchTrackW, SwitchTrackH + 4'f32, innerW, y)
    divide(v.generalCard, y)
    y = layoutSettingRow(v.autostartTitleLbl, v.autostartHintLbl, v.autostartSwitch,
                         SwitchTrackW, SwitchTrackH + 4'f32, innerW, y)
    y = layoutNote(v.autostartErrorLbl, innerW, y)
    y += 6'f32
    v.generalCard.setBounds(0, 0, cardW, y)
    contentH = y + PanelGap

  of 1:
    # Updates, then the install commands
    var y = startCard(v.updatesCard, v.updatesHeading, innerW)
    y = layoutSettingRow(v.notifyTitleLbl, v.notifyHintLbl, v.notifySwitch,
                         SwitchTrackW, SwitchTrackH + 4'f32, innerW, y)
    divide(v.updatesCard, y)
    y = layoutSettingRow(v.intervalTitleLbl, v.intervalHintLbl, v.intervalBox,
                         190'f32, FieldH, innerW, y)
    y += 6'f32
    v.updatesCard.setBounds(0, 0, cardW, y)

    let commandsY = y + PanelGap
    var cy = startCard(v.commandsCard, v.commandsHeading, innerW)
    cy += placeText(v.commandsIntroLbl, CardPad, cy, innerW)
    for kind in CommandKind:
      let f = v.commands[kind]
      if kind != CommandKind.low: divide(v.commandsCard, cy)
      cy += RowPadY
      f.titleLbl.setBounds(CardPad, cy, innerW, 18'f32)
      cy += 20'f32
      cy += placeText(f.hintLbl, CardPad, cy, innerW) + 8'f32
      f.edit.setBounds(CardPad, cy, max(innerW - SideBtnW - Gap, 80'f32), FieldH)
      f.applyBtn.setBounds(CardPad + innerW - SideBtnW, cy, SideBtnW, FieldH)
      cy += FieldH + 8'f32
      cy = layoutNote(f.statusLbl, innerW, cy)
      cy += 4'f32
    cy += 6'f32
    v.commandsCard.setBounds(0, commandsY, cardW, cy)
    contentH = commandsY + cy + PanelGap

  of 2:
    # Catalogs
    var y = startCard(v.catalogsCard, v.catalogsHeading, innerW)
    y = layoutSettingRow(v.exampleTitleLbl, v.exampleHintLbl, v.exampleBtn,
                         160'f32, BtnH, innerW, y)
    divide(v.catalogsCard, y)
    y = layoutSettingRow(v.importTitleLbl, v.importHintLbl, v.importBtn,
                         160'f32, BtnH, innerW, y)
    divide(v.catalogsCard, y)
    y = layoutSettingRow(v.addressTitleLbl, v.addressHintLbl, v.addressBtn,
                         160'f32, BtnH, innerW, y)
    divide(v.catalogsCard, y)
    y = layoutSettingRow(v.exportTitleLbl, v.exportHintLbl, v.exportBtn,
                         160'f32, BtnH, innerW, y)
    divide(v.catalogsCard, y)
    y = layoutSettingRow(v.fetchIconsTitleLbl, v.fetchIconsHintLbl, v.fetchIconsBtn,
                         160'f32, BtnH, innerW, y)
    y = layoutNote(v.catalogNoteLbl, innerW, y)
    y += 6'f32
    v.catalogsCard.setBounds(0, 0, cardW, y)
    contentH = y + PanelGap

  of 3:
    # Storage: install folder card + Space used custom-painted panel
    var y = startCard(v.storageFolderCard, v.storageHeading, innerW)
    y += RowPadY
    v.folderTitleLbl.setBounds(CardPad, y, innerW, 18'f32)
    y += 20'f32
    y += placeText(v.folderHintLbl, CardPad, y, innerW) + 8'f32
    let editW = max(innerW - (SideBtnW + Gap) * 2, 80'f32)
    v.folderEdit.setBounds(CardPad, y, editW, FieldH)
    v.chooseFolderBtn.setBounds(CardPad + editW + Gap, y, SideBtnW, FieldH)
    v.applyFolderBtn.setBounds(CardPad + editW + Gap * 2 + SideBtnW, y, SideBtnW, FieldH)
    y += FieldH + 8'f32
    y = layoutNote(v.folderErrorLbl, innerW, y)
    y = layoutNote(v.folderNoteLbl, innerW, y)
    y = layoutNote(v.folderWarningLbl, innerW, y)
    v.moveTitleLbl.visible = v.canMove
    v.moveHintLbl.visible = v.canMove
    v.moveBtn.visible = v.canMove
    if v.canMove:
      divide(v.storageFolderCard, y)
      y = layoutSettingRow(v.moveTitleLbl, v.moveHintLbl, v.moveBtn,
                           110'f32, BtnH, innerW, y)
    y += 6'f32
    v.storageFolderCard.setBounds(0, 0, cardW, y)

    let spaceY = y + PanelGap
    let spaceH = v.spacePanel.computeSpaceHeight()
    v.spacePanel.setBounds(0, spaceY, cardW, spaceH)
    contentH = spaceY + spaceH + PanelGap

  else:
    # About
    var y = startCard(v.aboutCard, v.aboutHeading, innerW)
    y = layoutSettingRow(v.aboutVersionLbl, v.aboutHintLbl, v.checkSelfBtn,
                         116'f32, BtnH, innerW, y)
    divide(v.aboutCard, y)
    y += RowPadY
    y += placeText(v.aboutTextLbl, CardPad, y, innerW) + 10'f32
    y += placeText(v.licenceLbl, CardPad, y, innerW) + 14'f32
    let linkW = min(145'f32, (innerW - Gap * 2) / 3'f32)
    v.websiteBtn.setBounds(CardPad, y, linkW, BtnH)
    v.githubBtn.setBounds(CardPad + linkW + Gap, y, linkW, BtnH)
    v.issuesBtn.setBounds(CardPad + (linkW + Gap) * 2, y, linkW, BtnH)
    y += BtnH + CardPad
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

proc styleText(l: Label, color: Color, size = 12'f32) =
  l.font = font(DefaultFamily, size)
  l.fontColor = color

proc styleNotes(v: SettingsPageView) =
  let at = v.appTheme
  styleText(v.autostartErrorLbl, at.danger)
  styleText(v.catalogNoteLbl, if v.catalogNoteIsError: at.danger else: at.muted)
  styleText(v.folderErrorLbl, at.danger)
  styleText(v.folderNoteLbl, at.muted)
  styleText(v.folderWarningLbl, at.warn)
  for kind in CommandKind:
    styleText(v.commands[kind].statusLbl,
              if v.commands[kind].isError: at.danger else: at.muted)

proc applyTheme*(v: SettingsPageView, at: AppTheme) =
  ## Applies `AppTheme` colours and typography to all Settings controls.
  v.appTheme = at
  v.color = at.bg
  v.contentScroll.color = at.bg

  v.titleLbl.font = font(DefaultFamily, 20'f32, {fsBold})
  v.titleLbl.fontColor = at.text

  styleText(v.savedNoteLbl, at.muted)

  v.navList.appTheme = at
  v.spacePanel.appTheme = at

  # General
  styleCard(v.generalCard, v.generalHeading, at)
  styleRowLabels(v.themeTitleLbl, v.themeHintLbl, at)
  styleRowLabels(v.accentTitleLbl, v.accentHintLbl, at)
  styleRowLabels(v.trayTitleLbl, v.trayHintLbl, at)
  v.themeSeg.font = font(DefaultFamily, 13'f32)
  v.accentSeg.font = font(DefaultFamily, 13'f32)
  styleRowLabels(v.autostartTitleLbl, v.autostartHintLbl, at)

  # Updates
  styleCard(v.updatesCard, v.updatesHeading, at)
  styleRowLabels(v.notifyTitleLbl, v.notifyHintLbl, at)
  styleRowLabels(v.intervalTitleLbl, v.intervalHintLbl, at)
  v.intervalBox.font = font(DefaultFamily, 13'f32)
  styleCard(v.commandsCard, v.commandsHeading, at)
  styleText(v.commandsIntroLbl, at.muted, 13'f32)
  for kind in CommandKind:
    let f = v.commands[kind]
    styleRowLabels(f.titleLbl, f.hintLbl, at)
    f.edit.font = font(DefaultFamily, 13'f32)
    styleNormalButton(f.applyBtn, at)

  # Catalogs
  styleCard(v.catalogsCard, v.catalogsHeading, at)
  styleRowLabels(v.importTitleLbl, v.importHintLbl, at)
  styleRowLabels(v.addressTitleLbl, v.addressHintLbl, at)
  styleRowLabels(v.exportTitleLbl, v.exportHintLbl, at)
  styleNormalButton(v.importBtn, at)
  styleNormalButton(v.addressBtn, at)
  styleNormalButton(v.exportBtn, at)
  styleRowLabels(v.exampleTitleLbl, v.exampleHintLbl, at)
  styleNormalButton(v.exampleBtn, at)
  styleRowLabels(v.fetchIconsTitleLbl, v.fetchIconsHintLbl, at)
  styleNormalButton(v.fetchIconsBtn, at)

  # Storage
  styleCard(v.storageFolderCard, v.storageHeading, at)
  styleRowLabels(v.folderTitleLbl, v.folderHintLbl, at)
  styleNormalButton(v.chooseFolderBtn, at)
  styleNormalButton(v.applyFolderBtn, at)
  styleRowLabels(v.moveTitleLbl, v.moveHintLbl, at)
  styleNormalButton(v.moveBtn, at)
  v.folderEdit.font = font(DefaultFamily, 13'f32)

  # About
  styleCard(v.aboutCard, v.aboutHeading, at)
  styleRowLabels(v.aboutVersionLbl, v.aboutHintLbl, at)
  styleNormalButton(v.checkSelfBtn, at)
  styleText(v.aboutTextLbl, at.text, 13'f32)
  styleText(v.licenceLbl, at.faint)
  styleNormalButton(v.websiteBtn, at)
  styleNormalButton(v.githubBtn, at)
  styleNormalButton(v.issuesBtn, at)
  v.styleNotes()
  v.relayoutContent()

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
  for wanted in [hours, DefaultCheckHours]:
    for i, choice in CheckIntervals:
      if choice.hours == wanted: return i
  0

proc refreshNotes(v: SettingsPageView) =
  v.styleNotes()
  v.relayoutContent()
  v.invalidate()

proc showCatalogNote*(v: SettingsPageView, message: string, isError = false) =
  ## Reports the result of an import or export inside the Catalogs panel.
  v.catalogNoteLbl.caption = message
  v.catalogNoteIsError = isError
  v.refreshNotes()

proc folderText*(v: SettingsPageView): string = v.folderEdit.text

proc loadSettings*(v: SettingsPageView, s: SettingsState) =
  ## Populates all Settings controls without firing change callbacks. Text the
  ## user typed but has not saved is kept while the saved value stays the same.
  v.loading = true
  defer: v.loading = false

  v.themeSeg.itemIndex = themeIndexFor(s.themeName)
  v.accentSeg.itemIndex = accentIndexFor(s.accentName)
  v.traySwitch.checked = s.closeToTray
  v.traySwitch.enabled = s.trayAvailable
  v.trayHintLbl.caption =
    if s.trayAvailable: "Keep AppGlider running in the system tray when closed."
    else: "No system tray is available on this desktop."
  v.autostartSwitch.checked = s.autostart

  v.notifySwitch.checked = s.notifyUpdates
  v.intervalBox.itemIndex = intervalIndexFor(s.checkIntervalHours)

  for kind in CommandKind:
    let saved = if kind == ckBefore: s.beforeCommand else: s.afterCommand
    if saved != v.commands[kind].loaded:
      v.commands[kind].loaded = saved
      v.commands[kind].edit.text = saved

  if s.installFolder != v.loadedFolder:
    v.loadedFolder = s.installFolder
    v.folderEdit.text = s.installFolder
    v.folderErrorLbl.caption = ""
  v.folderWarningLbl.caption = s.folderWarning
  v.canMove = s.moveFrom.len > 0
  v.moveHintLbl.caption =
    if v.canMove: "AppGlider runs from " & s.moveFrom & ". It restarts from here."
    else: ""

  var sortedEntries = s.spaceEntries
  sortedEntries.sort(proc (a, b: SpaceEntry): int =
    let ta = max(a.activeBytes, 0'i64) + max(a.prevBytes, 0'i64)
    let tb = max(b.activeBytes, 0'i64) + max(b.prevBytes, 0'i64)
    if ta != tb: cmp(tb, ta)
    else: cmpIgnoreCase(a.name, b.name))
  v.spacePanel.entries = sortedEntries
  v.spacePanel.freeBytes = s.freeBytes

  v.aboutVersionLbl.caption = "AppGlider " & appVersion
  v.aboutHintLbl.caption =
    if s.aboutHint.strip().len > 0: s.aboutHint.strip()
    else: "Not checked yet"

  v.refreshNotes()
  v.spacePanel.invalidate()

# ------------------------------------------------------------- construction

proc emitThemeChanged(v: SettingsPageView) =
  if v.loading or v.callbacks.onThemeChanged == nil: return
  let tIdx = clamp(v.themeSeg.itemIndex, 0, ThemeItems.high)
  let aIdx = clamp(v.accentSeg.itemIndex, 0, AccentItems.high)
  v.callbacks.onThemeChanged(ThemeItems[tIdx], AccentItems[aIdx])

proc applyCommand(v: SettingsPageView, kind: CommandKind) =
  if v.loading or v.callbacks.onApplyCommand == nil: return
  let outcome = v.callbacks.onApplyCommand(kind, v.commands[kind].edit.text)
  if outcome.problem.len > 0:
    v.commands[kind].isError = true
    v.commands[kind].statusLbl.caption = outcome.problem
  else:
    v.commands[kind].loaded = outcome.text
    v.loading = true
    v.commands[kind].edit.text = outcome.text
    v.loading = false
    if outcome.changed:
      v.commands[kind].statusLbl.caption = "Saved"
    elif v.commands[kind].isError:
      v.commands[kind].statusLbl.caption = ""
    v.commands[kind].isError = false
  v.refreshNotes()

proc applyFolder(v: SettingsPageView): bool =
  ## Saves the typed install folder; false when it was refused.
  if v.loading or v.callbacks.onApplyInstallFolder == nil: return false
  let previous = v.loadedFolder
  let problem = v.callbacks.onApplyInstallFolder(v.folderEdit.text)
  v.folderErrorLbl.caption = problem
  if problem.len > 0:
    v.folderNoteLbl.caption = ""
  else:
    v.folderEdit.text = v.loadedFolder
    if v.loadedFolder != previous:
      v.folderNoteLbl.caption = "Applies to apps you install next."
  v.refreshNotes()
  problem.len == 0

proc setFolderText*(v: SettingsPageView, folder: string) =
  ## Enters a folder picked with Browse and applies it.
  v.folderEdit.text = folder
  discard v.applyFolder()

proc newCommandField(v: SettingsPageView, kind: CommandKind,
                     title, hint, placeholder: string) =
  v.commands[kind] = CommandField(
    titleLbl: newLabel(v.commandsCard, title, 0, 0, 180, 18),
    hintLbl: newLabel(v.commandsCard, hint, 0, 0, 240, 16),
    edit: newEdit(v.commandsCard, "", 0, 0, 200, FieldH),
    applyBtn: newButton(v.commandsCard, "Apply", 0, 0, SideBtnW, FieldH),
    statusLbl: newLabel(v.commandsCard, "", 0, 0, 240, 16),
  )
  v.commands[kind].hintLbl.wordWrap = true
  v.commands[kind].statusLbl.wordWrap = true
  v.commands[kind].edit.placeholder = placeholder
  let view = v
  v.commands[kind].edit.onExit = proc (_: Control) =
    view.applyCommand(kind)
  v.commands[kind].edit.onKeyDown = proc (_: Control, key: var Key, shift: ShiftState) =
    if key == keyEnter:
      key = Key(0)
      view.applyCommand(kind)
  v.commands[kind].applyBtn.onClick = proc (_: Control) =
    view.applyCommand(kind)

proc initSettingsPageView*(v: SettingsPageView, owner: Component = nil) =
  v.initPanel(owner)
  v.borderStyle = pbNone

  v.titleLbl = newLabel(v, "Settings", 0, 0, 200, 28)
  v.titleLbl.layout = vaCenter
  v.savedNoteLbl = newLabel(v, "✓ Changes save automatically", 0, 0, HeaderNoteW, 28)
  v.savedNoteLbl.layout = vaCenter
  v.savedNoteLbl.alignment = taRight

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

  v.autostartTitleLbl = newLabel(v.generalCard, "Start with my desktop", 0, 0, 180, 18)
  v.autostartHintLbl = newLabel(v.generalCard, "Opens in the tray when you log in", 0, 0, 260, 16)
  v.autostartSwitch = newToggleSwitch(v.generalCard, "", false, 0, 0, SwitchTrackW, SwitchTrackH + 4)
  v.autostartErrorLbl = newLabel(v.generalCard, "", 0, 0, 240, 16)

  # Section 1: Updates
  v.updatesCard = newSettingsCard(v.contentScroll)
  v.updatesHeading = newLabel(v.updatesCard, "UPDATES", 0, 0, 180, 18)
  v.notifyTitleLbl = newLabel(v.updatesCard, "Desktop notifications", 0, 0, 180, 18)
  v.notifyHintLbl = newLabel(v.updatesCard, "Notify when app updates are ready to install.", 0, 0, 260, 16)
  v.notifySwitch = newToggleSwitch(v.updatesCard, "", false, 0, 0, SwitchTrackW, SwitchTrackH + 4)

  v.intervalTitleLbl = newLabel(v.updatesCard, "Check interval", 0, 0, 180, 18)
  v.intervalHintLbl = newLabel(v.updatesCard, "How often to check GitHub for new releases.", 0, 0, 240, 16)
  v.intervalBox = newComboBox(v.updatesCard, csDropDownList, 0, 0, 190, FieldH)
  var labels: seq[string]
  for choice in CheckIntervals: labels.add choice.label
  v.intervalBox.items = labels

  v.commandsCard = newSettingsCard(v.contentScroll)
  v.commandsHeading = newLabel(v.commandsCard, "INSTALL COMMANDS", 0, 0, 180, 18)
  v.commandsIntroLbl = newLabel(v.commandsCard,
    "Advanced: run your own programs on each install.", 0, 0, 240, 16)
  v.newCommandField(ckBefore, "Before install",
    "Runs before each install; {file} is the download. A failure stops the install.",
    "clamscan --no-summary {file}")
  v.newCommandField(ckAfter, "After install",
    "Runs after each install. A failure only shows a warning.",
    "sh -c 'notify-send \"Installed $APPGLIDER_APP\"'")

  # Section 2: Catalogs
  v.catalogsCard = newSettingsCard(v.contentScroll)
  v.catalogsHeading = newLabel(v.catalogsCard, "CATALOGS", 0, 0, 180, 18)
  v.importTitleLbl = newLabel(v.catalogsCard, "Import catalog", 0, 0, 180, 18)
  v.importHintLbl = newLabel(v.catalogsCard, "Add apps from a local .toml catalog file.", 0, 0, 240, 16)
  v.importBtn = newButton(v.catalogsCard, "Import file…", 0, 0, 160, BtnH)

  v.addressTitleLbl = newLabel(v.catalogsCard, "Import from address", 0, 0, 180, 18)
  v.addressHintLbl = newLabel(v.catalogsCard, "Fetch a .toml catalog from a GitHub link.", 0, 0, 240, 16)
  v.addressBtn = newButton(v.catalogsCard, "Import from link…", 0, 0, 160, BtnH)

  v.exportTitleLbl = newLabel(v.catalogsCard, "Export catalog", 0, 0, 180, 18)
  v.exportHintLbl = newLabel(v.catalogsCard, "Save your library as a .toml catalog file.", 0, 0, 240, 16)
  v.exportBtn = newButton(v.catalogsCard, "Export catalog…", 0, 0, 160, BtnH)

  v.exampleTitleLbl = newLabel(v.catalogsCard, "Add example catalog", 0, 0, 180, 18)
  v.exampleHintLbl = newLabel(v.catalogsCard, "The ArtCraft apps and SolidCraft.", 0, 0, 240, 16)
  v.exampleBtn = newButton(v.catalogsCard, "Add example", 0, 0, 160, BtnH)

  v.fetchIconsTitleLbl = newLabel(v.catalogsCard, "Fetch missing icons", 0, 0, 180, 18)
  v.fetchIconsHintLbl = newLabel(v.catalogsCard,
    "Look up icons on GitHub for apps still using the default icon.", 0, 0, 240, 16)
  v.fetchIconsBtn = newButton(v.catalogsCard, "Fetch icons", 0, 0, 160, BtnH)
  v.catalogNoteLbl = newLabel(v.catalogsCard, "", 0, 0, 240, 16)

  # Section 3: Storage
  v.storageFolderCard = newSettingsCard(v.contentScroll)
  v.storageHeading = newLabel(v.storageFolderCard, "STORAGE", 0, 0, 180, 18)
  v.folderTitleLbl = newLabel(v.storageFolderCard, "Install folder", 0, 0, 180, 18)
  v.folderHintLbl = newLabel(v.storageFolderCard,
    "Existing applications stay in their current folders.", 0, 0, 240, 16)
  v.folderEdit = newEdit(v.storageFolderCard, "", 0, 0, 200, FieldH)
  v.chooseFolderBtn = newButton(v.storageFolderCard, "Browse…", 0, 0, SideBtnW, FieldH)
  v.applyFolderBtn = newButton(v.storageFolderCard, "Apply", 0, 0, SideBtnW, FieldH)
  v.folderErrorLbl = newLabel(v.storageFolderCard, "", 0, 0, 240, 16)
  v.folderNoteLbl = newLabel(v.storageFolderCard, "", 0, 0, 240, 16)
  v.folderWarningLbl = newLabel(v.storageFolderCard, "", 0, 0, 240, 16)
  v.moveTitleLbl = newLabel(v.storageFolderCard, "Move AppGlider here", 0, 0, 180, 18)
  v.moveHintLbl = newLabel(v.storageFolderCard, "", 0, 0, 240, 16)
  v.moveBtn = newButton(v.storageFolderCard, "Move here", 0, 0, 110, BtnH)
  v.spacePanel = newSpaceUsedPanel(v.contentScroll)

  # Section 4: About
  v.aboutCard = newSettingsCard(v.contentScroll)
  v.aboutHeading = newLabel(v.aboutCard, "ABOUT", 0, 0, 180, 18)
  v.aboutVersionLbl = newLabel(v.aboutCard, "AppGlider " & appVersion, 0, 0, 200, 18)
  v.aboutHintLbl = newLabel(v.aboutCard, "Not checked yet", 0, 0, 240, 16)
  v.checkSelfBtn = newButton(v.aboutCard, "Check now", 0, 0, 116, BtnH)
  v.aboutTextLbl = newLabel(v.aboutCard, AboutText, 0, 0, 240, 32)
  v.licenceLbl = newLabel(v.aboutCard, LicenceText, 0, 0, 240, 16)
  v.websiteBtn = newButton(v.aboutCard, "Website", 0, 0, 145, BtnH)
  v.githubBtn = newButton(v.aboutCard, "View on GitHub", 0, 0, 145, BtnH)
  v.issuesBtn = newButton(v.aboutCard, "Report an issue", 0, 0, 145, BtnH)

  for l in [v.themeHintLbl, v.accentHintLbl, v.trayHintLbl, v.autostartHintLbl,
            v.autostartErrorLbl, v.notifyHintLbl, v.intervalHintLbl, v.commandsIntroLbl,
            v.exampleHintLbl, v.importHintLbl, v.addressHintLbl, v.exportHintLbl,
            v.fetchIconsHintLbl, v.catalogNoteLbl,
            v.folderHintLbl, v.folderErrorLbl, v.folderNoteLbl, v.folderWarningLbl,
            v.moveHintLbl, v.aboutHintLbl, v.aboutTextLbl, v.licenceLbl]:
    l.wordWrap = true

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

  v.intervalBox.onChange = proc(_: Control) =
    if not view.loading and view.callbacks.onCheckIntervalChanged != nil:
      let idx = clamp(view.intervalBox.itemIndex, 0, CheckIntervals.high)
      view.callbacks.onCheckIntervalChanged(CheckIntervals[idx].hours)

  v.autostartSwitch.onChange = proc(_: Control) =
    if view.loading or view.callbacks.onAutostartChanged == nil: return
    let on = view.autostartSwitch.checked
    let problem = view.callbacks.onAutostartChanged(on)
    if problem.len > 0:
      view.loading = true
      view.autostartSwitch.checked = not on
      view.loading = false
    view.autostartErrorLbl.caption = problem
    view.refreshNotes()

  v.importBtn.onClick = proc (_: Control) =
    if view.callbacks.onImportCatalog != nil:
      view.callbacks.onImportCatalog()

  v.addressBtn.onClick = proc (_: Control) =
    if view.callbacks.onImportFromAddress != nil:
      view.callbacks.onImportFromAddress()

  v.exportBtn.onClick = proc (_: Control) =
    if view.callbacks.onExportCatalog != nil:
      view.callbacks.onExportCatalog()

  v.exampleBtn.onClick = proc(_: Control) =
    if view.callbacks.onExampleCatalog != nil:
      view.callbacks.onExampleCatalog()

  v.fetchIconsBtn.onClick = proc(_: Control) =
    if view.callbacks.onFetchMissingIcons != nil:
      view.callbacks.onFetchMissingIcons()

  v.folderEdit.onExit = proc(_: Control) =
    discard view.applyFolder()

  v.folderEdit.onKeyDown = proc(_: Control, key: var Key, shift: ShiftState) =
    if key == keyEnter:
      key = Key(0)
      discard view.applyFolder()

  v.folderEdit.onChange = proc(_: Control) =
    # The confirmation was about the previous entry.
    if not view.loading and view.folderEdit.text != view.loadedFolder and
        view.folderNoteLbl.caption.len > 0:
      view.folderNoteLbl.caption = ""
      view.refreshNotes()

  v.applyFolderBtn.onClick = proc(_: Control) =
    discard view.applyFolder()

  v.moveBtn.onClick = proc(_: Control) =
    if view.applyFolder() and view.canMove and view.callbacks.onMoveSelf != nil:
      view.callbacks.onMoveSelf()

  v.websiteBtn.onClick = proc(_: Control) =
    if view.callbacks.onOpenUrl != nil:
      view.callbacks.onOpenUrl(WebsiteUrl)

  v.githubBtn.onClick = proc(_: Control) =
    if view.callbacks.onOpenUrl != nil:
      view.callbacks.onOpenUrl(GitHubUrl)

  v.issuesBtn.onClick = proc(_: Control) =
    if view.callbacks.onOpenUrl != nil:
      view.callbacks.onOpenUrl(IssuesUrl)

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
