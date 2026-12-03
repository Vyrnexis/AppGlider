# Included by librarywindow.nim; not a module.

proc showSelfState(win: MainWindow) =
  ## Brings the hint, banner, tray and About page up to date.
  win.syncSelfUpdateHint()
  win.syncSelfUpdateBanner()
  win.syncTrayMenu()  # the badge follows the offered version
  if win.activeView == avSettings:
    win.refreshSettingsPage()

proc hasInstalledApps(win: MainWindow): bool =
  ## Whether any app is installed with its file in place.
  for row in win.allRows:
    if row.installed.isSome: return true
  false

proc onSelfUpdateResult(msg: SelfUpdateResultMsg) {.nimcall.} =
  let win = gActiveWindow
  if win == nil or win.quitting: return
  let explicit = win.selfCheck.explicit
  endSelfCheck(win.selfCheck, msg.tag, msg.failed, msg.checkedAt)
  # Offline, the release page names no latest release, so any background failure retries.
  gSelfRetry = msg.failed and not explicit
  if explicit and not win.taskBusy and not win.checking:
    # Background checks stay silent; only a check the user asked for reports failure.
    if msg.failed:
      win.showNotice("Couldn't check for a new AppGlider version.")
    elif not win.hasInstalledApps:
      let version = win.selfCheck.found.version
      win.showNotice(if version.len > 0: "AppGlider " & version & " is available."
                     else: "AppGlider is up to date.")
  discard win.retryWhenOffline(offlineAppIds(win.allRows, win.statusMap).len)
  win.showSelfState()
  # AppGlider's own update joins the apps' in one notification.
  win.notifyWhenIdle()

proc selfUpdateWorker(job: SelfUpdateJob) {.thread.} =
  {.cast(gcsafe).}:
    let now = epochTime()
    try:
      let tagOpt = selfupdate.check(job.lib.client(), job.cancel)
      runOnUi(SelfUpdateResultMsg(
        tag: tagOpt.get(""),
        failed: false,
        checkedAt: now,
      ), onSelfUpdateResult)
    except Cancelled:
      discard
    except CatchableError:
      runOnUi(SelfUpdateResultMsg(
        tag: "",
        failed: true,
        checkedAt: now,
      ), onSelfUpdateResult)

proc startSelfUpdateCheck(win: MainWindow, explicit = false, notify = false) =
  ## Asks about a newer AppGlider; `explicit` is a check the user asked for, `notify` a
  ## scheduled one that may announce what it finds.
  if win.lib == nil or win.quitting: return
  gSelfNotify = gSelfNotify or notify
  let (start, reopened) = beginSelfCheck(win.selfCheck, win.settings, explicit)
  if reopened:
    win.saveSettingsSafe()
  if start:
    if win.selfCheckThreadStarted:
      joinThread(win.selfCheckThread)  # it has posted its answer
      win.selfCheckThreadStarted = false
    if win.selfCheckCancel != nil:
      free(win.selfCheckCancel)
    win.selfCheckCancel = newCancelToken()
    createThread(win.selfCheckThread, selfUpdateWorker,
                 SelfUpdateJob(lib: win.lib, cancel: win.selfCheckCancel))
    win.selfCheckThreadStarted = true
  win.selfUpdateHint = "Checking for updates…"
  if win.activeView == avSettings:
    win.refreshSettingsPage()

proc startSelfUpdateDownload*(win: MainWindow)
proc stopBackgroundWork*(win: MainWindow)

proc restartIntoImage(win: MainWindow, targetPath: string) =
  ## Starts `targetPath` and exits this instance. Raises when it is not an AppImage that
  ## can run, or cannot be started, so callers can report it.
  let problem = startProblem(targetPath)
  if problem.len > 0:
    raise newException(ValueError, problem)
  startImage(targetPath)
  win.quitting = true
  win.stopBackgroundWork()
  Application.terminate()

proc failureDialog(win: MainWindow, title, text: string) =
  ## A failure the user must act on: the notice, and a dialog.
  win.showNotice(title & ": " & text)
  discard messageDlg(text, mtWarning, {mbOK}, title = title)

proc restartSelf(win: MainWindow) =
  ## Starts the downloaded AppGlider, which waits for this one to quit, then quits.
  let refusal = restartRefusal(win.taskBusy, win.checking)
  if refusal.len > 0:
    win.showNotice(refusal)
    return
  let version = win.selfUpdateReadyVersion
  try:
    win.restartIntoImage(win.selfUpdateReadyPath)
  except CatchableError as e:
    win.failureDialog("Couldn't start AppGlider " & version, describeError(e))

proc openSelfRelease(win: MainWindow) =
  let tag = win.selfCheck.found.tag
  let target = releasesPage(if tag.len > 0: win.selfCheck.found.url else: "")
  if isSafeWebUrl(target):
    discard openURL(target.cstring)

proc wireSelfBanner(win: MainWindow) =
  win.selfUpdateBanner.activity = proc(): SelfActivity =
    (ready: win.selfUpdateReadyPath.len > 0,
     busy: win.taskBusy,
     checking: win.checking)
  win.selfUpdateBanner.onOpenNotes = proc(_: Control) =
    win.openSelfRelease()

proc onSelfDownloadResult(msg: SelfDownloadResultMsg) {.nimcall.} =
  let win = gActiveWindow
  if win == nil: return
  if not msg.done:
    if msg.progress.isSome:
      win.showNotice("Downloading AppGlider " & win.selfCheck.found.version & "… " &
                     $msg.progress.get & "%")
    return
  win.selfUpdating = false
  win.rebuildRows()  # the work slot is free again
  defer:
    if gActiveWindow == win:  # not closed while a dialog was up
      win.notifyWhenIdle()
  if msg.cancelled:
    win.showNotice("AppGlider update cancelled.")
    return
  if msg.error.len > 0:
    win.failureDialog("Couldn't update AppGlider", msg.error)
    return
  if msg.downloaded.isSome and win.lib != nil:
    let done = msg.downloaded.get
    var problem = ""
    try:
      problem = takeDownloadedSelf(win.lib.shortcuts, win.settings, win.settingsPath, done)
    except CatchableError as e:
      win.failureDialog("Couldn't update AppGlider", describeError(e))
      return
    # The restart is the user's to choose: the banner offers it.
    win.selfUpdateReadyPath = done.new
    win.selfUpdateReadyVersion = done.version
    win.showSelfState()
    let message = readyMessage(done.version, problem)
    win.showNotice(message)
    if not win.visible and win.notifier != nil:
      discard win.notifier.notify("AppGlider", message, timeoutMs = TrayMessageMs)

proc selfDownloadWorker(job: SelfDownloadJob) {.thread.} =
  {.cast(gcsafe).}:
    var lastPct = -1
    var lastReport = getMonoTime()
    let progressCb: Progress = proc (message: string, received, total: int64) {.closure, gcsafe.} =
      if total > 0:
        let pct = int(clamp((received * 100) div total, 0'i64, 100'i64))
        let now = getMonoTime()
        let elapsed = float((now - lastReport).inNanoseconds) / 1e9
        if pct != lastPct and (pct == 100 or elapsed >= 0.1):
          lastPct = pct
          lastReport = now
          runOnUi(SelfDownloadResultMsg(
            done: false,
            progress: some(pct),
          ), onSelfDownloadResult)
    try:
      let res = selfupdate.downloadUpdate(
        job.lib.client(), job.image, job.tag, job.lib.cacheDir, job.cancel, progressCb)
      runOnUi(SelfDownloadResultMsg(
        done: true,
        downloaded: some(res),
      ), onSelfDownloadResult)
    except Cancelled:
      runOnUi(SelfDownloadResultMsg(done: true, cancelled: true), onSelfDownloadResult)
    except CatchableError as e:
      runOnUi(SelfDownloadResultMsg(done: true, error: describeError(e)),
              onSelfDownloadResult)

proc startSelfUpdateDownload*(win: MainWindow) =
  ## The banner's button: restarts into a downloaded AppGlider, else downloads the one
  ## found next to the running AppImage, else opens the release page.
  if win.lib == nil: return
  if win.selfUpdateReadyPath.len > 0:
    win.restartSelf()
    return
  let img = selfupdate.runningImage()
  let tag = win.selfCheck.found.tag
  if img.isNone or not selfupdate.canReplace(img.get) or tag.len == 0:
    win.openSelfRelease()
    return
  if win.taskBusy:
    win.showNotice(WaitTip)
    return
  if win.selfDownloadThreadStarted:
    joinThread(win.selfDownloadThread)
    win.selfDownloadThreadStarted = false
  if win.selfDownloadCancel != nil:
    free(win.selfDownloadCancel)
  win.selfDownloadCancel = newCancelToken()
  win.selfUpdating = true
  win.showNotice("Downloading AppGlider " & win.selfCheck.found.version & "…")
  win.rebuildRows()  # other tasks wait for it
  createThread(win.selfDownloadThread, selfDownloadWorker, SelfDownloadJob(
    lib: win.lib,
    image: img.get,
    tag: tag,
    cancel: win.selfDownloadCancel,
  ))
  win.selfDownloadThreadStarted = true
