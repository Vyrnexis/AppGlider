# Included by librarywindow.nim; not a module.

proc applyInstallCommand(win: MainWindow, kind: CommandKind,
                         text: string): CommandResult =
  let (outcome, commands) = planInstallCommand(
    preferences.installCommands(win.settings), kind, text)
  if not outcome.changed: return outcome
  setInstallCommands(win.settings, commands)
  win.saveSettingsSafe()
  if win.lib != nil:
    win.lib.setInstallCommands(
      hooks.InstallCommands(before: commands.before, after: commands.after))
  outcome

proc readersBusy(win: MainWindow): bool =
  ## An icon lookup, repository lookup or the startup sweep is still running.
  (win.iconThreadStarted and running(win.iconThread)) or
    (win.lookupThreadStarted and running(win.lookupThread)) or
    (win.linkStarted and running(win.linkThread)) or
    (win.startupStarted and running(win.startupThread))

proc pauseRunningScan(win: MainWindow) =
  ## Waits for a running-apps scan (a short /proc pass) and drops any repeat it asked for;
  ## `startRunningScan` resumes. Its late result is ignored, since its thread is joined.
  win.runScanAgain = false
  if win.runScanStarted:
    joinThread(win.runScanThread)
    win.runScanStarted = false

proc applyInstallFolder(win: MainWindow, text: string): string =
  ## Uses the entered folder if it is valid and exists; returns the problem if not.
  let current = installFolder(win.settings,
                              if win.lib != nil: win.lib.appsDir else: "")
  if text == current: return ""
  let (folder, problem) = checkedFolder(text)
  if problem.len > 0: return problem
  if folder != current:
    let refusal = folderChangeProblem(folder, win.taskBusy, win.checking, win.readersBusy)
    if refusal.len > 0: return refusal
    setInstallFolder(win.settings, folder)
    win.saveSettingsSafe()
    if win.lib != nil:
      # Workers read `appsDir`: none may run while it changes.
      win.pauseRunningScan()
      win.lib.appsDir = folder
      win.loadFromLibrary()
      win.startRunningScan()
  win.refreshSettingsPage()

proc moveSelf(win: MainWindow) =
  ## Copies the running AppImage into the install folder, then starts the copy,
  ## which removes the old file.
  let running = selfupdate.runningImage()
  if running.isNone or win.lib == nil: return
  if win.taskBusy or win.checking:
    showMessage("Wait for the current task to finish, then try again.")
    return
  let image = running.get
  let folder = expandTilde(installFolder(win.settings, win.lib.appsDir))
  let target = folder / extractFilename(image)
  let question = moveSelfQuestion(folder, image, fileExists(target))
  if messageDlg(question, mtConfirmation, {mbYes, mbNo}, mbNo,
                "Move AppGlider here?") != mrYes:
    return
  # The copy runs on the work slot; `onWorkResult` restarts into it.
  if not win.prepareWorkSlot(): return
  win.actionRunning = true
  win.startWork(WorkJob(kind: wkMoveSelf, lib: win.lib, source: image, folder: folder,
                        cancel: win.workCancel))

proc inspectLocalAppImage(win: MainWindow, path: string)

proc onInspectResult(msg: InspectResultMsg) {.nimcall.} =
  let win = gActiveWindow
  # Only one read runs at a time, so this is its result, unless `stopBackgroundWork`
  # already joined it.
  if win == nil or not win.inspectStarted: return
  joinThread(win.inspectThread)  # the worker has posted this and is returning
  win.inspectStarted = false
  free(win.inspectCancel)
  win.inspectCancel = nil
  if win.inspectPending.len > 0:
    let next = win.inspectPending
    win.inspectPending = ""
    win.inspectLocalAppImage(next)
    return
  if msg.gen != win.inspectGen: return  # replaced by a later pick
  if msg.error.len > 0:
    win.addPage.showPickedFile("", "", "", "", "", error = msg.error)
    return
  win.pickedLocalIcon = msg.icon
  win.pickedIdentify = msg.identify
  win.addPage.showPickedFile(msg.path, msg.name, msg.version, msg.sizeText, msg.note)

proc inspectWorker(job: InspectJob) {.thread.} =
  var msg = InspectResultMsg(gen: job.gen, path: job.path)
  {.cast(gcsafe).}:
    try:
      msg.sizeText = formatBytes(getFileSize(job.path))
    except OSError:
      discard
    try:
      let info = place.describeAppImage(job.path, job.cancel)
      msg.icon = info.icon
      let shown = pickedDetails(job.path, info)
      msg.name = shown.name
      msg.version = shown.version
      msg.identify = shown.identify
      msg.note = shown.note
    except Cancelled:
      msg.error = "Cancelled."
      runOnUi(msg, onInspectResult)
      return
    except CatchableError as e:
      msg.error = describeError(e)
  runOnUi(msg, onInspectResult)

proc inspectLocalAppImage(win: MainWindow, path: string) =
  ## Reads a picked AppImage's details on a worker (it may unpack its icon);
  ## `onInspectResult` shows them. A pick while one is read waits for it.
  win.pickedLocalIcon = none(string)
  win.pickedIdentify = false
  inc win.inspectGen  # any result still on its way is for an earlier pick
  let fname = extractFilename(path)
  if not validFileName(fname):
    win.inspectPending = ""
    win.addPage.showPickedFile("", "", "", "", "",
      error = "Choose a file whose name ends in .AppImage.")
    return
  if win.inspectStarted:
    win.inspectPending = path
    return
  win.addPage.showFileBusy("Reading AppImage…")
  win.inspectCancel = newCancelToken()
  createThread(win.inspectThread, inspectWorker,
               InspectJob(path: path, gen: win.inspectGen, cancel: win.inspectCancel))
  win.inspectStarted = true
