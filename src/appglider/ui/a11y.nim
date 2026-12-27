## AT-SPI accessibility for AppGlider's owner-drawn controls.
##
## `newAppGliderA11yBuilder` describes the controls nimvcl cannot infer (they
## draw their own items), and `A11yController` publishes the tree on the
## accessibility bus. The owner marks the controller dirty when the UI changes,
## then calls `syncIfDirty` and `pump` from its idle handler or a timer.

import std/[hashes, options, strutils, unicode]
import ./toolkit
import ./[addpage, apppage, appstatus, banners, filterheader, librarylist, selfrules,
          settingspage, sidebar, viewlogic]

type
  A11yController* = ref object
    appName*: string
    builder*: A11yBuilder
    bridge*: AtspiBridge
    dirty: bool
    pumping: bool
    closed: bool

# ------------------------------------------------------------------ helpers

func usable(c: Control): bool =
  ## A node can be activated after the UI moved on; only act on what a click could.
  c.isVisible and c.isEnabled

func spoken(text: string): string =
  ## A chip's text without its leading symbol ("✓ Up to date" -> "Up to date").
  let space = text.find(' ')
  if space > 0:
    let first = text.runeAt(0)
    if first.size == space and first.int32 >= 0x2000:
      return text[space + 1 .. ^1]
  text

proc item(key: int, role: A11yRole, name: string, bounds: RectF,
          action: proc() {.closure.} = nil, selected = false,
          description = "", value = "", position = 0, size = 0): A11yVirtualItem =
  result = A11yVirtualItem(key: key, role: role, name: name, description: description,
                           value: value, bounds: bounds, action: action,
                           positionInSet: position, setSize: size)
  if selected:
    result.states.incl asSelected

# ------------------------------------------------------------------ sidebar

proc navAction(s: SidebarView, page: NavPage): proc() {.closure.} =
  result = proc() =
    if s.usable and s.onNavigate != nil: s.onNavigate(page)

proc githubAction(s: SidebarView): proc() {.closure.} =
  result = proc() =
    if s.usable and s.onGithubStatusClick != nil: s.onGithubStatusClick(s)

proc sidebarItems(s: SidebarView): seq[A11yVirtualItem] =
  for page in NavPage:
    let idx = page.ord
    var name, description: string
    case page
    of npLibrary:
      name = "Library"
      if s.totalCount > 0:
        description = $s.totalCount & (if s.totalCount == 1: " app" else: " apps")
    of npUpdates:
      name = "Updates"
      if s.updatesBadge > 0:
        name.add " " & $s.updatesBadge
        description = $s.updatesBadge & " waiting"
    of npAddApp: name = "Add app"
    of npSettings: name = "Settings"
    result.add item(idx, arListItem, name, s.navItemRect(idx), navAction(s, page),
                    selected = s.activePage == page, description = description,
                    position = idx + 1, size = NavPage.high.ord + 1)
  if s.checkedText.len > 0:
    result.add item(NavPage.high.ord + 1, arLabel, s.checkedText, s.statusTextRect)
  if s.githubText.len > 0:
    result.add item(NavPage.high.ord + 2, arButton, s.githubText, s.githubStatusRect,
                    githubAction(s))

# ------------------------------------------------------------ filter header

proc filterAction(h: FilterHeader, filter: LibraryFilter): proc() {.closure.} =
  result = proc() =
    if h.usable and h.showPills: h.selectFilter(filter)

proc filterItems(h: FilterHeader): seq[A11yVirtualItem] =
  if not h.showPills: return
  let (allLbl, instLbl) = pillLabels(h.allCount, h.installedCount)
  let (_, allR, instR) = h.pillRects()
  result.add item(0, arTab, allLbl, allR, filterAction(h, lfAll),
                  selected = h.filter == lfAll, position = 1, size = 2)
  result.add item(1, arTab, instLbl, instR, filterAction(h, lfInstalled),
                  selected = h.filter == lfInstalled, position = 2, size = 2)

# ------------------------------------------------------------- library list

proc rowAction(l: LibraryList, appId: string): proc() {.closure.} =
  result = proc() =
    if l.usable: l.activateApp(appId)

func rowDescription(row: RowItem): string =
  var parts: seq[string]
  let version = rowVersionText(row)
  if row.installed.isNone: parts.add "Not installed"
  elif version == "—": parts.add "Version unknown"
  else: parts.add "Version " & version
  let status = spoken(row.status.text)
  if status.len > 0: parts.add status
  if row.pinned: parts.add "Pinned"
  if row.running and status != spoken(RunningText): parts.add "Running"
  let subtitle = rowSubtitle(row.app)
  if subtitle.len > 0: parts.add subtitle
  parts.join(", ")

proc libraryItems(l: LibraryList, limit: int): seq[A11yVirtualItem] =
  ## Every row, so a screen reader can reach those scrolled out of view; only
  ## the ones in view have bounds.
  for i in 0 ..< min(l.rows.len, limit):
    let row = l.rows[i]
    result.add item(int(hash(row.app.id)), arListItem, row.app.name, l.rowBounds(i),
                    rowAction(l, row.app.id), selected = i == l.selectedIndex,
                    description = rowDescription(row), value = spoken(row.status.text),
                    position = i + 1, size = l.rows.len)

# ------------------------------------------------------------------ banners

proc selfButtonAction(b: SelfUpdateBanner): proc() {.closure.} =
  # Like a click, it reports the press even when it cannot act, so the window says why.
  result = proc() =
    if b.usable and b.onOpenReleases != nil: b.onOpenReleases(b)

proc selfNotesAction(b: SelfUpdateBanner): proc() {.closure.} =
  result = proc() =
    if b.usable and b.onOpenNotes != nil: b.onOpenNotes(b)

proc selfDismissAction(b: SelfUpdateBanner): proc() {.closure.} =
  result = proc() =
    if b.usable and b.onDismiss != nil: b.onDismiss(b)

proc selfBannerItems(b: SelfUpdateBanner, v: SelfBannerView): seq[A11yVirtualItem] =
  let rects = b.selfBannerRects(v.notes)
  if v.notes:
    result.add item(0, arButton, "What's new", rects.notes, selfNotesAction(b))
  result.add item(1, arButton, v.button, rects.btn, selfButtonAction(b),
                  description = v.tip)
  result.add item(2, arButton, "Dismiss", rects.dismiss, selfDismissAction(b),
                  description = CloseSelfTip)

proc updatesButtonAction(b: UpdatesBanner): proc() {.closure.} =
  result = proc() =
    if b.usable and not b.busy and b.actionLabel.len > 0 and b.onUpdateAll != nil:
      b.onUpdateAll(b)

proc updatesDismissAction(b: UpdatesBanner): proc() {.closure.} =
  result = proc() =
    if b.usable and b.showDismiss and b.onDismiss != nil: b.onDismiss(b)

proc updatesBannerItems(b: UpdatesBanner): seq[A11yVirtualItem] =
  let (btnR, dismissR) = b.bannerRects()
  if b.actionLabel.len > 0:
    # A waiting button gets no action: an item cannot be marked disabled.
    result.add item(0, arButton, b.actionLabel, btnR,
                    if b.busy: nil else: updatesButtonAction(b),
                    description = if b.busy: WaitTip else: "")
  if b.showDismiss:
    result.add item(1, arButton, "Dismiss", dismissR, updatesDismissAction(b))

proc noticeDismissAction(n: NoticeBanner): proc() {.closure.} =
  result = proc() =
    if n.usable and n.onDismiss != nil: n.onDismiss(n)

# ------------------------------------------------------------------ settings

proc sectionAction(n: SettingsNavList, idx: int): proc() {.closure.} =
  result = proc() =
    if n.usable: n.selectSection(idx)

proc sectionItems(n: SettingsNavList): seq[A11yVirtualItem] =
  for i in 0 ..< n.sectionCount:
    result.add item(i, arListItem, n.sectionName(i), n.sectionRect(i), sectionAction(n, i),
                    selected = i == n.selectedSection, position = i + 1,
                    size = n.sectionCount)

func sizeText(activeBytes, prevBytes: int64): string =
  let active = max(activeBytes, 0'i64)
  let prev = max(prevBytes, 0'i64)
  result = formatBytes(active + prev)
  if prev > 0:
    result.add " (" & formatBytes(prev) & " kept for roll back)"

proc describeSpace(p: SpaceUsedPanel, node: var A11yNode,
                   items: var seq[A11yVirtualItem]) =
  var active, prev = 0'i64
  let entries = p.spaceEntries
  for i, e in entries:
    active += max(e.activeBytes, 0'i64)
    prev += max(e.prevBytes, 0'i64)
    let size = sizeText(e.activeBytes, e.prevBytes)
    items.add item(i, arListItem, e.name, rectF(0, 0, 0, 0), value = size,
                   description = size, position = i + 1, size = entries.len)
  node.role = arList
  node.name = "Storage used"
  node.description = sizeText(active, prev)
  if p.freeSpace.isSome:
    node.description.add ", " & formatBytes(p.freeSpace.get) & " free"
  if entries.len == 0:
    node.description.add ". No apps installed yet."

# ------------------------------------------------------------------ builder

proc describeControl(c: Control, node: var A11yNode, items: var seq[A11yVirtualItem],
                     limit: int): bool =
  result = true
  if c of Form and '&' in c.caption:
    # Native window captions contain literal ampersands, not button mnemonics.
    node.role = arWindow
    node.name = c.caption
  elif c of Label and not Label(c).showAccelChar and '&' in c.caption:
    node.role = arLabel
    node.name = c.caption
  elif c of SidebarView:
    node.role = arList
    node.name = "Navigation"
    items = sidebarItems(SidebarView(c))
  elif c of FilterHeader:
    let h = FilterHeader(c)
    node.role = if h.showPills: arTabList else: arPanel
    node.name = h.title
    items = filterItems(h)
  elif c of LibraryList:
    let l = LibraryList(c)
    node.role = arList
    node.name = if l.rows.len == 0: l.emptyMessage else: "Applications"
    items = libraryItems(l, limit)
  elif c of SelfUpdateBanner:
    let b = SelfUpdateBanner(c)
    let v = b.currentView
    node.role = arGroup
    node.name = v.lead & " " & v.rest
    items = selfBannerItems(b, v)
  elif c of UpdatesBanner:
    let b = UpdatesBanner(c)
    node.role = arGroup
    node.name = b.text
    items = updatesBannerItems(b)
  elif c of NoticeBanner:
    let n = NoticeBanner(c)
    node.role = arGroup
    node.name = n.message
    items = @[item(0, arButton, "Dismiss", n.closeRect, noticeDismissAction(n))]
  elif c of SettingsNavList:
    node.role = arList
    node.name = "Settings sections"
    items = sectionItems(SettingsNavList(c))
  elif c of SpaceUsedPanel:
    describeSpace(SpaceUsedPanel(c), node, items)
  elif c of VersionValue:
    node.role = arLabel
    node.name = VersionValue(c).readableText
    node.description = c.hint
  elif c of IconPreviewBox:
    node.role = arImage
    node.name = "App icon preview"
  elif c of FadeOverlay:
    node.role = arPanel  # decoration: no name, no items
  else:
    result = false

proc newAppGliderA11yBuilder*(): A11yBuilder =
  ## A nimvcl builder that also knows AppGlider's owner-drawn controls.
  let builder = newA11yBuilder()
  let limit = builder.maxVirtualItems
  builder.addProvider(proc(c: Control, node: var A11yNode,
                           items: var seq[A11yVirtualItem]): bool =
    describeControl(c, node, items, limit))
  builder

# --------------------------------------------------------------- controller

proc newA11yController*(appName = "AppGlider", connect = true): A11yController =
  ## Never raises for a missing accessibility bus; check `isAvailable`. With
  ## `connect = false` nothing goes on the bus (tests).
  A11yController(appName: appName, builder: newAppGliderA11yBuilder(),
                 bridge: newAtspiBridge(appName, connect), dirty: true)

proc markDirty*(c: A11yController) =
  ## Asks the next `syncIfDirty` to rebuild the tree.
  c.dirty = true

proc buildSnapshot*(c: A11yController, forms: openArray[Form]): A11ySnapshot =
  ## The tree of `forms`, without publishing it.
  c.builder.buildA11ySnapshot(forms, c.appName)

proc sync*(c: A11yController, forms: openArray[Form]) =
  ## Rebuilds the tree and publishes it.
  if c.closed: return
  c.bridge.update(c.buildSnapshot(forms))
  c.dirty = false

proc syncIfDirty*(c: A11yController, forms: openArray[Form]) =
  if c.dirty: c.sync(forms)

proc snapshot*(c: A11yController): A11ySnapshot =
  ## The last published tree.
  c.bridge.snapshot

proc isAvailable*(c: A11yController): bool =
  ## True while connected to an accessibility bus.
  not c.closed and c.bridge.isAvailable

proc pump*(c: A11yController) =
  ## Answers pending queries without blocking.
  # An action may open a modal dialog, whose event loop calls this again while
  # D-Bus is still dispatching; D-Bus cannot dispatch recursively.
  if c.closed or c.pumping: return
  c.pumping = true
  try:
    c.bridge.pump()
  finally:
    c.pumping = false

proc close*(c: A11yController) =
  ## Leaves the accessibility bus. Idempotent.
  if c == nil or c.closed: return
  c.closed = true
  c.bridge.close()
