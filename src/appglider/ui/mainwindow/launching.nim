# Included by librarywindow.nim; not a module.

const LaunchPollMs = 100  ## how often waiting startup checks look at the clock

proc currentPlace(win: MainWindow): string =
  ## The page being looked at; the App page counts per app.
  result = $win.activeView
  if win.activeView == avApp: result.add " " & win.openAppId

proc showStartFailures(win: MainWindow) =
  ## Opens the dialogs of apps that could not start, once no other dialog is open.
  showWaiting(win.startFailures,
    proc(): bool = win.windowGone or modalForm() != nil,
    proc(failure: StartupFailure) =
      discard messageDlg(failure.text, mtWarning, {mbOK}, title = failure.title))

proc checkLaunches(win: MainWindow) =
  ## Looks at the launches whose moment has come. One that ended with an error is said on
  ## the line, and in a dialog when the user is still where they launched it.
  if win.windowGone: return
  for watch in takeDue(win.launchWatches):
    let failure = startupFailure(win.lib, watch)
    if failure.isNone: continue
    # It is gone: do not keep showing it as running for the launch grace.
    win.launchedAt.del watch.appId
    win.scannedRunning.excl watch.appId
    win.rebuildRows()
    win.startRunningScan()
    win.showNotice(failure.get.note)
    if failure.get.place == win.currentPlace:
      win.startFailures.add failure.get
  win.showStartFailures()
  if win.launchTimer != nil and win.launchWatches.len == 0 and win.startFailures.len == 0:
    win.launchTimer.enabled = false

proc watchStartup(win: MainWindow, watch: LaunchWatch) =
  win.launchWatches.add watch
  if win.launchTimer == nil:
    win.launchTimer = newTimer(win, interval = LaunchPollMs)
    win.launchTimer.onTimer = proc(_: Timer) = win.checkLaunches()
  win.launchTimer.enabled = true

proc launchApp(self: MainWindow, row: RowItem) =
  let win = self
  if win.lib == nil: return
  if row.installed.isNone:
    win.loadFromLibrary()  # the row is out of date
    return
  let app = row.app
  if app.id == win.workingAppId or
      win.statusMap.getOrDefault(app.id).working.len > 0:
    win.showNotice(waitToLaunchNote(app.name))
    return
  win.lib.reapProcesses()
  if win.lib.launchedProcess(app.id).isSome:
    win.showNotice(alreadyRunningNote(app.name))
    return
  var started: tuple[log: string, pid: int]
  try:
    started = win.lib.launchTracked(app, row.installed.get)
  except CatchableError as e:
    discard messageDlg(describeError(e), mtWarning, {mbOK},
                       title = launchFailedTitle(app.name))
    return
  win.scannedRunning.incl app.id
  win.launchedAt[app.id] = getMonoTime()
  win.rebuildRows()
  win.startRunningScan()
  win.showNotice(launchedNote(app.name))
  win.watchStartup(newLaunchWatch(app, started.log, started.pid, win.currentPlace))
