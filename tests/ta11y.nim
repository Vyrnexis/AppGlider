## The accessibility tree of the owner-drawn controls and the main window's AT-SPI wiring.
## Headless: the controller never connects to an accessibility bus.

import std/[importutils, json, options, os, sequtils, strutils, unittest]
import nimvcl
import appglider/core/[catalog, qtini]
import appglider/install/[launchoptions, library, records]
import appglider/ui/[a11y, actionrules, addpage, addrules, apppage, appstatus, banners, filterheader, librarylist,
                     librarywindow, notes, selfrules, settingspage, sidebar, theme, viewlogic]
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
      page.showApp(rowOf(starter[0], inputs), RichDocument(), LaunchOptions(), "",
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

  test "repository errors clear on correction and only Enter starts a lookup":
    withForm form:
      privateAccess(AddPageView)
      let page = newAddPageView(form)
      page.setBounds(0, 0, 600, 500)
      var requests = 0
      page.callbacks.onLookupRepo = proc(req: LookupRequest) = inc requests
      discard page.startForm()
      let field = page.repoEdit
      check not page.lookupBtn.enabled and field.errorText == ""
      field.text = "owner/"
      check field.errorText.len > 0 and not page.lookupBtn.enabled
      check page.githubNoteLbl.caption == field.errorText
      check asInvalid in snapshotOf(form).nodeOf(field).states
      var key = keyEnter
      field.onKeyDown(field, key, {})
      check requests == 0
      page.offerClipboard("https://github.com/owner/tool/releases")
      check page.suggestBtn.visible and field.text == "owner/"
      page.suggestBtn.onClick(page.suggestBtn)
      check field.text == "https://github.com/owner/tool"
      check field.errorText == "" and page.lookupBtn.enabled
      check asInvalid notin snapshotOf(form).nodeOf(field).states
      check requests == 0
      key = keyEnter
      field.onKeyDown(field, key, {})
      check requests == 1 and page.lookupBtn.caption == CancelLabel
      check page.lookupBtn.enabled

  test "the icon preview is an image":
    withForm form:
      let page = newAddPageView(form)
      page.setBounds(0, 0, 900, 640)
      let preview = findControl(Control(page), IconPreviewBox)
      check preview != nil
      let node = snapshotOf(form, hidden = true).nodeOf(preview)
      check node.role == arImage
      check node.name == "App icon preview"

# ---------------------------------------------------------------- keyboard

suite "keyboard access":
  proc press(form: Form, key: Key) =
    Application.dispatch(PlatformEvent(kind: ekKeyDown, windowId: form.win.id, key: key))

  template duringConfirmation(body: untyped) =
    Application.queue(proc() {.closure, gcsafe.} =
      {.cast(gcsafe).}:
        let dialog {.inject.} = modalForm()
        body)

  test "Enter, Escape and closing the window cancel confirmations":
    withForm form:
      let prompt = rollbackPrompt(starter[0], "v1.0")
      duringConfirmation:
        check dialog.caption == prompt.title
        check dialog.activeControl.caption == "Cancel"
        check findControl(dialog, CheckBox).checked
        dialog.press(keyEnter)
      check ask(prompt) == (prompt.escapeButton, false)
      duringConfirmation:
        dialog.press(keyEscape)
      check ask(prompt) == (prompt.escapeButton, false)
      duringConfirmation:
        dialog.close()
      check ask(prompt) == (prompt.escapeButton, false)

  test "confirmation returns only the visible checkbox choice":
    withForm form:
      duringConfirmation:
        check not findControl(dialog, CheckBox).checked
        check findControl(dialog, Button).caption == "Uninstall"
        findControl(dialog, CheckBox).checked = true
        findControl(dialog, Button).click()
      check ask(uninstallPrompt(starter[0])) == (0, true)
      duringConfirmation:
        check findControl(dialog, CheckBox).checked
        findControl(dialog, CheckBox).checked = false
        findControl(dialog, Button).click()
      check ask(rollbackPrompt(starter[0], "v1.0")) == (0, false)
      let manual = rollbackPrompt(manualApp("R&D Tool", "Sketch.AppImage"), "v1")
      duringConfirmation:
        check dialog.caption == manual.title
        check snapshotOf(dialog).nodeOf(dialog).name == manual.title
        check manual.title in findControl(dialog, Label).caption
        check not findControl(dialog, CheckBox).visible
        findControl(dialog, Button).click()
      check ask(manual) == (0, false)

  test "a row chosen with the arrow keys says what pointing at it does":
    withForm form:
      let list = newLibraryList(form, 0, 0, 600, RowHeight * 2 + 2)
      list.appTheme = testTheme
      check not list.hasKeyboardHint
      list.setRows(@[rowOf(starter[0]),
                     rowOf(starter[1], StatusInputs(installed: some(installedAt("1.2.0"))))],
                   false, "")
      form.press(keyTab)
      form.press(keyDown)
      check list.focused and list.hasKeyboardHint
      check "Not installed" in list.clippedHint(pointF(0, 0), true).text
      form.press(keyDown)
      let hint = list.clippedHint(pointF(0, 0), true)
      check "/apps/Demo.AppImage" in hint.text
      check hint.anchor == list.rowBounds(1)
      check list.clippedHint(pointF(60, 20), false).text == ""  # over the row's name

  test "links in the notes are reached once shown, and the page follows them":
    withForm form:
      let page = newAppPageView(form, 0, 0, 900, 300)
      page.applyTheme(testTheme)
      var notes: seq[string]
      for i in 1 .. 40: notes.add "Change " & $i & ", see [report](https://example.com/" & $i & ")."
      let markdown = notes.join("\n\n")
      var release = releaseFor(starter[0], "1.3.0", "x")
      release.notes = markdown
      let inputs = StatusInputs(release: some(release))
      page.showApp(rowOf(starter[0], inputs), markdownToRichDoc(markdown).doc,
                   LaunchOptions(), "", inputs = inputs)
      let view = findControl(Control(page), RichView)
      check view.isVisible
      check not view.canFocus  # collapsed: most links are not on screen
      let toggle = findControl(Control(page), FadeOverlay)
      check toggle.visible
      for c in Container(view.parent).children:
        if c.caption.startsWith("Show all notes"): c.onClick(c)
      check view.canFocus
      form.press(keyTab)
      for _ in 0 ..< 12:
        if not view.focused: form.press(keyTab)
      check view.focused
      for _ in 1 ..< 40: form.press(keyDown)
      check view.scrollY == 0
      # The last link is in the notes' last line, which the page now shows.
      let bottom = page.rectInAncestor(view).bottom
      check bottom > 0 and bottom <= page.height + 24
      for _ in 1 ..< 40: form.press(keyUp)
      let top = page.rectInAncestor(view).y
      check top >= 0 and top < page.height

  test "the sidebar's pages and GitHub status are reached with the arrow keys":
    withForm form:
      let side = newSidebarView(form, 0, 0, SidebarWidth, 600)
      side.appTheme = testTheme
      var pages: seq[NavPage]
      var github = 0
      side.onNavigate = proc(page: NavPage) = pages.add page
      side.onGithubStatusClick = proc(_: Control) = inc github
      form.press(keyTab)
      check side.focused
      for _ in 1 .. 4: form.press(keyDown)
      check pages == @[npUpdates, npAddApp, npSettings]
      check github == 0  # reached, not opened
      form.press(keyEnter)
      check github == 1
      form.press(keyDown)
      check side.activePage == npLibrary
      form.press(keyUp)
      form.press(keyUp)
      check side.activePage == npSettings
      side.githubText = ""
      form.press(keyDown)
      check side.activePage == npLibrary

  test "the filters and the banners are pressed from the keyboard":
    withForm form:
      let head = newFilterHeader(form, 0, 0, 400, 40)
      let own = newSelfUpdateBanner(form, 0, 50, 800, 48)
      let updates = newUpdatesBanner(form, 0, 110, 800, 48)
      let notice = newNoticeBanner(form, 0, 170, 800, 36)
      own.version = "9.9.9"
      updates.text = "2 updates ready."
      notice.message = "Done"
      head.appTheme = testTheme
      own.appTheme = testTheme
      updates.appTheme = testTheme
      notice.appTheme = testTheme
      var pressed: seq[string]
      head.onFilterChange = proc(filter: LibraryFilter) = pressed.add $filter
      own.onOpenReleases = proc(_: Control) = pressed.add "own"
      own.onDismiss = proc(_: Control) = pressed.add "own dismiss"
      updates.onUpdateAll = proc(_: Control) = pressed.add "update"
      updates.onDismiss = proc(_: Control) = pressed.add "update dismiss"
      notice.onDismiss = proc(_: Control) = pressed.add "notice dismiss"
      form.press(keyTab)
      form.press(keyRight)
      form.press(keyTab)
      form.press(keyEnter)
      form.press(keyRight)
      form.press(keyEnter)
      form.press(keyTab)
      form.press(keyEnter)
      updates.busy = true
      form.press(keyEnter)
      form.press(keyEscape)
      form.press(keyTab)
      check notice.focused
      form.press(keyEnter)
      check pressed == @["lfInstalled", "own", "own dismiss", "update", "update dismiss",
                         "notice dismiss"]

  test "controls without a caption are named by their row":
    withForm form:
      let settings = newSettingsPageView(form)
      settings.applyTheme(testTheme)
      let app = newAppPageView(form, 0, 0, 900, 600)
      app.applyTheme(testTheme)
      let inputs = StatusInputs(installed: some(installedAt("1.2.0")))
      app.showApp(rowOf(starter[0], inputs), RichDocument(), LaunchOptions(), "",
                  inputs = inputs)
      let add = newAddPageView(form)
      let snap = snapshotOf(form, hidden = true)
      var seen: seq[string]
      for n in snap.nodes:
        let c = n.control
        if c == nil or c.parent of ComboBox: continue  # the drop-down's own, hidden edit
        if c of ToggleSwitch or c of SegmentedControl or c of ComboBox or c of Edit:
          if n.name.len == 0: checkpoint $n.role & " in " & $c.parent.type
          check n.name.len > 0
          seen.add n.name
      for name in ["Theme", "Close to tray", "Install folder", "Before install",
                   "Release channel", "Pin to top", "Environment", "Build variant"]:
        check name in seen

suite "mouse clicks on drawn parts":
  proc feed(form: Form, kind: EventKind, at: PointF) =
    Application.dispatch(PlatformEvent(kind: kind, windowId: form.win.id, x: at.x, y: at.y,
                                       button: mbLeft, clicks: 1))

  proc middle(r: RectF): PointF = pointF(r.x + r.w / 2, r.y + r.h / 2)

  test "a press that ends on another part does nothing":
    withForm form:
      let side = newSidebarView(form, 0, 0, SidebarWidth, 600)
      side.appTheme = testTheme
      var pages: seq[NavPage]
      side.onNavigate = proc(page: NavPage) = pages.add page
      form.feed(ekMouseDown, side.navItemRect(1).middle)
      form.feed(ekMouseUp, side.navItemRect(3).middle)
      check pages.len == 0
      form.feed(ekMouseDown, side.navItemRect(3).middle)
      form.feed(ekMouseUp, side.navItemRect(3).middle)
      check pages == @[npSettings]

  test "a row opens only when pressed and released on it, and a refresh ends a stale drag":
    withForm form:
      let list = newLibraryList(form, 0, 0, 600, RowHeight * 3 + 2)
      list.appTheme = testTheme
      let rows = starter[0 .. 2].mapIt(rowOf(it))
      list.setRows(rows, true, "")
      var opened, moved: seq[string]
      list.onRowActivate = proc(row: RowItem) = opened.add row.app.id
      list.onReorder = proc(fromId, toId: string) = moved.add fromId & ">" & toId
      let name = proc(row: int): PointF = pointF(90, list.rowBounds(row).middle.y)
      let handle = proc(row: int): PointF = pointF(17, list.rowBounds(row).middle.y)
      form.feed(ekMouseDown, name(0))
      form.feed(ekMouseUp, name(1))
      check opened.len == 0
      form.feed(ekMouseDown, name(1))
      form.feed(ekMouseUp, name(1))
      check opened == @[rows[1].app.id]

      form.feed(ekMouseDown, handle(0))
      form.feed(ekMouseMove, handle(2))
      form.feed(ekMouseUp, handle(2))
      check moved == @[rows[0].app.id & ">" & rows[2].app.id]
      form.feed(ekMouseDown, handle(0))
      form.feed(ekMouseMove, handle(2))
      list.setRows(@[rows[1], rows[0], rows[2]], true, "")
      form.feed(ekMouseUp, handle(2))
      check moved.len == 1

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

      let originalIds = list.rows.mapIt(it.app.id)
      let search = findControl(Control(win), SearchEdit)
      head.selectFilter(lfInstalled)
      check search.enabled
      search.text = "no-such-app"
      check list.rows.len == 0 and not list.showAllBtn.visible
      search.text = starter[0].name
      check list.rows.len == 0 and list.showAllBtn.visible
      snap = snapshotOf(win.a11yForms())
      check snap.activateNode(snap.nodes.named("Show in All").id)
      check head.filter == lfAll and search.text == starter[0].name
      check list.rows.len > 0 and not list.showAllBtn.visible
      check not list.reorderable
      check head.allCount == originalIds.len and head.installedCount == 0
      check side.totalCount == originalIds.len
      Application.dispatch(PlatformEvent(kind: ekKeyDown, windowId: win.win.id,
                                         key: Key(ord('f')), shift: {ssCtrl}))
      check search.edit.focused
      Application.dispatch(PlatformEvent(kind: ekKeyDown, windowId: win.win.id, key: keyEscape))
      check search.text == "" and list.reorderable
      check list.rows.mapIt(it.app.id) == originalIds
      snap = snapshotOf(win.a11yForms())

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

      # The arrow keys walk the pages without a page taking the keyboard away.
      check snap.activateNode(snap.items(side).named("Library").id)
      setFocus(side)
      for page in [npUpdates, npAddApp, npSettings]:
        Application.dispatch(PlatformEvent(kind: ekKeyDown, windowId: win.win.id, key: keyDown))
        check side.activePage == page
        check side.focused

      win.stopBackgroundWork()
      win.stopBackgroundWork()
    finally:
      Application.shutdown()
      env.close()

suite "changing the build":
  template withAppPage(win, env, body: untyped) =
    ## The window on the first app's page, over a library that asks the fake GitHub.
    let env = newLibEnv(fake)
    Application.init()
    try:
      Application.theme = toNimvclTheme(testTheme)
      let win = newMainWindow()
      let settingsPath = env.root / "settings.conf"
      win.configureMainWindow(env.lib, loadQtIni(settingsPath), settingsPath, testTheme)
      win.show()
      win.showPage("app")
      Application.processMessages()
      body
      win.stopBackgroundWork()
    finally:
      Application.shutdown()
      env.close()

  proc press(root: Control, caption: string) =
    if root of AppButton and root.caption == caption and root.isVisible:
      root.onClick(root)
    elif root of Container:
      for child in Container(root).children: press(child, caption)

  proc routeBuilds(target: App, names: openArray[string]) =
    var assets = newJArray()
    for name in names:
      let release = releaseNamed(target, "1.3.0", name, name)
      assets.add releaseJson(release)["assets"][0]
    fake.route("api.github.com/repos/" & target.repo & "/releases/latest",
               reply(200, $ %*{"tag_name": "v1.3.0", "prerelease": false, "assets": assets}))

  proc waitForWork(win: MainWindow) =
    privateAccess(MainWindow)
    for _ in 0 ..< 200:
      Application.processMessages()
      if win.workingAppId.len == 0: return
      sleep(10)

  test "it lists the builds and installs nothing by itself":
    withAppPage(win, env):
      privateAccess(MainWindow)
      let target = win.allApps[0]
      routeBuilds(target, ["Photo-ubuntu22.04-1.3.0.AppImage", "Photo-ubuntu24.04-1.3.0.AppImage"])
      press(win, "Change build")
      win.waitForWork()
      check win.buildChoiceMenu != nil and win.buildChoiceMenu.items.count == 2
      check env.lib.records().len == 0
      win.buildChoiceMenu.close()

  test "a single build is said, not installed":
    withAppPage(win, env):
      privateAccess(MainWindow)
      routeBuilds(win.allApps[0], ["Photo-1.3.0.AppImage"])
      press(win, "Change build")
      win.waitForWork()
      check win.buildChoiceMenu == nil
      check "only one build" in win.noticeBanner.message
      check env.lib.records().len == 0
