# Included by librarywindow.nim; not a module.

var
  gOfflineTimer: Timer = nil
  gOfflineAttempts: int = 0
  gOfflineDue: MonoTime  ## when the waiting retry fires; a timer cannot say what is left
  gNotifyPending: bool = false  ## a scheduled run's app checks may announce what they find
  gSelfNotify: bool = false  ## a scheduled check of AppGlider may announce what it finds
  gSelfRetry: bool = false  ## a background check of AppGlider failed: try it again

proc offlineRetry(win: MainWindow)

proc onRunningScan(msg: RunningScanMsg) {.nimcall.} =
  let win = gActiveWindow
  # A result whose thread `stopBackgroundWork` already joined, or that a newer scan replaced.
  if win == nil or not win.runScanStarted or msg.gen != win.runScanGen: return
  joinThread(win.runScanThread)  # the worker has posted its last message and is returning
  win.runScanStarted = false
  if not msg.failed:
    var ids = msg.ids
    let now = getMonoTime()
    var expired: seq[string]
    for appId, at in win.launchedAt:
      if appId in ids or (now - at).inMilliseconds > int64(LaunchGraceSeconds * 1000):
        expired.add appId
      else:
        ids.incl appId
    for appId in expired:
      win.launchedAt.del appId
    if ids != win.scannedRunning:
      win.scannedRunning = ids
      win.rebuildRows()
  if win.runScanAgain:
    win.runScanAgain = false
    win.startRunningScan()

proc runningScanWorker(job: RunningScanJob) {.thread.} =
  var msg = RunningScanMsg(gen: job.gen)
  {.cast(gcsafe).}:
    try:
      msg.ids = job.lib.runningApps(job.apps)
    except CatchableError:
      msg.failed = true
  runOnUi(msg, onRunningScan)

proc startRunningScan(self: MainWindow, fromTimer = false) =
  ## Looks up which installed apps are running on a worker; `onRunningScan` applies the
  ## result. A timer tick while a scan runs is skipped; any other request runs once the
  ## current scan is done.
  let win = self
  if win.lib == nil or win.quitting: return
  if win.runScanStarted:
    if not fromTimer: win.runScanAgain = true
    return
  var apps: seq[App]
  for r in win.allRows:
    if r.installed.isSome and r.app.id notin win.demoRunning:
      apps.add r.app
  if apps.len == 0:
    win.lib.reapProcesses()  # a launch of an app uninstalled since may still need reaping
    win.launchedAt.clear()
    if win.scannedRunning.len > 0:
      win.scannedRunning.clear()
      win.rebuildRows()
    return
  inc win.runScanGen
  createThread(win.runScanThread, runningScanWorker,
               RunningScanJob(lib: win.lib, apps: apps, gen: win.runScanGen))
  win.runScanStarted = true

proc takeMovesNote(win: MainWindow): string =
  ## A sentence for each repository that moved on GitHub since the last note, or "".
  if win.lib == nil: return ""
  movesNote(win.lib.takeMoves())

proc withMovesNote(win: MainWindow, message: string): string =
  ## `message`, followed by any repository move not reported yet.
  joinNotes(message, win.takeMovesNote())

proc announceWaiting(win: MainWindow) =
  ## Notifies about newly waiting updates and records what waits now.
  let trayOk = win.trayIcon != nil and win.trayIcon.available
  let winVisibleFocused = win.visible and Application.activeForm == Form(win)
  let res = takeUpdateNotification(
    win.settings,
    waitingAppUpdates(win.allRows, win.statusMap),
    win.selfCheck.found,
    trayAvailable = trayOk,
    windowVisibleAndFocused = winVisibleFocused,
  )
  if res.changed:
    win.saveSettingsSafe()
  if res.send and win.notifier != nil:
    discard win.notifier.notify(
      res.title,
      res.body,
      @[NotifyAction(id: "updates", label: "View updates")],
      timeoutMs = TrayMessageMs,
    )

proc notifyWhenIdle(win: MainWindow) =
  ## Announces waiting updates, AppGlider's own among them, in one notification once the
  ## checks a scheduled run started have all finished and no task or retry is pending.
  let timerActive = gOfflineTimer != nil and gOfflineTimer.enabled
  if shouldNotifyWhenIdle(timerActive, gNotifyPending, gSelfNotify, win.selfCheck.running,
                          win.checking, win.taskBusy):
    gNotifyPending = false
    gSelfNotify = false
    win.announceWaiting()

proc retryWhenOffline(win: MainWindow, offlineCount: int): Option[int] =
  let timerActive = gOfflineTimer != nil and gOfflineTimer.enabled
  let plan = planOfflineRetry(
    timerActive,
    win.quitting,
    win.checking,
    win.selfCheck.running,
    gSelfRetry,
    offlineCount,
    gOfflineAttempts,
  )
  if plan.resetAttempts:
    gOfflineAttempts = 0
  if plan.startTimer:
    gOfflineAttempts = plan.nextAttempts
    if gOfflineTimer == nil:
      let timer = newTimer(win, interval = plan.delayMs)
      let targetWin = win
      timer.onTimer = proc(t: Timer) =
        t.enabled = false
        targetWin.offlineRetry()
      gOfflineTimer = timer
    else:
      gOfflineTimer.interval = plan.delayMs
    gOfflineTimer.enabled = true
    gOfflineDue = getMonoTime() + initDuration(milliseconds = plan.delayMs)
  let remaining =
    if timerActive: (gOfflineDue - getMonoTime()).inMilliseconds
    else: 0'i64
  offlineWaitSeconds(timerActive, remaining, plan)

proc onCheckResult(msg: CheckResultMsg) {.nimcall.} =
  let win = gActiveWindow
  if win == nil or win.quitting: return
  if msg.done:
    win.checking = false
    win.refreshBtn.enabled = true
    win.lastCheckTime = if msg.checkedAt > 0: msg.checkedAt else: epochTime()
    let checkedTxt =
      if msg.checkedAt > 0: checkedLabel(msg.checkedAt)
      else: win.sidebar.checkedText
    let ghTxt =
      if msg.githubLabel == "GitHub: limited": msg.githubLabel
      elif msg.offline: "GitHub: offline"
      elif msg.githubLabel.len > 0: msg.githubLabel
      else: win.sidebar.githubText
    win.setSidebarStatus(checkedTxt, ghTxt,
                         alert = msg.offline or ghTxt == "GitHub: limited")
    let moved = win.takeMovesNote()
    if moved.len > 0:
      win.loadFromLibrary()  # a moved app now has its new address
    else:
      win.rebuildRows()
    let offlineIds = offlineAppIds(win.allRows, win.statusMap)
    let retryDelay = win.retryWhenOffline(offlineIds.len)
    win.notifyWhenIdle()
    if not win.taskBusy:
      let notice = checkDrainNotice(
        win.allRows, win.statusMap, offlineIds.len > 0, retryDelay, moved)
      if notice.len > 0:
        win.showNotice(notice)
      elif win.noticeBanner.visible and
          win.noticeBanner.message.startsWith("Couldn't reach GitHub."):
        win.hideNotice()
    return

  var inp = win.statusMap.getOrDefault(msg.appId)
  applyCheckResult(inp, msg.info, msg.release, msg.error)
  win.statusMap[msg.appId] = inp
  win.rebuildRows()

type
  ParallelCheckState = object
    lock: Lock
    nextIdx: int
    anyOffline: bool
    lastChecked: float
    job: RefreshJob

proc checkOneApp(lib: Library, app: App, cancel: CancelToken, force: bool,
                 anyOffline: var bool, lastChecked: var float): bool =
  ## Checks a single app; returns false if cancelled and the loop should stop.
  if cancel.isCancelled:
    return false
  if app.manual:
    return true
  try:
    let info = lib.followingMoves(app, proc (cur: App): ReleaseInfo =
      lib.discoverReleases(cur, cancel, force = force, cheap = true))
    let ch = info.choice(app.includePrereleases)
    let rel = if ch.isSome: ch.get.release else: none(Release)
    let err = if ch.isSome: ch.get.error else: ""
    lastChecked = max(lastChecked, info.checkedAt)
    runOnUi(CheckResultMsg(
      appId: app.id,
      info: some(info),
      release: rel,
      error: err,
    ), onCheckResult)
  except Cancelled:
    return false
  except Unreachable as e:
    anyOffline = true
    runOnUi(CheckResultMsg(
      appId: app.id,
      error: e.msg,
      offline: true,
    ), onCheckResult)
  except CatchableError as e:
    runOnUi(CheckResultMsg(
      appId: app.id,
      error: e.msg,
    ), onCheckResult)
  true

proc parallelCheckWorker(statePtr: ptr ParallelCheckState) {.thread.} =
  {.cast(gcsafe).}:
    while true:
      if statePtr[].job.cancel.isCancelled:
        break
      var idx = -1
      withLock statePtr[].lock:
        if statePtr[].nextIdx < statePtr[].job.apps.len:
          idx = statePtr[].nextIdx
          inc statePtr[].nextIdx
      if idx < 0:
        break
      var offline = false
      var checked = 0.0
      let keepGoing = checkOneApp(
        statePtr[].job.lib,
        statePtr[].job.apps[idx],
        statePtr[].job.cancel,
        statePtr[].job.force,
        offline,
        checked,
      )
      withLock statePtr[].lock:
        if offline: statePtr[].anyOffline = true
        if checked > statePtr[].lastChecked: statePtr[].lastChecked = checked
      if not keepGoing:
        break

proc refreshWorker(job: RefreshJob) {.thread.} =
  var anyOffline = false
  var lastChecked = 0.0
  {.cast(gcsafe).}:
    let client = job.lib.client()
    let workerCount = checkWorkerCount(
      job.apps.len, client != nil and client.status.quotaPlentiful())
    if workerCount > 1:
      var state = ParallelCheckState(job: job)
      initLock(state.lock)
      var workers = newSeq[Thread[ptr ParallelCheckState]](workerCount)
      for i in 0 ..< workerCount:
        createThread(workers[i], parallelCheckWorker, addr state)
      for i in 0 ..< workerCount:
        joinThread(workers[i])
      deinitLock(state.lock)
      anyOffline = state.anyOffline
      lastChecked = state.lastChecked
    else:
      for app in job.apps:
        if not checkOneApp(job.lib, app, job.cancel, job.force, anyOffline, lastChecked):
          break

    let githubLabel =
      if client != nil:
        client.status.describe(
          client.retryUntil("api.github.com"),
          client.retryUntil("github.com"),
        ).label
      else:
        ""
    runOnUi(CheckResultMsg(
      done: true,
      offline: anyOffline,
      githubLabel: githubLabel,
      checkedAt: if lastChecked > 0: lastChecked else: epochTime(),
    ), onCheckResult)

proc onRepoLookupResult(msg: RepoLookupResultMsg) {.nimcall.} =
  let win = gActiveWindow
  if win == nil: return
  win.addPage.showRepoLookup(msg.repo, msg.name, msg.version, msg.description,
                             msg.error, msg.iconCandidates)

proc repoLookupWorker(job: RepoLookupJob) {.thread.} =
  {.cast(gcsafe).}:
    try:
      let info = job.lib.discoverReleases(job.app, job.cancel, force = false, cheap = false)
      let ch =
        if info.stable.isSome: info.stable
        elif info.preview.isSome: info.preview
        else: info.newerStable
      var ver = ""
      if ch.isSome:
        ver = versionText(ch.get.version)
      var foundIcons: seq[IconCandidate]
      if job.lib.client() != nil:
        try:
          foundIcons = icons.discoverIcons(job.lib.client(), job.app, job.cancel)
        except Cancelled:
          return
        except CatchableError:
          discard
      runOnUi(RepoLookupResultMsg(
        repo: job.app.repo,
        name: job.app.name,
        version: ver,
        description: job.app.description,
        iconCandidates: foundIcons,
      ), onRepoLookupResult)
    except Cancelled:
      discard  # a newer lookup replaced this one, or the window is closing
    except CatchableError as e:
      runOnUi(RepoLookupResultMsg(
        repo: job.app.repo,
        name: job.app.name,
        error: e.msg,
      ), onRepoLookupResult)

proc startRepoLookup(win: MainWindow, address, customName: string) =
  let (found, problem) = lookupApp(address, customName)
  if found.isNone:
    win.addPage.showRepoLookup("", "", "", "", error = problem)
    return
  let app = found.get
  if win.lib == nil:
    win.addPage.showRepoLookup(app.repo, app.name, "", app.description)
    return
  if win.lookupCancel != nil:
    win.lookupCancel.cancel()
  if win.lookupThreadStarted:
    joinThread(win.lookupThread)
    win.lookupThreadStarted = false
  if win.lookupCancel != nil:
    free(win.lookupCancel)
  win.lookupCancel = newCancelToken()
  createThread(win.lookupThread, repoLookupWorker,
               RepoLookupJob(lib: win.lib, app: app, cancel: win.lookupCancel))
  win.lookupThreadStarted = true
