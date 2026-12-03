## The sentences the window reports results with: installs, Update all, repository
## moves, update notifications and catalog import and export.
## Pure Nim with no SDL or nimvcl dependencies so it can be tested headless.

import std/[options, strutils, tables]
import ../core/[catalogfile, preferences, qtini]
import ../github/assets
import ../install/[librarycatalog, selfupdate]
import ./appstatus

# -------------------------------------------------------- installs and runs

proc installNotice*(isUpdate: bool, appName: string, release: Option[Release],
                    warnings: openArray[string]): string =
  let verb = if isUpdate: "Updated " else: "Installed "
  let verTxt = if release.isSome: " to " & versionText(release.get.version) else: ""
  result = verb & appName & verTxt & "."
  if warnings.len > 0:
    result &= " " & warnings[0]

proc updateAllNotice*(updated, skippedRunning, needBuildChoice, errors: int,
                      firstError, stopped: string, cancelled: bool,
                      firstWarning: string): string =
  ## One line for everything an Update all run did.
  var parts: seq[string]
  if updated > 0:
    parts.add("Updated " & $updated & (if updated == 1: " app." else: " apps."))
  if skippedRunning > 0:
    parts.add("Skipped " & $skippedRunning &
              (if skippedRunning == 1: " running app." else: " running apps."))
  if needBuildChoice > 0:
    parts.add($needBuildChoice &
              (if needBuildChoice == 1: " app needs a build choice."
               else: " apps need a build choice."))
  if errors > 0:
    if errors == 1 and firstError.len > 0:
      parts.add(firstError)
    else:
      parts.add($errors & " updates failed.")
  if stopped.len > 0:
    parts.add(stopped)
  if cancelled:
    parts.add("Update all cancelled.")
  if firstWarning.len > 0:
    parts.add(firstWarning)
  if parts.len == 0:
    parts.add("All apps are up to date.")
  parts.join(" ")

proc movesNote*(moves: openArray[(string, string, string)]): string =
  ## A sentence for each (name, old repository, new repository) move, or "".
  var parts: seq[string]
  for (name, _, newRepo) in moves:
    parts.add name & " moved to " & newRepo & " on GitHub; AppGlider now uses the new address."
  parts.join(" ")

proc joinNotes*(message, moved: string): string =
  ## `message`, followed by `moved` when there is one.
  if moved.len == 0: message
  elif message.len == 0: moved
  else: message & " " & moved

# ------------------------------------------------------------ notifications

proc waitingVersions*(rows: openArray[RowItem],
                      inputs: Table[string, StatusInputs]): OrderedTable[string, string] =
  ## The newest version waiting for each app that has an update, by app id, including
  ## those that need a build choice. An app being updated still counts.
  result = initOrderedTable[string, string]()
  for r in rows:
    if r.app.holdUpdates or r.installed.isNone:
      continue
    let known = inputs.getOrDefault(r.app.id)
    # A known release settles it; only without one does a build still to be chosen count.
    if known.release.isSome and not known.release.get.newerThan(r.installed.get.version):
      continue
    let version = waitingVersion(r.app, r.installed, known.release, known.info)
    if version.isSome:
      result[r.app.id] = version.get

proc waitingUpdates*(rows: openArray[RowItem],
                     inputs: Table[string, StatusInputs]): OrderedTable[string, string] =
  ## The versions a notification may name: those waiting with a known release.
  result = initOrderedTable[string, string]()
  for id, version in waitingVersions(rows, inputs):
    if inputs.getOrDefault(id).release.isSome:
      result[id] = version

proc updateAnnouncement*(waiting, announced: OrderedTable[string, string]): Option[string] =
  ## The notification's summary when some waiting version was not announced yet.
  if waiting.len == 0:
    return none(string)
  for id, ver in waiting:
    if announced.getOrDefault(id) != ver:
      return some(
        if waiting.len == 1: "1 AppImage update available"
        else: $waiting.len & " AppImage updates available")
  none(string)

proc takeAnnouncement*(settings: var QtIni, waiting: OrderedTable[string, string],
                       own: SelfUpdate): tuple[summary: Option[string], changed: bool] =
  ## Records what waits now as announced, so a version that goes away and comes back is
  ## announced again. `summary` is the notification to send, when notifications are on and
  ## something waiting is new; `changed` says the settings need saving.
  let announced = notifiedVersions(settings)
  if notifyUpdates(settings):
    result.summary = updateAnnouncement(waiting, announced)
  var record = waiting
  # AppGlider's own entry stays until a check this session finds nothing newer.
  if NotifyKey in announced and (own.checkedAt == 0.0 or own.version.len > 0):
    record[NotifyKey] = announced[NotifyKey]
  var same = record.len == announced.len
  for id, version in record:
    if announced.getOrDefault(id) != version: same = false
  if not same:
    setNotifiedVersions(settings, record)
    result.changed = true

# ----------------------------------------------------------- updates banner

proc updatesBannerShown*(count: int, onUpdates: bool, waiting: OrderedTable[string, string],
                         settings: QtIni): bool =
  ## Whether the "updates ready" banner shows. Updates always keeps it; elsewhere a closed
  ## one returns only when an update waits that was not on it when it was closed.
  if count <= 0: return false
  if onUpdates: return true
  let dismissed = dismissedVersions(settings)
  for id, version in waiting:
    if dismissed.getOrDefault(id) != version:
      return true
  false

proc dismissUpdatesBanner*(settings: var QtIni, waiting: OrderedTable[string, string]) =
  ## Closes the banner for the versions waiting now; AppGlider's own closed version stays.
  var dismissed = waiting
  let own = dismissedVersions(settings).getOrDefault(NotifyKey)
  if own.len > 0:
    dismissed[NotifyKey] = own
  setDismissedVersions(settings, dismissed)

# ----------------------------------------------------------------- catalogs

proc catalogAddedNote*(added: int, source: string): string =
  if added == 0:
    "Nothing new in " & source & ": its apps are already in your library."
  else:
    "Added " & $added & (if added == 1: " app" else: " apps") & " from " &
      source & ". Open an app to choose its icon."

proc nothingNewNote*(title: string, already: int): string =
  "Nothing new in " & title & ": all " & $already &
    (if already == 1: " app is" else: " apps are") & " already in your library."

proc catalogQuestion*(title: string, parsed: ParsedCatalog, plan: ImportPlan): string =
  ## The preview shown before a catalog's new entries are added.
  let newEntries = plan.new
  let already = plan.existing.len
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
  lines.join("\n")

proc cannotImportNote*(source, problem: string): string =
  "Cannot import " & source & ": " & problem

proc cannotFetchNote*(source, problem: string): string =
  "Cannot fetch " & source & ": " & problem

proc exportedNote*(entries: int, fileName: string): string =
  "Exported " & $entries & (if entries == 1: " app" else: " apps") & " to " & fileName & "."
