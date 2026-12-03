# Included by librarywindow.nim; not a module.

proc workSlotProblem(win: MainWindow): string =
  ## Why the work slot cannot take a new job now, or "".
  if win.lib == nil: "Library is not available."
  elif win.workBusy: "Wait for the current task to finish, then try again."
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

proc startAction(win: MainWindow, kind: WorkKind, app: App) =
  ## Rolls back, uninstalls, force closes, removes `app` or forgets its missing copy on the
  ## work slot; `onWorkResult` reports it. The row menu and the app page both start here.
  if not win.prepareWorkSlot(): return
  win.actionRunning = true
  win.startWork(WorkJob(kind: kind, lib: win.lib, app: app, cancel: win.workCancel))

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

  var cachedRel = none(Release)
  if inp.release.isSome:
    if isUpdate:
      if inp.installed.isSome and inp.release.get.newerThan(inp.installed.get.version):
        cachedRel = inp.release
    elif inp.info.isSome and inp.info.get.fresh():
      cachedRel = inp.release

  let job = WorkJob(
    kind: wkInstall,
    lib: win.lib,
    app: app,
    isUpdate: isUpdate,
    cachedRelease: cachedRel,
    cancel: win.workCancel,
  )
  createThread(win.workThread, workWorker, job)
  win.workThreadStarted = true

proc startBuildProbe(win: MainWindow, app: App, isUpdate: bool) =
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
    cancel: win.workCancel,
  )
  createThread(win.workThread, workWorker, job)
  win.workThreadStarted = true

proc startUpdateAll*(win: MainWindow) =
  ## Runs `updateall.runUpdateAll` on a background thread for eligible installed apps.
  if not win.prepareWorkSlot(): return
  var targets: seq[App]
  var versions = initTable[string, Option[string]]()
  for row in win.allRows:
    if row.installed.isSome and not row.app.manual and not row.app.holdUpdates and
        row.status.mode == "update":
      targets.add row.app
      versions[row.app.id] = row.installed.get.version
  if targets.len == 0:
    for row in win.allRows:
      if row.installed.isSome and not row.app.manual and not row.app.holdUpdates:
        targets.add row.app
        versions[row.app.id] = row.installed.get.version
  if targets.len == 0:
    free(win.workCancel)
    win.workCancel = nil
    win.showNotice("No installed apps to update.")
    return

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
    cancel: win.workCancel,
  )
  createThread(win.workThread, workWorker, job)
  win.workThreadStarted = true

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
        targetWin.showNotice(e.msg))

  let px = max(24'f32, min(win.width - 280'f32, win.width * 0.42'f32))
  let py = max(80'f32, min(win.height - 200'f32, win.height * 0.32'f32))
  discard win.buildChoiceMenu.popup(win, px, py)

proc handlePrimaryAction(win: MainWindow, row: RowItem) =
  case row.status.mode
  of "launch":
    win.launchApp(row)
  of "update":
    win.startAppInstall(row.app, isUpdate = true)
  of "install", "reinstall":
    win.startAppInstall(row.app, isUpdate = false)
  of "build":
    let cached = win.buildChoicesCache.getOrDefault(row.app.id)
    if cached.len > 0:
      win.openBuildChoicePicker(row.app, cached, autoInstall = true,
                                isUpdate = row.installed.isSome)
    else:
      win.startBuildProbe(row.app, isUpdate = row.installed.isSome)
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
  win.rowMenu.addItem("Open details", proc(_: MenuItem) =
    targetWin.openAppPage(r.app))
  if r.installed.isSome:
    win.rowMenu.addItem("Launch", proc(_: MenuItem) =
      targetWin.launchApp(r))
  win.rowMenu.addItem(
    if r.pinned: "Unpin" else: "Pin to top",
    proc(_: MenuItem) = targetWin.togglePin(r.app.id))

  let effectiveFilter = if win.activePage == npUpdates: lfUpdates else: win.activeFilter
  if canReorder(effectiveFilter, win.searchEdit.text):
    win.rowMenu.addItem("Move up", proc(_: MenuItem) = targetWin.moveApp(r.app.id, -1))
    win.rowMenu.addItem("Move down", proc(_: MenuItem) = targetWin.moveApp(r.app.id, 1))

  if r.installed.isSome and not r.app.manual:
    win.rowMenu.addItem(
      if r.app.holdUpdates: "Resume updates" else: "Hold updates",
      proc(_: MenuItem) = targetWin.toggleHold(r))

  if r.hasPrevious:
    win.rowMenu.addItem("Roll back", proc(_: MenuItem) =
      targetWin.startAction(wkRollback, r.app))

  # The same removal the app page offers: Uninstall | Forget missing copy | Remove from library
  win.rowMenu.addSeparator()
  if r.installed.isSome:
    win.rowMenu.addItem("Uninstall", proc(_: MenuItem) =
      targetWin.startAction(wkUninstall, r.app))
  elif r.status.state == "missing":
    win.rowMenu.addItem("Forget missing copy", proc(_: MenuItem) =
      targetWin.startAction(wkForgetMissing, r.app))
  else:
    win.rowMenu.addItem("Remove from library", proc(_: MenuItem) =
      targetWin.startAction(wkRemoveRepo, r.app))

  discard win.rowMenu.popup(win, max(8'f32, formX - 160), formY)
