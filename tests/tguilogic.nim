## The window rules of tests/test_gui.py, test_app_page.py, test_window_ux.py,
## test_manual_apps.py, test_file_flow.py, test_move_self.py and test_self_update.py that
## need no window: row status, filters and order, menus, the App page's buttons, the tray,
## checks and the self-update banner. Test names are the Python ones in words.

import std/[options, os, sets, sequtils, strutils, tables, times, unittest]
import appglider/core/[catalog, catalogfile, preferences, qtini]
import appglider/github/[assets, http, releaseinfo, status]
import appglider/install/[library, manual, place, records, selfupdate]
import appglider/ui/[appstatus, checkrules, notes, selfrules, viewlogic]
import ./[fakegithub, helpers, libfixture]

var fake = startFake()
var fakeNow = 1000.0

const NoActivity: SelfActivity = (ready: false, busy: false, checking: false)

proc clock(): float {.nimcall, gcsafe.} =
  {.cast(gcsafe).}:
    fakeNow

template withLib(e, body: untyped) =
  let e = newLibEnv(fake)
  try:
    body
  finally:
    e.close()

proc release(version: string, prerelease = false, isLatest = true, notes = ""): Release =
  initRelease(version, "Demo-" & version & "-x86_64.AppImage",
              "https://github.com/storytold/photocraft/releases/download/v" & version &
              "/Demo-" & version & "-x86_64.AppImage",
              1024, "0".repeat(64), prerelease = prerelease, isLatest = isLatest,
              notes = notes)

proc option(rel: Release): Option[ReleaseOption] =
  some(ReleaseOption(version: rel.version, release: some(rel)))

proc channels(checkedAt = epochTime()): ReleaseInfo =
  ## A stable 1.0.0 and a preview 1.1.0-beta.1, as the Python tests' release_info.
  ReleaseInfo(stable: option(release("1.0.0")),
              preview: option(release("1.1.0-beta.1", prerelease = true, isLatest = false)),
              checkedAt: checkedAt)

proc installedAt(version: string, path = "/apps/Demo.AppImage",
                 prerelease = false): Installed =
  Installed(path: path, version: some(version), managed: true, prerelease: prerelease)

proc channel(target: App, previews: bool): App =
  result = target
  result.includePrereleases = previews

proc rowOf(target: App, inputs = StatusInputs(), pinned = false, running = false,
           hasPrevious = false): RowItem =
  RowItem(app: target, installed: inputs.installed, status: inputs.status(target, running),
          pinned: pinned, running: running, hasPrevious: hasPrevious)

proc ids(apps: openArray[App]): seq[string] = apps.mapIt(it.id)

proc ids(rows: openArray[RowItem]): seq[string] = rows.mapIt(it.app.id)

proc byName(): seq[string] = orderApps(starter, initHashSet[string](), []).ids

proc rowsFor(installed: openArray[string] = [], order: openArray[string] = [],
             pinned = initHashSet[string]()): seq[RowItem] =
  ## The example apps in library order, those named installed at 1.0.0.
  for target in orderApps(starter, pinned, order):
    var inputs = StatusInputs()
    if target.id in installed:
      inputs.installed = some(installedAt("1.0.0"))
    result.add rowOf(target, inputs, pinned = target.id in pinned)

proc found(query: string, filter = lfAll, rows = rowsFor()): HashSet[string] =
  filterRows(rows, filter, query).ids.toHashSet

proc menu(row: RowItem, reorderable = true): seq[string] =
  for entry in rowMenuEntries(row, reorderable):
    if entry.kind != rmSeparator: result.add entry.caption

proc rowAfterScan(e: LibEnv, target = app): RowItem =
  ## The row as a reload of the library makes it.
  let records = e.lib.records
  let scanned = e.lib.scan(records)
  let missing = e.lib.missing(records)
  let inputs = refreshedInputs(
    StatusInputs(), target,
    if target.id in scanned: some(scanned[target.id]) else: none(Installed),
    if target.id in missing: some(missing[target.id]) else: none(Installed),
    proc (): Option[ReleaseInfo] = none(ReleaseInfo))
  rowOf(target, inputs, hasPrevious = previousCopy(inputs.installed).isSome)

suite "library rows":
  test "an installed app without a version shows a dash":
    var inputs = StatusInputs(installed: some(Installed(path: "/x", managed: true)))
    check rowVersionText(rowOf(app, inputs)) == "—"
    check "Version not reported" in rowVersionTooltip(rowOf(app, inputs))
    inputs.installed.get.version = some("")
    check rowVersionText(rowOf(app, inputs)) == "—"
    inputs = StatusInputs(installed: some(installedAt("1.0.0", prerelease = true)))
    check rowVersionTooltip(rowOf(app, inputs)) ==
      "Installed with AppGlider\n/apps/Demo.AppImage\nPreview version"
    check rowVersionTooltip(rowOf(app)) == "Not installed"

  test "row chip states follow the status table":
    var target = app.channel(false)
    proc chip(inputs: StatusInputs): (string, string, string) =
      let s = inputs.status(target)
      (s.state, s.text, primaryButtonLabel(s.mode))
    let installed = some(installedAt("1.0.0"))
    let current = some(release("1.0.0"))
    let newer = some(release("1.1.0"))
    check chip(StatusInputs()) == ("none", "Not installed", "Install")
    check rowVersionText(rowOf(target)) == "—"
    check chip(StatusInputs(installed: installed)) == ("none", "Not checked", "Launch")
    check rowVersionText(rowOf(target, StatusInputs(installed: installed))) == "v1.0.0"
    check chip(StatusInputs(installed: installed, refreshing: true)) ==
      ("none", "Checking…", "Launch")
    check chip(StatusInputs(installed: installed, release: current)) ==
      ("ok", "✓ Up to date", "Launch")
    let failed = StatusInputs(installed: installed, release: current, error: "Offline",
                              refreshError: "Offline")
    check chip(failed) == ("failed", "Check failed", "Launch")
    check "Offline" in failed.status(target).tooltip
    # No network is not a failed check: the row keeps what was known before.
    let offline = StatusInputs(installed: installed, release: current,
                               refreshError: unreachableText)
    check chip(offline) == ("ok", "✓ Up to date", "Launch")
    check "Offline: could not reach GitHub" in offline.status(target).tooltip
    check chip(StatusInputs(installed: installed, release: newer,
                            refreshError: unreachableText)) == ("update", "↑ v1.1.0", "Update")
    check chip(StatusInputs(installed: installed, refreshError: unreachableText)) ==
      ("none", "Not checked", "Launch")
    check chip(StatusInputs(installed: installed, release: newer)) ==
      ("update", "↑ v1.1.0", "Update")
    target = app.channel(true)
    check chip(StatusInputs(installed: some(installedAt("1.0.0", prerelease = true)),
                            release: current)) == ("preview", "Preview channel", "Launch")
    target = app.channel(false)
    target.holdUpdates = true
    let held = StatusInputs(installed: installed, release: newer)
    check chip(held) == ("held", "‖ Held · v1.1.0 out", "Launch")
    check "Held at v1.0.0 · v1.1.0 available" in held.status(target).tooltip
    check chip(StatusInputs(installed: installed, release: current)) ==
      ("held", "‖ Held", "Launch")
    check "Resume updates" in menu(rowOf(target, held))
    target = app.channel(false)
    let working = StatusInputs(installed: installed, release: newer, working: "Updating")
    check chip(working) == ("busy", "Updating…", "Cancel")
    check headerButtons(rowOf(target, working)).primaryEnabled

  test "install shows a busy chip on that row only":
    let one = rowOf(starter[0], StatusInputs(working: "Installing"))
    let other = rowOf(starter[3])
    check one.status.text == "Installing…"
    check primaryButtonLabel(one.status.mode) == "Cancel"
    check other.status.text == "Not installed"
    let after = rowOf(starter[0])
    check after.status.text == "Not installed"
    check primaryButtonLabel(after.status.mode) == "Install"

  test "preview update row shows the update and installed version":
    let target = app.channel(true)
    let info = channels()
    let installed = some(installedAt("1.1.0-beta.0", prerelease = true))
    let row = rowOf(target, StatusInputs(installed: installed,
                                         release: info.preview.get.release, info: some(info)))
    check row.status.text == "↑ v1.1.0-beta.1"
    check "pre-release" in row.status.tooltip
    check "v1.0.0" notin row.status.text
    check rowVersionText(row) == "v1.1.0-beta.0"
    check row.status.mode == "update"
    check headerButtons(row).primaryAccent
    check "Launch" in menu(row)
    let waiting = StatusInputs(installed: installed, info: some(info)).status(app.channel(false))
    check waiting.text == "Waiting for stable"

  test "search by name description repository and clear":
    check found("  SOLIDcraft  ") == ["solidcraft"].toHashSet
    check found("CAD") == ["cadcraft", "solidcraft"].toHashSet
    check found("tangency-labs") == ["solidcraft"].toHashSet
    check found("no matching app").len == 0
    check emptyListMessage(14, false, "no matching app") ==
      "No apps match \"no matching app\"."
    check found("").len == 14

  test "empty filters and return to library":
    check pillLabels(14, 0) == ("All 14", "Installed")
    check found("", lfInstalled).len == 0
    check emptyListMessage(14, false, "") == "No installed apps yet."
    check found("", lfUpdates).len == 0
    check emptyListMessage(14, true, "") == "All installed apps are up to date."
    check found("", lfAll).len == 14

  test "installed filter counts and hides other apps":
    let rows = rowsFor(installed = ["solidcraft"])
    check installedCount(rows) == 1
    check pillLabels(rows.len, installedCount(rows)) == ("All 14", "Installed 1")
    check found("", lfInstalled, rows) == ["solidcraft"].toHashSet
    check found("", lfAll, rows).len == 14

  test "update count and versions are visible before selecting updates":
    var rows: seq[RowItem]
    for target in starter:
      var inputs = StatusInputs()
      if target.id == "solidcraft":
        inputs.installed = some(installedAt("0.16.1"))
        inputs.release = some(release("0.16.2"))
      rows.add rowOf(target, inputs)
    check updatesCount(rows) == 1
    let updates = filterRows(rows, lfUpdates, "")
    check updates.ids == @["solidcraft"]
    check rowVersionText(updates[0]) == "v0.16.1"
    check updates[0].status.text == "↑ v0.16.2"
    check primaryButtonLabel(updates[0].status.mode) == "Update"
    check filterRows(rows, lfUpdates, "photocraft").len == 0
    check rows.len == 14
    check installedCount(rows) == 1
    check updatesCount(rows) == 1
    let done = rowOf(starter[0], StatusInputs(installed: some(installedAt("0.16.2")),
                                              release: some(release("0.16.2"))))
    check updatesCount([done]) == 0

suite "library order":
  test "apps are in name order without a saved order":
    let settings = initQtIni()
    check customOrder(settings).len == 0
    let names = starter.mapIt(it.name.toLowerAscii)
    let shown = orderApps(starter, initHashSet[string](), customOrder(settings))
    check shown.mapIt(it.name.toLowerAscii) != names  # the catalog is not in name order
    for i in 1 ..< shown.len:
      check shown[i - 1].name.toLowerAscii <= shown[i].name.toLowerAscii

  test "pinned apps come first in every order and persist":
    withTempRoot dir:
      let target = starter[5]
      var settings = initQtIni()
      check "Pin to top" in menu(rowOf(target))
      setPinnedApps(settings, [target.id].toHashSet)
      let pinned = pinnedApps(settings)
      check orderApps(starter, pinned, []).ids[0] == target.id
      check orderApps(starter, pinned, byName()).ids[0] == target.id
      check "Unpin" in menu(rowOf(target, pinned = true))
      check rowOf(target, pinned = true).app.name == target.name
      settings.save(dir / "settings.ini")
      check pinnedApps(loadQtIni(dir / "settings.ini")) == [target.id].toHashSet
      setPinnedApps(settings, initHashSet[string]())
      check pinnedApps(settings).len == 0

  test "pinning still works with search and the tray menu follows the order":
    let first = starter[0]
    let fourth = starter[3]
    let rows = rowsFor(installed = [first.id, fourth.id], pinned = [fourth.id].toHashSet)
    check trayRows(rows).mapIt(trayAppLabel(it)) == @[fourth.name, first.name]
    check filterRows(rows, lfAll, "craft")[0].app.id == fourth.id
    check filterRows(rows, lfAll, first.name).ids == @[first.id]

  test "moving a row saves a custom order":
    withTempRoot dir:
      let names = byName()
      let none = initHashSet[string]()
      let up = movedOrder(names, names, none, names[2], -1).get
      check up == @[names[0], names[2], names[1]] & names[3 .. ^1]
      let down = movedOrder(up, up, none, names[0], 1).get
      check down == @[names[2], names[0], names[1]] & names[3 .. ^1]
      var settings = initQtIni()
      setCustomOrder(settings, down)
      settings.save(dir / "settings.ini")
      check orderApps(starter, none, customOrder(loadQtIni(dir / "settings.ini"))).ids == down
      check movedOrder(down, down, none, down[0], -1).isNone
      check movedOrder(down, down, none, down[^1], 1).isNone

  test "custom order keeps pinned apps above unpinned ones":
    let names = byName()
    let pinned = [names[4], names[7]].toHashSet
    let rows = rowsFor(pinned = pinned)
    let before = rows.ids
    check before[0 .. 1].toHashSet == pinned
    check movedOrder(before, before, pinned, before[2], -1).isNone
    check movedOrder(before, before, pinned, before[0], 1).isSome
    check movedOrder(before, before, pinned, before[1], 1).isNone
    # A drag past the boundary stops at it: the first unpinned row dragged to the top.
    check dragTarget(rows, 2, 0) == 2
    check reorderedOrder(before, pinned, before[2], before[0]).isNone
    let last = dragTarget(rows, 0, rows.high)
    check last == 1
    let swapped = reorderedOrder(before, pinned, before[0], before[last]).get
    check swapped[0 .. 1] == @[before[1], before[0]]
    check swapped[2 .. ^1] == before[2 .. ^1]
    let bottom = reorderedOrder(before, pinned, before[^1], before[2]).get
    check bottom[2] == before[^1]

  test "installed filter reorders and keeps hidden apps in place":
    let names = byName()
    let (a, b, c) = (names[1], names[4], names[7])
    let none = initHashSet[string]()
    var order = names
    proc shown(order: seq[string]): seq[string] =
      filterRows(rowsFor(installed = [a, b, c], order = order), lfInstalled, "").ids
    check shown(order) == @[a, b, c]
    let hidden = order.filterIt(it notin [a, b, c])
    # Move down: directly after the next visible row, hidden apps between stay put.
    order = movedOrder(order, shown(order), none, a, 1).get
    check shown(order) == @[b, a, c]
    check order.filterIt(it notin [a, b, c]) == hidden
    check order.find(a) == order.find(b) + 1
    # Move up: directly before the previous visible row.
    order = movedOrder(order, shown(order), none, c, -1).get
    check shown(order) == @[b, c, a]
    check order.find(c) == order.find(a) - 1
    check order.filterIt(it notin [a, b, c]) == hidden
    # The ends of the shown list stay put, whatever hidden apps lie beyond them.
    check movedOrder(order, shown(order), none, b, -1).isNone
    check movedOrder(order, shown(order), none, a, 1).isNone
    check movedOrder(order, shown(order), none, hidden[0], 1).isNone

  test "installed filter drop before a row and at the end":
    let names = byName()
    let (a, b, c) = (names[1], names[4], names[7])
    let none = initHashSet[string]()
    var order = names
    proc shown(order: seq[string]): seq[string] =
      filterRows(rowsFor(installed = [a, b, c], order = order), lfInstalled, "").ids
    check shown(order) == @[a, b, c]
    check canReorder(lfInstalled, "")
    let hidden = order.filterIt(it notin [a, b, c])
    order = reorderedOrder(order, none, c, b).get  # dragged up onto b: before it
    check shown(order) == @[a, c, b]
    check order.find(c) == order.find(b) - 1
    check order.filterIt(it notin [a, b, c]) == hidden
    order = reorderedOrder(order, none, a, b).get  # dragged down onto the last row: after it
    check shown(order) == @[c, b, a]
    check order.find(a) == order.find(b) + 1
    check order.filterIt(it notin [a, b, c]) == hidden
    check reorderedOrder(order, none, a, a).isNone  # where it already is

  test "installed filter reordering stays inside the pinned group":
    let names = byName()
    let (a, b, c) = (names[1], names[4], names[7])
    let pinned = [b].toHashSet
    let all = rowsFor(installed = [a, b, c], pinned = pinned)
    let rows = filterRows(all, lfInstalled, "")
    check rows[0].app.id == b
    check movedOrder(all.ids, rows.ids, pinned, b, 1).isNone
    check movedOrder(all.ids, rows.ids, pinned, rows[1].app.id, -1).isNone
    check dragTarget(rows, 0, 2) == 0  # the pinned app cannot go below the unpinned ones
    check dragTarget(rows, 1, 0) == 1  # nor an unpinned one above it
    check reorderedOrder(all.ids, pinned, b, rows[2].app.id).isNone
    check reorderedOrder(all.ids, pinned, rows[1].app.id, b).isNone

  test "dropping a row reorders the list":
    let names = byName()
    let rows = rowsFor()
    let none = initHashSet[string]()
    check canReorder(lfAll, "")
    let target = dragTarget(rows, 5, 1)
    check target == 1
    check reorderedOrder(rows.ids, none, names[5], rows[target].app.id).get ==
      @[names[0], names[5]] & names[1 .. 4] & names[6 .. ^1]
    check reorderedOrder(rows.ids, none, names[3], names[3]).isNone

  test "dropping below the last row and across the pin boundary is clamped":
    let names = byName()
    let pinned = [names[0]].toHashSet
    let rows = rowsFor(pinned = pinned)
    check dragTarget(rows, 0, rows.high) == 0  # the pinned app cannot leave the top
    let top = dragTarget(rows, 3, 0)
    check top == 1
    check reorderedOrder(rows.ids, pinned, names[3], rows[top].app.id).get[0 .. 1] ==
      @[names[0], names[3]]

  test "reordering is disabled while searching and on updates":
    check not canReorder(lfAll, "craft")
    check not canReorder(lfInstalled, "craft")
    check canReorder(lfAll, "")
    check canReorder(lfInstalled, "")
    check not canReorder(lfUpdates, "")
    let row = rowsFor()[1]
    check "Move up" in menu(row, reorderable = true)
    check "Move up" notin menu(row, reorderable = false)
    check "Move down" notin menu(row, reorderable = false)

suite "tray":
  test "tray menu lists only installed apps and shows the update count":
    check trayRows(rowsFor()).len == 0
    check trayCheckLabel(false) == "Check for updates"
    let rows = [rowOf(app, StatusInputs(installed: some(installedAt("1.0.0")),
                                        release: some(release("1.1.0")))),
                rowOf(starter[3])]
    let updates = updatesCount(rows)
    check trayTooltip(updates) == "AppGlider · Updates: 1"
    check trayRows(rows).mapIt(trayAppLabel(it)) == @[app.name & " · update available"]
    check trayUpdateAllLabel(updates) == "Update all (1)"
    check trayUpdateAllEnabled(updates, busy = false)
    check not trayUpdateAllEnabled(updates, busy = true)
    check not trayUpdateAllEnabled(0, busy = false)

  test "tray badge shows only while updates wait":
    check not trayWantsBadge(0, "")
    check trayTooltip(0) == "AppGlider"
    check trayWantsBadge(1, "")
    check "Updates: 1" in trayTooltip(1)
    check not trayWantsBadge(0, "")

  test "tray installed apps follow the custom order":
    let chosen = [starter[0], starter[3], starter[6]]
    let installed = chosen.mapIt(it.id)
    let expected = orderApps(chosen, initHashSet[string](), []).mapIt(it.name)
    let rows = rowsFor(installed = installed)
    check trayRows(rows).mapIt(trayAppLabel(it)) == expected
    let last = trayRows(rows)[^1].app.id
    let order = reorderedOrder(rows.ids, initHashSet[string](), last, rows[0].app.id).get
    check trayRows(rowsFor(installed, order)).mapIt(trayAppLabel(it)) ==
      @[expected[^1]] & expected[0 .. ^2]
    let first = trayRows(rows)[0].app.id
    check trayRows(rowsFor(installed, order, [first].toHashSet))[0].app.id == first

  test "the tray check item reads checking while a check runs":
    check trayCheckLabel(true) == "Checking for updates…"
    check trayCheckLabel(false) == "Check for updates"

suite "holds and release checks":
  test "held update is hidden until released":
    let inputs = StatusInputs(installed: some(installedAt("1.0.0")),
                              release: some(release("1.1.0")))
    var target = app.channel(false)
    check updatesCount([rowOf(target, inputs)]) == 1
    target.holdUpdates = true
    let held = rowOf(target, inputs)
    check updatesCount([held]) == 0
    check not trayWantsBadge(updatesCount([held]), "")
    check primaryButtonLabel(held.status.mode) == "Launch"
    check (held.status.state, held.status.text) == ("held", "‖ Held · v1.1.0 out")
    check "Held at v1.0.0 · v1.1.0 available" in held.status.tooltip
    check "Resume updates" in menu(held)
    check updateAllTargets([held], {target.id: inputs}.toTable).len == 0
    target.holdUpdates = false
    let released = rowOf(target, inputs)
    check updatesCount([released]) == 1
    check primaryButtonLabel(released.status.mode) == "Update"
    check released.status.state == "update"
    check "Hold updates" in menu(released)

  test "release checks overlap only when quota is plentiful":
    check checkWorkerCount(2, plentiful = false) == 1
    check checkWorkerCount(2, plentiful = true) == 2
    check checkWorkerCount(1, plentiful = true) == 1
    check checkWorkerCount(14, plentiful = true) == 4

  test "quota low needs a known low unexpired report":
    withTempRoot dir:
      let client = fake.newTestClient(dir)
      defer: free(client)
      fakeNow = 1000
      client.status.setClock(clock)
      proc report(remaining: int, reset: int) =
        client.status.observeHeaders([("X-RateLimit-Remaining", $remaining),
                                      ("X-RateLimit-Limit", "60"),
                                      ("X-RateLimit-Reset", $reset)])
      check not client.status.quotaLow
      report(5, 1600)
      check client.status.quotaLow
      report(45, 1700)
      check not client.status.quotaLow
      report(5, 1800)
      fakeNow = 1801  # the window has reset
      check not client.status.quotaLow

  test "refresh only checks installed apps and respects release preferences":
    withLib e:
      discard e.install("0.9.0")
      let targets = refreshTargets(e.lib.apps, e.lib.scan())
      check targets.ids == @[app.id]
      let info = channels()
      var inputs = refreshedInputs(
        StatusInputs(), app.channel(false), some(installedAt("0.9.0")), none(Installed),
        proc (): Option[ReleaseInfo] = some(info))
      let stable = rowOf(app.channel(false), inputs)
      check stable.status.text == "↑ v1.0.0"
      check "latest release" in stable.status.tooltip
      check "beta" notin stable.status.text
      check primaryButtonLabel(stable.status.mode) == "Update"
      check updatesCount([stable]) == 1
      inputs = refreshedInputs(
        inputs, app.channel(true), inputs.installed, none(Installed),
        proc (): Option[ReleaseInfo] = none(ReleaseInfo))
      let preview = rowOf(app.channel(true), inputs)
      check preview.status.text == "↑ v1.1.0-beta.1"
      check "pre-release" in preview.status.tooltip

  test "card preference changes offers and count without installing":
    withLib e:
      let record = e.install("1.0.0")
      let info = channels()
      proc cached(): Option[ReleaseInfo] = some(info)
      e.lib.setReleasePreference(app.id, false)
      proc current(): App = e.lib.apps.filterIt(it.id == app.id)[0]
      var inputs = refreshedInputs(StatusInputs(), current(), some(record), none(Installed),
                                   cached)
      check updatesCount([rowOf(current(), inputs)]) == 0
      e.lib.setReleasePreference(app.id, true)
      inputs = refreshedInputs(inputs, current(), some(record), none(Installed), cached)
      let preview = rowOf(current(), inputs)
      check updatesCount([preview]) == 1
      check preview.status.text == "↑ v1.1.0-beta.1"
      check "pre-release" in preview.status.tooltip
      check primaryButtonLabel(preview.status.mode) == "Update"
      check e.lib.scan()[app.id].version == some("1.0.0")  # nothing was installed
      check e.reopened.apps.filterIt(it.id == app.id)[0].includePrereleases
      e.lib.setReleasePreference(app.id, false)
      inputs = refreshedInputs(inputs, current(), some(record), none(Installed), cached)
      let stable = rowOf(current(), inputs)
      check updatesCount([stable]) == 0
      check stable.status.state == "ok"
      check primaryButtonLabel(stable.status.mode) == "Launch"
      check "latest release" in stable.status.tooltip

  test "failed refresh retains badges and shows last checked":
    let target = app.channel(false)
    let info = channels(checkedAt = epochTime() - 3600)
    var inputs = refreshedInputs(
      StatusInputs(), target, some(installedAt("0.9.0")), none(Installed),
      proc (): Option[ReleaseInfo] = some(info))
    check "check needed" in inputs.status(target).tooltip
    inputs.refreshing = true
    applyCheckResult(inputs, none(ReleaseInfo), none(Release), "Offline")
    check not inputs.refreshing
    let s = inputs.status(target)
    check s.state == "update"  # the saved release is kept
    check primaryButtonLabel(s.mode) == "Update"
    check inputs.info.get.preview.get.version == "1.1.0-beta.1"
    check "Last checked" in s.tooltip
    check "Offline" in s.tooltip

  test "scan keeps newer channel information when the catalog timestamp is equal":
    let target = app.channel(false)
    let saved = channels()
    var held = saved
    let newer = release("1.2.0")
    held.stable = option(newer)
    var asked = false
    let inputs = refreshedInputs(
      StatusInputs(info: some(held)), target, none(Installed), none(Installed),
      proc (): Option[ReleaseInfo] =
        asked = true
        some(saved))
    check inputs.release.get.version == "1.2.0"
    check not asked

  test "install rechecks an uninstalled app after a cached preview failure":
    let target = app.channel(true)
    var info = channels()
    info.preview = some(ReleaseOption(version: "1.1.0-beta.1",
                                      error: "No supported AppImage was found."))
    let inputs = refreshedInputs(
      StatusInputs(), target, none(Installed), none(Installed),
      proc (): Option[ReleaseInfo] = some(info))
    let row = rowOf(target, inputs)
    check headerButtons(row).primaryEnabled
    check row.status.text == "Not installed"
    check updatesCount([row]) == 0
    check cachedReleaseFor(inputs, isUpdate = false).isNone  # GitHub is asked again

  test "legacy external link does not appear as installed or updatable":
    withLib e:
      let path = e.root / "solidcraft.AppImage"
      writeFile(path, appimageBytes())
      var records = initOrderedTable[string, Installed]()
      records["solidcraft"] = Installed(path: path, version: some("0.16.1"), managed: false)
      e.lib.saveRecords(records)
      let target = e.lib.apps.filterIt(it.id == "solidcraft")[0]
      check "solidcraft" notin e.lib.scan()
      var row = rowAfterScan(e, target)
      check row.installed.isNone
      check primaryButtonLabel(row.status.mode) == "Install"
      check updatesCount([row]) == 0
      check filterRows([row], lfInstalled, "").len == 0
      check readFile(path) == appimageBytes()

  test "managed AppImage gets the launch action and the installed filter":
    withLib e:
      discard e.install("1.0.0")
      let row = rowAfterScan(e)
      check primaryButtonLabel(row.status.mode) == "Launch"
      check filterRows([row, rowOf(starter[3])], lfInstalled, "").ids == @[app.id]
      check "Launch" in menu(row)
      check "Uninstall" in menu(row)

suite "app page":
  test "the primary action follows the same rules as the row":
    let target = app.channel(false)
    let bare = headerButtons(rowOf(target))
    check bare.showPrimary and not bare.showLaunch
    check bare.primaryLabel == "Install"
    check bare.primaryEnabled
    let installed = StatusInputs(installed: some(installedAt("1.0.0")))
    let current = headerButtons(rowOf(target, installed))
    check current.showLaunch and not current.showPrimary
    var update = installed
    update.release = some(release("1.1.0"))
    let offered = headerButtons(rowOf(target, update))
    check offered.showLaunch and offered.showPrimary
    check offered.primaryAccent
    check offered.primaryLabel == "Update"
    var waiting = update
    waiting.working = Waiting
    check not headerButtons(rowOf(target, waiting)).primaryEnabled
    check offered.primaryEnabled

  test "launch waits only while this app is worked on":
    var inputs = StatusInputs(installed: some(installedAt("1.0.0")))
    check headerButtons(rowOf(app, inputs)).launchEnabled
    let other = rowOf(starter[3], StatusInputs(working: "Updating"))
    check isBusy(other.status)
    check headerButtons(rowOf(app, inputs)).launchEnabled
    inputs.working = "Updating"
    check not headerButtons(rowOf(app, inputs)).launchEnabled

  test "manage shows only the action that applies":
    let bare = rowOf(app)
    check removalKind(bare) == rakRemoveFromLibrary
    check removalCaption(removalKind(bare)) == "Remove from library"
    check removalHint(bare) == "Removes this app from your list"
    let installed = rowOf(app, StatusInputs(installed: some(installedAt("1.0.0"))))
    check removalKind(installed) == rakUninstall
    check removalCaption(removalKind(installed)) == "Uninstall"
    check removalHint(installed) == "Removes the installed AppImage"

  test "an installed app cannot be removed from the library":
    let row = rowOf(app, StatusInputs(installed: some(installedAt("1.0.0"))))
    check removalKind(row) != rakRemoveFromLibrary
    check "Remove from library" notin menu(row)

  test "forget hint matches what is deleted":
    let inputs = StatusInputs(missing: some(installedAt("1.0.0")))
    let row = rowOf(app, inputs)
    check removalKind(row) == rakForgetMissing
    check removalCaption(removalKind(row)) == "Forget missing copy"
    check removalHint(row) == "Stops tracking the missing AppImage"
    var fromFile = app
    fromFile.file = "App.AppImage"
    check removalHint(rowOf(fromFile, inputs)) == "Removes this app from the library"

  test "the menu offers exactly one way out for each state":
    proc offered(row: RowItem): seq[string] =
      menu(row).filterIt(it in ["Remove from library", "Uninstall", "Forget missing copy"])
    check offered(rowOf(app)) == @["Remove from library"]
    check offered(rowOf(app, StatusInputs(installed: some(installedAt("1.0.0"))))) ==
      @["Uninstall"]
    check offered(rowOf(app, StatusInputs(missing: some(installedAt("1.0.0"))))) ==
      @["Forget missing copy"]

  test "the row menu offers only what fits the app state":
    check menu(rowOf(app)) ==
      @["Open details", "Open repository", "Pin to top", "Move up", "Move down",
        "Remove from library"]
    let installed = StatusInputs(installed: some(installedAt("1.0.0")))
    check menu(rowOf(app, installed)) ==
      @["Open details", "Launch", "Open repository", "Pin to top", "Move up", "Move down",
        "Hold updates", "Uninstall"]
    var runningRow = rowOf(app, installed)
    runningRow.running = true
    check "Force close" in menu(runningRow)
    check "Roll back" in menu(rowOf(app, installed, hasPrevious = true))
    # The removal is set apart from the rest.
    let entries = rowMenuEntries(rowOf(app), true)
    check entries[^2].kind == rmSeparator
    check entries[^1].kind == rmRemoval

  test "a moved AppImage shows as missing and can be reinstalled or forgotten":
    withLib e:
      let record = e.install("1.0.0")
      moveFile(record.path, record.path.parentDir / "moved.AppImage")
      var row = rowAfterScan(e)
      check row.status.text == "⚠ File missing"
      check record.path in row.status.tooltip
      check primaryButtonLabel(row.status.mode) == "Reinstall"
      check headerButtons(row).primaryLabel == "Reinstall"
      check "Forget missing copy" in menu(row)
      check "Uninstall" notin menu(row)
      check "Remove from library" notin menu(row)
      check removalKind(row) == rakForgetMissing
      check installedCount([row]) == 1  # the pill counts a missing copy
      e.lib.forgetMissing(app.id)
      check e.lib.missing().len == 0
      row = rowAfterScan(e)
      check row.status.text == "Not installed"
      check primaryButtonLabel(row.status.mode) == "Install"
      check removalKind(row) == rakRemoveFromLibrary
      check fileExists(record.path.parentDir / "moved.AppImage")

  test "up to date apps show the notes of their current release":
    let target = app.channel(false)
    let inputs = StatusInputs(installed: some(installedAt("1.0.0")),
                              release: some(release("1.0.0", notes = "Current notes")))
    check inputs.status(target).text == "✓ Up to date"
    check releaseNotesMarkdown(inputs, target) == "Current notes"
    check offeredRelease(inputs, target).get.version == "1.0.0"
    var info = channels()
    info.stable = option(release("1.0.0", notes = "From the channel"))
    check releaseNotesMarkdown(StatusInputs(info: some(info)), target) == "From the channel"
    check releaseNotesMarkdown(StatusInputs(), target) == ""
    check offeredRelease(StatusInputs(), target).isNone

  test "a running app shows running on the page":
    let inputs = StatusInputs(installed: some(installedAt("1.0.0")),
                              release: some(release("1.0.0")))
    let row = rowOf(app.channel(false), inputs, running = true)
    check row.status.text == "▶ Running"
    check removalHint(row) == "Close the app first or use Force close"
    check headerButtons(row).launchEnabled
    check rowOf(app.channel(false), inputs).status.text != "▶ Running"

  test "an available update outranks running":
    let inputs = StatusInputs(installed: some(installedAt("1.0.0")),
                              release: some(release("1.1.0")))
    let row = rowOf(app.channel(false), inputs, running = true)
    check row.status.text == "↑ v1.1.0"
    check "Running now" in row.status.tooltip
    check headerButtons(row).primaryLabel == "Update"

  test "a manual app keeps roll back in Manage with its own hints":
    var fromFile = app
    fromFile.file = "App.AppImage"
    let row = rowOf(fromFile, StatusInputs(installed: some(installedAt("1.1.0"))),
                    hasPrevious = true)
    check "Roll back" in menu(row)
    check manualRollbackHint(false, "1.0.0") == "Restore v1.0.0"
    check manualRollbackHint(true, "1.0.0") == "Close the app first or use Force close"
    check removalHint(row) == "Removes the AppImage and library entry"

  test "notes never load resources and only web links open":
    let markdown = "![remote](https://example.com/x.png)\n\n" &
      "<img src=\"file:///etc/passwd\">\n\n[local](file:///etc/passwd)\n\ntext"
    let (doc, _) = releaseNotesDoc(markdown, expanded = true)
    for blk in doc.blocks:
      for run in blk.runs:
        check run.href.len == 0
        check "passwd" notin run.text
        check "x.png" notin run.text
    check "text" in doc.plainText
    for url in ["file:///etc/passwd", "javascript:alert(1)", "ftp://example.com/x",
                "mailto:a@example.com", "relative/page.html", "https:///nohost"]:
      check not isSafeWebUrl(url)
    check isSafeWebUrl("https://example.com/page")
    check isSafeWebUrl("http://example.com/page")

suite "apps added from a file":
  test "row and app page for a manual app":
    withLib e:
      let source = e.external / "Sketchpad-1.2.0-x86_64.AppImage"
      writeFile(source, appimageBytes("one"))
      let added = manualApp("Sketchpad", source.extractFilename)
      discard manual.addFile(e.lib, added, source, "1.2.0", none(string))
      let target = e.lib.apps.filterIt(it.id == added.id)[0]
      let row = rowAfterScan(e, target)
      check (row.status.state, row.status.text) == ("none", "◇ Manual")
      check rowSubtitle(target) == "Added from a file"
      check primaryButtonLabel(row.status.mode) == "Launch"
      check updatesCount([row]) == 0
      check refreshTargets([target], e.lib.scan()).len == 0
      check "Hold updates" notin menu(row)

  test "update all and release refresh skip manual apps":
    withLib e:
      let source = e.external / "Sketchpad-1.2.0-x86_64.AppImage"
      writeFile(source, appimageBytes("one"))
      let added = manualApp("Sketchpad", source.extractFilename)
      discard manual.addFile(e.lib, added, source, "1.2.0", none(string))
      let installed = e.lib.scan()
      check added.id in installed
      check refreshTargets(e.lib.apps, installed).len == 0
      let target = e.lib.apps.filterIt(it.id == added.id)[0]
      # Even a saved answer offering something newer is not read for it.
      let known = refreshedInputs(
        StatusInputs(), target, some(installed[added.id]), none(Installed),
        proc (): Option[ReleaseInfo] =
          some(ReleaseInfo(stable: option(release("9.0.0")), checkedAt: epochTime())))
      check updateAllTargets([rowOf(target, known)], {target.id: known}.toTable).len == 0

  test "the fallback note is shown and the read happens on add":
    let shown = pickedDetails("/tmp/Sketchpad-1.2.0-x86_64.AppImage",
                              FileDetails(name: "Sketchpad", version: "1.2.0",
                                          note: NoReaderNote))
    check shown.note == NoReaderNote
    check shown.identify
    check "once the file is added" in NoReaderNote
    check "once the file is added" in UnreadableNote

  test "no note when the details were read":
    let shown = pickedDetails("/tmp/Sketchpad-1.2.0-x86_64.AppImage",
                              FileDetails(name: "Sketchpad", version: "1.2.0"))
    check "squashfs" notin shown.note
    check shown.note == "AppGlider will copy this file into your library."
    check not shown.identify
    check (shown.name, shown.version) == ("Sketchpad", "1.2.0")

suite "add page and self-update banner":
  test "the add page says why before any lookup":
    let looked = lookupApp("https://github.com/vyrnexis/appglider", "")
    check looked.app.isNone
    check looked.error == OwnRepoNote
    let other = lookupApp("https://github.com/owner/tool", "  Tool  ")
    check other.error == ""
    check other.app.get.name == "Tool"
    check lookupApp("not a repository", "").app.isNone
    check lookupApp("not a repository", "").error.len > 0

  test "without an AppImage the button opens the releases page":
    check not selfUpdateInPlace("", none(string))
    check selfBannerView("0.9.1", NoActivity, replaceable = false).button ==
      "Releases on GitHub ↗"
    let found = SelfUpdate(checkedAt: 1.0, tag: "v0.9.1")
    check found.hint(none(string), currentVersion = "0.8.1").endsWith(NoImageHint)
    check releasesPage(found.url) ==
      "https://github.com/" & SelfUpdateRepo & "/releases/tag/v0.9.1"
    check releasesPage("") == "https://github.com/" & SelfUpdateRepo & "/releases"

  test "an image in a folder that cannot be written gets the releases button":
    withTempRoot dir:
      let folder = dir / "locked"
      createDir(folder)
      let image = folder / "AppGlider.AppImage"
      writeFile(image, "x")
      check selfUpdateInPlace("", some(image))
      check selfBannerView("0.9.1", NoActivity, replaceable = true).button ==
        "Update AppGlider"
      setFilePermissions(folder, {fpUserRead, fpUserExec})
      try:
        let probe = folder / "probe"
        var enforced = false
        try: writeFile(probe, "")
        except IOError: enforced = true
        if enforced:
          check selfBannerView("0.9.1", NoActivity,
                               selfUpdateInPlace("", some(image))).button ==
            "Releases on GitHub ↗"
        else:
          skip()
      finally:
        setFilePermissions(folder, {fpUserRead, fpUserWrite, fpUserExec})

  test "AppGlider's own update is not an app and is not counted":
    let rows = [rowOf(app.channel(false),
                      StatusInputs(installed: some(installedAt("1.0.0")),
                                   release: some(release("1.1.0"))))]
    check updatesCount(rows) == 1
    check rows.len == 1
    check trayTooltip(updatesCount(rows)) == "AppGlider · Updates: 1"

  test "alone it adds no count but does light the tray badge":
    check updatesCount(rowsFor()) == 0
    check trayWantsBadge(0, "0.9.1")
    check not trayUpdateAllEnabled(0, busy = false)
    check not trayWantsBadge(0, "")

suite "AppGlider's own banner":
  const current = "0.8.1"

  proc ask(check: var SelfCheck, settings: var QtIni, explicit = false): bool =
    beginSelfCheck(check, settings, explicit).start

  proc answer(check: var SelfCheck, settings: var QtIni, tag: string, explicit = false,
              failed = false) =
    discard ask(check, settings, explicit)
    endSelfCheck(check, tag, failed, 1000.0)

  proc shown(check: SelfCheck, settings: QtIni, ready = ""): bool =
    selfBannerShown(check, settings, ready, current)

  proc offered(check: SelfCheck, ready = ""): string =
    selfBannerVersion(check, ready, current)

  proc hint(check: SelfCheck): string =
    check.found.hint(some("/apps/AppGlider.AppImage"), currentVersion = current)

  test "a closed banner returns for a newer version or a check now":
    withTempRoot dir:
      var check: SelfCheck
      var settings = initQtIni()
      answer(check, settings, "v0.9.1")
      check shown(check, settings)
      dismissSelfBanner(check, settings, "", current)
      check not shown(check, settings)
      check hint(check) == "Version 0.9.1 is available"  # About still says so
      answer(check, settings, "v0.9.1")  # a background check finds the same version
      check not shown(check, settings)
      settings.save(dir / "settings.ini")  # and it stays closed in the next session
      var later = loadQtIni(dir / "settings.ini")
      var fresh: SelfCheck
      answer(fresh, later, "v0.9.1")
      check not shown(fresh, later)
      answer(check, settings, "v0.9.2")
      check shown(check, settings)
      check offered(check) == "0.9.2"
      dismissSelfBanner(check, settings, "", current)
      answer(check, settings, "v0.9.2", explicit = true)  # Check now
      check shown(check, settings)

  test "the banner goes away when no newer release remains":
    var check: SelfCheck
    var settings = initQtIni()
    answer(check, settings, "v0.9.1")
    answer(check, settings, "", explicit = true)
    check not shown(check, settings)
    check offered(check) == ""
    check not trayWantsBadge(0, offered(check))
    check hint(check).startsWith("Up to date")

  test "a downloaded version stays on the banner whatever a check finds":
    var check: SelfCheck
    var settings = initQtIni()
    answer(check, settings, "v0.9.2")
    check offered(check, "0.9.1") == "0.9.1"
    answer(check, settings, "")
    check shown(check, settings, "0.9.1")
    dismissSelfBanner(check, settings, "0.9.1", current)
    check not shown(check, settings, "0.9.1")

  test "nothing shows before a check":
    var check: SelfCheck
    var settings = initQtIni()
    check not shown(check, settings)
    check offered(check) == ""
    check hint(check) == "Not checked yet"

  test "hint states":
    var check: SelfCheck
    var settings = initQtIni()
    check hint(check) == "Not checked yet"
    answer(check, settings, "", explicit = true)
    check hint(check).startsWith("Up to date")
    answer(check, settings, "v0.9.1")
    check hint(check) == "Version 0.9.1 is available"
    answer(check, settings, "", explicit = true, failed = true)
    check hint(check).startsWith("Couldn't check")
    check shown(check, settings)  # what was found before is still offered
    check offered(check) == "0.9.1"
    answer(check, settings, "", explicit = true)
    check hint(check).startsWith("Up to date")

  test "background failures stay silent":
    var check: SelfCheck
    var settings = initQtIni()
    answer(check, settings, "", failed = true)
    check hint(check) == "Not checked yet"
    check not shown(check, settings)
    answer(check, settings, "v0.9.1")
    answer(check, settings, "", failed = true)
    check hint(check) == "Version 0.9.1 is available"
    check shown(check, settings)

  test "a check never runs twice and an explicit request during it still reports failure":
    var check: SelfCheck
    var settings = initQtIni()
    check ask(check, settings)
    check not ask(check, settings, explicit = true)
    endSelfCheck(check, "", true, 1000.0)
    check hint(check).startsWith("Couldn't check")
    check ask(check, settings)  # the next one starts, and is a background one again
    endSelfCheck(check, "v0.9.1", false, 2000.0)
    check ask(check, settings)
    endSelfCheck(check, "", true, 3000.0)
    check hint(check) == "Version 0.9.1 is available"

  test "only a request that forgets a closed banner asks for a save":
    var check: SelfCheck
    var settings = initQtIni()
    check not beginSelfCheck(check, settings, explicit = true).reopened
    endSelfCheck(check, "v0.9.1", false, 1000.0)
    dismissSelfBanner(check, settings, "", current)
    check not beginSelfCheck(check, settings, explicit = false).reopened
    check beginSelfCheck(check, settings, explicit = true).reopened

suite "the welcome panel":
  test "an empty library shows a welcome with add and import":
    withLib e:
      for target in e.lib.apps():
        e.lib.removeRepository(target.id)
      check welcomeShown(e.lib.apps().len)
      check WelcomeTitle == "Welcome to AppGlider"
      check WelcomeAddLabel == "Add your first app"
      check WelcomeImportLabel == "Import a catalog file…"
      let count = catalogfile.parse(ExampleCatalogText).entries.len
      check welcomeExampleLabel(count) ==
        "Try an example list (adds " & $count & " creative apps: painting, 3D, CAD)"
      check welcomeExampleLabel(0) == "Try an example list"
      discard e.lib.importCatalog(starterEntries()[0 .. 1])
      check not welcomeShown(e.lib.apps().len)
      check e.lib.apps().len == 2

  test "the welcome hides what has nothing to act on":
    for onUpdates in [false, true]:
      let state = toolbarState(0, 0, onUpdates, "")
      check not state.search
      check not state.filters
      check not state.sort
      check not state.check
    let stocked = toolbarState(3, 3, false, "")
    check stocked.search and stocked.searchEnabled and stocked.filters and
      stocked.sort and stocked.check
    let updates = toolbarState(3, 0, true, "")
    check updates.search and updates.check
    check not updates.searchEnabled
    check not updates.filters and not updates.sort
    check toolbarState(3, 0, true, "zed").searchEnabled

  test "check for updates stays enabled with no apps installed":
    check "only AppGlider" in checkButtonHint(false, 0)
    check checkButtonHint(false, 2) == "Check for updates"
    check checkButtonHint(true, 0) == "Checking for updates…"
