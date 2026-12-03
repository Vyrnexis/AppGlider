# Included by librarywindow.nim; not a module.

proc startAppInstall*(win: MainWindow, app: App, isUpdate: bool)
proc showPage*(win: MainWindow, page: string, settingsSection = 0)
proc applyAppIconPng(win: MainWindow, app: App, png: Option[string])
proc startIconDiscovery(win: MainWindow, app: App, interactive = false)
proc openBuildChoicePicker(win: MainWindow, app: App,
                           choices: seq[tuple[pattern, name: string]],
                           autoInstall = true, isUpdate = false)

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

proc finishAction(win: MainWindow, msg: WorkResultMsg) =
  ## Reports a roll back, uninstall, force close, removal or forgotten copy.
  if msg.error.len > 0:
    if msg.kind == wkForceClose:
      win.startRunningScan()  # it may have closed some of its processes
    else:
      win.loadFromLibrary()  # a failed step can still have changed the library
    win.showNotice(msg.error)
    return
  case msg.kind
  of wkRollback:
    win.loadFromLibrary()
    win.showNotice("Rolled back " & msg.appName & ".")
  of wkForceClose:
    win.launchedAt.del msg.appId
    win.startRunningScan()
    win.showNotice("Closed " & msg.appName & ".")
  of wkUninstall:
    win.launchedAt.del msg.appId
    if msg.manual:  # an app added from a file leaves the library with its file
      win.unpin(msg.appId)
      win.leaveAppPage(msg.appId)
    win.loadFromLibrary()
    win.startRunningScan()
    win.showNotice("Uninstalled " & msg.appName & "." &
                   (if msg.note.len > 0: " " & msg.note else: ""))
  of wkRemoveRepo:
    win.unpin(msg.appId)
    win.leaveAppPage(msg.appId)
    win.loadFromLibrary()
    win.showNotice("Removed " & msg.appName & " from library.")
  of wkForgetMissing:
    if msg.manual:
      win.unpin(msg.appId)
      win.leaveAppPage(msg.appId)
    win.loadFromLibrary()
    win.showNotice("Forgot missing copy of " & msg.appName & ".")
  else:
    discard

proc onWorkResult(msg: WorkResultMsg) {.nimcall.} =
  let win = gActiveWindow
  if win == nil: return
  case msg.kind
  of wkRollback, wkUninstall, wkForceClose, wkRemoveRepo, wkForgetMissing:
    win.actionRunning = false
    win.finishAction(msg)

  of wkAddFile:
    win.actionRunning = false
    if msg.error.len > 0:
      if win.activeView == avAdd:
        win.addPage.showPickedFile("", "", "", "", "", error = msg.error)
      else:
        win.showNotice(msg.error)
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
      win.showNotice(msg.error)
      return
    win.loadFromLibrary()
    win.showNotice("Replaced " & msg.appName & ".")

  of wkMoveSelf:
    win.actionRunning = false
    if msg.error.len > 0:
      showMessage("Couldn't move AppGlider: " & msg.error)
      return
    try:
      selfupdate.recordMove(win.settings, msg.source, msg.path, win.settingsPath)
      let problems = win.updateSelfShortcuts(msg.path)
      if problems.len > 0:
        showMessage(problems.join(" "))
      win.restartIntoImage(msg.path)
    except CatchableError as e:
      showMessage("Couldn't move AppGlider: " & e.msg)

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
      win.showNotice(msg.error)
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
    let verb = if msg.isUpdate: "Updated " else: "Installed "
    let verTxt = if msg.release.isSome: " to " & versionText(msg.release.get.version) else: ""
    var note = verb & msg.appName & verTxt & "."
    if msg.warnings.len > 0:
      note &= " " & msg.warnings[0]
    win.showNotice(win.withMovesNote(note))

  of wkProbeBuild:
    win.workingAppId = ""
    win.progressMap.del(msg.appId)
    if msg.appId in win.statusMap:
      var inp = win.statusMap[msg.appId]
      inp.working = ""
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
      win.rebuildRows()
      win.showNotice("Cancelled " & msg.appName & ".")
      return
    if msg.error.len > 0:
      win.rebuildRows()
      win.showNotice(msg.error)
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
    var parts: seq[string]
    if msg.updatedCount > 0:
      parts.add("Updated " & $msg.updatedCount &
                (if msg.updatedCount == 1: " app." else: " apps."))
    if msg.skippedRunningCount > 0:
      parts.add("Skipped " & $msg.skippedRunningCount &
                (if msg.skippedRunningCount == 1: " running app." else: " running apps."))
    if msg.multiBuildChoices.len > 0:
      parts.add($msg.multiBuildChoices.len &
                (if msg.multiBuildChoices.len == 1: " app needs a build choice."
                 else: " apps need a build choice."))
    if msg.errorCount > 0:
      if msg.errorCount == 1 and msg.firstError.len > 0:
        parts.add(msg.firstError)
      else:
        parts.add($msg.errorCount & " updates failed.")
    if msg.stopped.len > 0:
      parts.add(msg.stopped)
    if msg.cancelled:
      parts.add("Update all cancelled.")
    if msg.firstWarning.len > 0:
      parts.add(msg.firstWarning)
    if parts.len == 0:
      parts.add("All apps are up to date.")
    win.showNotice(win.withMovesNote(parts.join(" ")))
