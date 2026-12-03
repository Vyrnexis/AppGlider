# Included by librarywindow.nim; not a module.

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
  var parts: seq[string]
  for (name, _, newRepo) in win.lib.takeMoves():
    parts.add name & " moved to " & newRepo & " on GitHub; AppGlider now uses the new address."
  parts.join(" ")

proc withMovesNote(win: MainWindow, message: string): string =
  ## `message`, followed by any repository move not reported yet.
  let moved = win.takeMovesNote()
  if moved.len == 0: message
  elif message.len == 0: moved
  else: message & " " & moved

proc onCheckResult(msg: CheckResultMsg) {.nimcall.} =
  let win = gActiveWindow
  if win == nil: return
  if msg.done:
    win.checking = false
    win.refreshBtn.enabled = true
    win.lastCheckTime = if msg.checkedAt > 0: msg.checkedAt else: epochTime()
    let checkedTxt =
      if msg.checkedAt > 0:
        "Checked " & fromUnixFloat(msg.checkedAt).local.format("HH:mm")
      else:
        win.sidebar.checkedText
    let ghTxt =
      if msg.offline: "GitHub: offline"
      elif msg.githubLabel.len > 0: msg.githubLabel
      else: win.sidebar.githubText
    win.setSidebarStatus(checkedTxt, ghTxt, alert = msg.offline)
    let moved = win.takeMovesNote()
    if moved.len > 0:
      win.loadFromLibrary()  # a moved app now has its new address
      win.showNotice(moved)
    else:
      win.rebuildRows()
    if win.notifier != nil and notifyUpdates(win.settings):
      var waiting = initOrderedTable[string, string]()
      for r in win.allRows:
        if r.status.mode == "update":
          let inp = win.statusMap.getOrDefault(r.app.id)
          let wv = waitingVersion(r.app, r.installed, inp.release, inp.info)
          waiting[r.app.id] = wv.get("update")
      if waiting.len > 0:
        let prev = notifiedVersions(win.settings)
        var anyNew = false
        for id, ver in waiting:
          if prev.getOrDefault(id) != ver:
            anyNew = true
            break
        if anyNew:
          setNotifiedVersions(win.settings, waiting)
          win.saveSettingsSafe()
          let summary =
            if waiting.len == 1: "1 AppImage update available"
            else: $waiting.len & " AppImage updates available"
          discard win.notifier.notify(
            summary,
            "Open AppGlider to review and install updates.",
            @[NotifyAction(id: "updates", label: "View updates")],
          )
    return

  var inp = win.statusMap.getOrDefault(msg.appId)
  inp.refreshing = false
  if msg.info.isSome:
    inp.info = msg.info
    inp.release = msg.release
    inp.error = msg.error
    inp.refreshError = ""
  elif msg.error.len > 0:
    inp.refreshError = msg.error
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
    let useParallel = job.apps.len > 1 and client != nil and client.status.quotaPlentiful()
    if useParallel:
      var state = ParallelCheckState(job: job)
      initLock(state.lock)
      let workerCount = min(4, job.apps.len)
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

    let desc = client.status.describe(
      client.retryUntil("api.github.com"),
      client.retryUntil("github.com"),
    )
    runOnUi(CheckResultMsg(
      done: true,
      offline: anyOffline,
      githubLabel: desc.label,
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
  var app: App
  try:
    let nameOpt = if customName.strip().len > 0: some(customName.strip()) else: none(string)
    app = customApp(address, nameOpt)
  except ValueError as e:
    win.addPage.showRepoLookup("", "", "", "", error = e.msg)
    return
  if isOwnRepo(app.repo):
    win.addPage.showRepoLookup("", "", "", "", error = OwnRepoNote)
    return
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
