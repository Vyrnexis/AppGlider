## AppGlider main window and pages (Library, Updates, App details, Add app, Settings).
## Uses nimvcl's `form` macro with owner-drawn Sidebar, SelfUpdateBanner,
## UpdatesBanner and LibraryList, embedded pages, desktop integration
## (TrayIcon + D-Bus Notifier), and background work delivered via `runOnUi`.

import std/[locks, math, monotimes, options, os, sets, strutils, tables, times]
from sdl3 import openURL
import ./toolkit
import ../core/[cancel, catalog, catalogfile, preferences, qtini]
import ../github/[assets, download, http, icons, releaseinfo, status]
import ../install/[appimage, hooks, launchoptions, library, linking, manual, place,
                   records, selfupdate, shortcuts, updateall]
import ./[a11y, addpage, appstatus, notes, settingspage, theme]
import ./[banners, drawhelpers, filterheader, librarylist, metrics, refreshbutton, sidebar]
import ./[actionrules, addrules, checkrules, launchrules, linkrules, notices, selfrules, viewlogic, welcomeview]
import ./mainwindow/settingshelpers
import ./apppage

export banners, filterheader, librarylist, metrics, refreshbutton, sidebar

const
  RunScanShownMs = 2_000  ## how often running apps are looked up while the window is shown
  RunScanHiddenMs = 5_000  ## the same while it is hidden to the tray
  HeldResultPollMs = 200  ## how often a result held back by a dialog looks again
  LaunchGraceSeconds = 10.0
    ## how long a fresh launch counts as running before a scan sees it (terminal apps
    ## start through the desktop, so their AppImage appears a little later)

type
  ActiveView* = enum
    avLibrary
    avApp
    avAdd
    avSettings

include mainwindow/jobs

# --------------------------------------------------------------- MainWindow

form MainWindow:
  caption = "AppGlider"
  width = PreferredWidth
  height = PreferredHeight
  keyPreview = true
  constraints.minWidth = 860
  constraints.minHeight = 560

  var appTheme: AppTheme
  var lib: Library
  var settingsPath: string
  var settings: QtIni
  var activePage: NavPage = npLibrary
  var activeView: ActiveView = avLibrary
  var activeFilter: LibraryFilter = lfAll
  var openAppId: string
  var notesKey: string  ## app id and source of the notes last parsed for the app page
  var notesDoc: RichDocument
  var allApps: seq[App]
  var allRows: seq[RowItem]
  var orphans: seq[Orphan]
  var pinnedIds: HashSet[string]
  var customOrderIds: seq[string]
  var demoRunning: HashSet[string]  ## shown as running in demo mode, never cleared
  var scannedRunning: HashSet[string]  ## installed apps the last scan found running
  var launchedAt: Table[string, MonoTime]  ## when each recent launch from here started
  var runScanThread: Thread[RunningScanJob]
  var runScanStarted: bool = false
  var runScanGen: int = 0
  var runScanAgain: bool = false
  var runScanTimer: Timer
  var statusMap: Table[string, StatusInputs]
  var progressMap: Table[string, Option[int]]
  var transferMap: Table[string, string]
  var buildChoicesCache: Table[string, seq[tuple[pattern, name: string]]]
  var selfUpdateReadyPath: string
  var selfUpdateReadyVersion: string
  var selfCheck: SelfCheck
  var selfUpdateHint: string = "Not checked yet"
  var checking: bool = false
  var checkCancel: CancelToken = nil
  var checkThread: Thread[RefreshJob]
  var checkThreadStarted: bool = false
  var lookupCancel: CancelToken = nil
  var lookupThread: Thread[RepoLookupJob]
  var lookupThreadStarted: bool = false
  var catalogCancel: CancelToken = nil
  var catalogThread: Thread[CatalogFetchJob]
  var catalogThreadStarted: bool = false
  var inspectCancel: CancelToken = nil
  var inspectThread: Thread[InspectJob]
  var inspectStarted: bool = false
  var inspectGen: int = 0
  var inspectPending: string  ## a file picked while another was still being read
  var linkCancel: CancelToken = nil
  var linkThread: Thread[LinkJob]
  var linkStarted: bool = false
  var linkGen: int = 0
  var startupCancel: CancelToken = nil
  var startupThread: Thread[StartupJob]
  var startupStarted: bool = false
  var desktopDbCancel: CancelToken = nil
  var desktopDbThread: Thread[DesktopDbJob]
  var desktopDbStarted: bool = false
  var desktopDbAgain: bool = false
  var iconCancel: CancelToken = nil
  var iconThread: Thread[IconFetchJob]
  var iconThreadStarted: bool = false
  var iconCandidatesCache: Table[string, seq[IconCandidate]]
  var iconCandidateIdx: Table[string, int]
  var pickedLocalIcon: Option[string]
  var pickedIdentify: bool = false  ## the picked file's details came from its name only
  var selfCheckCancel: CancelToken = nil
  var selfCheckThread: Thread[SelfUpdateJob]
  var selfCheckThreadStarted: bool = false
  var selfDownloadCancel: CancelToken = nil
  var selfDownloadThread: Thread[SelfDownloadJob]
  var selfDownloadThreadStarted: bool = false
  var selfUpdating: bool = false
  var workingAppId: string
  var updatingAll: bool = false
  var actionRunning: bool = false  ## a library action (uninstall, roll back…) on the work slot
  var forceThread: Thread[WorkJob]  ## force close runs apart from the work slot
  var forceStarted: bool = false
  var forceRunning: bool = false
  var workCancel: CancelToken = nil
  var workThread: Thread[WorkJob]
  var workThreadStarted: bool = false
  var rowMenu: PopupMenu
  var buildChoiceMenu: PopupMenu
  var trayIcon: TrayIcon
  var trayAppsMenu: TrayMenuItem
  var trayCheckItem: TrayMenuItem
  var trayUpdateItem: TrayMenuItem
  var trayIconPath: string
  var trayUpdateIconPath: string
  var trayHasUpdates: bool = false
  var trayAppsKey: seq[string]  ## id|name|update|path of each installed row in the tray menu
  var notifier: Notifier
  var a11y: A11yController
  var a11yWatch: FdWatch
  var a11yTimer: Timer  ## only when the bus cannot be watched
  var checkTimer: Timer
  var startupTimer: Timer
  var cleanupTimer: Timer  ## removes the file an update replaced, a while after the restart
  var heldForceCloses: seq[WorkResultMsg]  ## force close results waiting out a dialog
  var heldTimer: Timer  ## looks for the moment they can be shown
  var launchWatches: seq[LaunchWatch]
  var startFailures: seq[StartupFailure]
  var launchTimer: Timer
  var lastCheckTime: float = 0.0
  var normalWidth: float32 = PreferredWidth
  var normalHeight: float32 = PreferredHeight
  var quitting: bool = false

  SidebarView sidebar:
    align = alLeft
    width = SidebarWidth

  Panel mainArea:
    align = alClient
    borderStyle = pbNone

    Panel libraryPanel:
      align = alClient
      borderStyle = pbNone
      padding = spacing(22)

      Panel toolbarPanel:
        align = alTop
        height = 40
        borderStyle = pbNone
        margins = spacing(0, 0, 0, 14)

        FilterHeader headerBar:
          left = 0
          top = 0
          width = 240
          height = 40

        SearchEdit searchEdit:
          searchDelay = 0
          placeholder = "Search apps…"
          hint = "Search apps"
          width = 200
          height = 34

        Button sortBtn:
          caption = "Sort A–Z"
          width = 86
          height = 34

        RefreshButton refreshBtn:
          caption = ""
          hint = "Check for updates"
          width = 36
          height = 34

      SelfUpdateBanner selfUpdateBanner:
        align = alTop
        height = 48
        margins = spacing(0, 0, 0, 12)
        visible = false

      UpdatesBanner updatesBanner:
        align = alTop
        height = 48
        margins = spacing(0, 0, 0, 12)
        visible = false

      Button orphansBtn:
        align = alTop
        height = 32
        margins = spacing(0, 0, 0, 10)
        visible = false

      LibraryList libraryList:
        align = alClient

      WelcomeView welcomeView:
        align = alClient
        visible = false

    NoticeBanner noticeBanner:
      align = alBottom
      height = 36
      margins = spacing(22, 0, 22, 14)
      visible = false

    AppPageView appPage:
      align = alClient
      visible = false

    AddPageView addPage:
      align = alClient
      visible = false

    SettingsPageView settingsPage:
      align = alClient
      visible = false

  proc layoutToolbar(self: MainWindow) =
    let tw = self.toolbarPanel.width
    let y = 3'f32
    let refW = 36'f32
    let sortW = 86'f32
    let gap = 8'f32
    let rightEnd = max(tw, 360'f32)
    let refX = rightEnd - refW
    let sortShown = self.sortBtn.visible
    let sortX = if sortShown: refX - gap - sortW else: refX
    let searchW = clamp(rightEnd - 296'f32 - sortW - refW - gap * 3, 130'f32, 240'f32)
    let searchX = sortX - gap - searchW
    self.refreshBtn.setBounds(refX, y, refW, 34)
    if sortShown:
      self.sortBtn.setBounds(sortX, y, sortW, 34)
    self.searchEdit.setBounds(searchX, y, searchW, 34)
    self.headerBar.setBounds(0, 0, max(searchX - gap, 280'f32), 40)

  proc showNotice(self: MainWindow, msg: string) =
    self.noticeBanner.message = msg
    self.noticeBanner.visible = true
    self.noticeBanner.invalidate()

  proc hideNotice(self: MainWindow) =
    self.noticeBanner.visible = false

  proc taskBusy(self: MainWindow): bool =
    ## A task holds the work slot, or AppGlider's own download runs: file changes wait.
    self.updatingAll or self.workingAppId.len > 0 or self.actionRunning or self.selfUpdating

  proc trayAvailable*(self: MainWindow): bool =
    self.trayIcon != nil and self.trayIcon.available

  proc offerAddClipboard(self: MainWindow, text: string) =
    if self.activeView != avAdd or self.quitting: return
    var repos: seq[string]
    for app in self.allApps:
      if app.repo.len > 0:
        repos.add app.repo
    self.addPage.offerClipboard(text, repos)

  proc setActiveView(self: MainWindow, view: ActiveView) =
    if self.activeView == avAdd and view != avAdd:
      Application.onClipboardChange = nil
      if self.addPage.leaveForm() and self.lookupCancel != nil:
        self.lookupCancel.cancel()
    self.activeView = view
    self.libraryPanel.visible = view == avLibrary
    self.appPage.visible = view == avApp
    self.addPage.visible = view == avAdd
    self.settingsPage.visible = view == avSettings
    if view == avAdd:
      self.addPage.setWindowBusy(self.taskBusy)
      let win = self
      Application.onClipboardChange = proc(text: string) =
        win.offerAddClipboard(text)
      try:
        self.offerAddClipboard(Application.clipboard)
      except CatchableError:
        discard
    self.mainArea.relayoutAll()
    self.mainArea.invalidate()

  proc applyAppTheme*(self: MainWindow, at: AppTheme) =
    self.appTheme = at
    let nt = toNimvclTheme(at)
    Application.theme = nt
    self.theme = nt
    self.color = at.bg
    self.mainArea.color = at.bg
    self.libraryPanel.color = at.bg
    self.toolbarPanel.color = at.bg
    self.sidebar.appTheme = at
    self.headerBar.appTheme = at
    self.selfUpdateBanner.appTheme = at
    self.updatesBanner.appTheme = at
    self.noticeBanner.appTheme = at
    self.orphansBtn.color = at.surface
    self.orphansBtn.font = font(DefaultFamily, 13'f32)
    self.orphansBtn.fontColor = at.accentText
    self.libraryList.appTheme = at
    self.welcomeView.applyTheme(at)
    self.appPage.applyTheme(at)
    self.addPage.applyTheme(at)
    self.settingsPage.applyTheme(at)
    self.invalidate()

  proc saveSettingsSafe(self: MainWindow) =
    if self.settingsPath.len > 0:
      try:
        self.settings.save(self.settingsPath)
      except CatchableError:
        discard

  proc selfVersionOffered(self: MainWindow): string =
    selfBannerVersion(self.selfCheck, self.selfUpdateReadyVersion)

  proc syncSelfUpdateHint(self: MainWindow) =
    self.selfUpdateHint = self.selfCheck.found.hint(
      selfupdate.runningImage(), ready = self.selfUpdateReadyVersion)

  proc syncSelfUpdateBanner(self: MainWindow) =
    let img = selfupdate.runningImage()
    self.selfUpdateBanner.version = self.selfVersionOffered()
    self.selfUpdateBanner.canSelfUpdate = selfUpdateInPlace(self.selfUpdateReadyPath, img)
    self.selfUpdateBanner.visible =
      selfBannerShown(self.selfCheck, self.settings, self.selfUpdateReadyVersion)
    self.selfUpdateBanner.invalidate()

  proc refreshSettingsPage(self: MainWindow) =
    let (themeName, accentName) = appearanceChoice(self.settings)
    let defaultFolder = if self.lib != nil: self.lib.appsDir else: ""
    let folder = installFolder(self.settings, defaultFolder)
    var autostart = false
    if self.lib != nil:
      try:
        autostart = self.lib.shortcuts.autostartEnabled
      except CatchableError:
        discard
    let commands = preferences.installCommands(self.settings)
    self.settingsPage.loadSettings(SettingsState(
      themeName: themeName,
      accentName: accentName,
      closeToTray: closeToTray(self.settings),
      trayAvailable: self.trayIcon == nil or self.trayIcon.available,
      autostart: autostart,
      notifyUpdates: notifyUpdates(self.settings),
      checkIntervalHours: checkIntervalHours(self.settings),
      beforeCommand: commands.before,
      afterCommand: commands.after,
      installFolder: folder,
      folderWarning: sharedFolderWarning(folder),
      moveFrom: movableImageFolder(folder),
      spaceEntries: computeSpaceEntries(self.lib),
      freeBytes: if folder.len > 0: driveFreeSpace(expandTilde(folder))
                 else: none(int64),
      aboutHint: self.selfUpdateHint,
    ))

  proc findRowById(self: MainWindow, appId: string): Option[RowItem] =
    for row in self.allRows:
      if row.app.id == appId:
        return some(row)
    none(RowItem)

  proc syncOpenAppPage(self: MainWindow) =
    if self.activeView != avApp or self.openAppId.len == 0:
      return
    let rowOpt = self.findRowById(self.openAppId)
    if rowOpt.isNone:
      self.openAppId = ""
      self.setActiveView(avLibrary)
      return
    let row = rowOpt.get
    let app = row.app
    let inp = self.statusMap.getOrDefault(app.id)
    let markdown = releaseNotesMarkdown(inp, app)
    # The page clips the full notes itself; "more" means more lines than the preview has.
    # They are parsed again only when they change, not on every refresh or progress tick.
    let notesKey = app.id & "\0" & markdown
    let notesChanged = notesKey != self.notesKey
    if notesChanged:
      let (doc, _) = releaseNotesDoc(markdown, expanded = true)
      self.notesKey = notesKey
      self.notesDoc = doc
    let notesDoc = self.notesDoc
    var launchOpts = LaunchOptions()
    if self.lib != nil:
      try:
        launchOpts = self.lib.launchOptions(app.id)
      except CatchableError:
        discard
    let prev = previousCopy(row.installed)
    let iconPath = if self.lib != nil: self.lib.iconPath(app) else: ""
    let backLabel = if self.activePage == npUpdates: "Updates" else: "Library"
    self.appPage.showApp(
      row,
      notesDoc,
      launchOpts,
      iconPath,
      backLabel = backLabel,
      inputs = inp,
      previous = prev,
      notesChanged = notesChanged,
    )

  proc launchApp(self: MainWindow, row: RowItem)
  proc startRunningScan(self: MainWindow, fromTimer = false)

  proc syncTrayMenu(self: MainWindow) =
    if self.trayIcon == nil or not self.trayIcon.available:
      return
    let updCount = updatesBadgeCount(self.allRows, self.statusMap)
    self.trayIcon.setTooltip(trayTooltip(updCount))

    let wantUpdIcon = trayWantsBadge(updCount, self.selfVersionOffered())
    if wantUpdIcon != self.trayHasUpdates:
      self.trayHasUpdates = wantUpdIcon
      if wantUpdIcon and self.trayUpdateIconPath.len > 0 and fileExists(self.trayUpdateIconPath):
        self.trayIcon.setIcon(self.trayUpdateIconPath)
      elif self.trayIconPath.len > 0:
        self.trayIcon.setIcon(self.trayIconPath)

    if self.trayCheckItem != nil:
      self.trayCheckItem.setCaption(trayCheckLabel(self.checking))
      self.trayCheckItem.setEnabled(not self.checking)

    if self.trayUpdateItem != nil:
      let ready = updatableRows(updateGroups(self.allRows, self.statusMap).ready,
                                self.statusMap).len
      self.trayUpdateItem.setCaption(trayUpdateAllLabel(ready))
      self.trayUpdateItem.setEnabled(trayUpdateAllEnabled(ready, self.taskBusy))

    if self.trayAppsMenu != nil:
      # Cheap key first: icon lookups read files, so they run only when the menu changes.
      # Icon changes clear `trayAppsKey` to force a rebuild.
      var key: seq[string]
      let installedRows = trayRows(self.allRows)
      for r in installedRows:
        let hasUpd = r.status.mode == "update"
        key.add r.app.id & "|" & r.app.name & "|" & (if hasUpd: "1" else: "0") & "|" &
                r.installed.get.path
      if key != self.trayAppsKey:
        self.trayAppsKey = key
        self.trayIcon.clearChildren(self.trayAppsMenu)
        self.trayAppsMenu.setEnabled(installedRows.len > 0)
        let win = self
        for r in installedRows:
          let itemRow = r
          let label = trayAppLabel(r)
          let ico = if self.lib != nil: self.lib.iconPath(r.app) else: ""
          discard self.trayIcon.addItem(self.trayAppsMenu, label, proc() =
            win.launchApp(itemRow), iconPath = ico)

  proc buildRow(self: MainWindow, app: App): RowItem =
    ## One library row from the current status, progress and running state.
    let inputs = self.statusMap.getOrDefault(app.id)
    let isRun = app.id in self.demoRunning or
                (inputs.installed.isSome and app.id in self.scannedRunning)
    var st = appStatus(
      app,
      inputs.installed,
      inputs.release,
      inputs.error,
      inputs.info,
      inputs.refreshing,
      inputs.refreshError,
      inputs.working,
      inputs.missing,
      running = isRun,
      progress = self.progressMap.getOrDefault(app.id),
    )
    if st.state == "busy":
      let td = self.transferMap.getOrDefault(app.id)
      if td.len > 0:
        st.text &= " · " & td
    let hasPrev = previousCopy(inputs.installed).isSome
    RowItem(
      app: app,
      installed: inputs.installed,
      status: st,
      pinned: app.id in self.pinnedIds,
      running: isRun,
      hasPrevious: hasPrev,
    )

  proc syncSortButton(self: MainWindow) =
    ## Sort A–Z needs two apps to order, and waits while the work slot is busy.
    let busy = self.taskBusy
    self.sortBtn.enabled = canSort(self.allApps.len, busy)
    self.sortBtn.hint = sortTip(busy)
    self.welcomeView.setBusy(busy)
    if self.updatesBanner.busy != busy:  # its button waits for the task too
      self.updatesBanner.busy = busy
      self.updatesBanner.invalidate()

  proc syncWelcome(self: MainWindow, shownRows: int, onUpdates: bool, query: string) =
    ## Swaps the list for the first-run panel while the library is empty, and keeps only
    ## the toolbar controls that have something to act on.
    let welcome = welcomeShown(self.allApps.len)
    let appeared = welcome and not self.welcomeView.visible
    let state = toolbarState(self.allApps.len, shownRows, onUpdates, query)
    self.searchEdit.visible = state.search
    self.searchEdit.enabled = state.searchEnabled
    self.headerBar.showPills = state.filters
    self.sortBtn.visible = state.sort
    self.refreshBtn.visible = state.check
    var installed = 0  # installed only: a missing file is not counted here
    for row in self.allRows:
      if row.installed.isSome: inc installed
    self.refreshBtn.hint = checkButtonHint(self.checking, installed)
    self.libraryList.visible = not welcome
    self.welcomeView.visible = welcome
    self.layoutToolbar()
    self.headerBar.invalidate()
    if appeared and self.visible and self.activeView == avLibrary:
      self.welcomeView.focusFirst()

  proc filterLibrary(self: MainWindow) =
    # Search and filter changes only affect the visible rows. Status, ordering,
    # update counts and the tray menu still describe the entire library.
    let onUpdates = self.activePage == npUpdates
    let effectiveFilter = if onUpdates: lfUpdates else: self.activeFilter
    let query = self.searchEdit.text
    let visibleRows = filterRows(self.allRows, effectiveFilter, query)
    let reorderOk = canReorder(effectiveFilter, query)
    let hiddenMatches = visibleRows.len == 0 and effectiveFilter == lfInstalled and
      query.strip().len > 0 and filterRows(self.allRows, lfAll, query).len > 0
    self.libraryList.showAllBtn.visible = hiddenMatches
    let emptyMsg = if hiddenMatches: "No installed apps match. See matching apps in All."
                   else: emptyListMessage(self.allRows.len, onUpdates, query)
    self.libraryList.setRows(visibleRows, reorderOk, emptyMsg)
    self.syncWelcome(self.libraryList.rows.len, onUpdates, query)

  proc rebuildRows(self: MainWindow) =
    let ordered = orderApps(self.allApps, self.pinnedIds, self.customOrderIds)
    var rows: seq[RowItem]
    for app in ordered:
      rows.add self.buildRow(app)
    self.allRows = rows

    let updCount = updatesBadgeCount(self.allRows, self.statusMap)
    let (ready, choose) = updateGroups(self.allRows, self.statusMap)
    self.sidebar.totalCount = self.allRows.len
    self.sidebar.updatesBadge = updCount
    self.sidebar.activePage = self.activePage
    self.sidebar.invalidate()
    self.syncTrayMenu()

    let onUpdates = self.activePage == npUpdates
    let instCount = installedCount(self.allRows)
    self.headerBar.title = if onUpdates: "Updates" else: "Library"
    self.headerBar.filter = self.activeFilter
    self.headerBar.allCount = self.allRows.len
    self.headerBar.installedCount = instCount
    self.headerBar.invalidate()

    self.syncSelfUpdateBanner()
    self.syncSortButton()

    let showBanner = updatesBannerShown(
      updCount, onUpdates, waitingVersions(self.allRows, self.statusMap), self.settings)
    self.updatesBanner.text = updatesBannerText(ready, choose, self.statusMap)
    self.updatesBanner.actionLabel =
      if updatableRows(ready, self.statusMap).len > 0 or choose.len > 0:
        updatesBannerActionLabel(ready, choose, self.statusMap)
      else: ""
    self.updatesBanner.showDismiss = not onUpdates
    self.updatesBanner.visible = showBanner
    self.updatesBanner.invalidate()

    self.filterLibrary()
    self.syncOpenAppPage()

  proc refreshRow(self: MainWindow, appId: string) =
    ## Repaints one app's row after a change that only touches that row (such as download
    ## progress). Rebuilds everything when the change could move the row in or out of the
    ## current filter or change the counts.
    var idx = -1
    for i, r in self.allRows:
      if r.app.id == appId:
        idx = i
        break
    if idx < 0:
      self.rebuildRows()
      return
    let old = self.allRows[idx]
    let row = self.buildRow(old.app)
    let filter = if self.activePage == npUpdates: lfUpdates else: self.activeFilter
    let query = self.searchEdit.text
    if row.status.state != old.status.state or row.status.mode != old.status.mode or
        row.installed.isSome != old.installed.isSome or row.running != old.running or
        filterRows([row], filter, query).len != filterRows([old], filter, query).len:
      self.rebuildRows()
      return
    self.allRows[idx] = row
    self.libraryList.updateRow(row)
    if self.activeView == avApp and self.openAppId == appId:
      self.syncOpenAppPage()

  proc loadFromLibrary(self: MainWindow) =
    if self.lib == nil: return
    try:
      self.allApps = self.lib.apps
    except CatchableError as e:
      self.showNotice(describeError(e))
      self.allApps = @[]
    var recs = initOrderedTable[string, Installed]()
    try:
      recs = self.lib.records
    except CatchableError as e:
      self.showNotice(describeError(e))
    let scanned = self.lib.scan(recs)
    let missingRecs = self.lib.missing(recs)
    try:
      self.orphans = self.lib.orphans()
    except CatchableError:
      self.orphans = @[]
    self.orphansBtn.visible = self.orphans.len > 0
    if self.orphans.len > 0:
      self.orphansBtn.caption = orphansButtonLabel(self.orphans.len)
    let client = self.lib.client()
    for app in self.allApps:
      let current = app
      self.statusMap[app.id] = refreshedInputs(
        self.statusMap.getOrDefault(app.id), app,
        if app.id in scanned: some(scanned[app.id]) else: none(Installed),
        if app.id in missingRecs: some(missingRecs[app.id]) else: none(Installed),
        proc (): Option[ReleaseInfo] = client.cachedInfo(current, self.lib.cacheDir))
    if migrateLegacySort(self.settings, self.allApps, self.statusMap):
      self.customOrderIds = customOrder(self.settings)
      self.saveSettingsSafe()
    self.rebuildRows()

  proc setSidebarStatus*(self: MainWindow, checkedText, githubText: string, alert = false) =
    self.sidebar.checkedText = checkedText
    self.sidebar.githubText = githubText
    self.sidebar.githubAlert = alert
    self.sidebar.invalidate()

  proc openAppPage*(self: MainWindow, app: App) =
    ## Opens the App details page for `app` while keeping Library or Updates active in the sidebar.
    self.openAppId = app.id
    if self.activePage notin {npLibrary, npUpdates}:
      self.activePage = npLibrary
      self.sidebar.activePage = npLibrary
      self.sidebar.invalidate()
    self.setActiveView(avApp)
    self.syncOpenAppPage()

  proc togglePin(self: MainWindow, appId: string): bool {.discardable.} =
    ## False when the pin limit refused it.
    result = togglePinned(self.pinnedIds, appId)
    if not result:
      self.showNotice(pinLimitNote())
    setPinnedApps(self.settings, self.pinnedIds)
    self.saveSettingsSafe()
    self.rebuildRows()

  proc moveApp(self: MainWindow, appId: string, delta: int) =
    let filter = if self.activePage == npUpdates: lfUpdates else: self.activeFilter
    let query = self.searchEdit.text
    if not canReorder(filter, query): return
    let ordered = orderApps(self.allApps, self.pinnedIds, self.customOrderIds)
    var ids, shown: seq[string]
    for a in ordered: ids.add a.id
    for r in filterRows(self.allRows, filter, query): shown.add r.app.id
    let moved = movedOrder(ids, shown, self.pinnedIds, appId, delta)
    if moved.isNone: return
    self.customOrderIds = moved.get
    setCustomOrder(self.settings, self.customOrderIds)
    self.saveSettingsSafe()
    self.rebuildRows()

  proc reorderApp(self: MainWindow, fromId, toId: string) =
    let ordered = orderApps(self.allApps, self.pinnedIds, self.customOrderIds)
    var ids: seq[string]
    for a in ordered: ids.add a.id
    let moved = reorderedOrder(ids, self.pinnedIds, fromId, toId)
    if moved.isNone: return
    self.customOrderIds = moved.get
    setCustomOrder(self.settings, self.customOrderIds)
    self.saveSettingsSafe()
    self.rebuildRows()

  proc toggleHold(self: MainWindow, row: RowItem) =
    if self.lib == nil: return
    try:
      self.lib.setUpdateHold(row.app.id, not row.app.holdUpdates)
      self.loadFromLibrary()
      let verb = if not row.app.holdUpdates: "Held updates for " else: "Resumed updates for "
      self.showNotice(verb & row.app.name & ".")
    except CatchableError as e:
      self.showNotice(describeError(e))

  init:
    let win = self
    self.toolbarPanel.onResize = proc(_: Control) =
      win.layoutToolbar()

    self.sidebar.onNavigate = proc(page: NavPage) =
      case page
      of npLibrary:
        win.activePage = npLibrary
        if win.activeFilter == lfUpdates:
          win.activeFilter = lfAll
        win.hideNotice()
        win.setActiveView(avLibrary)
        win.rebuildRows()
      of npUpdates:
        win.activePage = npUpdates
        win.hideNotice()
        win.setActiveView(avLibrary)
        win.rebuildRows()
      of npAddApp:
        win.activePage = npAddApp
        win.sidebar.activePage = npAddApp
        win.sidebar.invalidate()
        if win.addPage.startForm() and win.lookupCancel != nil:
          win.lookupCancel.cancel()
        win.setActiveView(avAdd)
      of npSettings:
        win.activePage = npSettings
        win.sidebar.activePage = npSettings
        win.sidebar.invalidate()
        win.refreshSettingsPage()
        win.setActiveView(avSettings)

    self.headerBar.onFilterChange = proc(f: LibraryFilter) =
      win.activeFilter = f
      win.filterLibrary()

    self.libraryList.showAllBtn.onClick = proc(_: Control) =
      win.headerBar.selectFilter(lfAll)
      win.libraryList.setFocus()

    self.searchEdit.onChange = proc(_: Control) =
      win.filterLibrary()

    self.selfUpdateBanner.onDismiss = proc(_: Control) =
      dismissSelfBanner(win.selfCheck, win.settings, win.selfUpdateReadyVersion)
      win.saveSettingsSafe()
      win.syncSelfUpdateBanner()

    self.updatesBanner.onDismiss = proc(_: Control) =
      dismissUpdatesBanner(win.settings, waitingVersions(win.allRows, win.statusMap))
      win.saveSettingsSafe()
      win.rebuildRows()

    self.noticeBanner.onDismiss = proc(_: Control) =
      win.hideNotice()

    self.libraryList.onRowActivate = proc(row: RowItem) =
      win.openAppPage(row.app)

    self.onResize = proc(_: Control) =
      if not win.isMaximized and not win.isMinimized and
          win.width >= MinWindowWidth and win.height >= MinWindowHeight:
        win.normalWidth = win.width
        win.normalHeight = win.height

    self.onShow = proc(_: Control) =
      if win.win != nil:
        if win.sidebar.brandIcon != nil:
          win.win.setIcon(win.sidebar.brandIcon)
      win.layoutToolbar()
      if win.welcomeView.visible and win.activeView == avLibrary:
        win.welcomeView.focusFirst()

# ------------------------------------------------ background workers & wiring

var gActiveWindow: MainWindow

include mainwindow/checks
include mainwindow/selfupdates
include mainwindow/workresults
include mainwindow/launching
include mainwindow/workworker
include mainwindow/actions
include mainwindow/lifecycle
include mainwindow/iconjobs
include mainwindow/catalogimport
include mainwindow/localfiles
include mainwindow/linkapp
include mainwindow/pages
include mainwindow/tray

proc screenArea(): Option[tuple[width, height: int]] =
  ## The primary screen's usable area in logical pixels, or none when no display is known.
  initPlatform()
  let area = primaryScreenArea(forcedScale(), userZoom())
  if area.ok and area.w > 0 and area.h > 0:
    return some((width: area.w, height: area.h))
  none(tuple[width, height: int])

proc configureMainWindow*(win: MainWindow, lib: Library, settings: QtIni,
                          settingsPath: string, appTheme: AppTheme) =
  ## Wires `lib`, `settings`, theme, icon lookup, page callbacks, and refresh handler onto `win`.
  gActiveWindow = win
  win.lib = lib
  win.settings = settings
  win.settingsPath = settingsPath
  win.pinnedIds = pinnedApps(settings)
  win.customOrderIds = customOrder(settings)
  let geom = startWindowGeometry(
    settings.getStr("window/nim-rect"),
    settings.getBool("window/nim-maximized", false),
    screenArea(),
  )
  win.width = float32(geom.width)
  win.height = float32(geom.height)
  win.normalWidth = win.width
  win.normalHeight = win.height
  if geom.maximized:
    win.windowState = wsMaximized
  win.libraryList.iconPathFn = proc(app: App): string =
    if win.lib != nil: win.lib.iconPath(app) else: ""
  if lib != nil and lib.defaultIcon.len > 0 and fileExists(lib.defaultIcon):
    try:
      # Set here, as desktops do not reliably find it through the menu entry for dialogs.
      win.icon = loadImageScaled(parentDir(lib.defaultIcon) / "appglider-taskbar.png", 128)
    except CatchableError: discard
    try:
      win.sidebar.brandIcon = loadImageScaled(lib.defaultIcon, 52)
      let lightIcon = parentDir(lib.defaultIcon) / "appglider-light.png"
      if fileExists(lightIcon):
        win.sidebar.lightBrandIcon = loadImageScaled(lightIcon, 52)
    except CatchableError:
      discard
  win.wirePageCallbacks()
  win.applyAppTheme(appTheme)
  win.loadFromLibrary()
  win.refreshSettingsPage()
  win.sortBtn.onClick = proc(_: Control) =
    win.sortAlphabetically()
  win.refreshBtn.onClick = proc(_: Control) =
    win.startRefresh(force = true)
  win.sidebar.onGithubStatusClick = proc(_: Control) =
    if win.lib != nil and win.lib.client != nil:
      let st = win.lib.client.requestStatus()
      discard messageDlg(st.details, mtInformation, {mbOK}, title = st.label)
    else:
      discard messageDlg("No GitHub requests have been made yet this session.",
                         mtInformation, {mbOK}, title = "GitHub status")
  win.updatesBanner.onUpdateAll = proc(_: Control) =
    win.bannerAction()
  win.orphansBtn.onClick = proc(_: Control) =
    win.reviewOrphans()
  win.selfUpdateBanner.onOpenReleases = proc(_: Control) =
    win.startSelfUpdateDownload()
  win.libraryList.onPrimaryAction = proc(row: RowItem) =
    win.handlePrimaryAction(row)
  win.libraryList.onOverflowClick = proc(row: RowItem, fx, fy: float32) =
    win.openRowOverflowMenu(row, fx, fy)
  win.libraryList.onReorder = proc(fromId, toId: string) =
    win.reorderApp(fromId, toId)
  win.onKeyDown = proc(_: Control, key: var Key, shift: ShiftState) =
    if key == Key(ord('f')) and ssCtrl in shift and shift * {ssAlt, ssSuper} == {}:
      if win.activeView != avLibrary:
        win.openAppId = ""
        if win.activePage notin {npLibrary, npUpdates}:
          win.activePage = npLibrary
          win.sidebar.activePage = npLibrary
          win.sidebar.invalidate()
        win.setActiveView(avLibrary)
        win.rebuildRows()
      setFocus(win.searchEdit)
      key = Key(0)
    elif key == keyF5 or (key == Key(ord('r')) and ssCtrl in shift and shift * {ssAlt, ssSuper} == {}):
      if win.activeView == avApp:
        let rowOpt = win.findRowById(win.openAppId)
        if rowOpt.isSome and not rowOpt.get.app.manual:
          win.checkSingleApp(rowOpt.get.app)
          key = Key(0)
          return
      win.startRefresh(force = true)
      key = Key(0)
    elif key == keyEscape and shift * {ssCtrl, ssAlt, ssSuper} == {}:
      if win.activeView == avApp:
        win.openAppId = ""
        win.setActiveView(avLibrary)
        win.rebuildRows()
        key = Key(0)
      elif win.activeView == avLibrary and win.searchEdit.text.len > 0:
        win.searchEdit.clear()
        key = Key(0)
  win.onClose = proc(sender: Form, action: var CloseAction) =
    win.stopBackgroundWork()
