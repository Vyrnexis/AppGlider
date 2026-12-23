# Included by librarywindow.nim; not a module.
# The Link to GitHub dialog: an address, what the project offers, and the confirmation.

const
  LinkW = 540'f32
  LinkPad = 20'f32
  LinkCtl = 32'f32
  LinkCaptionW = 110'f32

form LinkAppForm:
  borderStyle = bsSingle
  position = poScreenCenter
  width = LinkW
  height = 210
  var state: LinkState
  var lookup: int  ## the generation of this dialog's lookup; 0 before the first
  var at: AppTheme
  var onLookUp: proc(address: string)
  var captions, values: seq[Label]
  Label addressLbl:
    caption = "Repository address"
    autoSize = false
  Edit addressEdit:
    placeholder = RepositoryPlaceholder
  Label statusLbl:
    autoSize = false
    wordWrap = true
    layout = vaTop
  Label replaceLbl:
    autoSize = false
    wordWrap = true
    layout = vaTop

var gLinkForm: LinkAppForm  ## the open dialog, for the worker's result; nil when closed

type LinkButtons = ref object
  lookUp, web, cancel, link: AppButton

proc arrange(dlg: LinkAppForm, buttons: LinkButtons) =
  ## Shows the state: what was found, the message and which button comes next.
  let state = dlg.state
  let at = dlg.at
  let innerW = LinkW - 2 * LinkPad
  let lookW = buttons.lookUp.preferredSize.w
  dlg.addressLbl.setBounds(LinkPad, LinkPad - 4, innerW, 20)
  dlg.addressEdit.setBounds(LinkPad, LinkPad + 20, innerW - lookW - 8, LinkCtl)
  dlg.addressEdit.enabled = not state.busy
  buttons.lookUp.setBounds(LinkW - LinkPad - lookW, LinkPad + 20, lookW, LinkCtl)
  var y = LinkPad + 20 + LinkCtl + 12
  let rows = if state.finding.isSome: details(state.finding.get) else: @[]
  for i in 0 ..< dlg.values.len:
    let shown = i < rows.len
    dlg.captions[i].visible = shown
    dlg.values[i].visible = shown
    if not shown: continue
    dlg.captions[i].caption = rows[i].label
    dlg.values[i].caption = rows[i].value
    dlg.values[i].hint = rows[i].value  # a long file name is cut short
    dlg.captions[i].setBounds(LinkPad, y, LinkCaptionW, 20)
    dlg.values[i].setBounds(LinkPad + LinkCaptionW, y, innerW - LinkCaptionW, 20)
    y += 24
  if rows.len > 0: y += 8
  dlg.statusLbl.caption = state.text
  dlg.statusLbl.fontColor =
    case state.tone
    of ltPlain: at.muted
    of ltOk: at.ok
    of ltWarn: at.warn
    of ltError: at.danger
  proc place(label: Label) =
    var textH = 20'f32
    if dlg.canMeasure:
      textH = max(textH, ceil(label.measure(label.caption, label.font, innerW).h))
    label.setBounds(LinkPad, y, innerW, textH)
    y += textH
  place(dlg.statusLbl)
  dlg.replaceLbl.caption =
    if state.finding.isSome: replaceText(state.finding.get) else: ""
  dlg.replaceLbl.visible = dlg.replaceLbl.caption.len > 0
  if dlg.replaceLbl.visible:
    y += 8
    place(dlg.replaceLbl)
  y += 18
  let found = state.canLink
  buttons.lookUp.enabled = state.canLookUp
  buttons.lookUp.variant = if found: bvNormal else: bvAccent
  buttons.lookUp.isDefault = not found
  buttons.link.enabled = found
  buttons.link.variant = if found: bvAccent else: bvNormal
  buttons.link.isDefault = found
  buttons.web.visible = found
  let linkW = buttons.link.preferredSize.w
  let cancelW = buttons.cancel.preferredSize.w
  buttons.link.setBounds(LinkW - LinkPad - linkW, y, linkW, LinkCtl)
  buttons.cancel.setBounds(LinkW - LinkPad - linkW - 8 - cancelW, y, cancelW, LinkCtl)
  buttons.web.setBounds(LinkPad, y, buttons.web.preferredSize.w, LinkCtl)
  dlg.setBounds(dlg.left, dlg.top, LinkW, y + LinkCtl + LinkPad)
  dlg.invalidate()

proc setup(dlg: LinkAppForm, app: App, address: string, at: AppTheme): LinkButtons =
  dlg.caption = "Link " & app.name & " to GitHub"
  dlg.at = at
  dlg.replaceLbl.fontColor = at.text
  dlg.state = initLinkState(address)
  dlg.addressLbl.font = font(DefaultFamily, 13'f32, {fsBold})
  dlg.addressEdit.text = address
  for _ in 0 ..< 4:
    for list in [addr dlg.captions, addr dlg.values]:
      let label = newLabel(dlg, "")
      label.autoSize = false
      label.fontColor = if list == addr dlg.captions: at.muted else: at.text
      list[].add label
  let buttons = LinkButtons(
    lookUp: newAppButton(dlg, LinkLookUp, bvAccent), web: newAppButton(dlg, "On GitHub ↗"),
    cancel: newAppButton(dlg, "Cancel"), link: newAppButton(dlg, LinkConfirm))
  for b in [buttons.lookUp, buttons.web, buttons.cancel, buttons.link]: b.appTheme = at
  buttons.cancel.isCancel = true
  buttons.cancel.onClick = proc(_: Control) = dlg.modalResult = mrCancel
  buttons.link.onClick = proc(_: Control) =
    if dlg.state.canLink: dlg.modalResult = mrOk
  buttons.web.onClick = proc(_: Control) =
    if dlg.state.finding.isSome:
      discard openURL(sourceUrl(dlg.state.finding.get.target).cstring)
  buttons.lookUp.onClick = proc(_: Control) =
    if not dlg.state.canLookUp: return
    dlg.state.begin()
    dlg.arrange(buttons)
    dlg.onLookUp(dlg.state.address)
  dlg.addressEdit.onChange = proc(_: Control) =
    dlg.state.setAddress(dlg.addressEdit.text.strip())
    dlg.arrange(buttons)
  dlg.activeControl = dlg.addressEdit
  dlg.onShow = proc(_: Control) = dlg.arrange(buttons)
  buttons

var gLinkButtons: LinkButtons

proc onLinkResult(msg: LinkResultMsg) {.nimcall.} =
  let win = gActiveWindow
  if win == nil or msg.gen != win.linkGen or not win.linkStarted: return
  win.stopLinkLookup()  # the worker has posted this and is returning
  # Closed while it ran; a dialog opened since may be for another app.
  if gLinkForm == nil or gLinkForm.lookup != msg.gen: return
  if msg.finding.isSome: gLinkForm.state.found(msg.finding.get)
  else: gLinkForm.state.failed(msg.error)
  gLinkForm.arrange(gLinkButtons)

proc linkWorker(job: LinkJob) {.thread.} =
  {.cast(gcsafe).}:
    var msg = LinkResultMsg(gen: job.gen)
    try:
      msg.finding = some(inspectLink(job.lib, job.app, job.address, job.cancel))
    except Cancelled:
      msg.error = CancelledText
    except CatchableError as e:
      msg.error = describeError(e)
    runOnUi(move msg, onLinkResult)

proc promptLinkRepo(win: MainWindow, app: App) =
  ## Asks for the project of an app added from a file and, once agreed, links the app to it.
  let problem = win.workSlotProblem()
  if problem.len > 0:
    win.showNotice(problem)
    return
  var address = ""
  let status = win.statusMap.getOrDefault(app.id)
  if status.installed.isSome:
    let repo = githubRepoFromUpdateInfo(readUpdateInfo(status.installed.get.path))
    if repo.isSome and not isOwnRepo(repo.get): address = "https://github.com/" & repo.get
  let dlg = newLinkAppForm()
  dlg.icon = win.icon
  gLinkButtons = dlg.setup(app, address, win.appTheme)
  gLinkForm = dlg
  dlg.onLookUp = proc(address: string) =
    win.stopLinkLookup()
    win.linkCancel = newCancelToken()
    dlg.lookup = win.linkGen
    createThread(win.linkThread, linkWorker,
                 LinkJob(lib: win.lib, app: app, address: address,
                         gen: win.linkGen, cancel: win.linkCancel))
    win.linkStarted = true
  var finding = none(LinkFinding)
  try:
    if dlg.showModal() == mrOk: finding = dlg.state.finding
  finally:
    gLinkForm = nil
    gLinkButtons = nil
    # Not joined here, which could wait on the network: its result does that.
    if win.linkCancel != nil: win.linkCancel.cancel()
    dlg.freeWindow()
  if finding.isNone or win.windowGone: return
  try:
    let linked = win.lib.linkApp(finding.get, refreshDatabase = false)
    win.startDesktopDbRefresh()
    win.trayAppsKey.setLen(0)
    if finding.get.replaces.isSome: win.unpin(finding.get.replaces.get.id)
    win.statusMap.del(app.id)  # the lookup saved the releases under this id
    win.loadFromLibrary()
    win.syncOpenAppPage()
    win.showNotice(linkedNote(linked))
  except CatchableError as e:
    win.failureDialog("Couldn't link " & app.name, describeError(e))
    win.loadFromLibrary()
