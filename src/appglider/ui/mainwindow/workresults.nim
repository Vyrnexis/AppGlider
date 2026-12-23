# Included by librarywindow.nim; not a module.

proc startAppInstall*(win: MainWindow, app: App, isUpdate: bool)
proc showPage*(win: MainWindow, page: string, settingsSection = 0)
proc applyAppIconPng(win: MainWindow, app: App, png: Option[string])
proc startIconDiscovery(win: MainWindow, app: App, interactive = false)
proc openBuildChoicePicker(win: MainWindow, app: App,
                           choices: seq[tuple[pattern, name: string]],
                           autoInstall = true, isUpdate = false)
proc offerForceClose(win: MainWindow, appId, message: string)
proc offerForceCloseSkipped(win: MainWindow, skipped: seq[App])
proc chooseBuild(win: MainWindow, appId: string)
proc windowGone(win: MainWindow): bool
proc offerBuildChange(win: MainWindow, row: RowItem,
                      choices: seq[tuple[pattern, name: string]])

proc unpin(win: MainWindow, appId: string) =
  ## Drops a pin left behind by an app that is no longer in the library.
  if appId in win.pinnedIds:
    win.pinnedIds.excl appId
    setPinnedApps(win.settings, win.pinnedIds)
    win.saveSettingsSafe()

proc leaveAppPage(win: MainWindow, appId: string) =
  ## Goes back to the list when the app page shows an app that left the library.
  if win.openAppId == appId:
    win.openAppId = ""
    if win.activeView == avApp:
      win.setActiveView(avLibrary)

proc actionFailure(msg: WorkResultMsg): string =
  ## What could not be done, for the line that says why.
  case msg.kind
  of wkRollback: "Couldn't roll back " & msg.appName
  of wkForceClose: "Couldn't force close " & msg.appName
  of wkUninstall: "Couldn't uninstall " & msg.appName
  of wkRemoveRepo: "Couldn't remove " & msg.appName
  of wkForgetMissing: "Couldn't forget " & msg.appName
  of wkReplaceFile: "Couldn't replace " & msg.appName
  of wkProbeBuild: "Couldn't check the builds for " & msg.appName
  of wkInstall:
    (if msg.isUpdate: "Couldn't update " else: "Couldn't install ") & msg.appName
  of wkUpdateAll: UpdateFailedTitle
  of wkAddFile, wkMoveSelf: ""

proc reportFailure(win: MainWindow, msg: WorkResultMsg) =
  ## Says why the work failed, in the line and a dialog; when the app is running, offers
  ## to force close it instead.
  if msg.appRunning:
    win.showNotice(msg.error)
    win.offerForceClose(msg.appId, msg.error)
  else:
    let failure = actionFailure(msg)
    if failure.len > 0: win.failureDialog(failure, msg.error)
    else: win.showNotice(msg.error)

proc finishAction(win: MainWindow, msg: WorkResultMsg) =
  ## Reports a roll back, uninstall, force close, removal or forgotten copy.
  if msg.error.len > 0:
    if msg.kind == wkForceClose:
      win.startRunningScan()  # it may have closed some of its processes
    else:
      win.loadFromLibrary()  # a failed step can still have changed the library
    win.reportFailure(msg)
    return
  if msg.removed:
    win.unpin(msg.appId)
    win.leaveAppPage(msg.appId)
  case msg.kind
  of wkForceClose:
    if msg.closed:
      win.launchedAt.del msg.appId
    win.startRunningScan()
  of wkUninstall:
    win.launchedAt.del msg.appId
    win.loadFromLibrary()
    win.startRunningScan()
  else:
    win.loadFromLibrary()
  win.showNotice(msg.note)

proc showHeldForceCloses(win: MainWindow) =
  ## Reports finished force closes once no dialog is open: until then a result would write
  ## over the line of what the dialog is about, or put another dialog on top of it.
  showWaiting(win.heldForceCloses,
    proc(): bool = win.windowGone or modalForm() != nil,
    proc(msg: WorkResultMsg) = win.finishAction(msg))
  if win.heldForceCloses.len > 0 and not win.windowGone:
    if win.heldTimer == nil:
      win.heldTimer = newTimer(win, interval = HeldResultPollMs)
      win.heldTimer.onTimer = proc(_: Timer) = win.showHeldForceCloses()
    win.heldTimer.enabled = true
  elif win.heldTimer != nil:
    win.heldTimer.enabled = false

proc reportUpdateAll(win: MainWindow, msg: WorkResultMsg) =
  ## The line for a whole Update all, then what the user has to see or decide.
  if msg.error.len > 0:
    let text = failureNote(UpdateFailedTitle, msg.error)
    win.showNotice(win.withMovesNote(text))
    messageDlg(msg.error, mtWarning, {mbOK}, title = UpdateFailedTitle)
    return
  var summary = msg.summary
  summary.noteArrivals(win.allRows, win.statusMap)  # the rows were just reloaded
  let apps = win.allApps
  let message = summaryMessage(summary, apps)
  win.showNotice(win.withMovesNote(withWarnings(message, summary.warnings)))
  var steps: seq[proc()]
  if summary.stopped.len > 0:
    steps.add proc() =
      messageDlg(message, mtWarning, {mbOK}, title = UpdateStoppedTitle)
  let skipped = summary.skippedApps(apps)
  if skipped.len > 0:
    steps.add proc() = win.offerForceCloseSkipped(skipped)
  if summary.warnings.len > 0:
    steps.add proc() =
      messageDlg(summary.warnings.join("\n\n"), mtWarning, {mbOK},
                 title = CommandWarningTitle)
  if summary.errors.len > 0:
    steps.add proc() =
      messageDlg(summary.errorList(apps), mtWarning, {mbOK}, title = UpdateFailedTitle)
  # One app waits for its build to be chosen: ask now, as its own update would.
  if msg.multiBuildChoices.len == 1 and summary.choices.len <= 1:
    let waitingId = msg.multiBuildChoices[0].appId
    steps.add proc() = win.chooseBuild(waitingId)
  runInTurn(steps, proc(): bool = win.windowGone)

proc onWorkResult(msg: WorkResultMsg) {.nimcall.} =
  let win = gActiveWindow
  if win == nil: return
  defer:
    if not win.windowGone:  # not closed or quitting while a dialog was up
      win.syncSortButton()
      win.addPage.setWindowBusy(win.taskBusy)
      # Updates found on schedule are announced once the task that held them up is done.
      if msg.done and msg.kind != wkForceClose:
        win.notifyWhenIdle()
  case msg.kind
  of wkForceClose:
    win.forceRunning = false
    if win.forceStarted:
      joinThread(win.forceThread)  # the worker has posted this and is returning
      win.forceStarted = false
    win.heldForceCloses.add msg
    win.showHeldForceCloses()

  of wkRollback, wkUninstall, wkRemoveRepo, wkForgetMissing:
    win.actionRunning = false
    win.finishAction(msg)

  of wkAddFile:
    win.actionRunning = false
    win.addPage.showFileBusy("")
    if msg.cancelled:
      if win.activeView == avAdd:
        win.addPage.showPickedFile("", "", "", "", "", error = "Cancelled.")
      else:
        win.showNotice("Cancelled adding " & msg.appName & ".")
      return
    if msg.error.len > 0:
      if win.activeView == avAdd:
        win.addPage.showPickedFile("", "", "", "", "", error = msg.error)
      else:
        win.failureDialog("Couldn't add the file", msg.error)
      win.syncSortButton()  # the welcome and toolbar buttons waited for this task
      return
    win.pickedLocalIcon = none(string)
    win.pickedIdentify = false
    win.loadFromLibrary()
    if win.activeView == avAdd:
      win.activePage = npLibrary
      win.setActiveView(avLibrary)
      win.rebuildRows()
    win.showNotice("Added " & msg.appName & " to library." &
                   (if msg.note.len > 0: " " & msg.note else: ""))

  of wkReplaceFile:
    win.actionRunning = false
    if msg.error.len > 0:
      win.reportFailure(msg)
      return
    win.loadFromLibrary()
    win.showNotice("Replaced " & msg.appName & ".")

  of wkMoveSelf:
    win.actionRunning = false
    if msg.error.len > 0:
      win.failureDialog("Couldn't move AppGlider", msg.error)
      win.syncSortButton()  # the welcome and toolbar buttons waited for this task
      return
    try:
      selfupdate.recordMove(win.settings, msg.source, msg.path, win.settingsPath)
      let problems = updateSelfShortcuts(win.lib.shortcuts, msg.path)
      if problems.len > 0:
        win.showNotice(problems.join(" "))
    except CatchableError as e:
      win.failureDialog("Couldn't move AppGlider", describeError(e))
      return
    try:
      win.restartIntoImage(msg.path)
    except CatchableError as e:
      win.failureDialog("Couldn't start AppGlider in its new folder", describeError(e))

  of wkInstall:
    if not msg.done:
      win.progressMap[msg.appId] = msg.progress
      if msg.transferDetail.len > 0:
        win.transferMap[msg.appId] = msg.transferDetail
      else:
        win.transferMap.del(msg.appId)
      win.refreshRow(msg.appId)
      return
    win.workingAppId = ""
    win.progressMap.del(msg.appId)
    win.transferMap.del(msg.appId)
    if msg.appId in win.statusMap:
      var inp = win.statusMap[msg.appId]
      inp.working = ""
      if msg.release.isSome:
        inp.release = msg.release
      win.statusMap[msg.appId] = inp
    if msg.buildChoices.len > 0:
      win.buildChoicesCache[msg.appId] = msg.buildChoices
      win.loadFromLibrary()  # the repository may have moved while its builds were read
      let rowOpt = win.findRowById(msg.appId)
      if rowOpt.isSome:
        win.openBuildChoicePicker(rowOpt.get.app, msg.buildChoices,
                                  autoInstall = true, isUpdate = msg.isUpdate)
      else:
        win.showNotice(msg.error)
      return
    if msg.cancelled:
      win.loadFromLibrary()
      win.showNotice("Cancelled " & msg.appName & ".")
      return
    if msg.error.len > 0:
      win.loadFromLibrary()
      win.reportFailure(msg)
      return
    if msg.iconApplied:
      win.libraryList.clearIconCache(msg.appId)
      win.appPage.clearIconCache()
      win.trayAppsKey.setLen(0)
    win.loadFromLibrary()
    # The worker saved the AppImage's own icon when it has one; otherwise look on GitHub.
    if msg.findIcon and win.lib != nil:
      let rowOpt = win.findRowById(msg.appId)
      if rowOpt.isSome and not rowOpt.get.app.manual:
        win.startIconDiscovery(rowOpt.get.app, interactive = false)
    win.showNotice(win.withMovesNote(
      installNotice(msg.isUpdate, msg.appName, msg.release, msg.warnings)))

  of wkProbeBuild:
    win.workingAppId = ""
    win.progressMap.del(msg.appId)
    if msg.appId in win.statusMap:
      var inp = win.statusMap[msg.appId]
      inp.working = ""
      win.statusMap[msg.appId] = inp
    if msg.buildChoices.len > 0:
      if not msg.changing: win.buildChoicesCache[msg.appId] = msg.buildChoices
      win.loadFromLibrary()  # the repository may have moved while its builds were read
      let rowOpt = win.findRowById(msg.appId)
      if rowOpt.isSome and msg.changing:
        win.offerBuildChange(rowOpt.get, msg.buildChoices)
      elif rowOpt.isSome:
        win.openBuildChoicePicker(rowOpt.get.app, msg.buildChoices,
                                  autoInstall = true, isUpdate = msg.isUpdate)
      else:
        win.showNotice(msg.error)
      return
    if msg.cancelled:
      win.rebuildRows()
      win.showNotice("Cancelled " & msg.appName & ".")
      return
    if msg.error.len > 0:
      win.rebuildRows()
      win.reportFailure(msg)
      return
    if msg.release.isSome:
      var inp = win.statusMap.getOrDefault(msg.appId)
      inp.release = msg.release
      inp.error = ""
      win.statusMap[msg.appId] = inp
      let moved = win.takeMovesNote()
      if moved.len > 0:
        win.loadFromLibrary()
        win.showNotice(moved)
      else:
        win.rebuildRows()
      let rowOpt = win.findRowById(msg.appId)
      if rowOpt.isSome:
        win.startAppInstall(rowOpt.get.app, isUpdate = msg.isUpdate)

  of wkUpdateAll:
    if not msg.done:
      if msg.stepDone:
        win.progressMap.del(msg.appId)
        win.transferMap.del(msg.appId)
        var inp = win.statusMap.getOrDefault(msg.appId)
        inp.working = ""
        if msg.installed.isSome:
          inp.installed = msg.installed
        if msg.release.isSome:
          inp.release = msg.release
        if msg.error.len > 0:
          inp.error = msg.error
        win.statusMap[msg.appId] = inp
        win.rebuildRows()
      else:
        var inp = win.statusMap.getOrDefault(msg.appId)
        inp.working = if msg.working.len > 0: msg.working else: "Updating"
        win.statusMap[msg.appId] = inp
        win.progressMap[msg.appId] = msg.progress
        if msg.transferDetail.len > 0:
          win.transferMap[msg.appId] = msg.transferDetail
        else:
          win.transferMap.del(msg.appId)
        win.refreshRow(msg.appId)
      return
    win.updatingAll = false
    win.workingAppId = ""
    win.progressMap.clear()
    win.transferMap.clear()
    for inp in win.statusMap.mvalues:
      inp.working = ""
    for item in msg.multiBuildChoices:
      win.buildChoicesCache[item.appId] = item.choices
    win.loadFromLibrary()
    win.reportUpdateAll(msg)
