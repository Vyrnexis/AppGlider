# Included by librarywindow.nim; not a module.

proc applyAppIconPng(win: MainWindow, app: App, png: Option[string]) =
  if win.lib == nil: return
  win.lib.setIcon(app, png, refreshDatabase = false)
  win.libraryList.clearIconCache(app.id)
  win.appPage.clearIconCache()
  win.trayAppsKey.setLen(0)
  win.rebuildRows()
  win.startDesktopDbRefresh()

proc iconSaveFailed(win: MainWindow, e: ref Exception) =
  ## The chosen icon could not be saved: the line, and a dialog.
  let reason = describeError(e)
  win.showNotice("Icon could not be saved: " & reason)
  discard messageDlg(reason, mtWarning, {mbOK}, title = "Cannot save the icon")

proc onIconFetchResult(msg: IconFetchResultMsg) {.nimcall.} =
  let win = gActiveWindow
  if win == nil or win.lib == nil: return
  if msg.batch and msg.batchDone:
    win.settingsPage.showCatalogNote(
      if msg.batchFound == 0:
        "No additional icons were found on GitHub for the " & $msg.batchTotal &
        (if msg.batchTotal == 1: " app checked." else: " apps checked.")
      else:
        "Fetched icons for " & $msg.batchFound & " of " & $msg.batchTotal &
        (if msg.batchTotal == 1: " app." else: " apps."))
    return
  if msg.error.len > 0:
    if msg.interactive:
      win.showNotice("Could not find an icon for " & msg.appName & ": " & msg.error)
    return
  if msg.candidates.len == 0:
    if msg.interactive:
      win.showNotice("No icon found in " & msg.appName & "'s GitHub repository. Use Choose file… instead.")
    return
  let rowOpt = win.findRowById(msg.appId)
  if rowOpt.isNone: return
  # A search the user did not ask for must not replace an icon they chose meanwhile.
  if not msg.interactive and not win.lib.usesDefaultIcon(rowOpt.get.app): return
  win.iconCandidatesCache[msg.appId] = msg.candidates
  win.iconCandidateIdx[msg.appId] = 0
  try:
    win.applyAppIconPng(rowOpt.get.app, some(msg.candidates[0].png))
    if msg.interactive:
      var note = "Updated icon for " & msg.appName & " (" & msg.candidates[0].name & ")."
      if msg.candidates.len > 1:
        note.add " Click Find on GitHub again to try icon 2 of " & $msg.candidates.len & "."
      win.showNotice(note)
  except CatchableError as e:
    if msg.interactive:
      win.iconSaveFailed(e)

proc iconFetchWorker(job: IconFetchJob) {.thread.} =
  {.cast(gcsafe).}:
    if job.batch:
      var foundCount = 0
      var checkedCount = 0
      let client = if job.lib != nil: job.lib.client() else: nil
      if client != nil:
        for app in job.apps:
          if job.cancel.isCancelled: break
          if client.status.quotaLow(): break
          try:
            let found = icons.discoverIcons(client, app, job.cancel)
            inc checkedCount
            if found.len > 0:
              inc foundCount
              runOnUi(IconFetchResultMsg(
                appId: app.id, appName: app.name, batch: true,
                candidates: found,
              ), onIconFetchResult)
          except Cancelled:
            break
          except CatchableError:
            inc checkedCount
      runOnUi(IconFetchResultMsg(
        batch: true, batchDone: true,
        batchFound: foundCount, batchTotal: checkedCount,
      ), onIconFetchResult)
      return
    try:
      if job.lib == nil or job.lib.client() == nil:
        runOnUi(IconFetchResultMsg(
          appId: job.app.id, appName: job.app.name, interactive: job.interactive,
          error: "Network client is not available.",
        ), onIconFetchResult)
        return
      let found = icons.discoverIcons(job.lib.client(), job.app, job.cancel)
      runOnUi(IconFetchResultMsg(
        appId: job.app.id, appName: job.app.name, interactive: job.interactive,
        candidates: found,
      ), onIconFetchResult)
    except Cancelled:
      discard
    except CatchableError as e:
      runOnUi(IconFetchResultMsg(
        appId: job.app.id, appName: job.app.name, interactive: job.interactive,
        error: describeError(e),
      ), onIconFetchResult)

proc startBatchIconFetch(win: MainWindow) =
  if win.lib == nil: return
  var missing: seq[App]
  for app in win.allApps:
    if not app.manual:
      if win.lib.usesDefaultIcon(app):
        missing.add app
  if missing.len == 0:
    win.settingsPage.showCatalogNote("Every GitHub app in your library already has an icon.")
    return
  win.settingsPage.showCatalogNote(
    "Fetching icons for " & $missing.len &
    (if missing.len == 1: " app…" else: " apps…"))
  if win.iconCancel != nil:
    win.iconCancel.cancel()
  if win.iconThreadStarted:
    joinThread(win.iconThread)
    win.iconThreadStarted = false
  if win.iconCancel != nil:
    free(win.iconCancel)
  win.iconCancel = newCancelToken()
  createThread(win.iconThread, iconFetchWorker, IconFetchJob(
    lib: win.lib, apps: missing, batch: true, cancel: win.iconCancel))
  win.iconThreadStarted = true

proc startIconDiscovery(win: MainWindow, app: App, interactive = false) =
  if win.lib == nil or app.manual: return
  if interactive and app.id in win.iconCandidatesCache:
    let list = win.iconCandidatesCache[app.id]
    if list.len > 1:
      let nextIdx = (win.iconCandidateIdx.getOrDefault(app.id) + 1) mod list.len
      win.iconCandidateIdx[app.id] = nextIdx
      try:
        win.applyAppIconPng(app, some(list[nextIdx].png))
        win.showNotice("Icon " & $(nextIdx + 1) & " of " & $list.len &
                       " (" & list[nextIdx].name & ") for " & app.name & ".")
      except CatchableError as e:
        win.iconSaveFailed(e)
      return
  if interactive:
    win.showNotice("Looking for " & app.name & "'s icon on GitHub…")
  if win.iconCancel != nil:
    win.iconCancel.cancel()
  if win.iconThreadStarted:
    joinThread(win.iconThread)
    win.iconThreadStarted = false
  if win.iconCancel != nil:
    free(win.iconCancel)
  win.iconCancel = newCancelToken()
  createThread(win.iconThread, iconFetchWorker, IconFetchJob(
    lib: win.lib, app: app, interactive: interactive, cancel: win.iconCancel))
  win.iconThreadStarted = true
