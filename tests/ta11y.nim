## The accessibility tree of the owner-drawn controls and the main window's AT-SPI wiring.
## Headless: the controller never connects to an accessibility bus.

import std/[options, os, sequtils, strutils, unittest]
import nimvcl
import appglider/core/[catalog, qtini]
import appglider/install/[launchoptions, library, records]
import appglider/ui/[a11y, addpage, apppage, appstatus, banners, filterheader, librarylist,
                     librarywindow, selfrules, settingspage, sidebar, theme, viewlogic]
import ./[fakegithub, helpers, libfixture]

putEnv("SDL_VIDEO_DRIVER", getEnv("SDL_VIDEO_DRIVER", "offscreen"))
putEnv("SDL_RENDER_DRIVER", getEnv("SDL_RENDER_DRIVER", "software"))

var fake = startFake()
let starter = starterApps()
let testTheme = buildAppTheme("Dark", "")

template withForm(form, body: untyped) =
  ## A shown window: controls are only "visible" to a screen reader inside one.
  Application.init()
  Application.theme = toNimvclTheme(testTheme)
  let form = newForm(width = 900, height = 640)
  form.show()
  try:
    body
  finally:
    Application.shutdown()

proc snapshotOf(forms: openArray[Form], hidden = false): A11ySnapshot =
  let c = newA11yController("AppGlider", connect = false)
  c.builder.includeHidden = hidden
  c.sync(forms)
  result = c.snapshot
  c.close()

proc snapshotOf(form: Form, hidden = false): A11ySnapshot =
  snapshotOf([form], hidden)

proc nodeOf(snap: A11ySnapshot, control: Control): A11yNode =
  for n in snap.nodes:
    if n.control == control: return n
  raise newException(KeyError, "the control has no node")

proc kids(snap: A11ySnapshot, node: A11yNode): seq[A11yNode] =
  ## The virtual items of a control's node (child controls are left out).
  for id in node.childIds:
    let child = snap.nodes[snap.findNode(id)]
    if child.control == nil: result.add child

proc items(snap: A11ySnapshot, control: Control): seq[A11yNode] =
  snap.kids(snap.nodeOf(control))

proc named(nodes: seq[A11yNode], name: string): A11yNode =
  for n in nodes:
    if n.name == name: return n
  raise newException(KeyError, "no node named " & name & " in " & $nodes.mapIt(it.name))

proc names(nodes: seq[A11yNode]): seq[string] = nodes.mapIt(it.name)

proc selected(nodes: seq[A11yNode]): seq[string] =
  nodes.filterIt(asSelected in it.states).names

proc findControl[T](root: Control, _: typedesc[T]): T =
  ## The first control of type `T` under `root`, or nil.
  if root of T: return T(root)
  if root of Container:
    for child in Container(root).children:
      let found = findControl(child, T)
      if found != nil: return found

proc installedAt(version: string): Installed =
  Installed(path: "/apps/Demo.AppImage", version: some(version), managed: true)

proc rowOf(target: App, inputs = StatusInputs(), pinned = false, running = false): RowItem =
  RowItem(app: target, installed: inputs.installed, status: inputs.status(target, running),
          pinned: pinned, running: running)

# ------------------------------------------------------------------ sidebar

suite "sidebar accessibility":
  test "the navigation list, the badge, the selection and the footer":
    withForm form:
      let side = newSidebarView(form, 0, 0, SidebarWidth, 600)
      side.appTheme = testTheme
      side.totalCount = 3
      side.updatesBadge = 2
      side.activePage = npUpdates
      side.checkedText = "Checked 21:56"
      side.githubText = "GitHub 49/60"
      let snap = snapshotOf(form)
      let node = snap.nodeOf(side)
      check node.role == arList
      check node.name == "Navigation"
      let entries = snap.items(side)
      check entries.names ==
        @["Library", "Updates 2", "Add app", "Settings", "Checked 21:56", "GitHub 49/60"]
      check entries.selected == @["Updates 2"]
      check entries.named("Library").description == "3 apps"
      check entries.named("Updates 2").description == "2 waiting"
      for i in 0 .. 3:
        check entries[i].role == arListItem
        check entries[i].positionInSet == i + 1
        check entries[i].setSize == 4
        check entries[i].bounds.h > 0
      check entries.named("Checked 21:56").role == arLabel
      check not entries.named("Checked 21:56").activatable
      check entries.named("GitHub 49/60").role == arButton

  test "singular count, no badge and empty footer texts":
    withForm form:
      let side = newSidebarView(form, 0, 0, SidebarWidth, 600)
      side.appTheme = testTheme
      side.totalCount = 1
      side.checkedText = ""
      side.githubText = ""
      let entries = snapshotOf(form).items(side)
      check entries.names == @["Library", "Updates", "Add app", "Settings"]
      check entries.named("Library").description == "1 app"
      check entries.named("Updates").description == ""

  test "activation navigates and opens the GitHub status":
    withForm form:
      let side = newSidebarView(form, 0, 0, SidebarWidth, 600)
      side.appTheme = testTheme
      var pages: seq[NavPage]
      var github = 0
      side.onNavigate = proc(page: NavPage) = pages.add page
      side.onGithubStatusClick = proc(_: Control) = inc github
      let snap = snapshotOf(form)
      for name in ["Library", "Updates", "Add app", "Settings"]:
        check snap.activateNode(snap.items(side).named(name).id)
      check snap.activateNode(snap.items(side).named("GitHub status").id)
      check pages == @[npLibrary, npUpdates, npAddApp, npSettings]
      check github == 1

  test "a stale node does nothing once the sidebar is disabled":
    withForm form:
      let side = newSidebarView(form, 0, 0, SidebarWidth, 600)
      side.appTheme = testTheme
      var calls = 0
      side.onNavigate = proc(page: NavPage) = inc calls
      let snap = snapshotOf(form)
      side.enabled = false
      discard snap.activateNode(snap.items(side).named("Library").id)
      check calls == 0
      let fresh = snapshotOf(form)
      check not fresh.activateNode(fresh.items(side).named("Library").id)
      check calls == 0

# ------------------------------------------------------------ filter header

suite "filter header accessibility":
  test "tabs carry counts and selection, and activation switches the filter":
    withForm form:
      let head = newFilterHeader(form, 0, 0, 400, 40)
      head.appTheme = testTheme
      head.allCount = 5
      head.installedCount = 2
      var changes: seq[LibraryFilter]
      head.onFilterChange = proc(f: LibraryFilter) = changes.add f
      var snap = snapshotOf(form)
      check snap.nodeOf(head).role == arTabList
      check snap.nodeOf(head).name == "Library"
      var tabs = snap.items(head)
      let (allLbl, instLbl) = pillLabels(5, 2)
      check tabs.names == @[allLbl, instLbl]
      check "5" in tabs[0].name
      check "2" in tabs[1].name
      check tabs.allIt(it.role == arTab and it.setSize == 2)
      check tabs.selected == @[allLbl]

      check snap.activateNode(tabs[1].id)
      check head.filter == lfInstalled
      check changes == @[lfInstalled]
      snap = snapshotOf(form)
      tabs = snap.items(head)
      check tabs.selected == @[instLbl]
      check snap.activateNode(tabs[1].id)  # already picked
      check changes == @[lfInstalled]
      check snap.activateNode(tabs[0].id)
      check changes == @[lfInstalled, lfAll]

  test "no tabs without pills":
    withForm form:
      let head = newFilterHeader(form, 0, 0, 400, 40)
      head.appTheme = testTheme
      head.title = "Updates"
      head.showPills = false
      let snap = snapshotOf(form)
      check snap.nodeOf(head).role == arPanel
      check snap.nodeOf(head).name == "Updates"
      check snap.items(head).len == 0

# ------------------------------------------------------------- library list

suite "library list accessibility":
  test "rows are described, including those scrolled out of view":
    withForm form:
      let list = newLibraryList(form, 0, 0, 600, RowHeight * 2 + 2)
      list.appTheme = testTheme
      var rows = @[
        rowOf(starter[0]),
        rowOf(starter[1], StatusInputs(installed: some(installedAt("1.2.0"))),
              pinned = true, running = true),
        rowOf(starter[2], StatusInputs(installed: some(installedAt("2.0.0")))),
        rowOf(starter[3])]
      list.setRows(rows, true, "Nothing here.")
      let snap = snapshotOf(form)
      let node = snap.nodeOf(list)
      check node.role == arList
      check node.name == "Applications"
      let entries = snap.items(list)
      check entries.names == rows.mapIt(it.app.name)
      for i, entry in entries:
        check entry.role == arListItem
        check entry.positionInSet == i + 1
        check entry.setSize == rows.len
      check entries[0].bounds.h > 0
      check entries[1].bounds.h > 0
      check entries[2].bounds.h == 0
      check entries[3].bounds.h == 0
      check "Not installed" in entries[0].description
      check "Version v1.2.0" in entries[1].description or
        "Version 1.2.0" in entries[1].description
      check "Pinned" in entries[1].description
      check entries[1].description.count("Running") == 1
      check "Pinned" notin entries[0].description
      check "▶" notin entries[1].description
      check "▶" notin entries[1].value
      check entries.selected.len == 0

  test "activating a scrolled-out row opens it":
    withForm form:
      let list = newLibraryList(form, 0, 0, 600, RowHeight + 2)
      list.appTheme = testTheme
      var opened: seq[string]
      list.onRowActivate = proc(row: RowItem) = opened.add row.app.id
      list.setRows(@[rowOf(starter[0]), rowOf(starter[1]), rowOf(starter[2])], true, "")
      let snap = snapshotOf(form)
      let last = snap.items(list)[2]
      check last.bounds.h == 0
      check snap.activateNode(last.id)
      check opened == @[starter[2].id]
      # The row left the list: the old node has nothing to open.
      list.setRows(@[rowOf(starter[0])], true, "")
      discard snap.activateNode(last.id)
      check opened == @[starter[2].id]

  test "a row keeps its node id when the order changes":
    withForm form:
      let list = newLibraryList(form, 0, 0, 600, 400)
      list.appTheme = testTheme
      let c = newA11yController("AppGlider", connect = false)
      list.setRows(@[rowOf(starter[0]), rowOf(starter[1])], true, "")
      c.sync([form])
      let before = c.snapshot.items(list).named(starter[1].name).id
      list.setRows(@[rowOf(starter[1]), rowOf(starter[0])], true, "")
      c.sync([form])
      check c.snapshot.items(list).named(starter[1].name).id == before
      c.close()

  test "an empty list is named by its message":
    withForm form:
      let list = newLibraryList(form, 0, 0, 600, 300)
      list.appTheme = testTheme
      list.setRows(@[], false, "No apps match your search.")
      let snap = snapshotOf(form)
      check snap.nodeOf(list).name == "No apps match your search."
      check snap.items(list).len == 0

# ------------------------------------------------------------------ banners

suite "banner accessibility":
  test "the self-update banner's three buttons":
    withForm form:
      let banner = newSelfUpdateBanner(form, 0, 0, 700, 48)
      banner.appTheme = testTheme
      banner.version = "9.9.9"
      var calls: seq[string]
      banner.onOpenNotes = proc(_: Control) = calls.add "notes"
      banner.onOpenReleases = proc(_: Control) = calls.add "action"
      banner.onDismiss = proc(_: Control) = calls.add "dismiss"
      let v = banner.currentView
      let snap = snapshotOf(form)
      let node = snap.nodeOf(banner)
      check node.role == arGroup
      check node.name == v.lead & " " & v.rest
      check "9.9.9" in node.name
      let buttons = snap.items(banner)
      var expected = @[v.button, "Dismiss"]
      if v.notes: expected.insert("What's new", 0)
      check v.notes
      check buttons.names == expected
      check buttons.allIt(it.role == arButton and it.activatable)
      check buttons.named("Dismiss").description == CloseSelfTip
      for b in buttons:
        check snap.activateNode(b.id)
      check calls == @["notes", "action", "dismiss"]

  test "the updates banner's action and dismiss":
    withForm form:
      let banner = newUpdatesBanner(form, 0, 0, 700, 48)
      banner.appTheme = testTheme
      banner.text = "2 updates ready. A and B."
      var calls: seq[string]
      banner.onUpdateAll = proc(_: Control) = calls.add "update"
      banner.onDismiss = proc(_: Control) = calls.add "dismiss"
      let snap = snapshotOf(form)
      check snap.nodeOf(banner).name == banner.text
      let buttons = snap.items(banner)
      check buttons.names == @["Update all", "Dismiss"]
      for b in buttons:
        check snap.activateNode(b.id)
      check calls == @["update", "dismiss"]

  test "a busy updates banner drops the action":
    withForm form:
      let banner = newUpdatesBanner(form, 0, 0, 700, 48)
      banner.appTheme = testTheme
      banner.text = "1 update ready."
      var calls = 0
      banner.onUpdateAll = proc(_: Control) = inc calls
      let stale = snapshotOf(form)
      banner.busy = true
      discard stale.activateNode(stale.items(banner).named("Update all").id)
      check calls == 0
      let snap = snapshotOf(form)
      let button = snap.items(banner).named("Update all")
      check not button.activatable
      check button.description.len > 0
      check not snap.activateNode(button.id)
      check calls == 0

  test "no action label and no dismiss button":
    withForm form:
      let banner = newUpdatesBanner(form, 0, 0, 700, 48)
      banner.appTheme = testTheme
      banner.actionLabel = ""
      check snapshotOf(form).items(banner).names == @["Dismiss"]
      banner.showDismiss = false
      check snapshotOf(form).items(banner).len == 0

  test "the notice banner's message and dismiss":
    withForm form:
      let notice = newNoticeBanner(form, 0, 0, 500, 36)
      notice.appTheme = testTheme
      notice.message = "Catalog imported."
      var calls = 0
      notice.onDismiss = proc(_: Control) = inc calls
      let snap = snapshotOf(form)
      check snap.nodeOf(notice).role == arGroup
      check snap.nodeOf(notice).name == "Catalog imported."
      let buttons = snap.items(notice)
      check buttons.names == @["Dismiss"]
      check snap.activateNode(buttons[0].id)
      check calls == 1

  test "a hidden banner is left out of the tree":
    withForm form:
      let notice = newNoticeBanner(form, 0, 0, 500, 36)
      notice.appTheme = testTheme
      notice.visible = false
      check snapshotOf(form).nodes.allIt(it.control != Control(notice))

# ------------------------------------------------------ settings, app, add

suite "settings, app and add page accessibility":
  test "settings sections and the storage summary":
    withForm form:
      let page = newSettingsPageView(form)
      page.setBounds(0, 0, 900, 640)
      page.applyTheme(testTheme)
      page.loadSettings(SettingsState(
        themeName: "Dark",
        spaceEntries: @[SpaceEntry(name: "Small", activeBytes: 1_000_000),
                        SpaceEntry(name: "Big", activeBytes: 5_000_000, prevBytes: 4_000_000)],
        freeBytes: some(50_000_000'i64)))
      let nav = findControl(Control(page), SettingsNavList)
      let panel = findControl(Control(page), SpaceUsedPanel)
      check nav != nil and panel != nil

      var snap = snapshotOf(form)
      check snap.nodeOf(nav).role == arList
      check snap.nodeOf(nav).name == "Settings sections"
      let sections = snap.items(nav)
      check sections.len == nav.sectionCount
      for i, section in sections:
        check section.name == nav.sectionName(i)
        check section.positionInSet == i + 1
      check sections.selected == @[nav.sectionName(0)]

      var sawStorage = false
      for i in countdown(nav.sectionCount - 1, 0):
        snap = snapshotOf(form)
        check snap.activateNode(snap.items(nav)[i].id)
        check nav.selectedSection == i
        snap = snapshotOf(form)
        check snap.items(nav).selected == @[nav.sectionName(i)]
        if snap.nodes.anyIt(it.control == Control(panel)):
          sawStorage = true
          let node = snap.nodeOf(panel)
          check node.role == arList
          check node.name == "Storage used"
          check node.description == formatBytes(10_000_000) & " (" & formatBytes(4_000_000) &
            " kept for roll back), " & formatBytes(50_000_000) & " free"
          let entries = snap.items(panel)
          check entries.names == @["Big", "Small"]
          check entries[0].value == formatBytes(9_000_000) & " (" & formatBytes(4_000_000) &
            " kept for roll back)"
          check entries[1].value == formatBytes(1_000_000)
          check entries[0].setSize == 2
      check sawStorage

  test "an empty storage panel says so":
    withForm form:
      let page = newSettingsPageView(form)
      page.applyTheme(testTheme)
      page.loadSettings(SettingsState())
      let panel = findControl(Control(page), SpaceUsedPanel)
      let snap = snapshotOf(form, hidden = true)
      check snap.nodeOf(panel).description.endsWith("No apps installed yet.")
      check snap.items(panel).len == 0

  test "version values are read with their badge, and the notes fade is silent":
    withForm form:
      let page = newAppPageView(form, 0, 0, 900, 640)
      page.applyTheme(testTheme)
      let inputs = StatusInputs(installed: some(installedAt("1.2.0")))
      page.showApp(rowOf(starter[0], inputs), RichDocument(), false, LaunchOptions(), "",
                   inputs = inputs)
      let snap = snapshotOf(form)
      let values = snap.nodes.filterIt(it.control != nil and it.control of VersionValue)
      check values.len > 0
      for n in values:
        check n.role == arLabel
        check n.name == VersionValue(n.control).readableText
      check values.anyIt("1.2.0" in it.name)

      let all = snapshotOf(form, hidden = true)
      let fade = findControl(Control(page), FadeOverlay)
      check fade != nil
      check all.nodeOf(fade).role == arPanel
      check all.nodeOf(fade).name == ""
      check all.items(fade).len == 0

  test "the icon preview is an image":
    withForm form:
      let page = newAddPageView(form)
      page.setBounds(0, 0, 900, 640)
      let preview = findControl(Control(page), IconPreviewBox)
      check preview != nil
      let node = snapshotOf(form, hidden = true).nodeOf(preview)
      check node.role == arImage
      check node.name == "App icon preview"

# ----------------------------------------------- controller and main window

suite "accessibility controller":
  test "an unconnected controller works and closes twice":
    withForm form:
      let c = newA11yController("AppGlider", connect = false)
      check not c.isAvailable
      c.pump()
      c.syncIfDirty([form])
      check c.snapshot.nodes.len > 1
      check c.snapshot.appName == "AppGlider"
      newNoticeBanner(form, 0, 0, 500, 36).appTheme = testTheme
      let before = c.snapshot.nodes.len
      c.syncIfDirty([form])  # clean: not rebuilt
      check c.snapshot.nodes.len == before
      c.markDirty()
      c.syncIfDirty([form])
      check c.snapshot.nodes.len > before
      c.close()
      c.close()
      check not c.isAvailable
      c.pump()
      c.markDirty()
      let last = c.snapshot.nodes.len
      c.syncIfDirty([form])  # closed: nothing is published
      check c.snapshot.nodes.len == last

  test "NO_AT_BRIDGE keeps a connecting controller off the bus":
    withEnv("NO_AT_BRIDGE", "1"):
      let c = newA11yController("AppGlider")
      check not c.isAvailable
      c.pump()
      c.close()
      c.close()

suite "main window accessibility":
  test "the wired window can be read and operated, then torn down":
    let env = newLibEnv(fake)
    Application.init()
    try:
      Application.theme = toNimvclTheme(testTheme)
      let win = newMainWindow()
      let settingsPath = env.root / "settings.conf"
      win.configureMainWindow(env.lib, loadQtIni(settingsPath), settingsPath, testTheme)
      win.show()
      Application.processMessages()

      win.setupAccessibility(connect = false)
      win.setupAccessibility(connect = false)  # replaces the first controller
      check Form(win) in win.a11yForms()
      check win.a11yForms().countIt(it == Form(win)) == 1

      let side = findControl(Control(win), SidebarView)
      let list = findControl(Control(win), LibraryList)
      let head = findControl(Control(win), FilterHeader)
      var snap = snapshotOf(win.a11yForms())
      let rows = snap.items(list)
      check rows.len == list.rows.len
      check rows.len == env.lib.apps().len
      check snap.items(head).len == 2

      check snap.activateNode(snap.items(side).named("Settings").id)
      check side.activePage == npSettings
      snap = snapshotOf(win.a11yForms())
      check snap.items(side).selected == @["Settings"]
      let nav = findControl(Control(win), SettingsNavList)
      check snap.items(nav).len == nav.sectionCount
      check snap.nodes.allIt(it.control != Control(list))  # the library is hidden

      check snap.activateNode(snap.items(side).named("Library").id)
      snap = snapshotOf(win.a11yForms())
      check snap.activateNode(snap.items(list)[0].id)
      snap = snapshotOf(win.a11yForms())
      check snap.nodes.anyIt(it.control != nil and it.control of VersionValue)

      win.stopBackgroundWork()
      win.stopBackgroundWork()
    finally:
      Application.shutdown()
      env.close()
