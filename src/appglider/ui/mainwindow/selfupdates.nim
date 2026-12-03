# Included by librarywindow.nim; not a module.

proc onSelfUpdateResult(msg: SelfUpdateResultMsg) {.nimcall.} =
  let win = gActiveWindow
  if win == nil: return
  win.selfUpdateState = SelfUpdate(
    checkedAt: msg.checkedAt,
    tag: msg.tag,
    failed: msg.failed,
  )
  win.selfUpdateHint = win.selfUpdateState.hint(
    selfupdate.runningImage(),
    ready = if win.selfUpdateReadyPath.len > 0: win.selfUpdateReadyVersion else: "")
  let newer = win.selfUpdateState.version()
  if newer.len > 0:
    win.selfUpdateVersion = newer
    win.selfUpdateUrl = win.selfUpdateState.url()
    win.selfUpdateDismissed = false
  win.syncSelfUpdateBanner()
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

proc startSelfUpdateCheck(win: MainWindow) =
  if win.lib == nil: return
  if win.selfCheckCancel != nil:
    win.selfCheckCancel.cancel()
  if win.selfCheckThreadStarted:
    joinThread(win.selfCheckThread)
    win.selfCheckThreadStarted = false
  if win.selfCheckCancel != nil:
    free(win.selfCheckCancel)
  win.selfCheckCancel = newCancelToken()
  win.selfUpdateHint = "Checking for updates…"
  if win.activeView == avSettings:
    win.refreshSettingsPage()
  createThread(win.selfCheckThread, selfUpdateWorker,
               SelfUpdateJob(lib: win.lib, cancel: win.selfCheckCancel))
  win.selfCheckThreadStarted = true

proc startSelfUpdateDownload*(win: MainWindow)
proc stopBackgroundWork*(win: MainWindow)
proc workBusy(win: MainWindow): bool

proc updateSelfShortcuts(win: MainWindow, targetPath: string): seq[string] =
  ## Updates AppGlider's launcher shortcut and autostart entry (if enabled) to
  ## point at `targetPath`, returning any non-fatal warning messages.
  let shortcuts = win.lib.shortcuts
  try:
    discard shortcuts.createLauncherShortcut([targetPath])
  except CatchableError as e:
    result.add "The menu shortcut was not updated: " & e.msg
  try:
    if shortcuts.autostartEnabled:
      discard shortcuts.enableAutostart([targetPath])
  except CatchableError as e:
    result.add "The login entry was not updated: " & e.msg

proc restartIntoImage(win: MainWindow, targetPath: string) =
  ## Spawns `targetPath` with `--after-update` in a clean environment and exits
  ## this instance. Raises on spawn failure so callers can report context.
  var environment: seq[(string, string)]
  for key, value in cleanEnvironment().pairs:
    environment.add (key, value)
  discard spawnProcess(@[targetPath, AfterUpdateFlag], environment,
                       parentDir(targetPath), "/dev/null")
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
    selfupdate.record(win.settings, done, win.settingsPath)
    discard win.updateSelfShortcuts(done.new)
    try:
      win.restartIntoImage(done.new)
    except CatchableError as e:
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
  if img.isNone or not selfupdate.canReplace(img.get) or win.selfUpdateState.tag.len == 0:
    let target =
      if win.selfUpdateUrl.len > 0: win.selfUpdateUrl
      else: "https://github.com/" & SelfUpdateRepo & "/releases"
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
    tag: win.selfUpdateState.tag,
    cancel: win.selfDownloadCancel,
  ))
  win.selfDownloadThreadStarted = true
