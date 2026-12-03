## AppGlider Add App page (Phase 3).
## Allows adding an AppImage from a GitHub repository or a local .AppImage file.

import std/[options, os, strutils]
import nimvcl
import ../github/icons
import ./theme

const
  PagePad = 22'f32
  PanelGap = 16'f32
  CardPad = 18'f32
  CardRadius = 10'f32
  InnerRadius = 8'f32
  FieldGap = 12'f32
  ControlH = 34'f32
  BtnH = 34'f32
  ScrollbarReserve = 16'f32
  MaxCardWidth = 760'f32

type
  AddPageCallbacks* = object
    onLookupRepo*: proc (address, customName: string)
    onConfirmAddRepo*: proc (repo, name, description: string, preview: bool,
                             iconPng: Option[string])
    onChooseRepoIcon*: proc ()
    onChooseLocalFile*: proc ()
    onConfirmAddFile*: proc (filePath, name, version: string)

  CardBox = ref object of Panel
    fillCol: Color
    borderCol: Color
    radiusPx: float32

  IconPreviewBox = ref object of Control
    fillCol: Color
    borderCol: Color
    img: Image

  AddPageView* = ref object of ScrollBox
    callbacks*: AddPageCallbacks
    appTheme: AppTheme

    titleLbl: Label

    # Card 1: Add from GitHub
    githubCard: CardBox
    githubHeading: Label
    repoLabel: Label
    repoEdit: Edit
    nameLabel: Label
    nameEdit: Edit
    lookupBtn: Button

    repoPreviewBox: CardBox
    repoStatusLbl: Label
    repoTitleLbl: Label
    repoVersionLbl: Label
    repoSubLbl: Label
    repoDescLbl: Label
    repoIconPreview: IconPreviewBox
    repoIconCombo: ComboBox
    chooseRepoIconBtn: Button
    previewSwitch: ToggleSwitch
    confirmRepoBtn: Button

    hasRepoResult: bool
    repoError: string
    foundRepo: string
    foundName: string
    foundVersion: string
    foundDesc: string
    repoIconOptions: seq[IconCandidate]
    customIconPng: Option[string]
    syncingIcons: bool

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

    hasFileResult: bool
    fileError: string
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
  cy += 18'f32 + 14'f32

  v.repoLabel.setBounds(CardPad, cy, innerW, 18'f32)
  cy += 18'f32 + 6'f32
  v.repoEdit.setBounds(CardPad, cy, innerW, ControlH)
  cy += ControlH + FieldGap

  v.nameLabel.setBounds(CardPad, cy, innerW, 18'f32)
  cy += 18'f32 + 6'f32
  v.nameEdit.setBounds(CardPad, cy, innerW, ControlH)
  cy += ControlH + 14'f32

  v.lookupBtn.setBounds(CardPad, cy, 128'f32, BtnH)
  cy += BtnH

  let showRepoBox = v.repoError.len > 0 or v.hasRepoResult
  v.repoPreviewBox.visible = showRepoBox
  if showRepoBox:
    cy += 14'f32
    let pPad = 14'f32
    let pInnerW = max(innerW - pPad * 2, 160'f32)
    var py = pPad

    if v.repoError.len > 0:
      v.repoStatusLbl.visible = true
      v.repoTitleLbl.visible = false
      v.repoVersionLbl.visible = false
      v.repoSubLbl.visible = false
      v.repoDescLbl.visible = false
      v.repoIconPreview.visible = false
      v.repoIconCombo.visible = false
      v.chooseRepoIconBtn.visible = false
      v.previewSwitch.visible = false
      v.confirmRepoBtn.visible = false

      let errH = max(20'f32, estimateWrappedHeight(v.repoError, pInnerW, 13'f32))
      v.repoStatusLbl.setBounds(pPad, py, pInnerW, errH)
      py += errH + pPad
    else:
      v.repoStatusLbl.visible = false
      v.repoTitleLbl.visible = true
      v.repoVersionLbl.visible = v.foundVersion.len > 0
      v.repoSubLbl.visible = true
      v.repoDescLbl.visible = v.foundDesc.len > 0
      v.repoIconPreview.visible = true
      v.repoIconCombo.visible = true
      v.chooseRepoIconBtn.visible = true
      v.previewSwitch.visible = true
      v.confirmRepoBtn.visible = true

      let verW = if v.foundVersion.len > 0: min(140'f32, pInnerW * 0.35'f32) else: 0'f32
      let titleW = if verW > 0: max(pInnerW - verW - 8'f32, 100'f32) else: pInnerW
      v.repoTitleLbl.setBounds(pPad, py, titleW, 22'f32)
      if verW > 0:
        v.repoVersionLbl.setBounds(pPad + titleW + 8'f32, py, verW, 22'f32)
      py += 22'f32 + 2'f32

      v.repoSubLbl.setBounds(pPad, py, pInnerW, 18'f32)
      py += 18'f32 + 6'f32

      if v.foundDesc.len > 0:
        let descH = max(20'f32, estimateWrappedHeight(v.foundDesc, pInnerW, 13'f32))
        v.repoDescLbl.setBounds(pPad, py, pInnerW, descH)
        py += descH + 10'f32
      else:
        py += 4'f32

      # Icon preview + discovered candidates dropdown + Choose file button
      const icoSz = 44'f32
      const chooseW = 112'f32
      v.repoIconPreview.setBounds(pPad, py, icoSz, icoSz)
      let comboX = pPad + icoSz + 10'f32
      let comboW = max(pInnerW - icoSz - 10'f32 - chooseW - 8'f32, 100'f32)
      v.repoIconCombo.setBounds(comboX, py + 6'f32, comboW, 32'f32)
      v.chooseRepoIconBtn.setBounds(comboX + comboW + 8'f32, py + 6'f32, chooseW, 32'f32)
      py += icoSz + 12'f32

      v.previewSwitch.setBounds(pPad, py, pInnerW, 26'f32)
      py += 26'f32 + 12'f32

      v.confirmRepoBtn.setBounds(pPad, py, 136'f32, BtnH)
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

  let showFileBox = v.fileError.len > 0 or v.hasFileResult
  v.filePreviewBox.visible = showFileBox
  if showFileBox:
    cy += 14'f32
    let pPad = 14'f32
    let pInnerW = max(innerW - pPad * 2, 160'f32)
    var py = pPad

    if v.fileError.len > 0:
      v.fileStatusLbl.visible = true
      v.fileTitleLbl.visible = false
      v.fileMetaLbl.visible = false
      v.fileNoteLbl.visible = false
      v.confirmFileBtn.visible = false

      let errH = max(20'f32, estimateWrappedHeight(v.fileError, pInnerW, 13'f32))
      v.fileStatusLbl.setBounds(pPad, py, pInnerW, errH)
      py += errH + pPad
    else:
      v.fileStatusLbl.visible = false
      v.fileTitleLbl.visible = true
      v.fileMetaLbl.visible = true
      v.fileNoteLbl.visible = v.pickedNote.len > 0
      v.confirmFileBtn.visible = true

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

# ------------------------------------------------------------------ styling

proc styleAccentButton(b: Button, at: AppTheme) =
  b.color = at.accentFill
  b.font = font(DefaultFamily, 13'f32, {fsBold})
  b.fontColor = at.onAccent

proc styleNormalButton(b: Button, at: AppTheme) =
  b.color = at.surface2
  b.font = font(DefaultFamily, 13'f32)
  b.fontColor = at.text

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
  v.repoLabel.font = font(DefaultFamily, 13'f32, {fsBold})
  v.repoLabel.fontColor = at.text
  v.nameLabel.font = font(DefaultFamily, 13'f32, {fsBold})
  v.nameLabel.fontColor = at.text
  v.repoEdit.font = font(DefaultFamily, 14'f32)
  v.repoEdit.color = at.surface2
  v.nameEdit.font = font(DefaultFamily, 14'f32)
  v.nameEdit.color = at.surface2
  styleAccentButton(v.lookupBtn, at)

  v.repoPreviewBox.fillCol = at.surface2
  v.repoPreviewBox.borderCol = at.line
  v.repoPreviewBox.color = at.surface2
  v.repoStatusLbl.font = font(DefaultFamily, 13'f32)
  v.repoStatusLbl.fontColor = at.danger
  v.repoTitleLbl.font = font(DefaultFamily, 14'f32, {fsBold})
  v.repoTitleLbl.fontColor = at.text
  v.repoVersionLbl.font = font(DefaultFamily, 12'f32, {fsBold})
  v.repoVersionLbl.fontColor = at.accentText
  v.repoSubLbl.font = font(DefaultFamily, 12'f32)
  v.repoSubLbl.fontColor = at.muted
  v.repoDescLbl.font = font(DefaultFamily, 13'f32)
  v.repoDescLbl.fontColor = at.faint
  v.repoIconPreview.fillCol = at.surface
  v.repoIconPreview.borderCol = at.line
  v.repoIconCombo.font = font(DefaultFamily, 13'f32)
  styleNormalButton(v.chooseRepoIconBtn, at)
  v.previewSwitch.font = font(DefaultFamily, 13'f32)
  v.previewSwitch.fontColor = at.text
  styleAccentButton(v.confirmRepoBtn, at)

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
  v.fileStatusLbl.fontColor = at.danger
  v.fileTitleLbl.font = font(DefaultFamily, 14'f32, {fsBold})
  v.fileTitleLbl.fontColor = at.text
  v.fileMetaLbl.font = font(DefaultFamily, 12'f32)
  v.fileMetaLbl.fontColor = at.muted
  v.fileNoteLbl.font = font(DefaultFamily, 12'f32)
  v.fileNoteLbl.fontColor = at.faint
  styleAccentButton(v.confirmFileBtn, at)

  v.invalidate()

# ------------------------------------------------------------- public state

proc selectedRepoIconPng*(v: AddPageView): Option[string] =
  if v.customIconPng.isSome:
    return v.customIconPng
  let idx = v.repoIconCombo.itemIndex
  if idx >= 0 and idx < v.repoIconOptions.len:
    return some(v.repoIconOptions[idx].png)
  none(string)

proc showRepoIcons*(v: AddPageView, candidates: seq[IconCandidate]) =
  ## Populates the icon dropdown and preview for the currently looked-up repo.
  v.repoIconOptions = candidates
  v.customIconPng = none(string)
  var labels: seq[string]
  for c in candidates:
    labels.add c.name
  labels.add "Default icon"
  v.syncingIcons = true
  v.repoIconCombo.items = labels
  v.repoIconCombo.itemIndex = 0
  v.syncingIcons = false
  v.repoIconPreview.setPreviewPng(v.selectedRepoIconPng())

proc setCustomRepoIcon*(v: AddPageView, label, png: string) =
  ## Selects a custom icon chosen from disk on the Add app page.
  v.customIconPng = some(png)
  var labels: seq[string]
  for c in v.repoIconOptions:
    labels.add c.name
  labels.add "Default icon"
  labels.add "Custom: " & label
  v.syncingIcons = true
  v.repoIconCombo.items = labels
  v.repoIconCombo.itemIndex = labels.high
  v.syncingIcons = false
  v.repoIconPreview.setPreviewPng(v.customIconPng)

proc showRepoLookup*(v: AddPageView, repo, name, version, description: string,
                     error = "", iconCandidates: seq[IconCandidate] = @[]) =
  ## Displays either a lookup error or the found GitHub release details with an
  ## "Add to library" confirmation button.
  v.repoError = error.strip()
  if v.repoError.len > 0:
    v.hasRepoResult = false
    v.foundRepo = ""
    v.foundName = ""
    v.foundVersion = ""
    v.foundDesc = ""
    v.repoStatusLbl.caption = v.repoError
  elif repo.strip().len > 0:
    v.hasRepoResult = true
    v.foundRepo = repo.strip()
    v.foundName = if name.strip().len > 0: name.strip() else: v.foundRepo
    v.foundVersion = version.strip()
    v.foundDesc = description.strip()
    v.repoTitleLbl.caption = v.foundName
    v.repoVersionLbl.caption = v.foundVersion
    v.repoSubLbl.caption = v.foundRepo
    v.repoDescLbl.caption = v.foundDesc
    v.showRepoIcons(iconCandidates)
  else:
    v.hasRepoResult = false
    v.foundRepo = ""
    v.foundName = ""
    v.foundVersion = ""
    v.foundDesc = ""

  v.relayoutContent()
  v.invalidate()

proc showPickedFile*(v: AddPageView, filePath, name, version, sizeText,
                     note: string, error = "") =
  ## Displays either a file error or the inspected local AppImage details with an
  ## "Add to library" confirmation button.
  v.fileError = error.strip()
  if v.fileError.len > 0:
    v.hasFileResult = false
    v.pickedFilePath = ""
    v.pickedName = ""
    v.pickedVersion = ""
    v.pickedSizeText = ""
    v.pickedNote = ""
    v.fileStatusLbl.caption = v.fileError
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

  v.relayoutContent()
  v.invalidate()

proc prefillRepo*(v: AddPageView, repo: string) =
  ## Populates `repo` in the GitHub field and triggers lookup.
  v.repoEdit.text = repo.strip()
  if v.callbacks.onLookupRepo != nil and v.repoEdit.text.len > 0:
    v.callbacks.onLookupRepo(v.repoEdit.text, v.nameEdit.text.strip())

proc reset*(v: AddPageView) =
  ## Clears form fields and hides lookup/file previews.
  v.repoEdit.text = ""
  v.nameEdit.text = ""
  v.previewSwitch.checked = false
  v.hasRepoResult = false
  v.repoError = ""
  v.foundRepo = ""
  v.foundName = ""
  v.foundVersion = ""
  v.foundDesc = ""
  v.repoIconOptions.setLen(0)
  v.customIconPng = none(string)
  v.repoIconPreview.setPreviewPng(none(string))
  v.hasFileResult = false
  v.fileError = ""
  v.pickedFilePath = ""
  v.pickedName = ""
  v.pickedVersion = ""
  v.pickedSizeText = ""
  v.pickedNote = ""
  v.scrollTo(0, 0)
  v.relayoutContent()
  v.invalidate()

# ------------------------------------------------------------- construction

proc triggerLookup(v: AddPageView) =
  let cb = v.callbacks.onLookupRepo
  if cb != nil:
    cb(v.repoEdit.text.strip(), v.nameEdit.text.strip())

proc initAddPageView*(v: AddPageView, owner: Component = nil) =
  v.initScrollBox(owner)
  v.hScrollMode = sbmNever
  v.vScrollMode = sbmAuto
  v.autoContentSize = false

  v.titleLbl = newLabel(v, "Add app", 0, 0, 200, 28)
  v.titleLbl.layout = vaCenter

  # Card 1: ADD FROM GITHUB
  v.githubCard = newCardBox(v, CardRadius)
  v.githubHeading = newLabel(v.githubCard, "ADD FROM GITHUB", 0, 0, 200, 18)
  v.githubHeading.layout = vaCenter

  v.repoLabel = newLabel(v.githubCard, "Repository address", 0, 0, 200, 18)
  v.repoEdit = newEdit(v.githubCard, "", 0, 0, 300, ControlH)
  v.repoEdit.placeholder = "owner/repo or GitHub URL"
  v.repoLabel.focusControl = v.repoEdit

  v.nameLabel = newLabel(v.githubCard, "Display name (optional)", 0, 0, 200, 18)
  v.nameEdit = newEdit(v.githubCard, "", 0, 0, 300, ControlH)
  v.nameEdit.placeholder = "Leave blank to use the repository name"
  v.nameLabel.focusControl = v.nameEdit

  v.lookupBtn = newButton(v.githubCard, "Look up app", 0, 0, 128, BtnH)

  v.repoPreviewBox = newCardBox(v.githubCard, InnerRadius)
  v.repoPreviewBox.visible = false
  v.repoStatusLbl = newLabel(v.repoPreviewBox, "", 0, 0, 200, 20)
  v.repoStatusLbl.wordWrap = true
  v.repoTitleLbl = newLabel(v.repoPreviewBox, "", 0, 0, 200, 22)
  v.repoTitleLbl.layout = vaCenter
  v.repoVersionLbl = newLabel(v.repoPreviewBox, "", 0, 0, 100, 22)
  v.repoVersionLbl.alignment = taRight
  v.repoVersionLbl.layout = vaCenter
  v.repoSubLbl = newLabel(v.repoPreviewBox, "", 0, 0, 200, 18)
  v.repoSubLbl.layout = vaCenter
  v.repoDescLbl = newLabel(v.repoPreviewBox, "", 0, 0, 200, 20)
  v.repoDescLbl.wordWrap = true
  v.repoIconPreview = newIconPreviewBox(v.repoPreviewBox)
  v.repoIconCombo = newComboBox(v.repoPreviewBox, csDropDownList, 0, 0, 180, 32)
  v.chooseRepoIconBtn = newButton(v.repoPreviewBox, "Choose icon…", 0, 0, 112, 32)
  v.previewSwitch = newToggleSwitch(v.repoPreviewBox, "Include pre-releases", false,
                                    0, 0, 220, 26)
  v.confirmRepoBtn = newButton(v.repoPreviewBox, "Add to library", 0, 0, 136, BtnH)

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
  v.confirmFileBtn = newButton(v.filePreviewBox, "Add to library", 0, 0, 136, BtnH)

  # Wire events
  let view = v
  v.lookupBtn.onClick = proc(_: Control) =
    view.triggerLookup()

  let enterLookup: KeyEvent = proc(_: Control, key: var Key, shift: ShiftState) =
    if key == keyEnter and shift * {ssCtrl, ssAlt, ssSuper} == {}:
      key = Key(0)
      view.triggerLookup()
  v.repoEdit.onKeyDown = enterLookup
  v.nameEdit.onKeyDown = enterLookup

  v.repoIconCombo.onChange = proc(_: Control) =
    if view.syncingIcons: return
    if view.repoIconCombo.itemIndex <= view.repoIconOptions.len:
      view.customIconPng = none(string)
    view.repoIconPreview.setPreviewPng(view.selectedRepoIconPng())

  v.chooseRepoIconBtn.onClick = proc(_: Control) =
    if view.callbacks.onChooseRepoIcon != nil:
      view.callbacks.onChooseRepoIcon()

  v.confirmRepoBtn.onClick = proc(_: Control) =
    if view.hasRepoResult and view.callbacks.onConfirmAddRepo != nil:
      view.callbacks.onConfirmAddRepo(
        view.foundRepo, view.foundName, view.foundDesc,
        view.previewSwitch.checked, view.selectedRepoIconPng())

  v.chooseFileBtn.onClick = proc(_: Control) =
    if view.callbacks.onChooseLocalFile != nil:
      view.callbacks.onChooseLocalFile()

  v.confirmFileBtn.onClick = proc(_: Control) =
    if view.hasFileResult and view.callbacks.onConfirmAddFile != nil:
      view.callbacks.onConfirmAddFile(
        view.pickedFilePath, view.pickedName, view.pickedVersion)

  v.applyTheme(buildAppTheme("Dark", "Blue"))
  v.relayoutContent()

proc newAddPageView*(parent: Container = nil): AddPageView {.discardable.} =
  new result
  result.initAddPageView(parent)
  result.placeControl(parent, 0, 0, -1, -1)
