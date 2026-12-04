## Pure rules for scheduled release checks, offline retry/backoff, update
## notifications, check-time and failed-check wording, and updates banner/badge
## counts. Pure Nim with no SDL or nimvcl dependencies so it can be tested headless.

import std/[options, strutils, tables, times, unicode]
import ../version
import ../core/[catalog, preferences, qtini]
import ../github/[assets, http]
import ../install/selfupdate
import ./[appstatus, notices]

const
  OfflineRetrySeconds* = [15, 30, 60, 120, 300]
    ## Waits before automatic checks retry when GitHub was unreachable.
  OfflineNoticeText* = "Couldn't reach GitHub. Rows show what was known before."

type
  OfflineRetryPlan* = object
    startTimer*: bool
    delayMs*: int
    nextAttempts*: int
    resetAttempts*: bool

  WaitingUpdate* = tuple[id, name, version: string]

  UpdateNotification* = object
    title*, body*: string
    send*, changed*: bool

  FailedCheck* = tuple[name, reason: string]

# ---------------------------------------------- scheduled checks and backoff

proc shouldRunScheduledAppChecks*(hours: int, workBusy, checking, quitting,
                                  hasInstalled, quotaLow: bool): bool =
  ## True when a scheduled run should check installed apps for updates.
  hours > 0 and not workBusy and not checking and not quitting and
    hasInstalled and not quotaLow

proc offlineAppIds*(rows: openArray[RowItem],
                    inputs: Table[string, StatusInputs]): seq[string] =
  ## Installed repository apps whose last check failed because GitHub was unreachable
  ## and that are not currently refreshing.
  for row in rows:
    if row.installed.isSome and not row.app.manual:
      let inp = inputs.getOrDefault(row.app.id)
      if inp.refreshError == unreachableText and not inp.refreshing:
        result.add row.app.id

proc nextOfflineRetryDelayMs*(attempts: int): Option[int] =
  ## Milliseconds to wait before the next offline retry, or none when exhausted.
  if attempts >= 0 and attempts < OfflineRetrySeconds.len:
    some(OfflineRetrySeconds[attempts] * 1000)
  else:
    none(int)

proc retryMessage*(remainingSeconds: int): string =
  ## The status line while automatic checks wait to try GitHub again.
  let secs = max(1, remainingSeconds)
  let wait = if secs > 1: "in " & $secs & " seconds" else: "shortly"
  "Couldn't reach GitHub. Trying again " & wait & "…"

proc planOfflineRetry*(timerActive, quitting, checking, selfRunning, selfRetry: bool,
                       offlineCount, attempts: int): OfflineRetryPlan =
  ## Decides whether to schedule another offline retry or reset the attempt counter.
  result.nextAttempts = attempts
  if timerActive or quitting:
    return
  if not selfRetry and offlineCount == 0:
    if not checking and not selfRunning:
      result.nextAttempts = 0
      result.resetAttempts = true
    return
  let delay = nextOfflineRetryDelayMs(attempts)
  if delay.isSome:
    result.startTimer = true
    result.delayMs = delay.get
    result.nextAttempts = attempts + 1

proc offlineWaitSeconds*(timerActive: bool, remainingMs: int64,
                         plan: OfflineRetryPlan): Option[int] =
  ## The wait to name after checks: what is left of a retry already counting down (a
  ## check of AppGlider may have started it), else that of the one planned now.
  if timerActive:
    some(int(max(remainingMs, 0'i64) div 1000) + 1)
  elif plan.startTimer:
    some(plan.delayMs div 1000)
  else:
    none(int)

# -------------------------------------------------------------- notifications

proc hasWaitingUpdate*(row: RowItem, inputs: StatusInputs): bool =
  ## True when an installed unheld app has a newer release or needs a build choice.
  if row.app.holdUpdates or row.installed.isNone:
    return false
  if inputs.release.isSome:
    return inputs.release.get.newerThan(row.installed.get.version)
  waitingVersion(row.app, row.installed, none(Release), inputs.info).isSome

proc waitingAppUpdates*(rows: openArray[RowItem],
                        inputs: Table[string, StatusInputs]): seq[WaitingUpdate] =
  ## Installed unheld apps with a known newer release, in row order.
  for r in rows:
    if r.app.holdUpdates or r.installed.isNone:
      continue
    let known = inputs.getOrDefault(r.app.id)
    if known.release.isSome and known.release.get.newerThan(r.installed.get.version):
      result.add (r.app.id, r.app.name, known.release.get.version)

proc shouldNotifyWhenIdle*(offlineTimerActive, notifyPending, selfNotify,
                           selfRunning, checking, workBusy: bool): bool =
  ## True when scheduled-check notifications are ready to send.
  not offlineTimerActive and (notifyPending or selfNotify) and
    not selfRunning and not checking and not workBusy

proc takeUpdateNotification*(settings: var QtIni,
                             waiting: openArray[WaitingUpdate],
                             own: SelfUpdate,
                             currentVersion = appVersion,
                             trayAvailable = true,
                             windowVisibleAndFocused = false): UpdateNotification =
  ## Records waiting versions in `settings` and formats one combined notification for
  ## newly seen updates (including AppGlider itself). Quiet when notifications are off,
  ## no tray is available, or the window is visible and focused.
  let oldNotified = notifiedVersions(settings)
  var record = initOrderedTable[string, string]()
  var names: seq[string]
  for item in waiting:
    record[item.id] = item.version
    if oldNotified.getOrDefault(item.id) != item.version:
      names.add item.name & " " & item.version
  let ownVer = own.version(currentVersion)
  if ownVer.len > 0 and oldNotified.getOrDefault(NotifyKey) != ownVer:
    names.insert("AppGlider " & ownVer, 0)
  if ownVer.len > 0:
    record[NotifyKey] = ownVer
  elif own.checkedAt == 0.0 and NotifyKey in oldNotified:
    # Not checked this session: keep what was announced rather than announce it twice.
    record[NotifyKey] = oldNotified[NotifyKey]

  var same = record.len == oldNotified.len
  if same:
    for id, ver in record:
      if oldNotified.getOrDefault(id) != ver:
        same = false
        break
  if not same:
    setNotifiedVersions(settings, record)
    result.changed = true

  if names.len == 0 or not notifyUpdates(settings) or
      not trayAvailable or windowVisibleAndFocused:
    return

  result.title = "Updates available"
  result.send = true
  if names.len == 1:
    result.body = names[0] & " is available."
  else:
    let more = if names.len > 3: ", and " & $(names.len - 3) & " more" else: ""
    let listed = names[0 ..< min(3, names.len)].join(", ")
    result.body = $names.len & " updates are waiting: " & listed & more & "."

# ------------------------------------------- check time and failed check text

proc whenText*(stamp: float, now = epochTime()): string =
  ## A time of day, with "yesterday" or the date when it was not today.
  let whenDt = fromUnixFloat(stamp).local()
  let todayDt = fromUnixFloat(now).local()
  if (whenDt.year, whenDt.month, whenDt.monthday) ==
      (todayDt.year, todayDt.month, todayDt.monthday):
    return whenDt.format("HH:mm")
  let noonToday = dateTime(todayDt.year, todayDt.month, todayDt.monthday, 12,
                           zone = todayDt.timezone)
  let yestDt = noonToday - initDuration(days = 1)
  if (whenDt.year, whenDt.month, whenDt.monthday) ==
      (yestDt.year, yestDt.month, yestDt.monthday):
    return "yesterday " & whenDt.format("HH:mm")
  whenDt.format("dd MMM HH:mm")

proc checkedLabel*(stamp: float, now = epochTime()): string =
  ## Sidebar checked label using `whenText`.
  "Checked " & whenText(stamp, now)

proc checkSummary*(lastCheckedAt: float, scheduled: bool,
                   nextCheckAt = 0.0, now = epochTime()): string =
  ## Describe the last release check and, when scheduled, the next one.
  if lastCheckedAt <= 0.0:
    return if scheduled: "Not checked yet" else: "Automatic checks off"
  result = checkedLabel(lastCheckedAt, now)
  if scheduled and nextCheckAt > 0.0:
    result &= " · next " & fromUnixFloat(nextCheckAt).local().format("HH:mm")

proc shortened*(text: string, limit = 70): string =
  ## Collapses whitespace and truncates with an ellipsis to at most `limit` runes.
  let collapsed = strutils.splitWhitespace(text).join(" ")
  let runes = collapsed.toRunes
  if runes.len <= limit:
    return collapsed
  let cut = max(0, limit - 1)
  var prefix = $runes[0 ..< cut]
  prefix = strutils.strip(prefix, leading = false)
  prefix & "…"

proc failedChecks*(rows: openArray[RowItem],
                   inputs: Table[string, StatusInputs]): seq[FailedCheck] =
  ## Installed repository apps whose last check failed for a reason other than offline.
  for row in rows:
    if row.installed.isSome and not row.app.manual:
      let reason = inputs.getOrDefault(row.app.id).refreshError
      if reason.len > 0 and reason != unreachableText:
        result.add (row.app.name, reason)

proc checkOutcome*(failed: openArray[FailedCheck]): string =
  ## Status sentence after a release check, naming failed apps and reasons.
  if failed.len == 0:
    return "Update check finished."
  if failed.len == 1:
    return "Check failed for " & failed[0].name & ": " &
      shortened(failed[0].reason, 120)
  var listed: seq[string]
  for i in 0 ..< min(2, failed.len):
    listed.add failed[i].name & " (" & shortened(failed[i].reason, 40) & ")"
  let more = if failed.len > 2: ", and " & $(failed.len - 2) & " more" else: ""
  $failed.len & " checks failed: " & listed.join(", ") & more &
    ". Rows keep what was known before."

proc checkOutcome*(rows: openArray[RowItem],
                   inputs: Table[string, StatusInputs]): string =
  checkOutcome(failedChecks(rows, inputs))

proc checkDrainNotice*(rows: openArray[RowItem],
                       inputs: Table[string, StatusInputs],
                       offline: bool,
                       retrySeconds: Option[int],
                       moved: string): string =
  ## Notice shown after checks drain, or "" when everything checked cleanly with no moves.
  if retrySeconds.isSome:
    return retryMessage(retrySeconds.get)
  if offline:
    return OfflineNoticeText
  let failed = failedChecks(rows, inputs)
  if failed.len > 0:
    return joinNotes(checkOutcome(failed), moved)
  moved

# ------------------------------------------------ updates banner and badge

proc updatesBadgeCount*(rows: openArray[RowItem],
                        inputs: Table[string, StatusInputs]): int =
  ## Number of updates waiting, including apps needing a build choice.
  for row in rows:
    if hasWaitingUpdate(row, inputs.getOrDefault(row.app.id)):
      inc result

proc updateGroups*(rows: openArray[RowItem],
                   inputs: Table[string, StatusInputs]): tuple[ready, choose: seq[RowItem]] =
  ## Splits waiting updates into ready-to-install apps and apps needing a build choice.
  for row in rows:
    if hasWaitingUpdate(row, inputs.getOrDefault(row.app.id)):
      if row.status.mode == "build":
        result.choose.add row
      else:
        result.ready.add row

proc updatableRows*(ready: openArray[RowItem],
                    inputs: Table[string, StatusInputs]): seq[RowItem] =
  ## Ready updates that Update all can install (managed installs with a resolved release).
  for row in ready:
    if row.installed.isSome and row.installed.get.managed and
        inputs.getOrDefault(row.app.id).release.isSome:
      result.add row

proc updateAllTargets*(rows: openArray[RowItem],
                       inputs: Table[string, StatusInputs]): seq[RowItem] =
  ## The apps Update all works through, in list order: the banner's ready updates that it
  ## can install, and no others.
  updatableRows(updateGroups(rows, inputs).ready, inputs)

proc updatesBannerActionLabel*(ready, choose: openArray[RowItem],
                               inputs: Table[string, StatusInputs]): string =
  ## Banner button text: "Update all" unless only build-choice updates are waiting.
  if updatableRows(ready, inputs).len > 0 or choose.len == 0:
    "Update all"
  else:
    "Choose build"

proc namedList(items: openArray[RowItem], inputs: Table[string, StatusInputs],
               includeVersion: bool): string =
  var names: seq[string]
  for row in items:
    let rel = inputs.getOrDefault(row.app.id).release
    let ver =
      if includeVersion and rel.isSome: " " & versionText(rel.get.version)
      else: ""
    names.add row.app.name & ver
  if names.len > 3:
    return names[0 .. 2].join(", ") & ", and " & $(names.len - 3) & " more"
  if names.len > 1:
    return names[0 .. ^2].join(", ") & " and " & names[^1]
  if names.len == 1:
    return names[0]
  ""

proc updatesBannerText*(ready, choose: openArray[RowItem],
                        inputs: Table[string, StatusInputs]): string =
  ## Summary text for the updates banner, matching Python's wording.
  if ready.len == 0:
    if choose.len == 0:
      return ""
    let count = choose.len
    let lead = $count & " update" & (if count == 1: " needs" else: "s need") & " a choice."
    return lead & " " & namedList(choose, inputs, includeVersion = false) &
      ": choose which build to install."
  let count = ready.len
  result = $count & " update" & (if count == 1: "" else: "s") & " ready. " &
    namedList(ready, inputs, includeVersion = true) & "."
  if choose.len > 0:
    result &= " " & $choose.len & " more " &
      (if choose.len == 1: "needs" else: "need") & " a build choice: " &
      namedList(choose, inputs, includeVersion = false) & "."
