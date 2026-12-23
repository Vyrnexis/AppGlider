# Included by librarywindow.nim; not a module.

proc launchRefresh(win: MainWindow, toCheck: seq[App], force: bool) =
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

proc installedTargets(win: MainWindow): seq[App] =
  ## Only installs whose file is there: a missing or foreign copy has nothing to update.
  let installedRecs =
    try: win.lib.scan(win.lib.records())
    except CatchableError: initOrderedTable[string, Installed]()
  refreshTargets(win.allApps, installedRecs)

proc refreshReleases(win: MainWindow, force = false) =
  ## Checks the installed apps' releases on a worker (cheap ETag and page lookups) and
  ## delivers the results through `runOnUi`.
  if win.checking or win.lib == nil or win.quitting: return
  let toCheck = win.installedTargets()
  if toCheck.len == 0:
    win.lastCheckTime = epochTime()
    if force:
      if win.allApps.len > 0 and not win.hasInstalledApps:
        win.showNotice("No apps are installed yet, so only AppGlider itself is being checked.")
      win.setSidebarStatus(checkedLabel(win.lastCheckTime), win.sidebar.githubText)
    return
  win.launchRefresh(toCheck, force)

proc startRefresh*(win: MainWindow, force = true) =
  ## With `force`, the toolbar and tray command: a full check of the apps and of AppGlider
  ## itself. Without, the startup check of the apps, which reuses fresh answers.
  if win.lib == nil or win.quitting: return
  if force:
    gOfflineAttempts = 0
    if gOfflineTimer != nil:
      gOfflineTimer.enabled = false
    win.startSelfUpdateCheck(explicit = true)
  win.refreshReleases(force)

proc checkSingleApp*(win: MainWindow, app: App) =
  ## Checks one app's releases (installed or not), bypassing cache freshness.
  if win.lib == nil or win.quitting or app.manual: return
  if win.checking:
    win.showNotice("Already checking for updates.")
    return
  win.launchRefresh(@[app], force = true)

proc scheduledCheck*(win: MainWindow) =
  ## Checks AppGlider and the installed apps on the chosen schedule, without disturbing a
  ## running task; what they find is announced together once both are done.
  if win.lib == nil or win.quitting: return
  gOfflineAttempts = 0
  if automaticSelfCheck(win.settings):
    win.startSelfUpdateCheck(notify = true)
  let client = win.lib.client()
  if shouldRunScheduledAppChecks(checkIntervalHours(win.settings), win.taskBusy,
                                 win.checking, win.quitting,
                                 win.installedTargets().len > 0,
                                 client != nil and client.status.quotaLow()):
    gNotifyPending = true
    win.refreshReleases()
    gNotifyPending = gNotifyPending and win.checking

proc startRefreshForIds(win: MainWindow, appIds: seq[string]) =
  if win.checking or win.lib == nil or win.quitting: return
  var toCheck: seq[App]
  for app in win.installedTargets():
    if app.id in appIds:
      toCheck.add app
  if toCheck.len == 0:
    win.notifyWhenIdle()
    return
  win.launchRefresh(toCheck, force = false)

proc offlineRetry(win: MainWindow) =
  if win == nil or win.quitting or win.lib == nil:
    return
  if gSelfRetry:
    gSelfRetry = false
    win.startSelfUpdateCheck()
  let offlineIds = offlineAppIds(win.allRows, win.statusMap)
  if offlineIds.len > 0:
    win.startRefreshForIds(offlineIds)
  else:
    win.notifyWhenIdle()

proc stopLinkLookup(win: MainWindow) =
  ## Cancels the Link to GitHub lookup and waits for its worker; its result is dropped.
  inc win.linkGen
  if win.linkCancel != nil: win.linkCancel.cancel()
  if win.linkStarted:
    joinThread(win.linkThread)
    win.linkStarted = false
  if win.linkCancel != nil:
    free(win.linkCancel)
    win.linkCancel = nil

proc stopBackgroundWork*(win: MainWindow) =
  # Cancel every job first, so no join below waits on another job's network or copy.
  for token in [win.workCancel, win.checkCancel, win.lookupCancel, win.catalogCancel,
                win.iconCancel, win.selfCheckCancel, win.selfDownloadCancel,
                win.startupCancel, win.inspectCancel, win.linkCancel, win.desktopDbCancel]:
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
  if win.forceStarted:
    joinThread(win.forceThread)
    win.forceStarted = false
  win.forceRunning = false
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
  win.stopLinkLookup()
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
  Application.removeIdleHook("appglider.a11y")
  Application.onClipboardChange = nil
  if win.a11yTimer != nil:
    win.a11yTimer.free()
    win.a11yTimer = nil
  if win.a11y != nil:
    win.a11y.close()
    win.a11y = nil
  if win.checkTimer != nil:
    win.checkTimer.free()
    win.checkTimer = nil
  if win.startupTimer != nil:
    win.startupTimer.free()
    win.startupTimer = nil
  if win.cleanupTimer != nil:
    win.cleanupTimer.free()
    win.cleanupTimer = nil
  if win.heldTimer != nil:
    win.heldTimer.free()
    win.heldTimer = nil
  win.heldForceCloses.setLen(0)
  if win.launchTimer != nil:
    win.launchTimer.free()
    win.launchTimer = nil
  win.launchWatches.setLen(0)
  win.startFailures.setLen(0)
  if gOfflineTimer != nil:
    gOfflineTimer.free()
    gOfflineTimer = nil
  gOfflineAttempts = 0
  gNotifyPending = false
  gSelfNotify = false
  gSelfRetry = false
  if win.notifier != nil:
    win.notifier.close()
    win.notifier = nil
  if win.trayIcon != nil:
    win.trayIcon.destroy()
    win.trayIcon = nil
  if gActiveWindow == win:
    gActiveWindow = nil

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
