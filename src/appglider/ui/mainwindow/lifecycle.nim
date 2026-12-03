# Included by librarywindow.nim; not a module.

proc startRefresh*(win: MainWindow, force = true) =
  ## Spawns a background thread to check installed apps for releases (with cheap ETag/page
  ## lookups) and delivers results via `runOnUi`.
  if win.checking or win.lib == nil: return
  if force:
    win.startSelfUpdateCheck(explicit = true)
  # Only installs whose file is there: a missing or foreign copy has nothing to update.
  let installedRecs =
    try: win.lib.scan(win.lib.records())
    except CatchableError: initOrderedTable[string, Installed]()
  let toCheck = refreshTargets(win.allApps, installedRecs)
  if toCheck.len == 0:
    win.lastCheckTime = epochTime()
    win.announceWaiting()  # nothing waits any more, so nothing stays announced
    if force:
      let checkedTxt = "Checked " & fromUnixFloat(win.lastCheckTime).local.format("HH:mm")
      win.setSidebarStatus(checkedTxt, win.sidebar.githubText)
    return

  if win.checkThreadStarted:
    joinThread(win.checkThread)
    win.checkThreadStarted = false
  if win.checkCancel != nil:
    free(win.checkCancel)
  win.checkCancel = newCancelToken()
  win.checking = true
  win.refreshBtn.enabled = false
  win.sidebar.checkedText = "Checking…"
  win.sidebar.invalidate()

  for app in toCheck:
    var inp = win.statusMap.getOrDefault(app.id)
    inp.refreshing = true
    inp.refreshError = ""
    win.statusMap[app.id] = inp
  win.rebuildRows()

  let job = RefreshJob(lib: win.lib, apps: toCheck, cancel: win.checkCancel, force: force)
  createThread(win.checkThread, refreshWorker, job)
  win.checkThreadStarted = true

proc stopBackgroundWork*(win: MainWindow) =
  # Cancel every job first, so no join below waits on another job's network or copy.
  for token in [win.workCancel, win.checkCancel, win.lookupCancel, win.catalogCancel,
                win.iconCancel, win.selfCheckCancel, win.selfDownloadCancel,
                win.startupCancel, win.inspectCancel, win.desktopDbCancel]:
    if token != nil:
      token.cancel()
  if win.runScanTimer != nil:
    win.runScanTimer.free()
    win.runScanTimer = nil
  win.runScanAgain = false
  if win.runScanStarted:
    joinThread(win.runScanThread)
    win.runScanStarted = false
  if win.workThreadStarted:
    joinThread(win.workThread)
    win.workThreadStarted = false
  if win.workCancel != nil:
    free(win.workCancel)
    win.workCancel = nil
  win.workingAppId = ""
  win.updatingAll = false
  win.actionRunning = false
  if win.checkThreadStarted:
    joinThread(win.checkThread)
    win.checkThreadStarted = false
  if win.checkCancel != nil:
    free(win.checkCancel)
    win.checkCancel = nil
  if win.lookupThreadStarted:
    joinThread(win.lookupThread)
    win.lookupThreadStarted = false
  if win.lookupCancel != nil:
    free(win.lookupCancel)
    win.lookupCancel = nil
  if win.catalogThreadStarted:
    joinThread(win.catalogThread)
    win.catalogThreadStarted = false
  if win.catalogCancel != nil:
    free(win.catalogCancel)
    win.catalogCancel = nil
  if win.iconThreadStarted:
    joinThread(win.iconThread)
    win.iconThreadStarted = false
  if win.iconCancel != nil:
    free(win.iconCancel)
    win.iconCancel = nil
  if win.selfCheckThreadStarted:
    joinThread(win.selfCheckThread)
    win.selfCheckThreadStarted = false
  if win.selfCheckCancel != nil:
    free(win.selfCheckCancel)
    win.selfCheckCancel = nil
  if win.selfDownloadThreadStarted:
    joinThread(win.selfDownloadThread)
    win.selfDownloadThreadStarted = false
  if win.selfDownloadCancel != nil:
    free(win.selfDownloadCancel)
    win.selfDownloadCancel = nil
  win.selfUpdating = false
  win.selfCheck.running = false
  win.inspectPending = ""
  if win.inspectStarted:
    joinThread(win.inspectThread)
    win.inspectStarted = false
  if win.inspectCancel != nil:
    free(win.inspectCancel)
    win.inspectCancel = nil
  if win.startupStarted:
    joinThread(win.startupThread)
    win.startupStarted = false
  if win.startupCancel != nil:
    free(win.startupCancel)
    win.startupCancel = nil
  win.desktopDbAgain = false
  if win.desktopDbStarted:
    joinThread(win.desktopDbThread)
    win.desktopDbStarted = false
  if win.desktopDbCancel != nil:
    free(win.desktopDbCancel)
    win.desktopDbCancel = nil
  if win.dbusTimer != nil:
    win.dbusTimer.free()
    win.dbusTimer = nil
  if win.checkTimer != nil:
    win.checkTimer.free()
    win.checkTimer = nil
  if win.startupTimer != nil:
    win.startupTimer.free()
    win.startupTimer = nil
  if win.notifier != nil:
    win.notifier.close()
    win.notifier = nil
  if win.trayIcon != nil:
    win.trayIcon.destroy()
    win.trayIcon = nil
  if gActiveWindow == win:
    gActiveWindow = nil

proc workBusy(win: MainWindow): bool =
  win.workingAppId.len > 0 or win.updatingAll or win.actionRunning

proc startDesktopDbRefresh(win: MainWindow)

proc onDesktopDbDone(msg: DesktopDbMsg) {.nimcall.} =
  let win = gActiveWindow
  if win == nil or not win.desktopDbStarted: return
  joinThread(win.desktopDbThread)  # the worker has posted this and is returning
  win.desktopDbStarted = false
  free(win.desktopDbCancel)
  win.desktopDbCancel = nil
  if win.desktopDbAgain:
    win.desktopDbAgain = false
    win.startDesktopDbRefresh()

proc desktopDbWorker(job: DesktopDbJob) {.thread.} =
  {.cast(gcsafe).}:
    try:
      job.lib.updateDesktopDatabase(job.cancel)
    except CatchableError:
      discard
  runOnUi(DesktopDbMsg(done: true), onDesktopDbDone)

proc startDesktopDbRefresh(win: MainWindow) =
  ## Refreshes the desktop menu's cache on a worker. A request while one runs repeats it
  ## once that is done, since that run may have read the files before this change.
  if win.lib == nil or win.quitting: return
  if win.desktopDbStarted:
    win.desktopDbAgain = true
    return
  win.desktopDbCancel = newCancelToken()
  createThread(win.desktopDbThread, desktopDbWorker,
               DesktopDbJob(lib: win.lib, cancel: win.desktopDbCancel))
  win.desktopDbStarted = true
