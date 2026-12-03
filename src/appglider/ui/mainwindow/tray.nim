# Included by librarywindow.nim; not a module.

proc startupWorker(job: StartupJob) {.thread.} =
  {.cast(gcsafe).}:
    try:
      discard job.lib.shortcuts.refreshShortcutNames(job.cancel)
    except CatchableError:
      discard
    try:
      discard job.lib.cleanupStale(job.cancel)
    except CatchableError:
      discard

proc startStartupSweep(win: MainWindow) =
  ## Renames menu entries whose names clash and sweeps crash leftovers, once, on a worker;
  ## `stopBackgroundWork` cancels and joins it.
  if win.lib == nil or win.startupStarted or win.quitting: return
  win.startupCancel = newCancelToken()
  createThread(win.startupThread, startupWorker,
               StartupJob(lib: win.lib, cancel: win.startupCancel))
  win.startupStarted = true

proc setupDesktopIntegration*(win: MainWindow, iconPath: string) =
  ## Sets up the system tray icon, D-Bus desktop notifier + poll timer, and close-to-tray.
  let tray = newTrayIcon(win, tooltip = "AppGlider", iconPath = iconPath)
  tray.onClick = proc() =
    if win.visible:
      win.hide()
    else:
      win.bringToFront()
  win.trayUpdateItem = tray.addItem("Update all", proc() =
    win.bringToFront()
    win.showPage("updates")
    if win.updatesBanner.onUpdateAll != nil:
      win.updatesBanner.onUpdateAll(win.updatesBanner), enabled = false)
  tray.addItem("Open AppGlider", proc() =
    win.bringToFront())
  win.trayCheckItem = tray.addItem("Check for updates", proc() =
    win.startRefresh())
  win.trayAppsMenu = tray.addSubmenu("Installed apps", enabled = false)
  tray.addSeparator()
  tray.addItem("Quit AppGlider", proc() =
    win.quitting = true
    win.stopBackgroundWork()
    Application.terminate())
  tray.show()
  win.trayIcon = tray
  win.trayIconPath = iconPath
  let updIcon = parentDir(iconPath) / "appglider-update.png"
  if fileExists(updIcon):
    win.trayUpdateIconPath = updIcon
  win.trayAppsKey.setLen(0)
  win.syncTrayMenu()

  let notifier = newNotifier("AppGlider", iconPath)
  notifier.onAction = proc(notificationId: uint32, actionKey: string) =
    win.bringToFront()
    if actionKey == "updates":
      win.showPage("updates")
  win.notifier = notifier

  let timer = newTimer(win, interval = 250)
  timer.onTimer = proc(_: Timer) =
    if win.notifier != nil:
      win.notifier.poll()
  timer.enabled = true
  win.dbusTimer = timer

  let autoCheck = newTimer(win, interval = 60_000)
  autoCheck.onTimer = proc(_: Timer) =
    let hours = checkIntervalHours(win.settings)
    if hours <= 0 or win.checking or win.workBusy:
      return
    let intervalSec = float(hours * 3600)
    if win.lastCheckTime <= 0.0:
      win.lastCheckTime = epochTime()
      return
    if epochTime() - win.lastCheckTime >= intervalSec:
      win.startRefresh(force = false)
  autoCheck.enabled = checkIntervalHours(win.settings) > 0
  win.checkTimer = autoCheck

  # Running apps: looked up every few seconds, also while hidden (the tray menu launches
  # them), less often then.
  let runScan = newTimer(win, interval = if win.visible: RunScanShownMs else: RunScanHiddenMs)
  runScan.onTimer = proc(_: Timer) =
    win.startRunningScan(fromTimer = true)
  runScan.enabled = true
  win.runScanTimer = runScan
  let shownHandler = win.onShow
  win.onShow = proc(sender: Control) =
    if shownHandler != nil: shownHandler(sender)
    if win.runScanTimer != nil: win.runScanTimer.interval = RunScanShownMs
    win.startRunningScan()
  let hiddenHandler = win.onHide
  win.onHide = proc(sender: Control) =
    if hiddenHandler != nil: hiddenHandler(sender)
    if win.runScanTimer != nil: win.runScanTimer.interval = RunScanHiddenMs
  let activateHandler = win.onActivate
  win.onActivate = proc(sender: Control) =
    if activateHandler != nil: activateHandler(sender)
    win.startRunningScan()
  win.startRunningScan()

  # Run a non-forced startup check shortly after the window opens (reusing fresh cache).
  let startupCheck = newTimer(win, interval = 300)
  startupCheck.onTimer = proc(t: Timer) =
    t.enabled = false
    if win.lib == nil: return
    win.startStartupSweep()
    win.startSelfUpdateCheck()
    if checkIntervalHours(win.settings) > 0:
      win.startRefresh(force = false)
  startupCheck.enabled = true
  win.startupTimer = startupCheck

  let ready = selfupdate.readyUpdate(win.settings, settingsFile = win.settingsPath)
  if ready.isSome:
    win.selfUpdateReadyPath = ready.get.path
    win.selfUpdateReadyVersion = ready.get.version
    win.syncSelfUpdateHint()
    win.syncSelfUpdateBanner()
    win.syncTrayMenu()

  Application.stayAliveWhenHidden = closeToTray(win.settings) and tray.available
  win.refreshSettingsPage()
  win.onClose = proc(sender: Form, action: var CloseAction) =
    let size = windowSizeText(win.width, win.height)
    if size.isSome:
      win.settings.setStr("window/nim-rect", size.get)
      win.saveSettingsSafe()
    # A quit request (SIGTERM, SIGINT) clears stayAliveWhenHidden for the close, so the
    # window is not just hidden then and background work stops before shutdown.
    if Application.stayAliveWhenHidden and closeToTray(win.settings) and
        tray.available and not win.quitting:
      action = caHide
    else:
      win.quitting = true
      win.stopBackgroundWork()
