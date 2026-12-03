# Included by librarywindow.nim; not a module.

proc importEntries(win: MainWindow, parsed: ParsedCatalog, source: string) =
  let added = win.lib.importCatalog(parsed.entries).new.len
  win.loadFromLibrary()
  win.refreshSettingsPage()
  win.settingsPage.showCatalogNote(
    if added == 0:
      "Nothing new in " & source & ": its apps are already in your library."
    else:
      "Added " & $added & (if added == 1: " app" else: " apps") & " from " &
        source & ". Open an app to choose its icon.")

proc confirmCatalogImport(win: MainWindow, parsed: ParsedCatalog, source: string) =
  ## Shows a preview summary of a parsed catalog before adding its new entries.
  if win.lib == nil: return
  var plan: ImportPlan
  try:
    plan = win.lib.planImport(parsed.entries)
  except CatchableError as e:
    win.settingsPage.showCatalogNote(
      "Cannot import " & source & ": " & e.msg, isError = true)
    return
  let newEntries = plan.new
  let already = plan.existing.len

  let title = if parsed.name.len > 0: parsed.name else: source
  if newEntries.len == 0:
    win.settingsPage.showCatalogNote(
      "Nothing new in " & title & ": all " & $already &
      (if already == 1: " app is" else: " apps are") & " already in your library.")
    return

  var lines: seq[string]
  lines.add title
  var summary = "Add " & $newEntries.len & (if newEntries.len == 1: " new app" else: " new apps")
  if already > 0:
    summary.add " (" & $already & " already in your library)"
  summary.add ":"
  lines.add ""
  lines.add summary
  let shown = min(newEntries.len, 12)
  for i in 0 ..< shown:
    let e = newEntries[i]
    lines.add "  • " & e.name & " (" & e.repo & ")"
  if newEntries.len > shown:
    lines.add "  … and " & $(newEntries.len - shown) & " more"
  if parsed.skipped.len > 0:
    lines.add ""
    lines.add "Skipped " & $parsed.skipped.len &
      (if parsed.skipped.len == 1: " invalid entry." else: " invalid entries.")

  if messageDlg(lines.join("\n"), mtConfirmation, {mbYes, mbNo},
                title = "Import catalog") == mrYes:
    win.importEntries(parsed, title)

proc onCatalogFetchResult(msg: CatalogFetchResultMsg) {.nimcall.} =
  let win = gActiveWindow
  if win == nil: return
  if msg.error.len > 0:
    win.settingsPage.showCatalogNote(
      "Cannot fetch " & msg.source & ": " & msg.error, isError = true)
  else:
    win.confirmCatalogImport(msg.parsed, msg.source)

proc catalogFetchWorker(job: CatalogFetchJob) {.thread.} =
  {.cast(gcsafe).}:
    try:
      if job.lib == nil or job.lib.client == nil:
        runOnUi(CatalogFetchResultMsg(
          source: job.source,
          error: "Network client is not available in demo mode.",
        ), onCatalogFetchResult)
        return
      let raw = job.lib.client.catalogBytes(job.url, job.cancel)
      let parsed = catalogfile.parse(raw)
      runOnUi(CatalogFetchResultMsg(
        source: job.source,
        parsed: parsed,
      ), onCatalogFetchResult)
    except Cancelled:
      discard  # a newer fetch replaced this one, or the window is closing
    except CatchableError as e:
      runOnUi(CatalogFetchResultMsg(
        source: job.source,
        error: e.msg,
      ), onCatalogFetchResult)

proc startImportFromAddress(win: MainWindow) =
  if win.lib == nil: return
  var text = ""
  if not inputQuery("Import catalog from GitHub",
                    "Paste a GitHub link to a .toml catalog file:", text):
    return
  let trimmed = text.strip()
  if trimmed.len == 0: return
  var rawUrl = ""
  try:
    rawUrl = catalogAddress(trimmed)
  except CatchableError as e:
    win.settingsPage.showCatalogNote(e.msg, isError = true)
    return
  let source = extractFilename(rawUrl)
  win.settingsPage.showCatalogNote("Fetching " & source & "…")
  if win.catalogCancel != nil:
    win.catalogCancel.cancel()
  if win.catalogThreadStarted:
    joinThread(win.catalogThread)
    win.catalogThreadStarted = false
  if win.catalogCancel != nil:
    free(win.catalogCancel)
  win.catalogCancel = newCancelToken()
  createThread(win.catalogThread, catalogFetchWorker,
               CatalogFetchJob(lib: win.lib, url: rawUrl, source: source,
                               cancel: win.catalogCancel))
  win.catalogThreadStarted = true
