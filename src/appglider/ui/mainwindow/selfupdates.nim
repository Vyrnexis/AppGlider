# Included by librarywindow.nim; not a module.

proc onSelfUpdateResult(msg: SelfUpdateResultMsg) {.nimcall.} =
  let win = gActiveWindow
  if win == nil: return
  endSelfCheck(win.selfCheck, msg.tag, msg.failed, msg.checkedAt)
  win.syncSelfUpdateHint()
  win.syncSelfUpdateBanner()
  win.syncTrayMenu()  # the badge follows the offered version
  if win.activeView == avSettings:
    win.refreshSettingsPage()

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

proc startSelfUpdateCheck(win: MainWindow, explicit = false) =
  ## Asks about a newer AppGlider; `explicit` is a check the user asked for.
  if win.lib == nil or win.quitting: return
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
proc workBusy(win: MainWindow): bool

proc restartIntoImage(win: MainWindow, targetPath: string) =
  ## Starts `targetPath` and exits this instance. Raises on spawn failure so callers can
  ## report context.
  startImage(targetPath)
  win.quitting = true
  win.stopBackgroundWork()
  Application.terminate()

proc onSelfDownloadResult(msg: SelfDownloadResultMsg) {.nimcall.} =
  let win = gActiveWindow
  if win == nil: return
  if not msg.done:
    win.selfUpdateBanner.busyText =
      if msg.progress.isSome: "Updating… " & $msg.progress.get & "%"
      else: "Updating…"
    win.selfUpdateBanner.invalidate()
    return
  win.selfUpdating = false
  win.selfUpdateBanner.busyText = ""
  win.selfUpdateBanner.invalidate()
  if msg.cancelled:
    win.showNotice("AppGlider update cancelled.")
    return
  if msg.error.len > 0:
    win.showNotice("AppGlider update failed: " & msg.error)
    return
  if msg.downloaded.isSome and win.lib != nil:
    let done = msg.downloaded.get
    let problem = takeDownloadedSelf(win.lib.shortcuts, win.settings, win.settingsPath, done)
    if problem.len > 0:
      # Restarting now would take the sentence with it; the banner's button restarts.
      win.selfUpdateReadyPath = done.new
      win.selfUpdateReadyVersion = done.version
      win.syncSelfUpdateHint()
      win.syncSelfUpdateBanner()
      win.syncTrayMenu()
      if win.activeView == avSettings:
        win.refreshSettingsPage()
      win.showNotice(problem)
      return
    try:
      win.restartIntoImage(done.new)
    except CatchableError as e:
      # Keep the download offered, so the banner's button retries the restart
      # instead of downloading again.
      win.selfUpdateReadyPath = done.new
      win.selfUpdateReadyVersion = done.version
      win.syncSelfUpdateHint()
      win.syncSelfUpdateBanner()
      win.syncTrayMenu()
      if win.activeView == avSettings:
        win.refreshSettingsPage()
      win.showNotice("Downloaded AppGlider " & done.version &
                     ", but could not restart: " & e.msg)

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
      runOnUi(SelfDownloadResultMsg(done: true, error: e.msg), onSelfDownloadResult)

proc startSelfUpdateDownload*(win: MainWindow) =
  if win.selfUpdating or win.lib == nil: return
  if win.selfUpdateReadyPath.len > 0 and fileExists(win.selfUpdateReadyPath):
    try:
      win.restartIntoImage(win.selfUpdateReadyPath)
    except CatchableError as e:
      win.showNotice("Could not restart into updated AppGlider: " & e.msg)
    return
  let img = selfupdate.runningImage()
  let tag = win.selfCheck.found.tag
  if img.isNone or not selfupdate.canReplace(img.get) or tag.len == 0:
    let target = releasesPage(if tag.len > 0: win.selfCheck.found.url else: "")
    if isSafeWebUrl(target):
      discard openURL(target.cstring)
    return
  if win.workBusy:
    win.showNotice("Wait for the current install or update to finish first.")
    return
  if win.selfDownloadThreadStarted:
    joinThread(win.selfDownloadThread)
    win.selfDownloadThreadStarted = false
  if win.selfDownloadCancel != nil:
    free(win.selfDownloadCancel)
  win.selfDownloadCancel = newCancelToken()
  win.selfUpdating = true
  win.selfUpdateBanner.busyText = "Updating…"
  win.selfUpdateBanner.invalidate()
  createThread(win.selfDownloadThread, selfDownloadWorker, SelfDownloadJob(
    lib: win.lib,
    image: img.get,
    tag: tag,
    cancel: win.selfDownloadCancel,
  ))
  win.selfDownloadThreadStarted = true
