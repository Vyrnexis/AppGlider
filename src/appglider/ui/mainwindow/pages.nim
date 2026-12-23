# Included by librarywindow.nim; not a module.

proc exampleAppCount(): int =
  ## How many apps the bundled example list holds, 0 when it cannot be read.
  try: catalogfile.parse(ExampleCatalogText).entries.len
  except CatchableError: 0

proc wirePageCallbacks(win: MainWindow) =
  win.welcomeView.onAddApp = proc() =
    if win.sidebar.onNavigate != nil: win.sidebar.onNavigate(npAddApp)
  win.welcomeView.onImportFile = proc() =
    win.settingsPage.callbacks.onImportCatalog()
  win.welcomeView.onExampleList = proc() =
    win.settingsPage.callbacks.onExampleCatalog()
  win.welcomeView.setExampleCount(exampleAppCount())

  win.appPage.callbacks = AppPageCallbacks(
    onBack: proc() =
      win.openAppId = ""
      win.setActiveView(avLibrary)
      win.rebuildRows(),
    onLaunch: proc(app: App) =
      let rowOpt = win.findRowById(app.id)
      if rowOpt.isSome:
        win.launchApp(rowOpt.get),
    onPrimaryAction: proc(app: App, mode: string) =
      let rowOpt = win.findRowById(app.id)
      if rowOpt.isSome:
        win.handlePrimaryAction(rowOpt.get),
    onSetChannel: proc(app: App, includePrereleases: bool) =
      if win.lib == nil: return
      try:
        win.lib.setReleasePreference(app.id, includePrereleases)
        win.loadFromLibrary()
      except CatchableError as e:
        win.showNotice(describeError(e)),
    onSetHold: proc(app: App, held: bool) =
      if win.lib == nil: return
      try:
        win.lib.setUpdateHold(app.id, held)
        win.loadFromLibrary()
      except CatchableError as e:
        win.showNotice(describeError(e)),
    onSetPin: proc(app: App, pinned: bool) =
      if (app.id in win.pinnedIds) != pinned and not win.togglePin(app.id):
        win.appPage.showPinRefused(),
    onSetLaunchOptions: proc(app: App, argsText, envText: string) =
      if win.lib == nil: return
      try:
        let args = parseArguments(argsText)
        let env = parseEnvironment(envText)
        let options = LaunchOptions(arguments: args, environment: env)
        win.lib.setLaunchOptions(app.id, options, refreshDatabase = false)
        win.appPage.launchOptionsSaved(options)
        win.showNotice("Saved launch options for " & app.name & ".")
      except CatchableError as e:
        win.showNotice(describeError(e)),
    onReplaceFile: proc(app: App) =
      win.promptReplaceFile(app),
    onLinkRepo: proc(app: App) =
      win.promptLinkRepo(app),
    onRollback: proc(app: App) =
      win.startAction(wkRollback, app),
    onForceClose: proc(app: App) =
      win.startAction(wkForceClose, app),
    onUninstall: proc(app: App) =
      win.startAction(wkUninstall, app),
    onRemoveFromLibrary: proc(app: App) =
      win.startAction(wkRemoveRepo, app),
    onForgetMissing: proc(app: App) =
      win.startAction(wkForgetMissing, app),
    onOpenUrl: proc(url: string) =
      if isSafeWebUrl(url):
        discard openURL(url.cstring),
    onFindIcon: proc(app: App) =
      win.startIconDiscovery(app, interactive = true),
    onChooseIcon: proc(app: App) =
      if win.lib == nil: return
      let targetApp = app
      let dlg = newOpenDialog(win)
      dlg.title = "Choose icon for " & targetApp.name
      dlg.filters = @[("Images", "png;svg;jpg;jpeg;webp;ico;bmp;gif"), ("All files", "*")]
      dlg.execute(proc(ok: bool, files: seq[string]) =
        if not ok or files.len == 0: return
        try:
          let png = icons.normaliseUserIcon(readFile(files[0]))
          win.applyAppIconPng(targetApp, some(png))
          win.showNotice("Updated icon for " & targetApp.name & ".")
        except CatchableError as e:
          win.showNotice("Could not use that image: " & describeError(e))),
    onResetIcon: proc(app: App) =
      try:
        win.iconCandidatesCache.del(app.id)
        win.iconCandidateIdx.del(app.id)
        win.applyAppIconPng(app, none(string))
        win.showNotice("Reset icon for " & app.name & ".")
      except CatchableError as e:
        win.showNotice(describeError(e)),
    onCheckNow: proc(app: App) =
      win.checkSingleApp(app),
    onRepairShortcut: proc(app: App) =
      if win.lib == nil: return
      try:
        discard win.lib.repairShortcut(app, refreshDatabase = false)
        win.startDesktopDbRefresh()
        win.showNotice("Menu shortcut created or repaired for " & app.name & ".")
      except CatchableError as e:
        win.showNotice(describeError(e)),
    onChangeBuild: proc(app: App) =
      if win.lib == nil or app.manual: return
      let rowOpt = win.findRowById(app.id)
      if rowOpt.isSome:
        win.pickBuild(rowOpt.get),
    onRenameApp: proc(app: App) =
      if win.lib == nil or not app.manual: return
      var name = app.name
      if not inputQuery("Rename app", "Display name for " & app.name & ":", name):
        return
      let trimmed = name.strip()
      if trimmed.len == 0 or trimmed == app.name: return
      try:
        let renamed = win.lib.renameManualApp(app.id, trimmed, refreshDatabase = false)
        win.startDesktopDbRefresh()
        win.trayAppsKey.setLen(0)
        win.loadFromLibrary()
        win.syncOpenAppPage()
        win.showNotice("Renamed to " & renamed.name & ".")
      except CatchableError as e:
        win.showNotice(describeError(e)),
  )

  proc handleDroppedFiles(win: MainWindow, files: seq[string]) =
    for path in files:
      let fname = extractFilename(path)
      if not validFileName(fname):
        continue
      win.showPage("add")
      win.bringToFront()
      let updInfo = readUpdateInfo(path)
      let repoOpt = githubRepoFromUpdateInfo(updInfo)
      if repoOpt.isSome and not isOwnRepo(repoOpt.get):
        let repo = repoOpt.get
        let question = "Found GitHub repository " & repo & " inside " & fname & ".\n\n" &
          "Track automatic updates from GitHub instead of adding as a local file?"
        if messageDlg(question, mtConfirmation, {mbYes, mbNo},
                      title = "AppImage dropped") == mrYes:
          win.addPage.prefillRepo(repo)
          return
      win.inspectLocalAppImage(path)
      return
    if files.len > 0:
      win.showNotice("Drop a .AppImage file to add it to AppGlider.")

  win.onDropFiles = proc(_: Form, files: seq[string]) =
    win.handleDroppedFiles(files)

  win.addPage.callbacks = AddPageCallbacks(
    knownApps: proc(): seq[App] = win.allApps,
    onLookupRepo: proc(request: LookupRequest) =
      win.startRepoLookup(request),
    onCancelLookup: proc() =
      if win.lookupCancel != nil:
        win.lookupCancel.cancel(),
    onAddRepo: proc(installNow: bool) =
      if win.lib == nil: return
      let added = win.lib.addInspected(win.addPage.form)
      win.addPage.syncForm()
      if added.isNone: return
      let (app, warning) = added.get
      win.loadFromLibrary()
      if installNow:
        win.openAppPage(app)
        if warning.len > 0:
          win.showNotice(warning.strip())
        win.startAppInstall(app, isUpdate = false)
      else:
        win.activePage = npLibrary
        win.sidebar.activePage = npLibrary
        win.sidebar.invalidate()
        win.setActiveView(avLibrary)
        win.rebuildRows()
        win.showNotice(addedNote(app.name, warning)),
    onChooseRepoIcon: proc() =
      let dlg = newOpenDialog(win)
      dlg.title = "Choose icon"
      dlg.filters = @[("Images", "png;svg;jpg;jpeg;webp;ico;bmp;gif"), ("All files", "*")]
      dlg.execute(proc(ok: bool, files: seq[string]) =
        if not ok or files.len == 0: return
        try:
          let png = icons.normaliseUserIcon(readFile(files[0]))
          win.addPage.setCustomRepoIcon(extractFilename(files[0]), png)
        except CatchableError as e:
          win.showNotice("Could not use that image: " & describeError(e))),
    onChooseLocalFile: proc() =
      let dlg = newOpenDialog(win)
      dlg.title = "Choose AppImage"
      dlg.filters = @[("AppImage files", "AppImage;appimage"), ("All files", "*")]
      dlg.execute(proc(ok: bool, files: seq[string]) =
        if not ok or files.len == 0: return
        win.inspectLocalAppImage(files[0])),
    onConfirmAddFile: proc(filePath, name, version: string) =
      if win.lib == nil: return
      # The copy and its checks run on the work slot; `onWorkResult` reports them.
      let problem = win.workSlotProblem()
      if problem.len > 0:
        win.showNotice(problem)  # the picked file stays, to confirm again
        return
      var app: App
      try:
        app = manualApp(name, extractFilename(filePath))
      except CatchableError as e:
        win.addPage.showPickedFile("", "", "", "", "", error = describeError(e))
        return
      if not win.prepareWorkSlot(): return
      win.actionRunning = true
      win.addPage.showFileBusy("Adding " & app.name & "…")
      win.addPage.setWindowBusy(true)
      win.startWork(WorkJob(
        kind: wkAddFile,
        lib: win.lib,
        app: app,
        source: filePath,
        version: version,
        icon: win.pickedLocalIcon,
        identify: win.pickedIdentify,
        cancel: win.workCancel,
      )),
    onCancelFileAdd: proc() =
      if win.inspectStarted and win.inspectCancel != nil:
        win.inspectPending = ""
        win.inspectCancel.cancel()
        win.addPage.showFileBusy("Cancelling…")
      elif win.actionRunning and win.workCancel != nil:
        win.workCancel.cancel()
        win.addPage.showFileBusy("Cancelling…"),
  )

  win.settingsPage.callbacks = SettingsCallbacks(
    onThemeChanged: proc(themeName, accentName: string) =
      setAppearance(win.settings, themeName, accentName)
      win.saveSettingsSafe()
      let newTheme = buildAppTheme(themeName, accentName)
      win.applyAppTheme(newTheme),
    onCloseToTrayChanged: proc(on: bool) =
      setCloseToTray(win.settings, on)
      win.saveSettingsSafe()
      Application.stayAliveWhenHidden =
        on and win.trayIcon != nil and win.trayIcon.available,
    onAutostartChanged: proc(on: bool): string =
      if win.lib == nil: return "Library is not available."
      try:
        if on:
          discard win.lib.shortcuts.enableAutostart(launcherCommand())
        else:
          win.lib.shortcuts.disableAutostart()
      except CatchableError as e:
        return describeError(e),
    onNotifyUpdatesChanged: proc(on: bool) =
      setNotifyUpdates(win.settings, on)
      win.saveSettingsSafe(),
    onCheckIntervalChanged: proc(hours: int) =
      setCheckIntervalHours(win.settings, hours)
      win.saveSettingsSafe()
      if win.checkTimer != nil:
        restartSchedule(win.checkTimer, hours),
    onApplyCommand: proc(kind: CommandKind, text: string): CommandResult =
      win.applyInstallCommand(kind, text),
    onImportCatalog: proc() =
      if win.lib == nil: return
      let dlg = newOpenDialog(win)
      dlg.title = "Import catalog"
      dlg.filters = @[("AppGlider catalogs", "toml"), ("All files", "*")]
      dlg.execute(proc(ok: bool, files: seq[string]) =
        if not ok or files.len == 0: return
        let name = extractFilename(files[0])
        try:
          win.confirmCatalogImport(catalogfile.read(files[0]), name)
        except CatchableError as e:
          win.sayCatalog(cannotImportNote(name, describeError(e)), isError = true)),
    onImportFromAddress: proc() =
      win.startImportFromAddress(),
    onExampleCatalog: proc() =
      if win.lib == nil: return
      let name = extractFilename(ExampleCatalog)
      try:
        win.confirmCatalogImport(catalogfile.parse(ExampleCatalogText), name)
      except CatchableError as e:
        win.sayCatalog(cannotImportNote(name, describeError(e)), isError = true),
    onFetchMissingIcons: proc() =
      win.startBatchIconFetch(),
    onExportCatalog: proc() =
      if win.lib == nil: return
      let dlg = newSaveDialog(win)
      dlg.title = "Export catalog"
      dlg.filters = @[("TOML catalogs", "toml"), ("All files", "*")]
      dlg.execute(proc(ok: bool, files: seq[string]) =
        if not ok or files.len == 0: return
        try:
          let (dest, entries) = exportCatalog(win.lib, files[0])
          win.settingsPage.showCatalogNote(exportedNote(entries, extractFilename(dest)))
        except CatchableError as e:
          win.settingsPage.showCatalogNote(
            "Cannot export the catalog: " & describeError(e), isError = true)),
    onChooseInstallFolder: proc() =
      let dlg = newSelectFolderDialog(win)
      dlg.title = "Choose AppImage folder"
      if win.lib != nil:
        dlg.initialDir = win.lib.appsDir
      dlg.execute(proc(ok: bool, files: seq[string]) =
        if not ok or files.len == 0: return
        win.settingsPage.setFolderText(files[0])),
    onApplyInstallFolder: proc(text: string): string =
      win.applyInstallFolder(text),
    onMoveSelf: proc() =
      win.moveSelf(),
    onOpenUrl: proc(url: string) =
      if isSafeWebUrl(url):
        discard openURL(url.cstring),
    onCheckSelfUpdate: proc() =
      win.startSelfUpdateCheck(explicit = true),
  )

proc showPage*(win: MainWindow, page: string, settingsSection = 0) =
  ## Switches `win` directly to a named page (`library`, `updates`, `app`, `add`, `settings`).
  case page.strip().toLowerAscii
  of "library", "":
    win.activePage = npLibrary
    win.activeFilter = lfAll
    win.openAppId = ""
    win.setActiveView(avLibrary)
    win.rebuildRows()
  of "updates":
    win.activePage = npUpdates
    win.openAppId = ""
    win.setActiveView(avLibrary)
    win.rebuildRows()
  of "app":
    if win.allApps.len > 0:
      win.activePage = npLibrary
      win.openAppPage(win.allApps[0])
    else:
      win.showPage("library")
  of "add":
    win.activePage = npAddApp
    win.sidebar.activePage = npAddApp
    win.sidebar.invalidate()
    if win.addPage.startForm() and win.lookupCancel != nil:
      win.lookupCancel.cancel()
    win.setActiveView(avAdd)
  of "settings":
    win.activePage = npSettings
    win.sidebar.activePage = npSettings
    win.sidebar.invalidate()
    win.refreshSettingsPage()
    win.settingsPage.setSection(settingsSection)
    win.setActiveView(avSettings)
  else:
    win.showPage("library")
