# Included by librarywindow.nim; not a module.

# ------------------------------------------------------------------- dialogs

const
  AskPad = 20'f32
  AskIcon = 40'f32
  AskTextWidth = 380'f32
  AskGap = 8'f32
  AskButtonHeight = 28'f32
  AskRowWidth = 520'f32  ## wider button rows are stacked instead

form AskForm:
  ## Running apps can need several wide Force close buttons. TaskDialog has one row.
  borderStyle = bsSingle
  position = poScreenCenter
  var chosen: int
  var buttonList: seq[Button]
  PaintBox iconBox:
    width = AskIcon
    height = AskIcon
    onPaint = proc(sender: Control, canvas: Canvas) =
      canvas.drawDlgIcon(sender.clientRect, sender.theme, mtWarning)
  Label msg:
    autoSize = false
    wordWrap = true
    layout = vaTop
  proc addChoice(self: AskForm, index: int, text: string, prompt: Prompt) =
    let button = newButton(self, text)
    button.tag = index
    button.isDefault = index == prompt.defaultButton
    button.isCancel = index == prompt.escapeButton
    button.onClick = proc(sender: Control) =
      let dlg = AskForm(sender.parent)
      dlg.chosen = sender.tag
      dlg.modalResult = mrOk
    self.buttonList.add button
    if button.isDefault: self.activeControl = button
  proc setup(self: AskForm, prompt: Prompt) =
    self.caption = prompt.title
    self.chosen = prompt.escapeButton
    self.msg.caption =
      if prompt.detail.len > 0: prompt.text & "\n\n" & prompt.detail else: prompt.text
    for i, text in prompt.buttons:
      self.addChoice(i, text, prompt)
  proc fit(self: AskForm) =
    ## Sizes and arranges everything (needs the window, so it runs on show).
    var rowW = 0'f32
    var widest = 0'f32
    for b in self.buttonList:
      b.width = max(88'f32, self.textWidth(b.caption, b.font) + 32)
      b.height = AskButtonHeight
      rowW += b.width
      widest = max(widest, b.width)
    rowW += AskGap * float32(max(self.buttonList.len - 1, 0))
    let stacked = rowW > AskRowWidth
    var textW = AskTextWidth
    var textH = 20'f32
    if self.canMeasure:
      textH = ceil(self.msg.measure(self.msg.caption, self.msg.font, textW).h)
    let bodyW = max(AskIcon + 16 + textW, if stacked: widest else: rowW)
    let w = bodyW + 2 * AskPad
    let left = AskPad + AskIcon + 16
    self.iconBox.setBounds(AskPad, AskPad, AskIcon, AskIcon)
    self.msg.setBounds(left, AskPad, textW, textH)
    var y = AskPad + max(AskIcon, textH)
    y += 20
    if stacked:
      for b in self.buttonList:
        b.setBounds(AskPad, y, bodyW, AskButtonHeight)
        y += AskButtonHeight + AskGap
      y -= AskGap
    else:
      var x = w - AskPad - rowW
      for b in self.buttonList:
        b.setBounds(x, y, b.width, AskButtonHeight)
        x += b.width + AskGap
      y += AskButtonHeight
    self.setBounds(self.left, self.top, w, y + AskPad - 4)
  onShow: AskForm(sender).fit()

proc askRunning(prompt: Prompt): int =
  let dlg = newAskForm()
  if gActiveWindow != nil: dlg.icon = gActiveWindow.icon
  dlg.setup(prompt)
  try:
    discard dlg.showModal()
    result = dlg.chosen
  finally:
    dlg.freeWindow()

proc askConfirmation*(prompt: Prompt): tuple[button: int, ticked: bool] =
  ## Only the named action confirms. Dismissal discards the checkbox state.
  let dlg = newTaskDialog()
  dlg.caption = prompt.title
  # TaskDialog labels interpret ampersands in app names and paths as mnemonics.
  dlg.title = prompt.title.replace("&", "&&")
  dlg.text = prompt.text.replace("&", "&&")
  dlg.mainIcon = tdiWarning
  dlg.buttons = @[prompt.buttons[0]]
  dlg.commonButtons = {mbCancel}
  # No custom default makes the first common button (Cancel) the default.
  dlg.defaultButton = -1
  dlg.verificationText = prompt.checkbox
  dlg.verificationChecked = prompt.checkbox.len > 0 and prompt.checked
  if dlg.execute() and dlg.buttonIndex == 0:
    return (0, prompt.checkbox.len > 0 and dlg.verificationChecked)
  result = (prompt.escapeButton, false)

form OrphansForm:
  ## Lists unrecognised entries in library.json so the user can choose which to forget.
  caption = "Unrecognised library entries"
  borderStyle = bsSingle
  position = poScreenCenter
  width = 560
  height = 380
  var checks: seq[tuple[appId: string, box: CheckBox]]
  var forgetAccepted: bool = false
  Label introLbl:
    autoSize = false
    wordWrap = true
    layout = vaTop
    caption = "These entries are in AppGlider's records but match no app in your library, " &
      "for example a repository that was removed. They are kept untouched unless you tick " &
      "them. Forgetting an entry never deletes files."
  ScrollBox listBox:
    hScrollMode = sbmNever
    vScrollMode = sbmAuto
    autoContentSize = false
  Button forgetBtn:
    caption = "Forget ticked entries"
    isDefault = true
  Button keepBtn:
    caption = "Keep all"
    isCancel = true

  proc setup(self: OrphansForm, orphans: seq[Orphan]) =
    let pad = 18'f32
    let innerW = self.width - pad * 2
    self.introLbl.setBounds(pad, pad, innerW, 56'f32)
    let listY = pad + 64'f32
    let listH = self.height - listY - 62'f32
    self.listBox.setBounds(pad, listY, innerW, listH)
    var cy = 8'f32
    for o in orphans:
      let cb = newCheckBox(self.listBox, orphanEntryText(o.appId, o.version, o.path),
                           false, 8'f32, cy, innerW - 32'f32, 24'f32)
      self.checks.add (appId: o.appId, box: cb)
      cy += 28'f32
    self.listBox.setContentSize(innerW - 16'f32, max(cy + 8'f32, listH))
    let btnY = self.height - 46'f32
    self.keepBtn.setBounds(self.width - pad - 96'f32, btnY, 96'f32, 30'f32)
    self.forgetBtn.setBounds(self.width - pad - 96'f32 - 10'f32 - 164'f32, btnY, 164'f32, 30'f32)
    let dlg = self
    self.forgetBtn.onClick = proc(_: Control) =
      dlg.forgetAccepted = true
      dlg.modalResult = mrOk
    self.keepBtn.onClick = proc(_: Control) =
      dlg.forgetAccepted = false
      dlg.modalResult = mrCancel

proc reviewOrphans(win: MainWindow) =
  if win.lib == nil or win.orphans.len == 0: return
  let dlg = newOrphansForm()
  dlg.icon = win.icon
  dlg.setup(win.orphans)
  var selected = initHashSet[string]()
  try:
    if dlg.showModal() == mrOk and dlg.forgetAccepted:
      for item in dlg.checks:
        if item.box.checked:
          selected.incl item.appId
  finally:
    dlg.freeWindow()
  if selected.len == 0: return
  try:
    win.lib.discardOrphans(selected)
    win.loadFromLibrary()
    win.showNotice(forgotOrphansNote(selected.len))
  except CatchableError as e:
    win.failureDialog("Couldn't update library records", describeError(e))

# ------------------------------------------------------------------ work slot

proc workSlotProblem(win: MainWindow): string =
  ## Why the work slot cannot take a new job now, or "".
  if win.lib == nil: "Library is not available."
  elif win.taskBusy: "Wait for the current task to finish, then try again."
  else: ""

proc prepareWorkSlot(win: MainWindow): bool =
  let problem = win.workSlotProblem()
  if problem.len > 0:
    win.showNotice(problem)
    return false
  if win.workThreadStarted:
    joinThread(win.workThread)
    win.workThreadStarted = false
  if win.workCancel != nil:
    free(win.workCancel)
    win.workCancel = nil
  win.workCancel = newCancelToken()
  true

proc startWork(win: MainWindow, job: sink WorkJob) =
  createThread(win.workThread, workWorker, job)
  win.workThreadStarted = true
  win.syncSortButton()

proc windowGone(win: MainWindow): bool =
  ## The window closed, or the app was told to quit, while a dialog was up.
  gActiveWindow != win or win.quitting or Application.terminated

proc runAction(win: MainWindow, kind: WorkKind, app: App, alsoRemove = false,
               hold = false, target = ""): bool {.discardable.} =
  ## False when the work slot could not take the job.
  if win.windowGone or not win.prepareWorkSlot(): return false
  win.actionRunning = true
  win.startWork(WorkJob(kind: kind, lib: win.lib, app: app, alsoRemove: alsoRemove,
                        hold: hold, target: target, cancel: win.workCancel))
  true

proc appIsRunning(win: MainWindow, row: RowItem): bool =
  ## Whether an app AppGlider installed is running now, however it was started.
  if row.installed.isNone or not row.installed.get.managed: return false
  try:
    win.lib.appRunning(row.app)
  except OSError, IOError, ValueError:
    false

proc askForceClose(win: MainWindow, app: App) =
  ## Asks, then closes every process of the app on a worker of its own (it may wait
  ## seconds), so it also works while a task holds the work slot. One at a time.
  if win.windowGone or win.lib == nil or win.forceRunning: return
  let prompt = forceClosePrompt(app.name)
  if not prompt.accepted(askConfirmation(prompt).button) or win.windowGone or win.forceRunning: return
  if win.forceStarted:
    joinThread(win.forceThread)  # it has posted its answer
    win.forceStarted = false
  win.forceRunning = true
  createThread(win.forceThread, workWorker,
               WorkJob(kind: wkForceClose, lib: win.lib, app: app))
  win.forceStarted = true
  win.showNotice("Closing " & app.name & "…")

proc offerForceClose(win: MainWindow, appId, message: string) =
  ## An action stopped because the app is running: say so, and offer to force close it.
  if win.windowGone: return
  let row = win.findRowById(appId)
  if row.isNone: return
  let app = row.get.app
  if askRunning(runningPrompt(app.name, message)) == 1:
    win.askForceClose(app)

proc offerForceCloseSkipped(win: MainWindow, skipped: seq[App]) =
  ## Update all skipped running apps: list them, with a Force close… button for each.
  if win.windowGone or skipped.len == 0: return
  let choice = askRunning(skippedPrompt(skipped))
  if choice > 0:
    win.askForceClose(skipped[choice - 1])

proc startAction(win: MainWindow, kind: WorkKind, app: App) =
  ## Asks about, then rolls back, uninstalls, force closes, removes `app` or forgets its
  ## missing copy on the work slot; `onWorkResult` reports it. The row menu and the app
  ## page both start here. Force close does not wait for the work slot.
  let found = win.findRowById(app.id)
  if found.isNone: return
  let row = found.get
  let current = row.app
  if kind == wkForceClose:
    win.askForceClose(current)
    return
  let problem = win.workSlotProblem()
  if problem.len > 0:
    win.showNotice(problem)
    return
  case kind
  of wkRollback:
    if win.appIsRunning(row):
      win.offerForceClose(current.id, closeBeforeRollback(current.name))
      return
    let target = rollbackTarget(row.installed)
    let prompt = rollbackPrompt(current, target)
    let answer = askConfirmation(prompt)
    if prompt.accepted(answer.button):
      win.runAction(kind, current, hold = answer.ticked, target = target)
  of wkUninstall:
    if win.appIsRunning(row):
      win.offerForceClose(current.id, closeBeforeUninstall(current.name))
      return
    let prompt = uninstallPrompt(current)
    let answer = askConfirmation(prompt)
    if prompt.accepted(answer.button):
      win.runAction(kind, current, alsoRemove = answer.ticked)
  of wkForgetMissing:
    let missing = win.statusMap.getOrDefault(current.id).missing
    if missing.isNone: return
    let prompt = forgetPrompt(current, missing.get.path)
    let answer = askConfirmation(prompt)
    if prompt.accepted(answer.button):
      win.runAction(kind, current, alsoRemove = answer.ticked)
  of wkRemoveRepo:
    if removalKind(row) != rakRemoveFromLibrary: return
    let prompt = removePrompt(current)
    if prompt.accepted(askConfirmation(prompt).button):
      win.runAction(kind, current)
  else:
    discard

proc sortAlphabetically(win: MainWindow) =
  ## Replaces the user's own order with A–Z, after asking.
  if win.allApps.len < 2: return
  let prompt = sortPrompt()
  if not prompt.accepted(askConfirmation(prompt).button) or win.windowGone: return
  win.customOrderIds = alphabeticalOrder(win.allApps)
  setCustomOrder(win.settings, win.customOrderIds)
  win.saveSettingsSafe()
  win.showNotice("Library sorted A–Z.")
  win.rebuildRows()

proc promptReplaceFile(win: MainWindow, app: App) =
  if win.lib == nil: return
  let dlg = newOpenDialog(win)
  dlg.title = "Replace AppImage for " & app.name
  dlg.filters = @[("AppImage files", "AppImage;appimage"), ("All files", "*")]
  let targetApp = app
  dlg.execute(proc(ok: bool, files: seq[string]) =
    if not ok or files.len == 0: return
    let src = files[0]
    if not win.prepareWorkSlot(): return
    win.actionRunning = true
    win.startWork(WorkJob(
      kind: wkReplaceFile,
      lib: win.lib,
      app: targetApp,
      source: src,
      version: place.versionFromName(extractFilename(src)),
      cancel: win.workCancel,
    )))

proc startAppInstall*(win: MainWindow, app: App, isUpdate: bool) =
  ## Downloads and installs/updates `app` on a background thread with live progress.
  if not win.prepareWorkSlot(): return
  win.workingAppId = app.id
  var inp = win.statusMap.getOrDefault(app.id)
  inp.working = if isUpdate: "Updating" else: "Installing"
  win.statusMap[app.id] = inp
  win.progressMap[app.id] = none(int)
  win.rebuildRows()

  let cachedRel = cachedReleaseFor(inp, isUpdate)

  let job = WorkJob(
    kind: wkInstall,
    lib: win.lib,
    app: app,
    isUpdate: isUpdate,
    cachedRelease: cachedRel,
    cancel: win.workCancel,
  )
  win.startWork(job)

proc startBuildProbe(win: MainWindow, app: App, isUpdate: bool, changing = false) =
  if not win.prepareWorkSlot(): return
  win.workingAppId = app.id
  var inp = win.statusMap.getOrDefault(app.id)
  inp.working = "Checking builds"
  win.statusMap[app.id] = inp
  win.progressMap[app.id] = none(int)
  win.rebuildRows()

  let job = WorkJob(
    kind: wkProbeBuild,
    lib: win.lib,
    app: app,
    isUpdate: isUpdate,
    changing: changing,
    cancel: win.workCancel,
  )
  win.startWork(job)

proc startUpdateAll*(win: MainWindow) =
  ## Runs `updateall.runUpdateAll` on a background thread for the updates ready to install.
  if not win.prepareWorkSlot(): return
  var targets: seq[App]
  var versions = initTable[string, Option[string]]()
  for row in updateAllTargets(win.allRows, win.statusMap):
    targets.add row.app
    versions[row.app.id] = row.installed.get.version
  if targets.len == 0:
    free(win.workCancel)
    win.workCancel = nil
    win.showNotice("No installed apps to update.")
    return

  var chooseFirst: seq[string]
  let waiting = waitingVersions(win.allRows, win.statusMap)
  for row in win.allRows:
    if row.status.mode == "build" and row.app.id in waiting and row.app.id notin versions:
      chooseFirst.add row.app.id

  win.updatingAll = true
  for app in targets:
    var inp = win.statusMap.getOrDefault(app.id)
    inp.working = Waiting
    win.statusMap[app.id] = inp
    win.progressMap.del(app.id)
  win.rebuildRows()

  let job = WorkJob(
    kind: wkUpdateAll,
    lib: win.lib,
    apps: targets,
    versions: versions,
    chooseFirst: chooseFirst,
    cancel: win.workCancel,
  )
  win.startWork(job)

proc openBuildChoicePicker(win: MainWindow, app: App,
                           choices: seq[tuple[pattern, name: string]],
                           autoInstall = true, isUpdate = false) =
  if win.lib == nil or choices.len == 0: return
  if win.buildChoiceMenu == nil:
    win.buildChoiceMenu = newPopupMenu(win)
  win.buildChoiceMenu.items.clear()

  let targetWin = win
  let targetApp = app
  let shouldInstall = autoInstall
  let updateFlag = isUpdate
  for ch in choices:
    let pattern = ch.pattern
    let fileName = ch.name
    let lbl = variantLabel(pattern)
    let caption = if lbl.len > 0: lbl & " (" & fileName & ")" else: fileName
    win.buildChoiceMenu.addItem(caption, proc(_: MenuItem) =
      if pattern == targetApp.buildVariant:
        targetWin.showNotice(targetApp.name & " already uses this build.")
        return
      try:
        targetWin.lib.setBuildVariant(targetApp.id, pattern)
        targetWin.buildChoicesCache.del(targetApp.id)
        if targetApp.id in targetWin.statusMap:
          var inp = targetWin.statusMap[targetApp.id]
          inp.info = none(ReleaseInfo)
          inp.release = none(Release)
          inp.error = ""
          targetWin.statusMap[targetApp.id] = inp
        targetWin.loadFromLibrary()
        let chosenName = if lbl.len > 0: lbl else: pattern
        targetWin.showNotice("Selected build \"" & chosenName & "\" for " & targetApp.name & ".")
        if shouldInstall:
          let rowOpt = targetWin.findRowById(targetApp.id)
          if rowOpt.isSome:
            targetWin.startAppInstall(rowOpt.get.app, isUpdate = updateFlag)
      except CatchableError as e:
        targetWin.showNotice(describeError(e)))

  let px = max(24'f32, min(win.width - 280'f32, win.width * 0.42'f32))
  let py = max(80'f32, min(win.height - 200'f32, win.height * 0.32'f32))
  discard win.buildChoiceMenu.popup(win, px, py)

proc pickBuild(win: MainWindow, row: RowItem) =
  ## Offers the builds the release has, looking them up first when none are known.
  let cached = win.buildChoicesCache.getOrDefault(row.app.id)
  if cached.len > 0:
    win.openBuildChoicePicker(row.app, cached, autoInstall = true,
                              isUpdate = row.installed.isSome)
  else:
    win.startBuildProbe(row.app, isUpdate = row.installed.isSome)

proc changeBuild(win: MainWindow, app: App) =
  ## Change build: looks up every build the release has. Nothing is installed until one is
  ## picked.
  if win.lib == nil or app.manual: return
  let row = win.findRowById(app.id)
  if row.isSome:
    win.startBuildProbe(row.get.app, isUpdate = row.get.installed.isSome, changing = true)

proc offerBuildChange(win: MainWindow, row: RowItem,
                      choices: seq[tuple[pattern, name: string]]) =
  ## Change build's answer. An installed app switches at once unless it is held at its version.
  if choices.len < 2:
    win.showNotice(row.app.name & " has only one build for this computer.")
  else:
    win.openBuildChoicePicker(row.app, choices, isUpdate = true,
      autoInstall = row.installed.isSome and not row.app.holdUpdates)

proc chooseBuild(win: MainWindow, appId: string) =
  ## Opens the App page and asks which build of the app to use.
  let row = win.findRowById(appId)
  if row.isNone: return
  win.openAppPage(row.get.app)
  if not win.taskBusy:
    win.pickBuild(row.get)

proc bannerAction(win: MainWindow) =
  ## The updates banner's button: Update all, or Choose build when only those are waiting.
  let (ready, choose) = updateGroups(win.allRows, win.statusMap)
  if updatableRows(ready, win.statusMap).len > 0 or choose.len == 0:
    win.startUpdateAll()
  else:
    win.chooseBuild(choose[0].app.id)

proc handlePrimaryAction(win: MainWindow, row: RowItem) =
  case row.status.mode
  of "launch":
    win.launchApp(row)
  of "update":
    win.startAppInstall(row.app, isUpdate = true)
  of "install", "reinstall":
    win.startAppInstall(row.app, isUpdate = false)
  of "build":
    win.pickBuild(row)
  of "replace":
    win.promptReplaceFile(row.app)
  of "cancel":
    if win.workCancel != nil:
      win.workCancel.cancel()
      win.showNotice("Cancelling " & row.app.name & "…")
    else:
      if row.app.id in win.statusMap:
        var inp = win.statusMap[row.app.id]
        inp.working = ""
        win.statusMap[row.app.id] = inp
      win.progressMap.del(row.app.id)
      win.rebuildRows()
  else:
    discard

proc openRowOverflowMenu(win: MainWindow, row: RowItem, formX, formY: float32) =
  if win.rowMenu == nil:
    win.rowMenu = newPopupMenu(win)
  win.rowMenu.items.clear()

  let targetWin = win
  let r = row
  let effectiveFilter = if win.activePage == npUpdates: lfUpdates else: win.activeFilter
  for entry in rowMenuEntries(r, canReorder(effectiveFilter, win.searchEdit.text)):
    case entry.kind
    of rmDetails:
      win.rowMenu.addItem(entry.caption, proc(_: MenuItem) = targetWin.openAppPage(r.app))
    of rmLaunch:
      win.rowMenu.addItem(entry.caption, proc(_: MenuItem) = targetWin.launchApp(r))
    of rmForceClose:
      win.rowMenu.addItem(entry.caption, proc(_: MenuItem) = targetWin.askForceClose(r.app))
    of rmOpenRepo:
      win.rowMenu.addItem(entry.caption, proc(_: MenuItem) =
        let url = sourceUrl(r.app)
        if isSafeWebUrl(url): discard openURL(url.cstring))
    of rmPin:
      win.rowMenu.addItem(entry.caption, proc(_: MenuItem) = targetWin.togglePin(r.app.id))
    of rmSeparator:
      win.rowMenu.addSeparator()
    of rmMoveUp:
      win.rowMenu.addItem(entry.caption, proc(_: MenuItem) = targetWin.moveApp(r.app.id, -1))
    of rmMoveDown:
      win.rowMenu.addItem(entry.caption, proc(_: MenuItem) = targetWin.moveApp(r.app.id, 1))
    of rmHold:
      win.rowMenu.addItem(entry.caption, proc(_: MenuItem) = targetWin.toggleHold(r))
    of rmRollback:
      win.rowMenu.addItem(entry.caption, proc(_: MenuItem) =
        targetWin.startAction(wkRollback, r.app))
    of rmRemoval:
      let kind =
        case removalKind(r)
        of rakUninstall: wkUninstall
        of rakForgetMissing: wkForgetMissing
        else: wkRemoveRepo
      win.rowMenu.addItem(entry.caption, proc(_: MenuItem) =
        targetWin.startAction(kind, r.app))

  discard win.rowMenu.popup(win, max(8'f32, formX - 160), formY)
