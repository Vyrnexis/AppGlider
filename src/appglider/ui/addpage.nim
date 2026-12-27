## AppGlider Add App page.
## Allows adding an AppImage from a GitHub repository or a local .AppImage file.

import std/[options, os, strutils]
import ./toolkit
import ../core/catalog
import ../github/assets
import ./[addrules, metrics, theme, viewlogic]

const
  PagePad = 22'f32
  PanelGap = 16'f32
  CardPad = 18'f32
  InnerRadius = 8'f32
  FieldGap = 12'f32
  ControlH = 34'f32
  BtnH = 34'f32
  SuggestH = 28'f32
  ScrollbarReserve = 16'f32
  MaxCardWidth = 760'f32

type
  AddPageCallbacks* = object
    onLookupRepo*: proc (request: LookupRequest)
    onCancelLookup*: proc ()
    onAddRepo*: proc (installNow: bool)
    onChooseRepoIcon*: proc ()
    onChooseLocalFile*: proc ()
    onConfirmAddFile*: proc (filePath, name, version: string)
    onCancelFileAdd*: proc ()
    knownApps*: proc (): seq[App]

  CardBox = ref object of Panel
    fillCol: Color
    borderCol: Color
    radiusPx: float32

  IconPreviewBox* = ref object of Control
    fillCol: Color
    borderCol: Color
    img: Image

  AddPageView* = ref object of ScrollBox
    callbacks*: AddPageCallbacks
    appTheme: AppTheme
    form*: AddForm

    titleLbl: Label

    # Card 1: Add from GitHub
    githubCard: CardBox
    githubHeading: Label
    githubNoteLbl: Label
    repoLabel: Label
    repoEdit: Edit
    suggestBtn: Button
    suggestion: Option[ClipboardSuggestion]
    nameLabel: Label
    nameEdit: Edit
    previewSwitch: ToggleSwitch
    previewHintLbl: Label
    buildLabel: Label
    buildCombo: ComboBox
    buildHintLbl: Label
    lookupBtn: Button
    repoStatusLbl: Label

    repoPreviewBox: CardBox
    repoTitleLbl: Label
    repoVersionLbl: Label
    repoAssetLbl: Label
    repoChecksumLbl: Label
    repoIconPreview: IconPreviewBox
    repoIconCombo: ComboBox
    chooseRepoIconBtn: Button
    confirmRepoBtn: Button
    confirmInstallBtn: Button

    syncingUi: bool

    # Card 2: Add a file from this computer
    fileCard: CardBox
    fileHeading: Label
    fileHintLbl: Label
    chooseFileBtn: Button

    filePreviewBox: CardBox
    fileStatusLbl: Label
    fileTitleLbl: Label
    fileMetaLbl: Label
    fileNoteLbl: Label
    confirmFileBtn: Button
    cancelFileBtn: Button

    hasFileResult: bool
    fileError: string
    fileBusy: bool
    fileBusyText: string
    pickedFilePath: string
    pickedName: string
    pickedVersion: string
    pickedSizeText: string
    pickedNote: string

# ------------------------------------------------------------------ CardBox

method paint*(b: CardBox, c: Canvas) =
  let r = b.clientRect
  c.fillRoundRect(r, b.radiusPx, b.fillCol)
  if b.borderCol.a > 0:
    c.strokeRoundRect(r, b.radiusPx, b.borderCol, 1'f32)
  procCall paint(Control(b), c)

proc newCardBox(parent: Container, radius = CardRadius): CardBox =
  new result
  result.initPanel(parent)
  result.borderStyle = pbNone
  result.radiusPx = radius
  result.placeControl(parent, 0, 0, 200, 100)

method paint*(p: IconPreviewBox, c: Canvas) =
  let r = p.clientRect
  c.fillRoundRect(r, 8'f32, p.fillCol)
  if p.borderCol.a > 0:
    c.strokeRoundRect(r, 8'f32, p.borderCol, 1'f32)
  if p.img != nil:
    c.drawImage(p.img, r.inflate(-3'f32))

proc newIconPreviewBox(parent: Container): IconPreviewBox =
  new result
  result.initControl(parent)
  result.placeControl(parent, 0, 0, 44, 44)

proc setPreviewPng(p: IconPreviewBox, png: Option[string]) =
  p.img = nil
  if png.isSome and png.get.len > 0:
    try:
      let raw = imageFromMemory(png.get)
      if raw != nil:
        p.img = scaledImage(raw, 88)
    except CatchableError:
      p.img = nil
  p.invalidate()

# ------------------------------------------------------------------ styling

proc styleAccentButton(b: Button, at: AppTheme) =
  b.color = at.accentFill
  b.font = font(DefaultFamily, 13'f32, {fsBold})
  b.fontColor = at.onAccent

proc styleNormalButton(b: Button, at: AppTheme) =
  b.color = at.surface2
  b.font = font(DefaultFamily, 13'f32)
  b.fontColor = at.text

proc applyButtonState(b: Button, st: ButtonState, at: AppTheme) =
  b.caption = st.label
  b.hint = st.tip
  b.enabled = st.enabled
  if st.primary:
    styleAccentButton(b, at)
  else:
    styleNormalButton(b, at)

# ------------------------------------------------------------------- layout

proc estimateWrappedHeight(text: string, availW, fontSize: float32): float32 =
  if text.len == 0: return 0'f32
  let charW = max(fontSize * 0.54'f32, 1'f32)
  let charsPerLine = max(int(availW / charW), 12)
  var lines = 0
  for para in text.splitLines:
    if para.len == 0:
      inc lines
    else:
      lines += max(1, (para.len + charsPerLine - 1) div charsPerLine)
  float32(lines) * (fontSize * 1.42'f32) + 4'f32

proc relayoutContent(v: AddPageView) =
  if v.titleLbl == nil: return
  let availW = max(v.width - PagePad * 2 - ScrollbarReserve, 320'f32)
  let cardW = min(availW, MaxCardWidth)
  let innerW = max(cardW - CardPad * 2, 200'f32)
  var y = PagePad

  # Page title
  v.titleLbl.setBounds(PagePad, y, cardW, 28'f32)
  y += 28'f32 + PanelGap

  # ---------------- Card 1: ADD FROM GITHUB ----------------
  var cy = CardPad
  v.githubHeading.setBounds(CardPad, cy, innerW, 18'f32)
  cy += 18'f32 + 6'f32

  v.repoLabel.setBounds(CardPad, cy, innerW, 18'f32)
  cy += 18'f32 + 6'f32
  v.repoEdit.setBounds(CardPad, cy, innerW, ControlH)
  cy += ControlH + 6'f32
  let noteH = max(18'f32, estimateWrappedHeight(v.githubNoteLbl.caption, innerW, 13'f32))
  v.githubNoteLbl.setBounds(CardPad, cy, innerW, noteH)
  cy += noteH

  let showSuggest = v.suggestion.isSome
  v.suggestBtn.visible = showSuggest
  if showSuggest:
    cy += 6'f32
    let caption = v.suggestBtn.caption
    let textW = v.suggestBtn.textWidth(caption, v.suggestBtn.font)
    v.suggestBtn.setBounds(CardPad, cy, min(textW + 28'f32, innerW), SuggestH)
    cy += SuggestH
  cy += FieldGap

  v.nameLabel.setBounds(CardPad, cy, innerW, 18'f32)
  cy += 18'f32 + 6'f32
  v.nameEdit.setBounds(CardPad, cy, innerW, ControlH)
  cy += ControlH + FieldGap

  v.previewSwitch.setBounds(CardPad, cy, innerW, 26'f32)
  cy += 26'f32 + 2'f32
  let prevHintH = max(18'f32, estimateWrappedHeight(v.previewHintLbl.caption, innerW, 12'f32))
  v.previewHintLbl.setBounds(CardPad, cy, innerW, prevHintH)
  cy += prevHintH + FieldGap

  let showBuilds = v.form.choices.len > 0
  v.buildLabel.visible = showBuilds
  v.buildCombo.visible = showBuilds
  v.buildHintLbl.visible = showBuilds
  if showBuilds:
    v.buildLabel.setBounds(CardPad, cy, innerW, 18'f32)
    cy += 18'f32 + 6'f32
    v.buildCombo.setBounds(CardPad, cy, innerW, ControlH)
    cy += ControlH + 4'f32
    let bHintH = max(18'f32, estimateWrappedHeight(v.buildHintLbl.caption, innerW, 12'f32))
    v.buildHintLbl.setBounds(CardPad, cy, innerW, bHintH)
    cy += bHintH + FieldGap

  v.lookupBtn.setBounds(CardPad, cy, 136'f32, BtnH)
  cy += BtnH + 10'f32

  let statusH = max(18'f32, estimateWrappedHeight(v.repoStatusLbl.caption, innerW, 13'f32))
  v.repoStatusLbl.setBounds(CardPad, cy, innerW, statusH)
  cy += statusH

  let showRepoBox = v.form.release.isSome
  v.repoPreviewBox.visible = showRepoBox
  if showRepoBox:
    cy += 12'f32
    let pPad = 14'f32
    let pInnerW = max(innerW - pPad * 2, 160'f32)
    var py = pPad

    let verW = min(220'f32, pInnerW * 0.45'f32)
    let titleW = max(pInnerW - verW - 8'f32, 100'f32)
    v.repoTitleLbl.setBounds(pPad, py, titleW, 22'f32)
    v.repoVersionLbl.setBounds(pPad + titleW + 8'f32, py, verW, 22'f32)
    py += 22'f32 + 4'f32

    let assetH = max(18'f32, estimateWrappedHeight(v.repoAssetLbl.caption, pInnerW, 12'f32))
    v.repoAssetLbl.setBounds(pPad, py, pInnerW, assetH)
    py += assetH + 4'f32

    v.repoChecksumLbl.setBounds(pPad, py, pInnerW, 18'f32)
    py += 18'f32 + 10'f32

    const icoSz = 44'f32
    const chooseW = 112'f32
    v.repoIconPreview.setBounds(pPad, py, icoSz, icoSz)
    let comboX = pPad + icoSz + 10'f32
    let comboW = max(pInnerW - icoSz - 10'f32 - chooseW - 8'f32, 100'f32)
    v.repoIconCombo.setBounds(comboX, py + 6'f32, comboW, 32'f32)
    v.chooseRepoIconBtn.setBounds(comboX + comboW + 8'f32, py + 6'f32, chooseW, 32'f32)
    py += icoSz + 14'f32

    const addBtnW = 136'f32
    const installBtnW = 144'f32
    v.confirmRepoBtn.setBounds(pPad, py, addBtnW, BtnH)
    v.confirmInstallBtn.setBounds(pPad + addBtnW + 10'f32, py, installBtnW, BtnH)
    py += BtnH + pPad

    v.repoPreviewBox.setBounds(CardPad, cy, innerW, py)
    cy += py

  cy += CardPad
  v.githubCard.setBounds(PagePad, y, cardW, cy)
  y += cy + PanelGap

  # ---------------- Card 2: ADD A FILE FROM THIS COMPUTER ----------------
  cy = CardPad
  v.fileHeading.setBounds(CardPad, cy, innerW, 18'f32)
  cy += 18'f32 + 8'f32

  let hintH = max(20'f32, estimateWrappedHeight(v.fileHintLbl.caption, innerW, 13'f32))
  v.fileHintLbl.setBounds(CardPad, cy, innerW, hintH)
  cy += hintH + 12'f32

  v.chooseFileBtn.setBounds(CardPad, cy, 168'f32, BtnH)
  cy += BtnH

  let showFileBox = v.fileError.len > 0 or v.hasFileResult or v.fileBusy
  v.filePreviewBox.visible = showFileBox
  if showFileBox:
    cy += 14'f32
    let pPad = 14'f32
    let pInnerW = max(innerW - pPad * 2, 160'f32)
    var py = pPad

    if v.fileBusy:
      v.fileStatusLbl.visible = true
      v.fileTitleLbl.visible = false
      v.fileMetaLbl.visible = false
      v.fileNoteLbl.visible = false
      v.confirmFileBtn.visible = false
      v.cancelFileBtn.visible = true

      let busyH = max(20'f32, estimateWrappedHeight(v.fileBusyText, pInnerW, 13'f32))
      v.fileStatusLbl.setBounds(pPad, py, pInnerW, busyH)
      py += busyH + 10'f32
      v.cancelFileBtn.setBounds(pPad, py, 108'f32, BtnH)
      py += BtnH + pPad
    elif v.fileError.len > 0:
      v.fileStatusLbl.visible = true
      v.fileTitleLbl.visible = false
      v.fileMetaLbl.visible = false
      v.fileNoteLbl.visible = false
      v.confirmFileBtn.visible = false
      v.cancelFileBtn.visible = false

      let errH = max(20'f32, estimateWrappedHeight(v.fileError, pInnerW, 13'f32))
      v.fileStatusLbl.setBounds(pPad, py, pInnerW, errH)
      py += errH + pPad
    else:
      v.fileStatusLbl.visible = false
      v.fileTitleLbl.visible = true
      v.fileMetaLbl.visible = true
      v.fileNoteLbl.visible = v.pickedNote.len > 0
      v.confirmFileBtn.visible = true
      v.cancelFileBtn.visible = false

      v.fileTitleLbl.setBounds(pPad, py, pInnerW, 22'f32)
      py += 22'f32 + 4'f32

      v.fileMetaLbl.setBounds(pPad, py, pInnerW, 18'f32)
      py += 18'f32 + 8'f32

      if v.pickedNote.len > 0:
        let noteH = max(18'f32, estimateWrappedHeight(v.pickedNote, pInnerW, 12'f32))
        v.fileNoteLbl.setBounds(pPad, py, pInnerW, noteH)
        py += noteH + 12'f32
      else:
        py += 4'f32

      v.confirmFileBtn.setBounds(pPad, py, 136'f32, BtnH)
      py += BtnH + pPad

    v.filePreviewBox.setBounds(CardPad, cy, innerW, py)
    cy += py

  cy += CardPad
  v.fileCard.setBounds(PagePad, y, cardW, cy)
  y += cy + PagePad

  v.setContentSize(cardW + PagePad * 2, y)

method doResize*(v: AddPageView) =
  procCall doResize(ScrollBox(v))
  v.relayoutContent()

# ------------------------------------------------------------- sync & theme

proc knownApps(v: AddPageView): seq[App] =
  if v.callbacks.knownApps != nil: v.callbacks.knownApps() else: @[]

proc syncForm*(v: AddPageView) =
  ## Syncs all GitHub-form widgets from `v.form`.
  v.syncingUi = true
  if not v.form.active or v.form.busy:
    v.suggestion = none(ClipboardSuggestion)
  if v.repoEdit.text != v.form.url:
    v.repoEdit.text = v.form.url
  if v.nameEdit.text != v.form.name:
    v.nameEdit.text = v.form.name
  v.previewSwitch.checked = v.form.preview

  let editable = v.form.fieldsEnabled
  let problem = if editable: addressError(v.form.url, v.knownApps()) else: ""
  v.repoEdit.errorText = problem
  v.githubNoteLbl.caption = if problem.len > 0: problem else: AddNote
  v.githubNoteLbl.fontColor = if problem.len > 0: v.appTheme.danger else: v.appTheme.muted
  v.repoEdit.enabled = editable
  v.nameEdit.enabled = editable
  v.previewSwitch.enabled = editable
  v.buildCombo.enabled = editable
  v.repoIconCombo.enabled = editable
  v.chooseRepoIconBtn.enabled = editable and v.form.iconTarget

  if v.form.choices.len > 0:
    v.buildCombo.items = v.form.buildItems()
    v.buildCombo.itemIndex = v.form.buildIndex()

  v.repoStatusLbl.caption = v.form.status
  v.repoStatusLbl.fontColor =
    if v.form.isError: v.appTheme.danger else: v.appTheme.muted

  if v.form.release.isSome:
    let rel = v.form.release.get
    let appName = if v.form.candidate.isSome: v.form.candidate.get.name else: ""
    v.repoTitleLbl.caption = appName
    var verStr = versionLine(rel)
    let badge = versionBadge(rel)
    if badge.len > 0:
      verStr.add " · " & badge
    v.repoVersionLbl.caption = verStr
    var assetLine = rel.name
    if rel.size > 0:
      assetLine.add " · " & formatBytes(rel.size)
    v.repoAssetLbl.caption = assetLine
    v.repoChecksumLbl.caption = ChecksumFoundText

    let items = v.form.iconItems()
    v.repoIconCombo.items = items
    if v.form.iconIndex >= 0 and v.form.iconIndex < items.len:
      v.repoIconCombo.itemIndex = v.form.iconIndex
    elif items.len > 0:
      v.repoIconCombo.itemIndex = items.high
    v.repoIconPreview.setPreviewPng(v.form.selectedIcon())

  applyButtonState(v.lookupBtn, v.form.lookupButton(v.hasFileResult, problem), v.appTheme)
  applyButtonState(v.confirmRepoBtn, v.form.addButton(), v.appTheme)
  applyButtonState(v.confirmInstallBtn, v.form.installButton(), v.appTheme)

  v.chooseFileBtn.enabled = not v.fileBusy and not v.form.windowBusy
  v.confirmFileBtn.enabled = not v.fileBusy and not v.form.windowBusy and v.hasFileResult
  v.syncingUi = false

  v.relayoutContent()
  v.invalidate()

proc applyTheme*(v: AddPageView, at: AppTheme) =
  ## Applies `AppTheme` colours and typography to every control on the Add App page.
  v.appTheme = at
  v.color = at.bg

  v.titleLbl.font = font(DefaultFamily, 20'f32, {fsBold})
  v.titleLbl.fontColor = at.text

  # Card 1
  v.githubCard.fillCol = at.surface
  v.githubCard.borderCol = at.line
  v.githubCard.color = at.surface
  v.githubHeading.font = font(DefaultFamily, 13'f32, {fsBold})
  v.githubHeading.fontColor = at.muted
  v.githubNoteLbl.font = font(DefaultFamily, 13'f32)
  v.repoLabel.font = font(DefaultFamily, 13'f32, {fsBold})
  v.repoLabel.fontColor = at.text
  v.nameLabel.font = font(DefaultFamily, 13'f32, {fsBold})
  v.nameLabel.fontColor = at.text
  v.repoEdit.font = font(DefaultFamily, 14'f32)
  v.repoEdit.color = at.surface2
  v.nameEdit.font = font(DefaultFamily, 14'f32)
  v.nameEdit.color = at.surface2
  styleNormalButton(v.suggestBtn, at)
  v.suggestBtn.font = font(DefaultFamily, 12'f32)
  v.suggestBtn.fontColor = at.accentText
  v.previewSwitch.font = font(DefaultFamily, 13'f32)
  v.previewSwitch.fontColor = at.text
  v.previewHintLbl.font = font(DefaultFamily, 12'f32)
  v.previewHintLbl.fontColor = at.faint
  v.buildLabel.font = font(DefaultFamily, 13'f32, {fsBold})
  v.buildLabel.fontColor = at.text
  v.buildCombo.font = font(DefaultFamily, 13'f32)
  v.buildHintLbl.font = font(DefaultFamily, 12'f32)
  v.buildHintLbl.fontColor = at.faint
  v.repoStatusLbl.font = font(DefaultFamily, 13'f32)

  v.repoPreviewBox.fillCol = at.surface2
  v.repoPreviewBox.borderCol = at.line
  v.repoPreviewBox.color = at.surface2
  v.repoTitleLbl.font = font(DefaultFamily, 14'f32, {fsBold})
  v.repoTitleLbl.fontColor = at.text
  v.repoVersionLbl.font = font(DefaultFamily, 12'f32, {fsBold})
  v.repoVersionLbl.fontColor = at.accentText
  v.repoAssetLbl.font = font(DefaultFamily, 12'f32)
  v.repoAssetLbl.fontColor = at.muted
  v.repoChecksumLbl.font = font(DefaultFamily, 12'f32)
  v.repoChecksumLbl.fontColor = at.ok
  v.repoIconPreview.fillCol = at.surface
  v.repoIconPreview.borderCol = at.line
  v.repoIconCombo.font = font(DefaultFamily, 13'f32)
  styleNormalButton(v.chooseRepoIconBtn, at)

  # Card 2
  v.fileCard.fillCol = at.surface
  v.fileCard.borderCol = at.line
  v.fileCard.color = at.surface
  v.fileHeading.font = font(DefaultFamily, 13'f32, {fsBold})
  v.fileHeading.fontColor = at.muted
  v.fileHintLbl.font = font(DefaultFamily, 13'f32)
  v.fileHintLbl.fontColor = at.muted
  styleNormalButton(v.chooseFileBtn, at)

  v.filePreviewBox.fillCol = at.surface2
  v.filePreviewBox.borderCol = at.line
  v.filePreviewBox.color = at.surface2
  v.fileStatusLbl.font = font(DefaultFamily, 13'f32)
  v.fileStatusLbl.fontColor = if v.fileBusy: at.muted else: at.danger
  v.fileTitleLbl.font = font(DefaultFamily, 14'f32, {fsBold})
  v.fileTitleLbl.fontColor = at.text
  v.fileMetaLbl.font = font(DefaultFamily, 12'f32)
  v.fileMetaLbl.fontColor = at.muted
  v.fileNoteLbl.font = font(DefaultFamily, 12'f32)
  v.fileNoteLbl.fontColor = at.faint
  styleAccentButton(v.confirmFileBtn, at)
  styleNormalButton(v.cancelFileBtn, at)

  v.syncForm()

# ---------------------------------------------------------------- clipboard

proc clearClipboardSuggestion*(v: AddPageView) =
  if v.suggestion.isNone: return
  v.suggestion = none(ClipboardSuggestion)
  v.relayoutContent()
  v.invalidate()

proc offerClipboard*(v: AddPageView, text: string, knownRepos: openArray[string] = []) =
  ## Offers to paste a GitHub address found in copied `text`; the field is only changed
  ## when the offer is clicked. Any earlier offer is replaced or withdrawn.
  if not v.form.active or v.form.busy:
    v.clearClipboardSuggestion()
    return
  let found = clipboardRepoSuggestion(text, v.form.url, knownRepos)
  if found.isNone:
    v.clearClipboardSuggestion()
    return
  v.suggestion = found
  v.suggestBtn.caption = clipboardSuggestionLabel(found.get.repo)
  v.relayoutContent()
  v.invalidate()

# ------------------------------------------------------------- public state

proc startForm*(v: AddPageView): bool =
  ## Resets the page when shown. Returns true if an in-flight lookup should be cancelled.
  result = v.form.start()
  v.suggestion = none(ClipboardSuggestion)
  v.hasFileResult = false
  v.fileError = ""
  v.fileBusy = false
  v.fileBusyText = ""
  v.pickedFilePath = ""
  v.pickedName = ""
  v.pickedVersion = ""
  v.pickedSizeText = ""
  v.pickedNote = ""
  v.scrollTo(0, 0)
  v.syncForm()

proc leaveForm*(v: AddPageView): bool =
  ## Marks the page inactive. Returns true if an in-flight lookup should be cancelled.
  result = v.form.leave()
  v.suggestion = none(ClipboardSuggestion)
  v.syncForm()

proc setWindowBusy*(v: AddPageView, busy: bool) =
  if v.form.windowBusy != busy:
    v.form.windowBusy = busy
    v.syncForm()

proc lookupProgressed*(v: AddPageView, text: string) =
  v.form.progressed(text)
  v.syncForm()

proc finishLookup*(v: AddPageView, outcome: LookupOutcome) =
  v.form.finishLookup(outcome)
  v.syncForm()

proc setCustomRepoIcon*(v: AddPageView, label, png: string) =
  ## Selects a custom icon chosen from disk on the Add app page.
  v.form.addIcon(label, png)
  v.syncForm()

proc showFileBusy*(v: AddPageView, text: string) =
  ## Shows progress and a Cancel button while copying or reading a local AppImage.
  v.fileBusy = text.len > 0
  v.fileBusyText = text
  if v.fileBusy:
    v.fileError = ""
    v.fileStatusLbl.caption = text
    v.fileStatusLbl.fontColor = v.appTheme.muted
  else:
    v.fileStatusLbl.fontColor = v.appTheme.danger
  v.syncForm()

proc showPickedFile*(v: AddPageView, filePath, name, version, sizeText,
                     note: string, error = "") =
  ## Displays either a file error or the inspected local AppImage details with an
  ## "Add to library" confirmation button.
  v.fileBusy = false
  v.fileBusyText = ""
  v.fileError = error.strip()
  if v.fileError.len > 0:
    v.hasFileResult = false
    v.pickedFilePath = ""
    v.pickedName = ""
    v.pickedVersion = ""
    v.pickedSizeText = ""
    v.pickedNote = ""
    v.fileStatusLbl.caption = v.fileError
    v.fileStatusLbl.fontColor = v.appTheme.danger
  elif filePath.strip().len > 0:
    v.hasFileResult = true
    v.pickedFilePath = filePath.strip()
    v.pickedName = if name.strip().len > 0: name.strip()
                   else: extractFilename(v.pickedFilePath)
    v.pickedVersion = version.strip()
    v.pickedSizeText = sizeText.strip()
    v.pickedNote = note.strip()

    let titleText =
      if v.pickedVersion.len > 0: v.pickedName & " · " & v.pickedVersion
      else: v.pickedName
    v.fileTitleLbl.caption = titleText

    let baseFile = extractFilename(v.pickedFilePath)
    v.fileMetaLbl.caption =
      if v.pickedSizeText.len > 0: baseFile & " · " & v.pickedSizeText
      else: baseFile
    v.fileNoteLbl.caption = v.pickedNote
  else:
    v.hasFileResult = false
    v.pickedFilePath = ""
    v.pickedName = ""
    v.pickedVersion = ""
    v.pickedSizeText = ""
    v.pickedNote = ""

  v.syncForm()

proc triggerLookup(v: AddPageView) =
  if v.form.busy:
    if v.form.cancelLookup():
      v.syncForm()
      if v.callbacks.onCancelLookup != nil:
        v.callbacks.onCancelLookup()
    return
  if not v.lookupBtn.enabled: return
  let req = v.form.beginLookup(v.knownApps())
  v.syncForm()
  if req.isSome and v.callbacks.onLookupRepo != nil:
    v.callbacks.onLookupRepo(req.get)

proc acceptSuggestion(v: AddPageView) =
  if v.suggestion.isNone or v.form.busy: return
  let url = v.suggestion.get.url
  v.suggestion = none(ClipboardSuggestion)
  v.form.setUrl(url)
  v.syncForm()
  v.repoEdit.setFocus()

proc prefillRepo*(v: AddPageView, repo: string) =
  ## Populates `repo` in the GitHub field and triggers lookup.
  v.form.active = true
  v.suggestion = none(ClipboardSuggestion)
  v.form.setUrl(repo.strip())
  v.syncForm()
  if v.form.url.len > 0:
    v.triggerLookup()

proc reset*(v: AddPageView) =
  discard v.startForm()

# ------------------------------------------------------------- construction

proc initAddPageView*(v: AddPageView, owner: Component = nil) =
  v.initScrollBox(owner)
  v.hScrollMode = sbmNever
  v.vScrollMode = sbmAuto
  v.autoContentSize = false
  v.form = initAddForm()

  v.titleLbl = newLabel(v, "Add app", 0, 0, 200, 28)
  v.titleLbl.layout = vaCenter

  # Card 1: ADD FROM GITHUB
  v.githubCard = newCardBox(v, CardRadius)
  v.githubHeading = newLabel(v.githubCard, "ADD FROM GITHUB", 0, 0, 200, 18)
  v.githubHeading.layout = vaCenter
  v.githubNoteLbl = newLabel(v.githubCard, AddNote, 0, 0, 320, 20)
  v.githubNoteLbl.wordWrap = true

  v.repoLabel = newLabel(v.githubCard, "Repository address", 0, 0, 200, 18)
  v.repoEdit = newEdit(v.githubCard, "", 0, 0, 300, ControlH)
  v.repoEdit.placeholder = RepositoryPlaceholder
  v.repoEdit.hint = RepositoryHint
  v.repoLabel.focusControl = v.repoEdit
  v.suggestBtn = newButton(v.githubCard, "", 0, 0, 200, SuggestH)
  v.suggestBtn.hint = SuggestTip
  v.suggestBtn.visible = false

  v.nameLabel = newLabel(v.githubCard, "Display name (optional)", 0, 0, 200, 18)
  v.nameEdit = newEdit(v.githubCard, "", 0, 0, 300, ControlH)
  v.nameEdit.placeholder = NamePlaceholder
  v.nameEdit.hint = NameHint
  v.nameLabel.focusControl = v.nameEdit

  v.previewSwitch = newToggleSwitch(v.githubCard, "Include pre-releases", false,
                                    0, 0, 220, 26)
  v.previewHintLbl = newLabel(v.githubCard, ChannelHint, 0, 0, 320, 18)
  v.previewHintLbl.wordWrap = true

  v.buildLabel = newLabel(v.githubCard, "Build variant", 0, 0, 200, 18)
  v.buildCombo = newComboBox(v.githubCard, csDropDownList, 0, 0, 300, ControlH)
  v.buildLabel.focusControl = v.buildCombo
  v.buildHintLbl = newLabel(v.githubCard, BuildHint, 0, 0, 320, 18)
  v.buildHintLbl.wordWrap = true
  v.buildLabel.visible = false
  v.buildCombo.visible = false
  v.buildHintLbl.visible = false

  v.lookupBtn = newButton(v.githubCard, LookUpLabel, 0, 0, 136, BtnH)
  v.repoStatusLbl = newLabel(v.githubCard, AddPrompt, 0, 0, 320, 20)
  v.repoStatusLbl.wordWrap = true

  v.repoPreviewBox = newCardBox(v.githubCard, InnerRadius)
  v.repoPreviewBox.visible = false
  v.repoTitleLbl = newLabel(v.repoPreviewBox, "", 0, 0, 200, 22)
  v.repoTitleLbl.layout = vaCenter
  v.repoVersionLbl = newLabel(v.repoPreviewBox, "", 0, 0, 160, 22)
  v.repoVersionLbl.alignment = taRight
  v.repoVersionLbl.layout = vaCenter
  v.repoAssetLbl = newLabel(v.repoPreviewBox, "", 0, 0, 200, 18)
  v.repoAssetLbl.wordWrap = true
  v.repoChecksumLbl = newLabel(v.repoPreviewBox, ChecksumFoundText, 0, 0, 260, 18)
  v.repoChecksumLbl.layout = vaCenter
  v.repoIconPreview = newIconPreviewBox(v.repoPreviewBox)
  v.repoIconCombo = newComboBox(v.repoPreviewBox, csDropDownList, 0, 0, 180, 32)
  v.repoIconCombo.hint = "App icon"
  v.chooseRepoIconBtn = newButton(v.repoPreviewBox, "Choose icon…", 0, 0, 112, 32)
  v.confirmRepoBtn = newButton(v.repoPreviewBox, AddLabel, 0, 0, 136, BtnH)
  v.confirmInstallBtn = newButton(v.repoPreviewBox, AddInstallLabel, 0, 0, 144, BtnH)

  # Card 2: ADD A FILE FROM THIS COMPUTER
  v.fileCard = newCardBox(v, CardRadius)
  v.fileHeading = newLabel(v.fileCard, "ADD A FILE FROM THIS COMPUTER", 0, 0, 260, 18)
  v.fileHeading.layout = vaCenter

  v.fileHintLbl = newLabel(v.fileCard,
    "AppGlider cannot check apps added from a file for updates.", 0, 0, 320, 20)
  v.fileHintLbl.wordWrap = true

  v.chooseFileBtn = newButton(v.fileCard, "Choose AppImage…", 0, 0, 168, BtnH)

  v.filePreviewBox = newCardBox(v.fileCard, InnerRadius)
  v.filePreviewBox.visible = false
  v.fileStatusLbl = newLabel(v.filePreviewBox, "", 0, 0, 200, 20)
  v.fileStatusLbl.wordWrap = true
  v.fileTitleLbl = newLabel(v.filePreviewBox, "", 0, 0, 200, 22)
  v.fileTitleLbl.layout = vaCenter
  v.fileMetaLbl = newLabel(v.filePreviewBox, "", 0, 0, 200, 18)
  v.fileMetaLbl.layout = vaCenter
  v.fileNoteLbl = newLabel(v.filePreviewBox, "", 0, 0, 200, 20)
  v.fileNoteLbl.wordWrap = true
  v.confirmFileBtn = newButton(v.filePreviewBox, AddLabel, 0, 0, 136, BtnH)
  v.cancelFileBtn = newButton(v.filePreviewBox, CancelLabel, 0, 0, 108, BtnH)
  v.cancelFileBtn.visible = false

  # Wire events
  let view = v
  v.repoEdit.onChange = proc(_: Control) =
    if view.syncingUi: return
    view.suggestion = none(ClipboardSuggestion)
    view.form.setUrl(view.repoEdit.text)
    view.syncForm()

  v.nameEdit.onChange = proc(_: Control) =
    if view.syncingUi: return
    view.form.setName(view.nameEdit.text)
    view.syncForm()

  v.previewSwitch.onChange = proc(_: Control) =
    if view.syncingUi: return
    view.form.setPreview(view.previewSwitch.checked)
    view.syncForm()

  v.buildCombo.onChange = proc(_: Control) =
    if view.syncingUi: return
    if view.form.chooseBuild(view.buildCombo.itemIndex):
      view.triggerLookup()

  v.suggestBtn.onClick = proc(_: Control) =
    view.acceptSuggestion()

  v.lookupBtn.onClick = proc(_: Control) =
    view.triggerLookup()

  let enterLookup: KeyEvent = proc(_: Control, key: var Key, shift: ShiftState) =
    if key == keyEnter and shift * {ssCtrl, ssAlt, ssSuper} == {}:
      key = Key(0)
      if not view.form.busy:
        view.triggerLookup()
  v.repoEdit.onKeyDown = enterLookup
  v.nameEdit.onKeyDown = enterLookup

  v.repoIconCombo.onChange = proc(_: Control) =
    if view.syncingUi: return
    view.form.selectIcon(view.repoIconCombo.itemIndex)
    view.repoIconPreview.setPreviewPng(view.form.selectedIcon())

  v.chooseRepoIconBtn.onClick = proc(_: Control) =
    if view.callbacks.onChooseRepoIcon != nil:
      view.callbacks.onChooseRepoIcon()

  v.confirmRepoBtn.onClick = proc(_: Control) =
    if view.callbacks.onAddRepo != nil:
      view.callbacks.onAddRepo(false)

  v.confirmInstallBtn.onClick = proc(_: Control) =
    if view.callbacks.onAddRepo != nil:
      view.callbacks.onAddRepo(true)

  v.chooseFileBtn.onClick = proc(_: Control) =
    if view.callbacks.onChooseLocalFile != nil:
      view.callbacks.onChooseLocalFile()

  v.confirmFileBtn.onClick = proc(_: Control) =
    if view.hasFileResult and view.callbacks.onConfirmAddFile != nil:
      view.callbacks.onConfirmAddFile(
        view.pickedFilePath, view.pickedName, view.pickedVersion)

  v.cancelFileBtn.onClick = proc(_: Control) =
    if view.callbacks.onCancelFileAdd != nil:
      view.callbacks.onCancelFileAdd()

  v.applyTheme(buildAppTheme("Dark", "Blue"))

proc newAddPageView*(parent: Container = nil): AddPageView {.discardable.} =
  new result
  result.initAddPageView(parent)
  result.placeControl(parent, 0, 0, -1, -1)
