## App details page.
## Displays an app's header, release notes (What's new), Versions, Preferences
## and danger-styled Manage panel, matching `docs/design.md`.

import std/[importutils, math, options, os, strutils]
import nimvcl
import ../core/catalog
import ../github/assets
import ../install/[launchoptions, library]
import ./[actionrules, appstatus, drawhelpers, linkrules, metrics, pagedetails, theme, tokens, viewlogic]

const
  PagePad* = 22'f32
  PanelGap* = 16'f32
  CardPad* = 16'f32
  HeaderIconSize* = 64'f32
  HeaderIconRadius* = 14'f32
  CollapsedNotesHeight* = 112'f32
  FadeOverlayHeight = 28'f32
  LinkMargin = 12'f32  ## kept around a link the page scrolls to
  SectionHeadingH = 20'f32
  RowDividerGap = 12'f32
  VersionCaptionW = 96'f32
  VersionLineH = 20'f32
  BadgeH = 18'f32
  BadgeGap = 8'f32

type
  AppPageCallbacks* = object
    onBack*: proc ()
    onLaunch*: proc (app: App)
    onPrimaryAction*: proc (app: App, mode: string)
    onSetChannel*: proc (app: App, includePrereleases: bool)
    onSetHold*: proc (app: App, held: bool)
    onSetPin*: proc (app: App, pinned: bool)
    onSetLaunchOptions*: proc (app: App, argsText, envText: string)
    onReplaceFile*: proc (app: App)
    onLinkRepo*: proc (app: App)
    onRollback*: proc (app: App)
    onForceClose*: proc (app: App)
    onUninstall*: proc (app: App)
    onRemoveFromLibrary*: proc (app: App)
    onForgetMissing*: proc (app: App)
    onOpenUrl*: proc (url: string)
    onFindIcon*: proc (app: App)
    onChooseIcon*: proc (app: App)
    onResetIcon*: proc (app: App)
    onCheckNow*: proc (app: App)
    onRepairShortcut*: proc (app: App)
    onChangeBuild*: proc (app: App)
    onRenameApp*: proc (app: App)

  ButtonVariant* = enum
    bvNormal
    bvAccent
    bvDanger

  LinkControl = ref object of ClickableControl
    appTheme: AppTheme
    mutedIdle: bool
    alwaysUnderline: bool

  AppButton* = ref object of Button
    appTheme*: AppTheme
    variant*: ButtonVariant

  VersionValue* = ref object of Control
    ## A version (or a short sentence about one) with its release badge.
    appTheme: AppTheme
    text, badge: string
    badgeAtEnd: bool  ## the badge sits at the right edge, else right after the text

  CardPanel = ref object of Container
    appTheme: AppTheme
    danger: bool
    dividers: seq[float32]

  NotesView = ref object of RichView
    ## Release notes. Its height is set by the page, so the wheel always scrolls the page.
    collapsed: bool  ## only the start is shown

  FadeOverlay* = ref object of Control
    appTheme: AppTheme

  HeaderCard = ref object of CardPanel
    item: RowItem
    iconImage: Image
    iconPathLoaded: string
    repoLink: LinkControl
    launchBtn: AppButton
    primaryBtn: AppButton
    primaryMode: string
    showLaunch: bool
    showPrimary: bool
    descLines: seq[string]

  AppPageView* = ref object of ScrollBox
    callbacks*: AppPageCallbacks
    appTheme*: AppTheme
    currentItem: RowItem
    hasApp: bool
    backLabel: string
    summary: ReleaseSummary
    details: VersionDetails
    rollback: RollbackLink
    notesExpanded: bool
    hasNotes: bool
    syncing: bool
    layoutDirty: bool
    lastLayoutW: float32
    removeKind: RemoveActionKind

    backLink: LinkControl
    headerCard: HeaderCard

    # Left column (hidden for manual apps)
    notesCard: CardPanel
    notesTitle: Label
    releaseValue: VersionValue
    releaseMetaLbl: Label
    releaseLink: LinkControl
    notesView: NotesView
    notesEmptyLbl: Label
    notesFade: FadeOverlay
    notesToggleLink: LinkControl

    versionsCard: CardPanel
    versionsTitle: Label
    installedKeyLbl, prevKeyLbl, stableKeyLbl, previewKeyLbl, checkedKeyLbl: Label
    installedVal, prevVal, stableVal, previewVal, checkedVal: VersionValue
    rollbackLink: LinkControl
    checkNowLink: LinkControl
    rollbackHintLbl, versionNoteLbl, missingNoteLbl: Label

    # Right column (full-width for manual apps)
    prefsCard: CardPanel
    prefsTitle: Label
    channelLbl, channelHint: Label
    channelSeg: SegmentedControl
    holdLbl, holdHint: Label
    holdSwitch: ToggleSwitch
    pinLbl, pinHint: Label
    pinSwitch: ToggleSwitch
    replaceLbl, replaceHint: Label
    replaceBtn: AppButton
    linkLbl, linkHint: Label
    linkBtn: AppButton
    iconLbl, iconHint: Label
    findIconBtn, chooseIconBtn, resetIconBtn: AppButton
    launchOptsLbl, launchOptsHint: Label
    argsLbl, envLbl: Label
    argsEdit, envEdit: Edit
    loadedArgs, loadedEnv: string  ## the saved launch options the edits were filled from
    saveOptsBtn: AppButton

    manageCard: CardPanel
    manageTitle: Label
    repairShortcutLbl, repairShortcutHint: Label
    repairShortcutBtn: AppButton
    changeBuildLbl, changeBuildHint: Label
    changeBuildBtn: AppButton
    renameLbl, renameHint: Label
    renameBtn: AppButton
    forceCloseLbl, forceCloseHint: Label
    forceCloseBtn: AppButton
    manualRollbackLbl, manualRollbackHint: Label
    manualRollbackBtn: AppButton
    removeLbl, removeHint: Label
    removeBtn: AppButton

method doMouseWheel*(r: NotesView, shift: ShiftState, dx, dy: float32,
                     handled: var bool) =
  procCall doMouseWheel(Control(r), shift, dx, dy, handled)

method canFocus*(r: NotesView): bool =
  ## Selecting a link scrolls to it, which would move the collapsed notes under their fade,
  ## so the keyboard gets the links once all notes are shown.
  not r.collapsed and procCall canFocus(RichView(r))

proc revealSelectedLink(r: NotesView) =
  ## Scrolls the page to the link chosen with the keyboard: the notes are shown at their full
  ## height, so nimvcl, which scrolls the notes themselves, leaves the page where it was.
  privateAccess(RichView)
  privateAccess(typeof(r.fSpans[0]))
  if not r.focusVisible or r.fLinkIndex >= r.fLinks.len: return
  var page = r.parent
  while page != nil and not (page of ScrollBox): page = page.parent
  if page == nil: return
  let link = r.fLinks[r.fLinkIndex]
  let top = r.fSpans[link.a].rect.y
  let box = ScrollBox(page)
  let notes = box.rectInAncestor(r)
  box.scrollIntoView(float64(box.scrollPos.x), box.scrollPosY + float64(notes.y + top - LinkMargin), 1.0,
                     float64(r.fSpans[link.b].rect.bottom - top + 2 * LinkMargin))

method doKeyDown*(r: NotesView, key: var Key, shift: ShiftState) =
  let pressed = key
  procCall doKeyDown(RichView(r), key, shift)
  if key != pressed: r.revealSelectedLink()

method revealControl*(v: AppPageView, d: Control) =
  # Notes can be taller than the page, so their link is what has to come into view.
  if d of NotesView: NotesView(d).revealSelectedLink()
  else: procCall revealControl(ScrollBox(v), d)

# --------------------------------------------------------- small draw helpers

proc measureTextW(c: Control, text: string, f: FontSpec): float32 =
  if text.len == 0: return 0'f32
  if c.canMeasure:
    ceil(c.measure(text, f).w)
  else:
    ceil(float32(text.len) * f.size * 0.56'f32)

proc measureTextH(c: Control, f: FontSpec): float32 =
  if c.canMeasure:
    ceil(c.measure("Ag", f).h)
  else:
    ceil(f.size * 1.35'f32)

proc wrappedHeight(c: Control, text: string, f: FontSpec, width: float32): float32 =
  ## The height `text` needs when wrapped between words at `width`.
  var lines = 0
  for paragraph in text.splitLines:
    inc lines
    var line = ""
    for word in paragraph.split(' '):
      let longer = if line.len == 0: word else: line & " " & word
      if measureTextW(c, longer, f) <= width:
        line = longer
        continue
      if line.len > 0: inc lines
      line = word
      # A word wider than the column, such as a path, runs over further lines.
      lines += int(measureTextW(c, word, f) / max(width, 1'f32))
  float32(lines) * (measureTextH(c, f) + 1'f32) + 2'f32

# ---------------------------------------------------------------- LinkControl

proc newLinkControl(parent: Container, caption = "", mutedIdle = false,
                    alwaysUnderline = false, fontSize = 13'f32): LinkControl =
  new result
  result.initControl(parent)
  result.caption = caption
  result.mutedIdle = mutedIdle
  result.alwaysUnderline = alwaysUnderline
  result.tabStop = true
  result.cursor = crHand
  result.font = font(DefaultFamily, fontSize)
  result.setBounds(0, 0, 80, 22)
  result.placeControl(parent, 0, 0, -1, -1)

method preferredSize*(l: LinkControl): SizeF =
  let w = measureTextW(l, l.caption, l.font) + 4'f32
  let h = max(22'f32, measureTextH(l, l.font) + 4'f32)
  sizeF(w, h)

method doKeyDown*(l: LinkControl, key: var Key, shift: ShiftState) =
  procCall doKeyDown(ClickableControl(l), key, shift)
  if key == keyEnter and shift * {ssCtrl, ssAlt, ssSuper} == {}:
    key = Key(0)
    if not l.keyIsRepeat: l.activate()

method paint*(l: LinkControl, c: Canvas) =
  let at = l.appTheme
  let st = l.visualState
  let r = l.clientRect
  let col =
    if st == vsDisabled: at.faint
    elif st in {vsHover, vsPressed}: at.accentText
    elif l.mutedIdle: at.muted
    else: at.accentText
  var f = l.font
  if st != vsDisabled and (l.alwaysUnderline or st in {vsHover, vsPressed}):
    f.style.incl fsUnderline
  c.textRect(l.caption, f, r, col, taLeft, vaCenter)
  if l.focused:
    drawFocusRing(c, r, l.theme, 4'f32)
  procCall paint(Control(l), c)

# ---------------------------------------------------------------- VersionValue

proc badgeFont(): FontSpec = font(DefaultFamily, 11'f32, {fsBold})

proc badgeWidth(v: VersionValue): float32 =
  if v.badge.len == 0: 0'f32 else: measureTextW(v, v.badge, badgeFont()) + 14'f32

proc naturalWidth(v: VersionValue): float32 =
  result = measureTextW(v, v.text, v.font) + 2'f32
  if v.badge.len > 0:
    result += BadgeGap + v.badgeWidth

proc newVersionValue(parent: Container, fontSize = 13'f32,
                     bold = false): VersionValue =
  new result
  result.initControl(parent)
  result.font = font(DefaultFamily, fontSize, if bold: {fsBold} else: {})
  result.setBounds(0, 0, 120, VersionLineH)
  result.placeControl(parent, 0, 0, -1, -1)

func readableText*(v: VersionValue): string =
  ## The text with its release badge, as read out.
  if v.badge.len == 0: v.text
  elif v.text.len == 0: v.badge
  else: v.text & ", " & v.badge

proc heightFor(v: VersionValue, width: float32): float32 =
  ## One line while the text and badge fit `width`; else the text wraps and the badge
  ## goes under it.
  if v.naturalWidth <= width: return VersionLineH
  let textH =
    if measureTextW(v, v.text, v.font) + 2'f32 <= width: VersionLineH
    else: max(VersionLineH, wrappedHeight(v, v.text, v.font, width))
  if v.badge.len == 0: textH else: textH + BadgeH + 2'f32

proc setVersion(v: VersionValue, text, badge, tooltip: string) =
  v.text = text
  v.badge = badge
  v.hint = tooltip
  v.invalidate()

method paint*(v: VersionValue, c: Canvas) =
  let at = v.appTheme
  let bw = v.badgeWidth
  let natural = ceil(c.measureText(v.text, v.font).w) + 2'f32
  let below = bw > 0 and natural + BadgeGap + bw > v.width + 0.5'f32
  let textH = if below: v.height - BadgeH - 2'f32 else: v.height
  let wraps = natural > v.width + 0.5'f32
  let textW = min(natural, v.width)
  c.textRect(v.text, v.font, rectF(0, 0, textW, textH), at.text, taLeft, vaCenter,
             wrap = wraps)
  if bw > 0:
    let x = if below: 0'f32
            elif v.badgeAtEnd: v.width - bw
            else: textW + BadgeGap
    let y = if below: textH + 1'f32 else: floor((v.height - BadgeH) / 2'f32)
    let r = rectF(x, y, bw, BadgeH)
    let col = if v.badge == PreReleaseBadge: at.warn else: at.ok
    c.strokeRoundRect(r, BadgeH / 2'f32, col, 1'f32)
    c.textRect(v.badge, badgeFont(), r, col, taCenter, vaCenter)

# ------------------------------------------------------------------ AppButton

proc newAppButton*(parent: Container, caption = "",
                   variant = bvNormal): AppButton =
  new result
  result.initButton(parent)
  result.caption = caption
  result.variant = variant
  result.font = font(DefaultFamily, 13'f32, {fsBold})
  result.setBounds(0, 0, 92, 32)
  result.placeControl(parent, 0, 0, -1, -1)

method preferredSize*(b: AppButton): SizeF =
  let w = max(76'f32, measureTextW(b, b.caption, b.font) + 28'f32)
  sizeF(w, 32'f32)

method paint*(b: AppButton, c: Canvas) =
  let at = b.appTheme
  let st = b.visualState
  let r = b.clientRect
  var fill, border, fg: Color
  var drawBorder = true

  case b.variant
  of bvAccent:
    drawBorder = false
    case st
    of vsDisabled:
      fill = at.surface2
      fg = at.faint
      border = at.line
      drawBorder = true
    of vsNormal:
      fill = at.accentFill
      fg = at.onAccent
    of vsHover:
      fill = mix(at.accentFill, if at.dark: clWhite else: clBlack, 0.10'f32)
      fg = at.onAccent
    of vsPressed:
      fill = mix(at.accentFill, clBlack, 0.16'f32)
      fg = at.onAccent
  of bvDanger:
    case st
    of vsDisabled:
      fill = at.surface2
      border = at.line
      fg = at.faint
    of vsNormal:
      fill = at.surface2
      border = tint(at.danger, 0.48'f32)
      fg = at.danger
    of vsHover:
      fill = blendedBg(at.tokens.danger, at.tokens.surface, 0.14)
      border = tint(at.danger, 0.72'f32)
      fg = at.danger
    of vsPressed:
      fill = blendedBg(at.tokens.danger, at.tokens.surface, 0.22)
      border = at.danger
      fg = at.danger
  of bvNormal:
    case st
    of vsDisabled:
      fill = at.surface2
      border = at.line
      fg = at.faint
    of vsNormal:
      fill = at.surface2
      border = at.line
      fg = at.text
    of vsHover:
      fill = at.raised
      border = mix(at.line, at.text, 0.14'f32)
      fg = at.text
    of vsPressed:
      fill = mix(at.raised, clBlack, 0.10'f32)
      border = mix(at.line, at.text, 0.20'f32)
      fg = at.text

  c.fillRoundRect(r, ButtonRadius, fill)
  if drawBorder:
    c.strokeRoundRect(r, ButtonRadius, border, 1'f32)
  c.textRect(b.caption, b.font, r.inflate(-8'f32, 0'f32), fg, taCenter, vaCenter)
  if b.focusVisible:
    drawFocusRing(c, r, b.theme, ButtonRadius,
                  onFilled = (b.variant == bvAccent and st != vsDisabled))
  procCall paint(Control(b), c)

# ------------------------------------------------------------------ CardPanel

proc initCardPanel(p: CardPanel, owner: Component = nil, danger = false) =
  p.initContainer(owner)
  p.danger = danger
  p.setBounds(0, 0, 300, 100)

proc newCardPanel(parent: Container, danger = false): CardPanel =
  new result
  result.initCardPanel(parent, danger)
  result.placeControl(parent, 0, 0, -1, -1)

method inheritedColor*(p: CardPanel): Color = p.appTheme.surface

method paint*(p: CardPanel, c: Canvas) =
  let at = p.appTheme
  let r = p.clientRect
  c.fillRoundRect(r, CardRadius, at.surface)
  let borderCol = if p.danger: tint(at.danger, 0.45'f32) else: at.line
  c.strokeRoundRect(r, CardRadius, borderCol, 1'f32)
  for dy in p.dividers:
    c.fillRect(rectF(CardPad, dy, max(r.w - 2 * CardPad, 0'f32), 1'f32), at.line)
  procCall paint(Control(p), c)

# ---------------------------------------------------------------- FadeOverlay

proc newFadeOverlay(parent: Container): FadeOverlay =
  new result
  result.initControl(parent)
  result.enabled = false
  result.setBounds(0, 0, 200, FadeOverlayHeight)
  result.placeControl(parent, 0, 0, -1, -1)

method paint*(f: FadeOverlay, c: Canvas) =
  let r = f.clientRect
  const steps = 14
  let stripH = r.h / float32(steps)
  for i in 0 ..< steps:
    let frac = float32(i + 1) / float32(steps)
    let alpha = frac * frac * 0.96'f32
    c.fillRect(rectF(0, float32(i) * stripH, r.w, ceil(stripH) + 0.5'f32),
               tint(f.appTheme.surface, alpha))

# ----------------------------------------------------------------- HeaderCard

proc newHeaderCard(parent: Container): HeaderCard =
  new result
  result.initCardPanel(parent, danger = false)
  result.repoLink = newLinkControl(result, "", mutedIdle = false,
                                   alwaysUnderline = false, fontSize = 13'f32)
  result.launchBtn = newAppButton(result, "Launch", bvNormal)
  result.primaryBtn = newAppButton(result, "Update", bvAccent)
  result.placeControl(parent, 0, 0, -1, -1)

proc loadHeaderIcon(h: HeaderCard, iconPath: string) =
  if iconPath == h.iconPathLoaded: return
  h.iconPathLoaded = iconPath
  h.iconImage = nil
  if iconPath.len > 0 and fileExists(iconPath):
    try:
      h.iconImage = loadImageScaled(iconPath, 128)
    except CatchableError:
      h.iconImage = nil

proc layoutHeader*(h: HeaderCard, availW: float32): float32 =
  const padX = 20'f32
  const padY = 18'f32
  const btnGap = 8'f32
  let w = max(availW, 400'f32)

  let launchW = if h.showLaunch: max(84'f32, h.launchBtn.preferredSize.w) else: 0'f32
  let primaryW = if h.showPrimary: max(88'f32, h.primaryBtn.preferredSize.w) else: 0'f32
  var rightBlockW = 0'f32
  if h.showLaunch: rightBlockW += launchW
  if h.showPrimary:
    if rightBlockW > 0: rightBlockW += btnGap
    rightBlockW += primaryW

  let textX = padX + HeaderIconSize + 16'f32
  let textW = max(160'f32, w - textX - rightBlockW - padX - 16'f32)

  # Top row: 22 px bold app name (28 px)
  var y = padY + 28'f32 + 2'f32

  # Repo link or manual filename row (22 px)
  let repoRowY = y
  if not h.item.app.manual and h.item.app.repo.len > 0:
    h.repoLink.visible = true
    let linkW = min(textW, h.repoLink.preferredSize.w)
    h.repoLink.setBounds(textX, repoRowY, linkW, 20'f32)
  else:
    h.repoLink.visible = false
  y += 22'f32

  # Description (1 line, 20 px)
  let descText =
    if h.item.app.description.len > 0: h.item.app.description
    elif h.item.app.manual: ManualDescription
    else: ""
  h.descLines.setLen 0
  if descText.len > 0:
    h.descLines.add descText
    y += 20'f32

  # Status chips row (24 px tall)
  y += 8'f32 + 24'f32

  let totalH = max(padY * 2 + HeaderIconSize, y + padY)

  # Place action buttons on the right, vertically centered
  let btnY = floor((totalH - 32'f32) / 2'f32)
  var bx = w - padX
  if h.showPrimary:
    bx -= primaryW
    h.primaryBtn.visible = true
    h.primaryBtn.setBounds(bx, btnY, primaryW, 32'f32)
    bx -= btnGap
  else:
    h.primaryBtn.visible = false

  if h.showLaunch:
    bx -= launchW
    h.launchBtn.visible = true
    h.launchBtn.setBounds(bx, btnY, launchW, 32'f32)
  else:
    h.launchBtn.visible = false

  totalH

method paint*(h: HeaderCard, c: Canvas) =
  procCall paint(CardPanel(h), c)
  let at = h.appTheme
  const padX = 20'f32
  const padY = 18'f32

  # 64x64 rounded icon, vertically centered in top area
  let iconY = floor((h.height - HeaderIconSize) / 2'f32)
  let iconR = rectF(padX, iconY, HeaderIconSize, HeaderIconSize)
  if h.iconImage != nil:
    c.drawImage(h.iconImage, iconR)
  else:
    let badgeHex = badgePaletteColor(at, h.item.app.id)
    let badgeBg = blendedBg(badgeHex, at.tokens.surface, 0.22)
    c.fillRoundRect(iconR, HeaderIconRadius, badgeBg)
    c.strokeRoundRect(iconR, HeaderIconRadius, tint(parseColor(badgeHex), 0.35'f32), 1'f32)
    c.textRect(appInitial(h.item.app.name), font(DefaultFamily, 26'f32, {fsBold}),
               iconR, parseColor(badgeHex), taCenter, vaCenter)

  let textX = padX + HeaderIconSize + 16'f32
  let rightLimit =
    if h.showLaunch: h.launchBtn.left - 16'f32
    elif h.showPrimary: h.primaryBtn.left - 16'f32
    else: h.width - padX
  let textW = max(120'f32, rightLimit - textX)

  # 22 px bold app name (+ gold ★ when pinned)
  let nameFont = font(DefaultFamily, 22'f32, {fsBold})
  var nameW = textW
  if h.item.pinned:
    let nw = min(ceil(c.measureText(h.item.app.name, nameFont).w), textW - 22'f32)
    nameW = nw + 2'f32
    c.textRect("★", font(DefaultFamily, 15'f32),
               rectF(textX + nw + 6'f32, padY + 4'f32, 18'f32, 22'f32),
               at.pin, taLeft, vaCenter)
  c.textRect(h.item.app.name, nameFont, rectF(textX, padY, nameW, 28'f32),
             at.text, taLeft, vaCenter)

  var y = padY + 30'f32

  # Manual filename (repo apps use h.repoLink)
  if h.item.app.manual:
    let fileText = if h.item.app.file.len > 0: h.item.app.file else: ManualDescription
    c.textRect(fileText, font(DefaultFamily, 13'f32),
               rectF(textX, y, textW, 20'f32), at.muted, taLeft, vaCenter)
  y += 22'f32

  # Description
  if h.descLines.len > 0:
    c.textRect(h.descLines[0], font(DefaultFamily, 13'f32),
               rectF(textX, y, textW, 20'f32), at.muted, taLeft, vaCenter)
    y += 20'f32

  # Status chip pill (+ Preview chip when includePrereleases)
  y += 8'f32
  let chipFont = font(DefaultFamily, 12'f32)
  let chipH = 24'f32
  let chipRadius = chipH / 2'f32
  var chipX = textX

  let stText = h.item.status.text
  if stText.len > 0:
    let stHex = stateColorHex(at, h.item.status.state)
    let stFg = stateColor(at, h.item.status.state)
    let stBg = blendedBg(stHex, at.tokens.surface, 0.14)
    let cw = ceil(c.measureText(stText, chipFont).w) + 18'f32
    let cr = rectF(chipX, y, min(cw, textW), chipH)
    c.fillRoundRect(cr, chipRadius, stBg)
    c.textRect(stText, chipFont, cr, stFg, taCenter, vaCenter)
    chipX += cr.w + 8'f32

  if not h.item.app.manual and h.item.app.includePrereleases:
    let pvText = "Preview"
    let pvHex = at.accentText.toHex
    let pvBg = blendedBg(pvHex, at.tokens.surface, 0.14)
    let pw = ceil(c.measureText(pvText, chipFont).w) + 18'f32
    if chipX + pw <= rightLimit:
      let pr = rectF(chipX, y, pw, chipH)
      c.fillRoundRect(pr, chipRadius, pvBg)
      c.textRect(pvText, chipFont, pr, at.accentText, taCenter, vaCenter)

# ---------------------------------------------------------------- AppPageView

proc makeSectionLabel(parent: Container, text: string): Label =
  result = newLabel(parent, text, 0, 0, 200, SectionHeadingH)
  result.font = font(DefaultFamily, 13'f32, {fsBold})
  result.layout = vaCenter

proc makeRowLabel(parent: Container, text: string, bold = false,
                  size = 14'f32, align = taLeft): Label =
  result = newLabel(parent, text, 0, 0, 160, 20)
  result.font = font(DefaultFamily, size, if bold: {fsBold} else: {})
  result.alignment = align
  result.layout = vaCenter

proc layoutPage(v: AppPageView)

proc initAppPageView*(v: AppPageView, owner: Component = nil) =
  v.initScrollBox(owner)
  v.hScrollMode = sbmNever
  v.vScrollMode = sbmAuto
  v.autoContentSize = false
  v.padding = spacing(0)
  v.appTheme = buildAppTheme("Dark", "Blue")
  v.backLabel = "Library"
  v.layoutDirty = true

  # Back link
  v.backLink = newLinkControl(v, "‹ Library", mutedIdle = true,
                              alwaysUnderline = false, fontSize = 13'f32)
  v.backLink.onClick = proc (_: Control) =
    if v.callbacks.onBack != nil: v.callbacks.onBack()

  # Header card
  v.headerCard = newHeaderCard(v)
  v.headerCard.repoLink.onClick = proc (_: Control) =
    if v.hasApp and not v.currentItem.app.manual and v.callbacks.onOpenUrl != nil:
      let url = v.currentItem.app.sourceUrl
      if url.len > 0: v.callbacks.onOpenUrl(url)
  v.headerCard.launchBtn.onClick = proc (_: Control) =
    if v.hasApp and v.callbacks.onLaunch != nil:
      v.callbacks.onLaunch(v.currentItem.app)
  v.headerCard.primaryBtn.onClick = proc (_: Control) =
    if v.hasApp and v.callbacks.onPrimaryAction != nil:
      v.callbacks.onPrimaryAction(v.currentItem.app, v.headerCard.primaryMode)

  # Left column: WHAT'S NEW
  v.notesCard = newCardPanel(v)
  v.notesTitle = makeSectionLabel(v.notesCard, "WHAT'S NEW")
  v.releaseValue = newVersionValue(v.notesCard, 14'f32, bold = true)
  v.releaseMetaLbl = makeRowLabel(v.notesCard, "", size = 13'f32)
  v.releaseMetaLbl.wordWrap = true
  v.releaseLink = newLinkControl(v.notesCard, "On GitHub ↗", mutedIdle = false,
                                 alwaysUnderline = false, fontSize = 13'f32)
  v.releaseLink.onClick = proc (_: Control) =
    if v.hasApp and v.summary.url.len > 0 and v.callbacks.onOpenUrl != nil:
      v.callbacks.onOpenUrl(v.summary.url)
  new v.notesView
  v.notesView.initRichView(v.notesCard)
  v.notesView.placeControl(v.notesCard, 0, 0, -1, -1)
  v.notesView.hScrollMode = sbmNever
  v.notesView.vScrollMode = sbmNever
  v.notesView.padding = 0'f32
  v.notesView.onLinkClick = proc (_: Control, href: string) =
    if href.len > 0 and v.callbacks.onOpenUrl != nil:
      v.callbacks.onOpenUrl(href)
  v.notesEmptyLbl = makeRowLabel(v.notesCard, NoNotesText, bold = false, size = 13'f32)
  v.notesFade = newFadeOverlay(v.notesCard)
  v.notesToggleLink = newLinkControl(v.notesCard, "Show all notes",
                                     mutedIdle = false, alwaysUnderline = false,
                                     fontSize = 13'f32)
  v.notesToggleLink.onClick = proc (_: Control) =
    v.notesExpanded = not v.notesExpanded
    v.layoutDirty = true
    v.layoutPage()
    v.invalidate()

  # Left column: VERSIONS
  v.versionsCard = newCardPanel(v)
  v.versionsTitle = makeSectionLabel(v.versionsCard, "VERSIONS")
  v.installedKeyLbl = makeRowLabel(v.versionsCard, "Installed", size = 13'f32)
  v.installedVal = newVersionValue(v.versionsCard)
  v.prevKeyLbl = makeRowLabel(v.versionsCard, "Previous copy", size = 13'f32)
  v.prevVal = newVersionValue(v.versionsCard)
  v.stableKeyLbl = makeRowLabel(v.versionsCard, "Latest stable", size = 13'f32)
  v.stableVal = newVersionValue(v.versionsCard)
  v.previewKeyLbl = makeRowLabel(v.versionsCard, "Latest preview", size = 13'f32)
  v.previewVal = newVersionValue(v.versionsCard)
  v.checkedKeyLbl = makeRowLabel(v.versionsCard, "Last checked", size = 13'f32)
  v.checkedVal = newVersionValue(v.versionsCard)
  for value in [v.installedVal, v.prevVal, v.stableVal, v.previewVal]:
    value.badgeAtEnd = true
  v.rollbackLink = newLinkControl(v.versionsCard, "Roll back",
                                  mutedIdle = false, alwaysUnderline = false,
                                  fontSize = 13'f32)
  v.rollbackLink.onClick = proc (_: Control) =
    if v.hasApp and v.callbacks.onRollback != nil:
      v.callbacks.onRollback(v.currentItem.app)
  v.checkNowLink = newLinkControl(v.versionsCard, "Check now",
                                  mutedIdle = false, alwaysUnderline = false,
                                  fontSize = 13'f32)
  v.checkNowLink.onClick = proc (_: Control) =
    if v.hasApp and v.callbacks.onCheckNow != nil:
      v.callbacks.onCheckNow(v.currentItem.app)
  v.rollbackHintLbl = makeRowLabel(v.versionsCard, "", size = 12'f32)
  v.rollbackHintLbl.wordWrap = true
  v.versionNoteLbl = makeRowLabel(v.versionsCard, "", size = 13'f32)
  v.versionNoteLbl.wordWrap = true
  v.missingNoteLbl = makeRowLabel(v.versionsCard, "", size = 13'f32)
  v.missingNoteLbl.wordWrap = true

  # Right column: PREFERENCES
  v.prefsCard = newCardPanel(v)
  v.prefsTitle = makeSectionLabel(v.prefsCard, "PREFERENCES")

  v.channelLbl = makeRowLabel(v.prefsCard, "Release channel", bold = true, size = 14'f32)
  v.channelHint = makeRowLabel(v.prefsCard, "Include preview releases", size = 12'f32)
  v.channelSeg = newSegmentedControl(v.prefsCard, @["Stable", "Preview"], itemIndex = 0)
  v.channelSeg.onChange = proc (_: Control) =
    if v.syncing or not v.hasApp: return
    if v.callbacks.onSetChannel != nil:
      v.callbacks.onSetChannel(v.currentItem.app, v.channelSeg.itemIndex == 1)

  v.holdLbl = makeRowLabel(v.prefsCard, "Hold updates", bold = true, size = 14'f32)
  v.holdHint = makeRowLabel(v.prefsCard, "Keep the installed version", size = 12'f32)
  v.holdSwitch = newToggleSwitch(v.prefsCard, "", checked = false)
  v.holdSwitch.onChange = proc (_: Control) =
    if v.syncing or not v.hasApp: return
    if v.callbacks.onSetHold != nil:
      v.callbacks.onSetHold(v.currentItem.app, v.holdSwitch.checked)

  v.pinLbl = makeRowLabel(v.prefsCard, "Pin to top", bold = true, size = 14'f32)
  v.pinHint = makeRowLabel(v.prefsCard, PinHint, size = 12'f32)
  v.pinHint.wordWrap = true
  v.pinSwitch = newToggleSwitch(v.prefsCard, "", checked = false)
  v.pinSwitch.onChange = proc (_: Control) =
    if v.syncing or not v.hasApp: return
    if v.callbacks.onSetPin != nil:
      v.callbacks.onSetPin(v.currentItem.app, v.pinSwitch.checked)

  v.linkLbl = makeRowLabel(v.prefsCard, LinkLabel, bold = true, size = 14'f32)
  v.linkHint = makeRowLabel(v.prefsCard, LinkHint, size = 12'f32)
  v.linkBtn = newAppButton(v.prefsCard, LinkButton, bvNormal)
  v.linkBtn.onClick = proc (_: Control) =
    if v.hasApp and v.callbacks.onLinkRepo != nil:
      v.callbacks.onLinkRepo(v.currentItem.app)

  v.replaceLbl = makeRowLabel(v.prefsCard, "AppImage file", bold = true, size = 14'f32)
  v.replaceHint = makeRowLabel(v.prefsCard, "Keeps the current file for roll back", size = 12'f32)
  v.replaceBtn = newAppButton(v.prefsCard, "Replace with a newer file…", bvNormal)
  v.replaceBtn.onClick = proc (_: Control) =
    if v.hasApp and v.callbacks.onReplaceFile != nil:
      v.callbacks.onReplaceFile(v.currentItem.app)

  v.iconLbl = makeRowLabel(v.prefsCard, "Icon", bold = true, size = 14'f32)
  v.iconHint = makeRowLabel(v.prefsCard, "Used in the library, tray, and desktop menu", size = 12'f32)
  v.findIconBtn = newAppButton(v.prefsCard, "Find on GitHub", bvNormal)
  v.findIconBtn.onClick = proc (_: Control) =
    if v.hasApp and v.callbacks.onFindIcon != nil:
      v.callbacks.onFindIcon(v.currentItem.app)
  v.chooseIconBtn = newAppButton(v.prefsCard, "Choose file…", bvNormal)
  v.chooseIconBtn.onClick = proc (_: Control) =
    if v.hasApp and v.callbacks.onChooseIcon != nil:
      v.callbacks.onChooseIcon(v.currentItem.app)
  v.resetIconBtn = newAppButton(v.prefsCard, "Reset", bvNormal)
  v.resetIconBtn.onClick = proc (_: Control) =
    if v.hasApp and v.callbacks.onResetIcon != nil:
      v.callbacks.onResetIcon(v.currentItem.app)

  v.launchOptsLbl = makeRowLabel(v.prefsCard, "Launch options", bold = true, size = 14'f32)
  v.launchOptsHint = makeRowLabel(v.prefsCard, "Arguments and environment variables", size = 12'f32)
  v.argsLbl = makeRowLabel(v.prefsCard, "Arguments", size = 12'f32)
  v.argsEdit = newEdit(v.prefsCard, "")
  v.argsEdit.placeholder = "--flag value"
  v.envLbl = makeRowLabel(v.prefsCard, "Environment", size = 12'f32)
  v.envEdit = newEdit(v.prefsCard, "")
  v.envEdit.placeholder = "NAME=value"
  v.saveOptsBtn = newAppButton(v.prefsCard, "Save", bvNormal)
  v.saveOptsBtn.onClick = proc (_: Control) =
    if v.hasApp and v.callbacks.onSetLaunchOptions != nil:
      v.callbacks.onSetLaunchOptions(v.currentItem.app, v.argsEdit.text, v.envEdit.text)

  # A control without a caption is read by its row's title.
  for (title, control) in {v.channelLbl: Control(v.channelSeg), v.holdLbl: v.holdSwitch,
                           v.pinLbl: v.pinSwitch, v.argsLbl: v.argsEdit, v.envLbl: v.envEdit}:
    title.focusControl = control

  # Right column: MANAGE (danger panel)
  v.manageCard = newCardPanel(v, danger = true)
  v.manageTitle = makeSectionLabel(v.manageCard, "MANAGE")

  v.repairShortcutLbl = makeRowLabel(v.manageCard, "Menu shortcut", bold = true, size = 14'f32)
  v.repairShortcutHint = makeRowLabel(v.manageCard, "Create or repair the desktop menu entry", size = 12'f32)
  v.repairShortcutBtn = newAppButton(v.manageCard, "Repair shortcut", bvNormal)
  v.repairShortcutBtn.onClick = proc (_: Control) =
    if v.hasApp and v.callbacks.onRepairShortcut != nil:
      v.callbacks.onRepairShortcut(v.currentItem.app)

  v.changeBuildLbl = makeRowLabel(v.manageCard, "Build variant", bold = true, size = 14'f32)
  v.changeBuildHint = makeRowLabel(v.manageCard, "Automatic", size = 12'f32)
  v.changeBuildBtn = newAppButton(v.manageCard, "Change build", bvNormal)
  v.changeBuildBtn.onClick = proc (_: Control) =
    if v.hasApp and v.callbacks.onChangeBuild != nil:
      v.callbacks.onChangeBuild(v.currentItem.app)

  v.renameLbl = makeRowLabel(v.manageCard, "Display name", bold = true, size = 14'f32)
  v.renameHint = makeRowLabel(v.manageCard, "Change how this app appears in your library", size = 12'f32)
  v.renameBtn = newAppButton(v.manageCard, "Rename…", bvNormal)
  v.renameBtn.onClick = proc (_: Control) =
    if v.hasApp and v.callbacks.onRenameApp != nil:
      v.callbacks.onRenameApp(v.currentItem.app)

  v.forceCloseLbl = makeRowLabel(v.manageCard, "Force close", bold = true, size = 14'f32)
  v.forceCloseHint = makeRowLabel(v.manageCard, "Stop the running application", size = 12'f32)
  v.forceCloseBtn = newAppButton(v.manageCard, "Force close", bvDanger)
  v.forceCloseBtn.onClick = proc (_: Control) =
    if v.hasApp and v.callbacks.onForceClose != nil:
      v.callbacks.onForceClose(v.currentItem.app)

  v.manualRollbackLbl = makeRowLabel(v.manageCard, "Roll back", bold = true, size = 14'f32)
  v.manualRollbackHint = makeRowLabel(v.manageCard, "", size = 12'f32)
  v.manualRollbackBtn = newAppButton(v.manageCard, "Roll back", bvNormal)
  v.manualRollbackBtn.onClick = proc (_: Control) =
    if v.hasApp and v.callbacks.onRollback != nil:
      v.callbacks.onRollback(v.currentItem.app)

  v.removeLbl = makeRowLabel(v.manageCard, "Uninstall", bold = true, size = 14'f32)
  v.removeHint = makeRowLabel(v.manageCard, "", size = 12'f32)
  v.removeBtn = newAppButton(v.manageCard, "Uninstall", bvDanger)
  v.removeBtn.onClick = proc (_: Control) =
    if not v.hasApp: return
    case v.removeKind
    of rakUninstall:
      if v.callbacks.onUninstall != nil: v.callbacks.onUninstall(v.currentItem.app)
    of rakForgetMissing:
      if v.callbacks.onForgetMissing != nil: v.callbacks.onForgetMissing(v.currentItem.app)
    of rakRemoveFromLibrary:
      if v.callbacks.onRemoveFromLibrary != nil: v.callbacks.onRemoveFromLibrary(v.currentItem.app)
    of rakNone:
      discard

proc applyTheme*(v: AppPageView, at: AppTheme) =
  ## Applies AppGlider colour tokens to the page and all child controls.
  v.appTheme = at
  v.color = at.bg

  v.backLink.appTheme = at
  v.headerCard.appTheme = at
  v.headerCard.repoLink.appTheme = at
  v.headerCard.launchBtn.appTheme = at
  v.headerCard.primaryBtn.appTheme = at

  v.notesCard.appTheme = at
  v.notesTitle.fontColor = at.muted
  v.notesView.color = at.surface
  v.notesEmptyLbl.fontColor = at.muted
  v.notesFade.appTheme = at
  v.notesToggleLink.appTheme = at

  v.versionsCard.appTheme = at
  v.versionsTitle.fontColor = at.muted
  for key in [v.installedKeyLbl, v.prevKeyLbl, v.stableKeyLbl, v.previewKeyLbl,
              v.checkedKeyLbl, v.missingNoteLbl]:
    key.fontColor = at.muted
  for value in [v.releaseValue, v.installedVal, v.prevVal, v.stableVal, v.previewVal,
                v.checkedVal]:
    value.appTheme = at
  v.rollbackLink.appTheme = at
  v.rollbackHintLbl.fontColor = at.faint
  v.versionNoteLbl.fontColor = if v.details.noteFailed: at.danger else: at.muted
  v.releaseMetaLbl.fontColor = at.muted
  v.releaseLink.appTheme = at

  v.prefsCard.appTheme = at
  v.prefsTitle.fontColor = at.muted
  v.channelLbl.fontColor = at.text
  v.channelHint.fontColor = at.faint
  v.holdLbl.fontColor = at.text
  v.holdHint.fontColor = at.faint
  v.pinLbl.fontColor = at.text
  v.pinHint.fontColor = at.faint
  v.linkLbl.fontColor = at.text
  v.linkHint.fontColor = at.faint
  v.linkBtn.appTheme = at
  v.replaceLbl.fontColor = at.text
  v.replaceHint.fontColor = at.faint
  v.replaceBtn.appTheme = at
  v.iconLbl.fontColor = at.text
  v.iconHint.fontColor = at.faint
  v.findIconBtn.appTheme = at
  v.chooseIconBtn.appTheme = at
  v.resetIconBtn.appTheme = at
  v.launchOptsLbl.fontColor = at.text
  v.launchOptsHint.fontColor = at.faint
  v.argsLbl.fontColor = at.muted
  v.envLbl.fontColor = at.muted
  v.saveOptsBtn.appTheme = at

  v.manageCard.appTheme = at
  v.manageTitle.fontColor = at.danger
  v.checkNowLink.appTheme = at
  v.repairShortcutLbl.fontColor = at.text
  v.repairShortcutHint.fontColor = at.faint
  v.repairShortcutBtn.appTheme = at
  v.changeBuildLbl.fontColor = at.text
  v.changeBuildHint.fontColor = at.faint
  v.changeBuildBtn.appTheme = at
  v.renameLbl.fontColor = at.text
  v.renameHint.fontColor = at.faint
  v.renameBtn.appTheme = at
  v.forceCloseLbl.fontColor = at.text
  v.forceCloseHint.fontColor = at.faint
  v.forceCloseBtn.appTheme = at
  v.manualRollbackLbl.fontColor = at.text
  v.manualRollbackHint.fontColor = at.faint
  v.manualRollbackBtn.appTheme = at
  v.removeLbl.fontColor = at.text
  v.removeHint.fontColor = at.faint
  v.removeBtn.appTheme = at

  v.invalidate()

proc clearIconCache*(v: AppPageView) =
  ## Forces the header card to reload the app icon on the next `showApp`.
  v.headerCard.iconPathLoaded = ""
  v.headerCard.iconImage = nil

proc newAppPageView*(parent: Container = nil, left = 0'f32, top = 0'f32,
                     width = -1'f32, height = -1'f32): AppPageView {.discardable.} =
  new result
  result.initAppPageView(parent)
  result.applyTheme(result.appTheme)
  result.placeControl(parent, left, top, width, height)

# ------------------------------------------------------------------- layout

proc placeText(v: AppPageView, lbl: Label, text: string, y: var float32, width: float32,
               gap = 6'f32) =
  ## Shows a wrapped line of muted text at `y`, or hides it when there is nothing to say.
  lbl.visible = text.len > 0
  if text.len == 0: return
  lbl.caption = text
  let h = wrappedHeight(lbl, text, lbl.font, width)
  lbl.setBounds(CardPad, y, width, h)
  y += h + gap

proc placeRowText(title, hint: Label, y, width: float32): float32 =
  ## Places a row's title with its hint below, wrapped when it does not fit. Returns their height.
  hint.wordWrap = true
  let hintH = max(wrappedHeight(hint, hint.caption, hint.font, width), 18'f32)
  title.setBounds(CardPad, y, width, 20'f32)
  hint.setBounds(CardPad, y + 20'f32, width, hintH)
  20'f32 + hintH

proc placeButtonRow(title, hint: Label, btn: Control, y, innerW, btnW,
                    minTextW: float32): float32 =
  ## A row with its button on the right, or below the text when there is no room. Returns its
  ## height.
  if innerW >= btnW + minTextW:
    result = placeRowText(title, hint, y, innerW - btnW - 12'f32)
    btn.setBounds(CardPad + innerW - btnW, y + 3'f32, btnW, 32'f32)
  else:
    let textH = placeRowText(title, hint, y, innerW)
    btn.setBounds(CardPad, y + textH + 6'f32, btnW, 32'f32)
    result = textH + 38'f32

proc layoutNotesCard(v: AppPageView, colW: float32): float32 =
  let innerW = max(colW - 2 * CardPad, 120'f32)
  var y = CardPad
  v.notesTitle.setBounds(CardPad, y, innerW, SectionHeadingH)
  y += SectionHeadingH + 10'f32

  let known = v.summary.title.len > 0
  v.releaseValue.visible = known
  if known:
    let titleH = max(22'f32, v.releaseValue.heightFor(innerW))
    v.releaseValue.setBounds(CardPad, y, min(innerW, v.releaseValue.naturalWidth), titleH)
    y += titleH + 4'f32
  v.placeText(v.releaseMetaLbl, v.summary.meta, y, innerW, gap = 8'f32)

  let showNotes = known and v.summary.notesEmpty.len == 0 and v.hasNotes
  v.notesEmptyLbl.visible = known and not showNotes
  v.notesView.visible = showNotes
  v.notesFade.visible = false
  var canCollapse = false

  if showNotes:
    # Set width first so RichView wraps at the exact column width.
    v.notesView.setBounds(CardPad, y, innerW, max(v.notesView.height, 40'f32))
    v.notesView.ensureLayout()
    let fullH = max(24'f32, float32(v.notesView.contentH) + 4'f32)
    # Only notes taller than the collapsed card can be expanded; anything shorter is
    # shown whole.
    canCollapse = fullH > CollapsedNotesHeight + 8'f32
    let viewH =
      if canCollapse and not v.notesExpanded: min(fullH, CollapsedNotesHeight)
      else: fullH
    v.notesView.setBounds(CardPad, y, innerW, viewH)
    v.notesView.collapsed = canCollapse and not v.notesExpanded
    if canCollapse and not v.notesExpanded:
      v.notesFade.visible = true
      let fadeH = min(FadeOverlayHeight, viewH)
      v.notesFade.setBounds(CardPad, y + viewH - fadeH, innerW, fadeH)
    y += viewH + 6'f32
  elif known:
    v.notesEmptyLbl.setBounds(CardPad, y, innerW, 20'f32)
    y += 20'f32 + 6'f32

  v.notesToggleLink.visible = canCollapse
  if canCollapse:
    v.notesToggleLink.caption = if v.notesExpanded: "Show less ▴" else: "Show all notes ▾"
    let lw = min(innerW, v.notesToggleLink.preferredSize.w)
    v.notesToggleLink.setBounds(CardPad, y, lw, 22'f32)
  v.releaseLink.caption = v.summary.linkLabel
  let linkW = min(innerW, v.releaseLink.preferredSize.w)
  v.releaseLink.setBounds(CardPad + innerW - linkW, y, linkW, 22'f32)
  y += 22'f32

  y + CardPad - 4'f32

proc layoutVersionsCard(v: AppPageView, colW: float32): float32 =
  let innerW = max(colW - 2 * CardPad, 120'f32)
  var y = CardPad
  v.versionsTitle.setBounds(CardPad, y, innerW, SectionHeadingH)
  y += SectionHeadingH + 10'f32

  let valX = CardPad + VersionCaptionW + 10'f32
  let valW = max(60'f32, innerW - VersionCaptionW - 10'f32)

  template row(key: Label, value: VersionValue, line: VersionLine, width: float32) =
    key.visible = line.shown
    value.visible = line.shown
    if line.shown:
      let height = value.heightFor(width)
      key.setBounds(CardPad, y, VersionCaptionW, VersionLineH)
      value.setBounds(valX, y, width, height)
      y += height + 8'f32

  row(v.installedKeyLbl, v.installedVal, v.details.installed, valW)

  v.rollbackLink.visible = v.details.previous.shown and v.rollback.shown
  v.rollbackHintLbl.visible = false
  if v.rollbackLink.visible:
    let linkW = v.rollbackLink.preferredSize.w
    # The link ends the line, or goes under it when the column is too narrow for both.
    let beside = v.prevVal.naturalWidth + 10'f32 + linkW <= valW
    let top = y
    row(v.prevKeyLbl, v.prevVal, v.details.previous,
        if beside: valW - linkW - 10'f32 else: valW)
    if beside:
      v.rollbackLink.setBounds(CardPad + innerW - linkW, top - 1'f32, linkW, 22'f32)
    else:
      y -= 6'f32
      v.rollbackLink.setBounds(valX - 2'f32, y, linkW, 22'f32)
      y += 28'f32
    # A running app cannot be rolled back yet: say so where it can be read.
    if v.currentItem.running:
      y -= 4'f32
      v.placeText(v.rollbackHintLbl, v.rollback.hint, y, innerW, gap = 8'f32)
  else:
    row(v.prevKeyLbl, v.prevVal, v.details.previous, valW)

  row(v.stableKeyLbl, v.stableVal, v.details.stable, valW)
  row(v.previewKeyLbl, v.previewVal, v.details.preview, valW)
  v.checkedKeyLbl.setBounds(CardPad, y, VersionCaptionW, VersionLineH)
  let checkW = v.checkNowLink.preferredSize.w
  v.checkNowLink.visible = not v.currentItem.app.manual
  if v.checkNowLink.visible and v.checkedVal.naturalWidth + 10'f32 + checkW <= valW:
    v.checkedVal.setBounds(valX, y, valW - checkW - 10'f32, VersionLineH)
    v.checkNowLink.setBounds(CardPad + innerW - checkW, y - 1'f32, checkW, 22'f32)
    y += VersionLineH + 8'f32
  elif v.checkNowLink.visible:
    v.checkedVal.setBounds(valX, y, valW, VersionLineH)
    y += VersionLineH + 2'f32
    v.checkNowLink.setBounds(valX - 2'f32, y, checkW, 22'f32)
    y += 28'f32
  else:
    v.checkedVal.setBounds(valX, y, valW, VersionLineH)
    y += VersionLineH + 8'f32

  v.placeText(v.versionNoteLbl, v.details.note, y, innerW)
  v.placeText(v.missingNoteLbl, v.details.missingNote, y, innerW)

  y + CardPad - 8'f32

proc layoutPrefsCard(v: AppPageView, colW: float32): float32 =
  let innerW = max(colW - 2 * CardPad, 160'f32)
  v.prefsCard.dividers.setLen 0
  var y = CardPad
  v.prefsTitle.setBounds(CardPad, y, innerW, SectionHeadingH)
  y += SectionHeadingH + 12'f32

  var hasPrevRow = false
  template addDivider() =
    if hasPrevRow:
      y += RowDividerGap
      v.prefsCard.dividers.add y
      y += RowDividerGap
    hasPrevRow = true

  let manual = v.currentItem.app.manual
  let isInstalled = v.currentItem.installed.isSome

  # 1. Release channel (hidden for manual apps)
  if not manual:
    addDivider()
    v.channelLbl.visible = true
    v.channelHint.visible = true
    v.channelSeg.visible = true
    let segW = clamp(v.channelSeg.preferredSize.w, 128'f32, min(168'f32, innerW * 0.52'f32))
    let lblW = max(80'f32, innerW - segW - 10'f32)
    let textH = placeRowText(v.channelLbl, v.channelHint, y, lblW)
    v.channelSeg.setBounds(CardPad + innerW - segW, y + 3'f32, segW, 32'f32)
    y += textH
  else:
    v.channelLbl.visible = false
    v.channelHint.visible = false
    v.channelSeg.visible = false

  # 2. Hold updates (hidden when manual or not installed)
  if not manual and isInstalled:
    addDivider()
    v.holdLbl.visible = true
    v.holdHint.visible = true
    v.holdSwitch.visible = true
    let swW = SwitchTrackW
    let lblW = max(80'f32, innerW - swW - 12'f32)
    let textH = placeRowText(v.holdLbl, v.holdHint, y, lblW)
    v.holdSwitch.setBounds(CardPad + innerW - swW, y + 6'f32, swW, SwitchTrackH + 4'f32)
    y += textH
  else:
    v.holdLbl.visible = false
    v.holdHint.visible = false
    v.holdSwitch.visible = false

  # 3. Pin to top (always shown)
  addDivider()
  v.pinLbl.visible = true
  v.pinHint.visible = true
  v.pinSwitch.visible = true
  let pinSwW = SwitchTrackW
  let pinLblW = max(80'f32, innerW - pinSwW - 12'f32)
  let pinTextH = placeRowText(v.pinLbl, v.pinHint, y, pinLblW)
  v.pinSwitch.setBounds(CardPad + innerW - pinSwW, y + 6'f32, pinSwW, SwitchTrackH + 4'f32)
  y += pinTextH

  # 4. Link to GitHub… (manual apps whose file is present)
  let linkable = manual and isInstalled
  v.linkLbl.visible = linkable
  v.linkHint.visible = linkable
  v.linkBtn.visible = linkable
  if linkable:
    addDivider()
    y += placeButtonRow(v.linkLbl, v.linkHint, v.linkBtn, y, innerW,
                        min(innerW, v.linkBtn.preferredSize.w), 150'f32)

  # 5. Replace with a newer file… (manual apps only)
  if manual:
    addDivider()
    v.replaceLbl.visible = true
    v.replaceHint.visible = true
    v.replaceBtn.visible = true
    y += placeButtonRow(v.replaceLbl, v.replaceHint, v.replaceBtn, y, innerW,
                        min(innerW, max(180'f32, v.replaceBtn.preferredSize.w)), 150'f32)
  else:
    v.replaceLbl.visible = false
    v.replaceHint.visible = false
    v.replaceBtn.visible = false

  # 6. Icon (Find on GitHub / Choose file… / Reset)
  addDivider()
  y += placeRowText(v.iconLbl, v.iconHint, y, innerW) + 6'f32
  var bx = CardPad
  let gap = 8'f32
  let isManual = v.hasApp and v.currentItem.app.manual
  v.findIconBtn.visible = not isManual
  if not isManual:
    let fw = max(112'f32, v.findIconBtn.preferredSize.w)
    v.findIconBtn.setBounds(bx, y, fw, 32'f32)
    bx += fw + gap
  let cw = max(96'f32, v.chooseIconBtn.preferredSize.w)
  let rw = max(64'f32, v.resetIconBtn.preferredSize.w)
  if bx + cw + gap + rw > CardPad + innerW and bx > CardPad:
    y += 38'f32
    bx = CardPad
  v.chooseIconBtn.setBounds(bx, y, cw, 32'f32)
  bx += cw + gap
  v.resetIconBtn.setBounds(bx, y, rw, 32'f32)
  y += 32'f32

  # 7. Launch options (Arguments + Environment + Save)
  addDivider()
  y += placeRowText(v.launchOptsLbl, v.launchOptsHint, y, innerW) + 6'f32

  v.argsLbl.setBounds(CardPad, y, innerW, 16'f32)
  y += 18'f32
  v.argsEdit.setBounds(CardPad, y, innerW, 32'f32)
  y += 40'f32

  v.envLbl.setBounds(CardPad, y, innerW, 16'f32)
  y += 18'f32
  v.envEdit.setBounds(CardPad, y, innerW, 32'f32)
  y += 42'f32

  let saveW = max(76'f32, v.saveOptsBtn.preferredSize.w)
  v.saveOptsBtn.setBounds(CardPad + innerW - saveW, y, saveW, 32'f32)
  y += 32'f32

  y + CardPad

proc layoutManageCard(v: AppPageView, colW: float32): float32 =
  let innerW = max(colW - 2 * CardPad, 160'f32)
  v.manageCard.dividers.setLen 0
  var y = CardPad
  v.manageTitle.setBounds(CardPad, y, innerW, SectionHeadingH)
  y += SectionHeadingH + 12'f32

  var hasPrevRow = false
  template addRow(lbl, hint: Label, btn: AppButton) =
    if hasPrevRow:
      y += RowDividerGap
      v.manageCard.dividers.add y
      y += RowDividerGap
    hasPrevRow = true
    y += placeButtonRow(lbl, hint, btn, y, innerW,
                        min(innerW, max(92'f32, btn.preferredSize.w)), 130'f32)

  if v.repairShortcutBtn.visible:
    addRow(v.repairShortcutLbl, v.repairShortcutHint, v.repairShortcutBtn)

  if v.changeBuildBtn.visible:
    addRow(v.changeBuildLbl, v.changeBuildHint, v.changeBuildBtn)

  if v.renameBtn.visible:
    addRow(v.renameLbl, v.renameHint, v.renameBtn)

  if v.forceCloseBtn.visible:
    addRow(v.forceCloseLbl, v.forceCloseHint, v.forceCloseBtn)

  if v.manualRollbackBtn.visible:
    addRow(v.manualRollbackLbl, v.manualRollbackHint, v.manualRollbackBtn)

  if v.removeBtn.visible:
    addRow(v.removeLbl, v.removeHint, v.removeBtn)

  y + CardPad

proc layoutPage(v: AppPageView) =
  if not v.hasApp:
    v.layoutDirty = false
    v.contentSize = sizeF(0'f32, 0'f32)
    return

  let vw = if v.viewport.w > 0'f32: v.viewport.w else: max(v.width, 650'f32)
  let innerW = max(vw - 2 * PagePad, 560'f32)
  v.lastLayoutW = vw
  v.layoutDirty = false

  var y = PagePad

  # Back link
  let backW = min(innerW, v.backLink.preferredSize.w)
  v.backLink.setBounds(PagePad, y, backW, 22'f32)
  y += 22'f32 + 12'f32

  # Header card
  let headerH = v.headerCard.layoutHeader(innerW)
  v.headerCard.setBounds(PagePad, y, innerW, headerH)
  y += headerH + PanelGap

  if v.currentItem.app.manual:
    v.notesCard.visible = false
    v.versionsCard.visible = false

    let prefsH = v.layoutPrefsCard(innerW)
    v.prefsCard.setBounds(PagePad, y, innerW, prefsH)
    y += prefsH + PanelGap

    let manageVisible = v.repairShortcutBtn.visible or v.changeBuildBtn.visible or
                        v.renameBtn.visible or v.forceCloseBtn.visible or
                        v.manualRollbackBtn.visible or v.removeBtn.visible
    v.manageCard.visible = manageVisible
    if manageVisible:
      let manageH = v.layoutManageCard(innerW)
      v.manageCard.setBounds(PagePad, y, innerW, manageH)
      y += manageH
  else:
    v.notesCard.visible = true
    v.versionsCard.visible = true

    let rightW = clamp(floor((innerW - PanelGap) * 0.48'f32), 290'f32, 420'f32)
    let leftW = max(250'f32, innerW - PanelGap - rightW)
    let leftX = PagePad
    let rightX = PagePad + leftW + PanelGap

    # Left column
    var ly = y
    let notesH = v.layoutNotesCard(leftW)
    v.notesCard.setBounds(leftX, ly, leftW, notesH)
    ly += notesH + PanelGap

    let versionsH = v.layoutVersionsCard(leftW)
    v.versionsCard.setBounds(leftX, ly, leftW, versionsH)
    ly += versionsH

    # Right column
    var ry = y
    let prefsH = v.layoutPrefsCard(rightW)
    v.prefsCard.setBounds(rightX, ry, rightW, prefsH)
    ry += prefsH + PanelGap

    let manageVisible = v.repairShortcutBtn.visible or v.changeBuildBtn.visible or
                        v.renameBtn.visible or v.forceCloseBtn.visible or
                        v.manualRollbackBtn.visible or v.removeBtn.visible
    v.manageCard.visible = manageVisible
    if manageVisible:
      let manageH = v.layoutManageCard(rightW)
      v.manageCard.setBounds(rightX, ry, rightW, manageH)
      ry += manageH

    y = max(ly, ry)

  v.contentSize = sizeF(0'f32, y + PagePad)

method beforeLayout*(v: AppPageView) =
  if v.hasApp and (v.layoutDirty or abs(v.viewport.w - v.lastLayoutW) > 0.5'f32):
    v.layoutPage()
  procCall beforeLayout(ScrollBox(v))

method doResize*(v: AppPageView) =
  procCall doResize(ScrollBox(v))
  if v.hasApp:
    v.layoutDirty = true
    v.layoutPage()

# -------------------------------------------------------------------- showApp

proc launchOptionsSaved*(v: AppPageView, options: LaunchOptions) =
  ## Fills the launch option edits with what was just saved.
  v.loadedArgs = formatArguments(options)
  v.loadedEnv = formatEnvironment(options)
  v.argsEdit.text = v.loadedArgs
  v.envEdit.text = v.loadedEnv

proc showPinRefused*(v: AppPageView) =
  ## Says beside the pin switch why it went back; the next `showApp` restores the hint.
  v.pinHint.caption = PinRefusedHint
  v.layoutDirty = true
  v.layoutPage()
  v.invalidate()

proc showApp*(v: AppPageView, item: RowItem, notesDoc: RichDocument,
              launchOpts: LaunchOptions, iconPath: string, backLabel = "Library",
              inputs = StatusInputs(), previous = none(PreviousCopy),
              notesChanged = true) =
  ## Populates the App details page for `item` and updates visibility and state
  ## of every section according to `docs/design.md`. With `notesChanged` false the
  ## notes already shown are kept, so a refresh does not lay them out again.
  let sameApp = v.hasApp and v.currentItem.app.id == item.app.id
  v.currentItem = item
  v.hasApp = true
  v.backLabel = if backLabel.len > 0: backLabel else: "Library"
  v.summary = releaseSummary(item.app, inputs)
  v.details = versionDetails(item.app, inputs, previous)
  v.rollback = rollbackLink(item, previous)
  let prevVersion = if previous.isSome: previous.get.version else: ""
  if not sameApp:
    v.notesExpanded = false
    v.scrollTo(0, 0)

  v.backLink.caption = "‹ " & v.backLabel

  let app = item.app
  let isInstalled = item.installed.isSome
  let busy = isBusy(item.status)

  # Header card
  v.headerCard.item = item
  v.headerCard.hint = item.status.tooltip
  v.headerCard.loadHeaderIcon(iconPath)
  if not app.manual and app.repo.len > 0:
    v.headerCard.repoLink.caption = app.repo & " ↗"
  else:
    v.headerCard.repoLink.caption = ""

  let buttons = headerButtons(item)
  v.headerCard.primaryMode = item.status.mode
  v.headerCard.showLaunch = buttons.showLaunch
  v.headerCard.showPrimary = buttons.showPrimary

  v.headerCard.launchBtn.enabled = buttons.launchEnabled
  v.headerCard.primaryBtn.caption = buttons.primaryLabel
  v.headerCard.primaryBtn.variant = if buttons.primaryAccent: bvAccent else: bvNormal
  v.headerCard.primaryBtn.enabled = buttons.primaryEnabled

  # What's new
  v.hasNotes = notesDoc.blocks.len > 0
  if notesChanged or not sameApp:
    v.notesView.document = notesDoc

  v.notesTitle.caption = v.summary.heading
  v.releaseValue.setVersion(v.summary.title, v.summary.badge, "")

  # Versions
  v.installedVal.setVersion(v.details.installed.text, v.details.installed.badge,
                      v.details.installed.tooltip)
  v.prevVal.setVersion(v.details.previous.text, v.details.previous.badge,
                 v.details.previous.tooltip)
  v.stableVal.setVersion(v.details.stable.text, v.details.stable.badge,
                   v.details.stable.tooltip)
  v.previewVal.setVersion(v.details.preview.text, v.details.preview.badge,
                    v.details.preview.tooltip)
  v.checkedVal.setVersion(v.details.checked, "", "")
  v.versionNoteLbl.fontColor =
    if v.details.noteFailed: v.appTheme.danger else: v.appTheme.muted
  v.rollbackLink.enabled = v.rollback.enabled
  v.rollbackLink.hint = v.rollback.hint

  # Preferences (suppress callbacks while syncing control values)
  v.syncing = true
  try:
    v.channelSeg.itemIndex = if app.includePrereleases: 1 else: 0
    v.channelSeg.enabled = not busy
    v.holdSwitch.checked = app.holdUpdates
    v.holdSwitch.enabled = not busy
    v.pinSwitch.checked = item.pinned
    v.pinHint.caption = PinHint
    v.pinSwitch.enabled = not busy
    v.replaceBtn.enabled = not busy
    v.linkBtn.enabled = not busy
    # Text typed but not saved is kept while the app and its saved value stay the same.
    let savedArgs = formatArguments(launchOpts)
    if not sameApp or savedArgs != v.loadedArgs:
      v.loadedArgs = savedArgs
      v.argsEdit.text = savedArgs
    v.argsEdit.enabled = not busy
    let savedEnv = formatEnvironment(launchOpts)
    if not sameApp or savedEnv != v.loadedEnv:
      v.loadedEnv = savedEnv
      v.envEdit.text = savedEnv
    v.envEdit.enabled = not busy
    v.saveOptsBtn.enabled = not busy
  finally:
    v.syncing = false

  # Manage panel: show ONLY applicable actions
  let showRepair = item.installed.isSome
  v.repairShortcutLbl.visible = showRepair
  v.repairShortcutHint.visible = showRepair
  v.repairShortcutBtn.visible = showRepair
  v.repairShortcutBtn.enabled = not busy

  let showChangeBuild = not app.manual
  v.changeBuildLbl.visible = showChangeBuild
  v.changeBuildHint.visible = showChangeBuild
  v.changeBuildBtn.visible = showChangeBuild
  if showChangeBuild:
    let lbl = if app.buildVariant.len > 0: variantLabel(app.buildVariant) else: ""
    v.changeBuildHint.caption =
      if lbl.len > 0: lbl
      elif app.buildVariant.len > 0: app.buildVariant
      else: "Automatic"
    v.changeBuildBtn.enabled = not busy

  let showRename = app.manual
  v.renameLbl.visible = showRename
  v.renameHint.visible = showRename
  v.renameBtn.visible = showRename
  v.renameBtn.enabled = not busy

  v.checkNowLink.enabled = not busy and not inputs.refreshing

  v.forceCloseLbl.visible = item.running
  v.forceCloseHint.visible = item.running
  v.forceCloseBtn.visible = item.running
  v.forceCloseBtn.enabled = true  # Force close stays enabled even while busy

  # Manual apps keep Roll back in Manage (since they have no Versions panel)
  let showManualRollback = app.manual and prevVersion.len > 0
  v.manualRollbackLbl.visible = showManualRollback
  v.manualRollbackHint.visible = showManualRollback
  v.manualRollbackBtn.visible = showManualRollback
  if showManualRollback:
    let pv = versionText(prevVersion)
    v.manualRollbackBtn.caption = "Roll back to " & pv
    v.manualRollbackHint.caption = manualRollbackHint(item.running, prevVersion)
    v.manualRollbackBtn.enabled = not busy

  # Mutually exclusive removal action: Uninstall | Forget missing copy | Remove from library
  v.removeKind = removalKind(item)
  v.removeLbl.caption = removalCaption(v.removeKind)
  v.removeBtn.caption = removalCaption(v.removeKind)
  v.removeHint.caption = removalHint(item)

  let showRemove = v.removeKind != rakNone
  v.removeLbl.visible = showRemove
  v.removeHint.visible = showRemove
  v.removeBtn.visible = showRemove
  v.removeBtn.enabled = not busy

  v.layoutDirty = true
  v.layoutPage()
  v.invalidate()
