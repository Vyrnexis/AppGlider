# Included by librarywindow.nim; not a module.

proc startupWorker(job: StartupJob) {.thread.} =
  {.cast(gcsafe).}:
    try:
      discard job.lib.refreshDefaultIcons(job.cancel)
    except CatchableError:
      discard
    try:
      discard job.lib.shortcuts.refreshShortcutNames(job.cancel)
    except CatchableError:
      discard
    try:
      discard job.lib.shortcuts.refreshShortcuts(job.cancel)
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

proc removeReplacedImageLater*(win: MainWindow) =
  ## After an update's restart the version that started this one may still be closing; its
  ## file goes once it has.
  let later = newTimer(win, interval = 10_000)
  later.onTimer = proc(t: Timer) =
    t.enabled = false
    if win.quitting: return
    try:
      selfupdate.cleanup(win.settings, settingsFile = win.settingsPath)
    except CatchableError:
      discard
  later.enabled = true
  win.cleanupTimer = later

proc dialogInTheWay(): bool =
  ## Tray commands reach the window past an open dialog, which blocks every other way to
  ## start something. They only bring that dialog forward.
  let dialog = modalForm()
  if dialog == nil: return false
  dialog.bringToFront()
  true

proc a11yForms*(win: MainWindow): seq[Form] =
  result = Application.forms
  if win != nil and Form(win) notin result:
    result.insert(Form(win), 0)

proc setupAccessibility*(win: MainWindow, connect = true) =
  ## Connects the Linux AT-SPI bridge so screen readers can inspect and operate the UI.
  ## A no-op when `NO_AT_BRIDGE=1` is set or no accessibility bus is present.
  if win.a11y != nil:
    win.a11y.close()
    win.a11y = nil
  if win.a11yTimer != nil:
    win.a11yTimer.free()
    win.a11yTimer = nil
  Application.removeIdleHook("appglider.a11y")
  win.a11y = newA11yController("AppGlider", connect = connect)
  if win.a11y.isAvailable:
    win.a11y.sync(win.a11yForms())
    let w = win
    var fromA11yTimer = false
    Application.addIdleHook("appglider.a11y", proc() =
      if w.a11y == nil or not w.a11y.isAvailable or w.quitting:
        return
      if fromA11yTimer:
        fromA11yTimer = false
        w.a11y.syncIfDirty(w.a11yForms())
      else:
        w.a11y.sync(w.a11yForms())
        w.a11y.pump())
    let t = newTimer(win, interval = 100)
    t.onTimer = proc(_: Timer) =
      if w.a11y != nil and w.a11y.isAvailable and not w.quitting:
        fromA11yTimer = true
        w.a11y.pump()
    t.enabled = true
    win.a11yTimer = t

proc setupDesktopIntegration*(win: MainWindow, iconPath: string) =
  ## Sets up the system tray icon, D-Bus desktop notifier + poll timer, and close-to-tray.
  let tray = newTrayIcon(win, tooltip = "AppGlider", iconPath = iconPath)
  tray.onClick = proc() =
    if win.visible:
      win.hide()
    else:
      win.bringToFront()
  win.trayUpdateItem = tray.addItem("Update all", proc() =
    if dialogInTheWay(): return
    win.bringToFront()
    win.showPage("updates")
    win.startUpdateAll(), enabled = false)
  tray.addItem("Open AppGlider", proc() =
    win.bringToFront())
  win.trayCheckItem = tray.addItem("Check for updates", proc() =
    if dialogInTheWay(): return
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

  # Startup and scheduled checks. The schedule is a timer of the chosen interval, which
  # Settings restarts when the choice changes.
  var autoCheck = newTimer(win)
  autoCheck.onTimer = proc(_: Timer) =
    if checkIntervalHours(win.settings) > 0:
      win.scheduledCheck()
  restartSchedule(autoCheck, checkIntervalHours(win.settings))
  win.checkTimer = autoCheck

  let timer = newTimer(win, interval = 250)
  timer.onTimer = proc(_: Timer) =
    if win.notifier != nil:
      win.notifier.poll()
  timer.enabled = true
  win.dbusTimer = timer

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
    if automaticSelfCheck(win.settings):
      win.startSelfUpdateCheck()
    if checkIntervalHours(win.settings) > 0:
      win.startRefresh(force = false)
  startupCheck.enabled = true
  win.startupTimer = startupCheck

  win.wireSelfBanner()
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
    let maximized = win.isMaximized
    win.settings.setBool("window/nim-maximized", maximized)
    let size =
      if maximized: windowSizeText(win.normalWidth, win.normalHeight)
      else: windowSizeText(win.width, win.height)
    if size.isSome:
      win.settings.setStr("window/nim-rect", size.get)
    win.saveSettingsSafe()
    # A quit request (SIGTERM, SIGINT) clears stayAliveWhenHidden for the close, so the
    # window is not just hidden then and background work stops before shutdown.
    if Application.stayAliveWhenHidden and closeToTray(win.settings) and
        tray.available and not win.quitting:
      action = caHide
      if takeFirstHideHint(win.settings):
        win.saveSettingsSafe()
        if win.notifier != nil:
          discard win.notifier.notify(FirstHideTitle, FirstHideText,
                                      timeoutMs = TrayMessageMs)
    else:
      win.quitting = true
      win.stopBackgroundWork()
