## The first-run panel that stands in for the list while the library is empty.

import std/math
import nimvcl
import ./[apppage, selfrules, theme, viewlogic]

const
  SidePad = 24'f32
  Gap = 16'f32
  ButtonGap = 8'f32
  ButtonH = 32'f32
  TitleH = 38'f32

type
  WelcomeView* = ref object of Container
    appTheme: AppTheme
    titleLbl, textLbl: Label
    addBtn, importBtn, exampleBtn: AppButton
    exampleCount: int
    onAddApp*, onImportFile*, onExampleList*: proc ()

proc layoutWelcome(v: WelcomeView) =
  let innerW = max(v.width - 2 * SidePad, 200'f32)
  let addW = max(150'f32, v.addBtn.preferredSize.w)
  let importW = max(150'f32, v.importBtn.preferredSize.w)
  let exampleW = max(150'f32, v.exampleBtn.preferredSize.w)
  # The two ways to bring a list sit side by side, or stack when the window is narrow.
  let beside = importW + ButtonGap + exampleW <= innerW
  let textH = if v.textLbl.canMeasure and
                  ceil(v.textLbl.measure(WelcomeText, v.textLbl.font).w) > innerW: 52'f32
              else: 26'f32
  let listH = if beside: ButtonH else: 2 * ButtonH + ButtonGap
  let total = TitleH + Gap + textH + Gap + ButtonH + Gap + listH
  var y = max(floor((v.height - total) / 2'f32), 0'f32)
  v.titleLbl.setBounds(SidePad, y, innerW, TitleH)
  y += TitleH + Gap
  v.textLbl.setBounds(SidePad, y, innerW, textH)
  y += textH + Gap
  v.addBtn.setBounds(floor((v.width - addW) / 2'f32), y, addW, ButtonH)
  y += ButtonH + Gap
  if beside:
    let x = floor((v.width - importW - ButtonGap - exampleW) / 2'f32)
    v.importBtn.setBounds(x, y, importW, ButtonH)
    v.exampleBtn.setBounds(x + importW + ButtonGap, y, exampleW, ButtonH)
  else:
    v.importBtn.setBounds(floor((v.width - importW) / 2'f32), y, importW, ButtonH)
    let w = min(exampleW, innerW)
    v.exampleBtn.setBounds(floor((v.width - w) / 2'f32), y + ButtonH + ButtonGap, w, ButtonH)

method doResize*(v: WelcomeView) =
  procCall doResize(Container(v))
  v.layoutWelcome()

method inheritedColor*(v: WelcomeView): Color = v.appTheme.bg

method paint*(v: WelcomeView, c: Canvas) =
  c.fillRect(v.clientRect, v.appTheme.bg)
  procCall paint(Control(v), c)

proc setBusy*(v: WelcomeView, busy: bool) =
  ## Adding waits for a running task, and the buttons say so.
  v.addBtn.enabled = not busy
  v.importBtn.enabled = not busy
  v.exampleBtn.enabled = not busy
  v.addBtn.hint = if busy: WaitTip else: ""
  v.importBtn.hint = if busy: WaitTip else: WelcomeImportTip
  v.exampleBtn.hint = if busy: WaitTip else: WelcomeExampleTip

proc setExampleCount*(v: WelcomeView, count: int) =
  v.exampleCount = count
  v.exampleBtn.caption = welcomeExampleLabel(count)
  v.layoutWelcome()

proc focusFirst*(v: WelcomeView) =
  if v.addBtn.canFocus: setFocus(v.addBtn)

proc applyTheme*(v: WelcomeView, at: AppTheme) =
  v.appTheme = at
  v.titleLbl.fontColor = at.text
  v.textLbl.fontColor = at.muted
  for button in [v.addBtn, v.importBtn, v.exampleBtn]:
    button.appTheme = at
  v.invalidate()

proc newWelcomeView*(parent: Container = nil, left = 0'f32, top = 0'f32,
                     width = -1'f32, height = -1'f32): WelcomeView {.discardable.} =
  new result
  result.initContainer(parent)
  result.titleLbl = newLabel(result, WelcomeTitle, 0, 0, 300, TitleH)
  result.titleLbl.font = font(DefaultFamily, 27'f32, {fsBold})
  result.textLbl = newLabel(result, WelcomeText, 0, 0, 300, 26)
  result.textLbl.font = font(DefaultFamily, 17'f32)
  result.textLbl.wordWrap = true
  for label in [result.titleLbl, result.textLbl]:
    label.alignment = taCenter
    label.layout = vaCenter
  result.addBtn = newAppButton(result, WelcomeAddLabel, bvAccent)
  result.importBtn = newAppButton(result, WelcomeImportLabel)
  result.exampleBtn = newAppButton(result, welcomeExampleLabel(0))
  let view = result
  result.addBtn.onClick = proc (_: Control) =
    if view.onAddApp != nil: view.onAddApp()
  result.importBtn.onClick = proc (_: Control) =
    if view.onImportFile != nil: view.onImportFile()
  result.exampleBtn.onClick = proc (_: Control) =
    if view.onExampleList != nil: view.onExampleList()
  result.applyTheme(buildAppTheme("Dark", "Blue"))
  result.setBusy(false)
  result.placeControl(parent, left, top, width, height)
