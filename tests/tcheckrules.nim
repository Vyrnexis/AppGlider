## Tests for ui/checkrules.nim: scheduled checks, low-quota skipping, offline
## backoff, update notifications, check-time / failed-check wording, and updates
## banner/badge counts for build choices. Ported from Python's test_gui.py,
## test_self_update.py and test_window_ux.py without widgets.

import std/[options, sequtils, strutils, tables, times, unittest]
import appglider/core/[catalog, preferences, qtini]
import appglider/github/[assets, http, releaseinfo, status]
import appglider/install/[records, selfupdate]
import appglider/ui/[appstatus, checkrules]
import ./[fakegithub, helpers]

const Current = "0.8.1"

var
  fake = startFake()
  fakeNow = 1000.0

proc testClock(): float {.nimcall, gcsafe.} =
  {.cast(gcsafe).}:
    fakeNow

proc makeRelease(version: string): Release =
  initRelease(version, "Demo-" & version & "-x86_64.AppImage",
              "https://github.com/owner/app/releases/download/v" & version &
              "/Demo-" & version & "-x86_64.AppImage",
              1024, "0".repeat(64))

proc makeApp(id, name: string, manual = false, held = false): App =
  if manual:
    manualApp(name, id & ".AppImage")
  else:
    var app = customApp("owner/" & id, name)
    app.id = id
    app.holdUpdates = held
    app

proc readyRow(id, name, currentVer, nextVer: string,
              held = false, refreshErr = "",
              refreshing = false): (RowItem, StatusInputs) =
  let app = makeApp(id, name, held = held)
  let inst = some(Installed(path: "/apps/" & id & ".AppImage",
                            version: some(currentVer), managed: true))
  let rel = some(makeRelease(nextVer))
  let inputs = StatusInputs(
    installed: inst,
    release: rel,
    refreshing: refreshing,
    refreshError: refreshErr,
  )
  (RowItem(app: app, installed: inst, status: inputs.status(app)), inputs)

proc buildChoiceRow(id, name, currentVer, nextVer: string,
                    held = false): (RowItem, StatusInputs) =
  let app = makeApp(id, name, held = held)
  let inst = some(Installed(path: "/apps/" & id & ".AppImage",
                            version: some(currentVer), managed: true))
  let opt = some(ReleaseOption(
    version: nextVer,
    buildRequired: true,
  ))
  let info = some(ReleaseInfo(stable: opt, checkedAt: 1000.0))
  let inputs = StatusInputs(installed: inst, info: info)
  (RowItem(app: app, installed: inst, status: inputs.status(app)), inputs)

proc toInputs(pairs: openArray[(RowItem, StatusInputs)]): (seq[RowItem], Table[string, StatusInputs]) =
  for (r, inp) in pairs:
    result[0].add r
    result[1][r.app.id] = inp

suite "scheduled checks and backoff":
  test "scheduled checks run only when idle with apps and enough quota":
    withTempRoot dir:
      let client = fake.newTestClient(dir)
      defer: free(client)
      fakeNow = 1000.0
      client.status.setClock(testClock)

      check not shouldRunScheduledAppChecks(
        hours = 6, workBusy = false, checking = false, quitting = false,
        hasInstalled = false, quotaLow = client.status.quotaLow())
      check shouldRunScheduledAppChecks(
        hours = 6, workBusy = false, checking = false, quitting = false,
        hasInstalled = true, quotaLow = client.status.quotaLow())

      client.status.observeHeaders([
        ("X-RateLimit-Remaining", "5"),
        ("X-RateLimit-Limit", "60"),
        ("X-RateLimit-Reset", "1600"),
      ])
      check client.status.quotaLow()
      check not shouldRunScheduledAppChecks(
        hours = 6, workBusy = false, checking = false, quitting = false,
        hasInstalled = true, quotaLow = client.status.quotaLow())

      client.status.observeHeaders([
        ("X-RateLimit-Remaining", "45"),
        ("X-RateLimit-Limit", "60"),
        ("X-RateLimit-Reset", "1700"),
      ])
      check not client.status.quotaLow()
      check not shouldRunScheduledAppChecks(
        hours = 6, workBusy = true, checking = false, quitting = false,
        hasInstalled = true, quotaLow = false)
      check not shouldRunScheduledAppChecks(
        hours = 6, workBusy = false, checking = true, quitting = false,
        hasInstalled = true, quotaLow = false)
      check not shouldRunScheduledAppChecks(
        hours = 6, workBusy = false, checking = false, quitting = true,
        hasInstalled = true, quotaLow = false)
      check not shouldRunScheduledAppChecks(
        hours = 0, workBusy = false, checking = false, quitting = false,
        hasInstalled = true, quotaLow = false)

  test "checks that could not reach GitHub retry with longer waits":
    var (rows, inputs) = toInputs([readyRow("photocraft", "PhotoCraft", "1.0.0", "1.1.0")])
    let manual = makeApp("manual-app", "ManualApp", manual = true)
    let manualInst = some(Installed(path: "/apps/Manual.AppImage", version: some("1.0.0"),
                                    managed: true))
    rows.add RowItem(app: manual, installed: manualInst,
                     status: manualStatus(manualInst, "", none(Installed)))
    inputs[manual.id] = StatusInputs(installed: manualInst, refreshError: unreachableText)

    var attempts = 0
    var waits: seq[int]
    for _ in 0 ..< 6:
      inputs["photocraft"].refreshError = unreachableText
      let offlineIds = offlineAppIds(rows, inputs)
      check offlineIds == @["photocraft"]
      let plan = planOfflineRetry(
        timerActive = false, quitting = false, checking = false, selfRunning = false,
        selfRetry = false, offlineCount = offlineIds.len, attempts = attempts)
      attempts = plan.nextAttempts
      let retrySecs =
        if plan.startTimer:
          waits.add plan.delayMs
          some(plan.delayMs div 1000)
        else:
          none(int)
      let notice = checkDrainNotice(rows, inputs, offlineIds.len > 0, retrySecs, "")
      if plan.startTimer:
        check "Trying again in" in notice
      else:
        check notice == "Couldn't reach GitHub. Rows show what was known before."

    check waits == @[15_000, 30_000, 60_000, 120_000, 300_000]
    check retryMessage(1) == "Couldn't reach GitHub. Trying again shortly…"

    # A check got through: the next outage starts over.
    inputs["photocraft"].refreshError = ""
    let cleared = offlineAppIds(rows, inputs)
    check cleared.len == 0
    let resetPlan = planOfflineRetry(
      timerActive = false, quitting = false, checking = false, selfRunning = false,
      selfRetry = false, offlineCount = 0, attempts = attempts)
    check resetPlan.resetAttempts
    check resetPlan.nextAttempts == 0
    check not resetPlan.startTimer

    # A non-offline failure does not retry and names the app.
    inputs["photocraft"].refreshError = "GitHub answered HTTP 404."
    check offlineAppIds(rows, inputs).len == 0
    let failedPlan = planOfflineRetry(
      timerActive = false, quitting = false, checking = false, selfRunning = false,
      selfRetry = false, offlineCount = 0, attempts = 0)
    check not failedPlan.startTimer
    check checkDrainNotice(rows, inputs, false, none(int), "") ==
      "Check failed for PhotoCraft: GitHub answered HTTP 404."

  test "a background self check failure retries and notifications wait":
    let bgPlan = planOfflineRetry(
      timerActive = false, quitting = false, checking = false, selfRunning = false,
      selfRetry = true, offlineCount = 0, attempts = 0)
    check bgPlan.startTimer
    check bgPlan.delayMs == 15_000

    let explicitPlan = planOfflineRetry(
      timerActive = false, quitting = false, checking = false, selfRunning = false,
      selfRetry = false, offlineCount = 0, attempts = 0)
    check not explicitPlan.startTimer

    # Scheduled notifications wait while the offline retry timer is active.
    check not shouldNotifyWhenIdle(
      offlineTimerActive = true, notifyPending = true, selfNotify = false,
      selfRunning = false, checking = false, workBusy = false)
    check shouldNotifyWhenIdle(
      offlineTimerActive = false, notifyPending = true, selfNotify = false,
      selfRunning = false, checking = false, workBusy = false)

  test "checks that finish while a retry waits show what is left of it":
    # A failed check of AppGlider started the countdown before the apps' check drained.
    let waiting = planOfflineRetry(
      timerActive = true, quitting = false, checking = false, selfRunning = false,
      selfRetry = true, offlineCount = 1, attempts = 1)
    check not waiting.startTimer
    check offlineWaitSeconds(true, 11_400, waiting) == some(12)
    check offlineWaitSeconds(true, -5, waiting) == some(1)
    let (rows, inputs) = toInputs([readyRow("photocraft", "PhotoCraft", "1.0.0", "1.1.0",
                                            refreshErr = unreachableText)])
    check checkDrainNotice(rows, inputs, true, offlineWaitSeconds(true, 11_400, waiting),
                           "") == "Couldn't reach GitHub. Trying again in 12 seconds…"

    let planned = planOfflineRetry(
      timerActive = false, quitting = false, checking = false, selfRunning = false,
      selfRetry = false, offlineCount = 1, attempts = 0)
    check offlineWaitSeconds(false, 0, planned) == some(15)
    check offlineWaitSeconds(false, 0, OfflineRetryPlan()).isNone

suite "update notifications":
  test "notifications are opt-in, name apps, and fire once per version":
    var settings = initQtIni()
    var (rows, inputs) = toInputs([readyRow("photocraft", "PhotoCraft", "1.0.0", "1.1.0")])
    var waiting = waitingAppUpdates(rows, inputs)

    var note = takeUpdateNotification(settings, waiting, SelfUpdate(), Current)
    check not note.send  # off by default
    check note.changed

    setNotifyUpdates(settings, true)
    setNotifiedVersions(settings, initOrderedTable[string, string]())
    note = takeUpdateNotification(settings, waiting, SelfUpdate(), Current)
    check note.send
    check note.title == "Updates available"
    check note.body == "PhotoCraft 1.1.0 is available."

    let repeat = takeUpdateNotification(settings, waiting, SelfUpdate(), Current)
    check not repeat.send
    check not repeat.changed

    (rows, inputs) = toInputs([readyRow("photocraft", "PhotoCraft", "1.0.0", "1.2.0")])
    waiting = waitingAppUpdates(rows, inputs)
    note = takeUpdateNotification(settings, waiting, SelfUpdate(), Current)
    check note.send
    check "1.2.0" in note.body
    check notifiedVersions(settings) == {"photocraft": "1.2.0"}.toOrderedTable

    # No longer waiting -> cleared; waiting again later -> announced again.
    (rows, inputs) = toInputs([readyRow("photocraft", "PhotoCraft", "1.2.0", "1.2.0")])
    let cleared = takeUpdateNotification(settings, waitingAppUpdates(rows, inputs),
                                         SelfUpdate(), Current)
    check not cleared.send
    check notifiedVersions(settings).len == 0

    (rows, inputs) = toInputs([readyRow("photocraft", "PhotoCraft", "1.0.0", "1.2.0")])
    note = takeUpdateNotification(settings, waitingAppUpdates(rows, inputs),
                                  SelfUpdate(), Current)
    check note.send

    # Held apps and apps without a resolved release are not announced.
    let (heldRows, heldInputs) = toInputs([readyRow("one", "One", "1.0.0", "1.1.0", held = true)])
    check waitingAppUpdates(heldRows, heldInputs).len == 0
    let (choiceRows, choiceInputs) = toInputs([buildChoiceRow("two", "Two", "1.0.0", "1.1.0")])
    check waitingAppUpdates(choiceRows, choiceInputs).len == 0

  test "notifications stay quiet when the window is visible and focused or no tray":
    var settings = initQtIni()
    setNotifyUpdates(settings, true)
    let (rows, inputs) = toInputs([readyRow("photocraft", "PhotoCraft", "1.0.0", "1.1.0")])
    let waiting = waitingAppUpdates(rows, inputs)

    let quietVisible = takeUpdateNotification(
      settings, waiting, SelfUpdate(), Current,
      trayAvailable = true, windowVisibleAndFocused = true)
    check not quietVisible.send
    check quietVisible.changed
    check notifiedVersions(settings) == {"photocraft": "1.1.0"}.toOrderedTable

    let (rows2, inputs2) = toInputs([readyRow("photocraft", "PhotoCraft", "1.0.0", "1.3.0")])
    let quietNoTray = takeUpdateNotification(
      settings, waitingAppUpdates(rows2, inputs2), SelfUpdate(), Current,
      trayAvailable = false, windowVisibleAndFocused = false)
    check not quietNoTray.send

  test "several updates are combined into one message":
    var settings = initQtIni()
    setNotifyUpdates(settings, true)
    var pairs: seq[(RowItem, StatusInputs)]
    for i in 1 .. 5:
      pairs.add readyRow("app" & $i, "App" & $i, "1.0.0", "2.0.0")
    let (rows, inputs) = toInputs(pairs)
    let note = takeUpdateNotification(settings, waitingAppUpdates(rows, inputs),
                                      SelfUpdate(), Current)
    check note.send
    check note.body ==
      "5 updates are waiting: App1 2.0.0, App2 2.0.0, App3 2.0.0, and 2 more."

  test "only scheduled checks notify and notifications wait for running tasks":
    check not shouldNotifyWhenIdle(
      offlineTimerActive = false, notifyPending = false, selfNotify = false,
      selfRunning = false, checking = false, workBusy = false)
    check not shouldNotifyWhenIdle(
      offlineTimerActive = false, notifyPending = true, selfNotify = false,
      selfRunning = false, checking = true, workBusy = false)
    check not shouldNotifyWhenIdle(
      offlineTimerActive = false, notifyPending = true, selfNotify = false,
      selfRunning = false, checking = false, workBusy = true)
    check shouldNotifyWhenIdle(
      offlineTimerActive = false, notifyPending = true, selfNotify = false,
      selfRunning = false, checking = false, workBusy = false)

    var settings = initQtIni()
    let off = takeUpdateNotification(settings, [], SelfUpdate(checkedAt: 1000.0, tag: "v0.9.1"),
                                     Current)
    check not off.send
    setNotifyUpdates(settings, true)
    check not shouldNotifyWhenIdle(
      offlineTimerActive = false, notifyPending = false, selfNotify = false,
      selfRunning = false, checking = false, workBusy = false)

  test "scheduled checks announce each AppGlider version once when enabled":
    var settings = initQtIni()
    setNotifyUpdates(settings, true)
    let first = takeUpdateNotification(settings, [], SelfUpdate(checkedAt: 1000.0, tag: "v0.9.1"),
                                       Current)
    check first.send
    check first.body == "AppGlider 0.9.1 is available."
    check notifiedVersions(settings) == {NotifyKey: "0.9.1"}.toOrderedTable

    let same = takeUpdateNotification(settings, [], SelfUpdate(checkedAt: 2000.0, tag: "v0.9.1"),
                                      Current)
    check not same.send
    check not same.changed

    let newer = takeUpdateNotification(settings, [], SelfUpdate(checkedAt: 3000.0, tag: "v0.9.2"),
                                       Current)
    check newer.send
    check newer.body == "AppGlider 0.9.2 is available."

  test "app and AppGlider updates share one notification":
    var settings = initQtIni()
    setNotifyUpdates(settings, true)
    let (rows, inputs) = toInputs([readyRow("photocraft", "PhotoCraft", "1.0.0", "1.1.0")])
    # App checks finish while the self-check still runs -> wait.
    check not shouldNotifyWhenIdle(
      offlineTimerActive = false, notifyPending = true, selfNotify = true,
      selfRunning = true, checking = false, workBusy = false)
    check shouldNotifyWhenIdle(
      offlineTimerActive = false, notifyPending = true, selfNotify = true,
      selfRunning = false, checking = false, workBusy = false)
    let combined = takeUpdateNotification(
      settings, waitingAppUpdates(rows, inputs),
      SelfUpdate(checkedAt: 1000.0, tag: "v0.9.1"), Current)
    check combined.send
    check combined.body == "2 updates are waiting: AppGlider 0.9.1, PhotoCraft 1.1.0."
    check notifiedVersions(settings) ==
      {"photocraft": "1.1.0", NotifyKey: "0.9.1"}.toOrderedTable

suite "check time and failed checks":
  test "a day other than today is named":
    let now = epochTime()
    let today = whenText(now, now)
    check today.len == 5
    check today[2] == ':'
    check whenText(now - 86400.0, now).startsWith("yesterday ")
    let older = whenText(now - 5.0 * 86400.0, now)
    check not older.startsWith("yesterday ")
    check older.len > 5
    check checkedLabel(now, now) == "Checked " & today
    check checkedLabel(now - 86400.0, now).startsWith("Checked yesterday ")
    check checkSummary(0.0, scheduled = true) == "Not checked yet"
    check checkSummary(0.0, scheduled = false) == "Automatic checks off"
    let nextAt = now + 3600.0
    check checkSummary(now, scheduled = true, nextCheckAt = nextAt, now = now) ==
      "Checked " & today & " · next " & fromUnixFloat(nextAt).local().format("HH:mm")

  test "failed checks are named in the status outcome":
    let (oneRows, oneInputs) = toInputs([
      readyRow("photocraft", "PhotoCraft", "1.0.0", "1.0.0", refreshErr = "GitHub says no"),
    ])
    check checkOutcome(oneRows, oneInputs) == "Check failed for PhotoCraft: GitHub says no"

    let (singleRows, singleInputs) = toInputs([readyRow("solidcraft", "SolidCraft", "0.16.1", "0.16.2")])
    let (singleReady, singleChoose) = updateGroups(singleRows, singleInputs)
    check updatesBadgeCount(singleRows, singleInputs) == 1
    check updatesBannerText(singleReady, singleChoose, singleInputs) ==
      "1 update ready. SolidCraft v0.16.2."

    let (manyRows, manyInputs) = toInputs([
      readyRow("photocraft", "PhotoCraft", "1.0.0", "1.0.0", refreshErr = "HTTP 404"),
      readyRow("vectorcraft", "VectorCraft", "1.0.0", "1.0.0", refreshErr = "HTTP 500"),
      readyRow("solidcraft", "SolidCraft", "1.0.0", "1.0.0", refreshErr = "Bad JSON"),
    ])
    check checkOutcome(manyRows, manyInputs) ==
      "3 checks failed: PhotoCraft (HTTP 404), VectorCraft (HTTP 500), and 1 more. " &
      "Rows keep what was known before."
    check checkOutcome(newSeq[FailedCheck]()) == "Update check finished."
    check checkDrainNotice(newSeq[RowItem](), initTable[string, StatusInputs](),
                           false, none(int), "") == ""

suite "updates banner and badge with build choices":
  test "the banner offers choose build when only choices wait":
    let (rows, inputs) = toInputs([buildChoiceRow("photocraft", "PhotoCraft", "1.0.0", "1.1.0")])
    check updatesBadgeCount(rows, inputs) == 1
    let (ready, choose) = updateGroups(rows, inputs)
    check ready.len == 0
    check choose.len == 1
    let text = updatesBannerText(ready, choose, inputs)
    check text == "1 update needs a choice. PhotoCraft: choose which build to install."
    check "1 update needs a choice" in text
    check "ready" notin text
    check updatesBannerActionLabel(ready, choose, inputs) == "Choose build"

  test "ready and build-choice updates combine in banner and badge":
    let (rows, inputs) = toInputs([
      readyRow("solidcraft", "SolidCraft", "0.16.1", "0.16.2"),
      buildChoiceRow("photocraft", "PhotoCraft", "1.0.0", "1.1.0"),
      buildChoiceRow("held", "HeldApp", "1.0.0", "2.0.0", held = true),
    ])
    check updatesBadgeCount(rows, inputs) == 2
    let (ready, choose) = updateGroups(rows, inputs)
    check ready.len == 1
    check choose.len == 1
    check updatesBannerText(ready, choose, inputs) ==
      "1 update ready. SolidCraft v0.16.2. 1 more needs a build choice: PhotoCraft."
    check updatesBannerActionLabel(ready, choose, inputs) == "Update all"

    let (singleRows, singleInputs) = toInputs([readyRow("solidcraft", "SolidCraft", "0.16.1", "0.16.2")])
    let (singleReady, singleChoose) = updateGroups(singleRows, singleInputs)
    check updatesBadgeCount(singleRows, singleInputs) == 1
    check updatesBannerText(singleReady, singleChoose, singleInputs) ==
      "1 update ready. SolidCraft v0.16.2."

    let (manyRows, manyInputs) = toInputs([
      readyRow("a", "AppA", "1.0.0", "2.0.0"),
      readyRow("b", "AppB", "1.0.0", "3.0.0"),
      readyRow("c", "AppC", "1.0.0", "4.0.0"),
      readyRow("d", "AppD", "1.0.0", "5.0.0"),
      readyRow("e", "AppE", "1.0.0", "6.0.0"),
      readyRow("f", "AppF", "1.0.0", "7.0.0"),
    ])
    let (manyReady, manyChoose) = updateGroups(manyRows, manyInputs)
    check updatesBadgeCount(manyRows, manyInputs) == 6
    check updatesBannerText(manyReady, manyChoose, manyInputs) ==
      "6 updates ready. AppA v2.0.0, AppB v3.0.0, AppC v4.0.0, and 3 more."

suite "the apps Update all works through":
  test "they are the banner's installable ready updates, in list order":
    var unmanaged = readyRow("loose", "Loose", "1.0.0", "2.0.0")
    unmanaged[1].installed.get.managed = false
    unmanaged[0].installed = unmanaged[1].installed
    let (rows, inputs) = toInputs([
      readyRow("b", "Beta", "1.0.0", "2.0.0"),
      readyRow("same", "Same", "1.0.0", "1.0.0"),
      unmanaged,
      buildChoiceRow("pick", "Pick", "1.0.0", "1.1.0"),
      readyRow("held", "Held", "1.0.0", "2.0.0", held = true),
      readyRow("a", "Alpha", "1.0.0", "2.0.0"),
    ])
    check updateAllTargets(rows, inputs).mapIt(it.app.id) == @["b", "a"]
    check updateAllTargets(rows, inputs) ==
      updatableRows(updateGroups(rows, inputs).ready, inputs)

  test "with no update waiting there is nothing to work through":
    let (rows, inputs) = toInputs([
      readyRow("a", "Alpha", "1.0.0", "1.0.0"),
      readyRow("b", "Beta", "2.0.0", "2.0.0"),
    ])
    check updateAllTargets(rows, inputs).len == 0

fake.stopFake()
