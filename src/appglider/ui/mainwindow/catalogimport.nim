# Included by librarywindow.nim; not a module.

proc sayCatalog(win: MainWindow, message: string, isError = false) =
  ## Reports a catalog result in the Catalogs panel and above the library, where an
  ## import started from the welcome panel is watched.
  win.settingsPage.showCatalogNote(message, isError = isError)
  win.showNotice(message)

proc importEntries(win: MainWindow, parsed: ParsedCatalog, source: string) =
  var added = 0
  try:
    added = win.lib.importCatalog(parsed.entries).new.len
  except CatchableError as e:
    win.sayCatalog("Nothing was imported: " & describeError(e), isError = true)
    return
  win.loadFromLibrary()
  win.refreshSettingsPage()
  win.sayCatalog(catalogAddedNote(added, source))

proc confirmCatalogImport(win: MainWindow, parsed: ParsedCatalog, source: string) =
  ## Shows a preview summary of a parsed catalog before adding its new entries.
  if win.lib == nil: return
  var plan: ImportPlan
  try:
    plan = win.lib.planImport(parsed.entries)
  except CatchableError as e:
    win.sayCatalog(cannotImportNote(source, describeError(e)), isError = true)
    return
  let title = if parsed.name.len > 0: parsed.name else: source
  if plan.new.len == 0:
    win.sayCatalog(nothingNewNote(title, plan.existing.len))
    return

  if messageDlg(catalogQuestion(title, parsed, plan), mtConfirmation, {mbYes, mbNo},
                title = "Import catalog") == mrYes:
    win.importEntries(parsed, title)

proc onCatalogFetchResult(msg: CatalogFetchResultMsg) {.nimcall.} =
  let win = gActiveWindow
  if win == nil: return
  if msg.error.len > 0:
    win.settingsPage.showCatalogNote(cannotFetchNote(msg.source, msg.error), isError = true)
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
        error: describeError(e),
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
    win.settingsPage.showCatalogNote(describeError(e), isError = true)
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
