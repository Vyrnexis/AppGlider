## The rules behind the window's actions: the questions asked before them, what they do to
## the library and report, Update all's summary, plain wording for file-system errors,
## Sort A–Z, the pin limit and the retired Sort choice.
## Pure Nim with no SDL or nimvcl dependencies so it can be tested headless.

import std/[algorithm, options, os, posix, sets, strutils, tables]
import ../core/[cancel, catalog, preferences, qtini, textutil]
import ../github/assets
import ../install/[library, manual, records]
import ../install/updateall
import ./[appstatus, checkrules]

# ------------------------------------------------------------- error wording

const
  StorageHint = "change the install folder in Settings → Storage"
  OfflineText* = "Couldn't reach GitHub. Check your internet connection and try again."

proc quotedStart(text: string): string =
  ## The first quoted string of a printed tuple such as `("/a", "/b")`.
  var i = 2
  while i < text.len and text[i] != '"':
    if text[i] == '\\' and i + 1 < text.len: inc i
    result.add text[i]
    inc i

proc errorPath(message: string): string =
  ## The file an OS error is about, as the standard library appends it, or "".
  const Marker = "Additional info: "
  let at = message.find(Marker)
  if at < 0: return ""
  var info = message[at + Marker.len .. ^1]
  if info.startsWith("(\""): info = quotedStart(info)
  if info.isAbsolute: info else: ""

proc errnoSentence(code: cint, path: string): string =
  if code in [ECONNREFUSED, ECONNRESET, ENETUNREACH, EHOSTUNREACH, ETIMEDOUT]:
    return OfflineText
  let folder =
    if path.len == 0: ""
    elif dirExists(path): path
    else: parentDir(path)
  let at = if folder.len > 0: " in " & folder else: ""
  if code == ENOSPC or code == EDQUOT:
    "There is not enough free disk space" & at & ". Free some space there or " &
      StorageHint & "."
  elif code == ENOENT or code == ENOTDIR:
    "A file or folder" & at & " could not be found. It may have been moved or deleted."
  elif code == EBUSY:
    "A file" & at & " is in use by another program. Close it and try again."
  elif code == EACCES or code == EPERM:
    "AppGlider is not allowed to change files" & at &
      ". Check the folder's permissions or " & StorageHint & "."
  elif code == EROFS:
    "The disk" & at & " is read-only. Choose a folder that can be written: " &
      StorageHint & "."
  elif code == ENAMETOOLONG:
    "A file name" & at & " is too long. Use a shorter name, or " & StorageHint & "."
  else:
    var reason = osErrorMsg(OSErrorCode(code)).strip()
    reason.removeSuffix('.')
    if reason.len == 0: reason = "the operation failed"
    else: reason[0] = reason[0].toLowerAscii
    "Something went wrong: " & reason &
      ". Try again; if it keeps happening, check the log."

proc openFailure(path: string): cint =
  ## Why `path` cannot be opened, asked again since `IOError` keeps no error number;
  ## 0 when nothing shows a reason.
  var info: Stat
  if stat(path.cstring, info) == 0:
    if access(path.cstring, R_OK) != 0: return errno
    if access(path.cstring, W_OK) != 0: return errno
    return 0
  if errno != ENOENT: return errno
  let folder = parentDir(path)
  if folder.len > 0 and dirExists(folder) and access(folder.cstring, W_OK) != 0:
    return errno
  ENOENT

proc describeError*(error: ref Exception): string =
  ## What went wrong and what to do next; other errors keep their own text.
  if error of OSError:
    let code = cint((ref OSError)(error).errorCode)
    if code == 0: return error.msg  # AppGlider's own sentence
    return errnoSentence(code, errorPath(error.msg))
  if error of IOError:
    const
      Open = "cannot open: "
      Number = "errno: "
    if error.msg.startsWith(Open):
      let path = error.msg[Open.len .. ^1]
      let code = openFailure(path)
      if code != 0: return errnoSentence(code, path)
    elif error.msg.startsWith(Number):
      let digits = error.msg[Number.len .. ^1].split(' ')[0]
      try: return errnoSentence(cint(parseInt(digits)), "")
      except ValueError: discard
  error.msg

proc failureNote*(failure, error: string): string =
  ## The line for a failed action: what could not be done, then why.
  if failure.len > 0: failure & ": " & error else: error

# ----------------------------------------------------------------- questions

type
  Prompt* = object
    ## A dialog to show: its words, its buttons and an optional checkbox.
    title*, text*: string
    detail*: string  ## a second paragraph under `text`
    checkbox*: string  ## "" for none
    checked*: bool  ## how the checkbox starts
    buttons*: seq[string]
    defaultButton*: int  ## answers Enter
    escapeButton*: int  ## answers Esc and closing the dialog

const
  ForceCloseLabel* = "Force close…"
  RemoveTick = "Also remove from my library"
  MaxForceButtons = 3

proc confirmation(title, text, action: string, checkbox = "", checked = false): Prompt =
  ## A question before something that cannot be undone: the action is named on its
  ## button, and Cancel is the default and the Esc answer.
  Prompt(title: title, text: text, checkbox: checkbox, checked: checked,
         buttons: @[action, "Cancel"], defaultButton: 1, escapeButton: 1)

proc accepted*(prompt: Prompt, button: int): bool =
  ## Whether `button` is the action a confirmation asked about.
  button == 0

proc uninstallPrompt*(app: App): Prompt =
  if app.manual:
    confirmation("Uninstall " & app.name & "?",
      app.name & " was added from a file, so it also leaves your library. " &
      "The file you added is not touched. Your documents and the app's settings " &
      "are kept.", "Uninstall")
  else:
    confirmation("Uninstall " & app.name & "?",
      "This deletes the app file and the kept previous copy, and releases any hold " &
      "on updates. Your documents and the app's settings are kept.",
      "Uninstall", RemoveTick)

proc forgetPrompt*(app: App, missingPath: string): Prompt =
  if app.manual:
    confirmation("Forget " & app.name & "?",
      "The file AppGlider kept at\n" & missingPath & "\nis gone. " & app.name &
      " is removed from your library, and its kept previous copy in AppGlider's apps " &
      "folder is deleted. The file you added is not touched.", "Forget")
  else:
    confirmation("Forget the missing " & app.name & " copy?",
      "AppGlider will stop tracking the AppImage it installed at\n" & missingPath &
      "\nNo files are deleted. You can install the app again afterwards.",
      "Forget", RemoveTick)

proc removePrompt*(app: App): Prompt =
  confirmation("Remove " & app.name & " from the library?",
    app.name & " will no longer be listed. No application files are deleted.", "Remove")

proc rollbackTarget*(installed: Option[Installed]): string =
  ## The version Roll back goes to, in words.
  let previous = previousCopy(installed)
  if previous.isSome: versionText(previous.get.version) else: "the previous version"

proc canHoldAfterRollback*(app: App): bool = not app.manual and not app.holdUpdates

proc rollbackPrompt*(app: App, target: string): Prompt =
  confirmation("Roll back " & app.name & "?",
    "Go back to " & target & " of " & app.name &
    "? The current version is kept, so you can switch back to it.", "Roll back",
    if canHoldAfterRollback(app):
      "Hold at " & target & " so the newer version isn't offered again"
    else: "",
    checked = true)

proc forceClosePrompt*(name: string): Prompt =
  result = confirmation("Force close " & name & "?", "Force close " & name & "?",
                        "Force close")
  result.detail = "Any unsaved work in it will be lost."

proc closeBeforeRollback*(name: string): string =
  "Close " & name & " before rolling it back, or force close it."

proc closeBeforeUninstall*(name: string): string =
  "Close " & name & " before uninstalling it, or force close it."

proc runningPrompt*(name, message: string): Prompt =
  ## An action stopped because the app runs: say so, and offer to force close it.
  Prompt(title: name & " is running", text: name & " is running.", detail: message,
         buttons: @["OK", ForceCloseLabel], defaultButton: 0, escapeButton: 0)

proc skippedPrompt*(skipped: openArray[App]): Prompt =
  ## Update all skipped running apps: list them, with a Force close button for each of
  ## the first three. Button `i` above 0 is for `skipped[i - 1]`.
  var names: seq[string]
  for app in skipped: names.add app.name
  result = Prompt(
    title: "Some apps are running",
    text: "Update all skipped " & names.join(", ") & " because " &
      (if skipped.len == 1: "it is" else: "they are") & " running.",
    detail: "Close them and press Update all again, or force close them here. " &
      "Unsaved work in a force closed app is lost.",
    buttons: @["OK"])
  for i in 0 ..< min(skipped.len, MaxForceButtons):
    result.buttons.add "Force close " & skipped[i].name & "…"

proc sortPrompt*(): Prompt =
  confirmation("Sort the library A–Z?",
    "This replaces your own order. Pinned apps stay on top.", "Replace my order")

# ------------------------------------------------------------------- actions

proc rollBackApp*(lib: Library, app: App, hold: bool, target: string,
                  cancel: CancelToken = nil): string =
  ## Restores the previous version and, when asked, holds the app there.
  lib.rollback(app, cancel)
  result = "Restored the previous " & app.name & " version."
  if hold and canHoldAfterRollback(app):
    try:
      lib.setUpdateHold(app.id, true)
      result.add " It is held at " & target & ", so the newer version isn't offered."
    except OSError, IOError, ValueError:
      result.add " It could not be held: " & describeError(getCurrentException())

proc uninstallApp*(lib: Library, app: App, alsoRemove: bool): string =
  ## Uninstalls the app's file. A GitHub app stays in the library unless asked otherwise;
  ## one added from a file always leaves it.
  var kept = ""
  if app.manual:
    kept = removeFileApp(lib, app)
  else:
    kept = lib.remove(app)
    if alsoRemove: lib.removeRepository(app.id)
  result =
    if app.manual or alsoRemove:
      "Uninstalled " & app.name & " and removed it from your library."
    else:
      "Uninstalled " & app.name & ". It stays in your library, so you can install it again."
  if kept.len > 0: result.add " " & kept

proc forgetApp*(lib: Library, app: App, alsoRemove: bool): string =
  ## Stops tracking an installation whose file is gone.
  lib.forgetMissing(app.id)
  if app.manual or alsoRemove: lib.removeRepository(app.id)
  if app.manual:
    "Forgot " & app.name & " and removed it from your library."
  elif alsoRemove:
    "Forgot the missing " & app.name &
      " copy and removed it from your library. No files were deleted."
  else:
    "Forgot the missing " & app.name & " copy. No files were deleted."

proc removeApp*(lib: Library, app: App): string =
  ## Takes an app that is neither installed nor missing out of the library.
  lib.removeRepository(app.id)
  "Removed " & app.name & " from the library. No application files were deleted."

proc forceClosedNote*(name: string, closed: bool): string =
  if closed: "Closed " & name & "." else: name & " is still running."

# ---------------------------------------------------------------- update all

type
  UpdateSummary* = object
    ## What one Update all leaves to report; apps are named by id.
    listed*: seq[string]  ## in the run, or left out of it until a build is chosen
    updated*: int
    upToDate*: seq[string]  ## in the run, but nothing newer was there
    arrived*: seq[string]  ## their update turned up while the run went on
    errors*: seq[tuple[id, text: string]]
    skipped*: seq[string]  ## running, so left alone
    choices*: seq[string]  ## need a build choice first
    warnings*: seq[string]  ## after-install commands that failed
    stopped*: string  ## why it stopped early
    cancelled*: bool

const
  UpdateStoppedTitle* = "Update all stopped"
  UpdateFailedTitle* = "Some apps couldn't be updated"
  CommandWarningTitle* = "An install command needs a look"

proc summaryOf*(run: UpdateRun, chooseFirst: openArray[string]): UpdateSummary =
  ## `chooseFirst` are the apps left out of the run because their build is not chosen.
  result = UpdateSummary(listed: run.listed & @chooseFirst, updated: run.updated.len,
                         upToDate: run.upToDate, skipped: run.skippedRunning,
                         stopped: run.stopped, cancelled: run.cancelled)
  for id, text in run.errors: result.errors.add (id, text)
  for _, text in run.warnings: result.warnings.add text
  for id in chooseFirst:
    if id notin result.choices: result.choices.add id
  for id in run.buildChoices.keys:
    if id notin result.choices: result.choices.add id

proc noteArrivals*(summary: var UpdateSummary, rows: openArray[RowItem],
                   inputs: Table[string, StatusInputs]) =
  ## Adds the updates waiting now for apps the run did not list: those ready to install
  ## as arrivals, those without a chosen build with the other build choices.
  for row in updateAllTargets(rows, inputs):
    if row.app.id notin summary.listed: summary.arrived.add row.app.id
  for row in updateGroups(rows, inputs).choose:
    if row.app.id notin summary.listed and row.app.id notin summary.choices:
      summary.choices.add row.app.id

proc updateAllMessage*(updated, failed: int, stopped = "",
                       skipped: openArray[string] = [], choices: openArray[string] = [],
                       cancelled = false, upToDate: openArray[string] = [],
                       arrived: openArray[string] = []): string =
  ## The line after Update all: what was updated, what was left, and why.
  result =
    if updated > 0: "Updated " & $updated & (if updated == 1: " app." else: " apps.")
    else: "No apps were updated."
  if cancelled: result = "Cancelled. " & result
  if failed > 0: result.add " " & $failed & " could not be updated."
  if upToDate.len == 1:
    result.add " " & upToDate[0] & " was already up to date."
  elif upToDate.len > 1:
    result.add " Already up to date: " & upToDate.join(", ") & "."
  if skipped.len > 0:
    result.add " Skipped because running: " & skipped.join(", ") & ". Close " &
      (if skipped.len == 1: "it" else: "them") & " and press Update all again."
  if choices.len > 0:
    result.add " Needs a build choice: " & choices.join(", ") & "."
  if arrived.len == 1:
    result.add " " & arrived[0] & "'s update arrived meanwhile; press Update all again."
  elif arrived.len > 1:
    result.add " Updates arrived meanwhile: " & arrived.join(", ") &
      "; press Update all again."
  if stopped.len > 0:
    result = stopped & " " & result

proc appName(apps: openArray[App], id: string): string =
  for app in apps:
    if app.id == id: return app.name
  id

proc appNames(apps: openArray[App], ids: openArray[string]): seq[string] =
  for id in ids: result.add appName(apps, id)

proc summaryMessage*(summary: UpdateSummary, apps: openArray[App]): string =
  updateAllMessage(summary.updated, summary.errors.len, summary.stopped,
                   appNames(apps, summary.skipped), appNames(apps, summary.choices),
                   summary.cancelled, appNames(apps, summary.upToDate),
                   appNames(apps, summary.arrived))

proc withWarnings*(message: string, warnings: openArray[string]): string =
  ## `message`, followed by what the after-install commands reported.
  if warnings.len == 0: return message
  let extra =
    if warnings.len == 1: warnings[0]
    else: $warnings.len & " after-install commands failed."
  (message & " " & extra).strip()

proc errorList*(summary: UpdateSummary, apps: openArray[App]): string =
  ## Each app that failed, by name, with why.
  var lines: seq[string]
  for (id, text) in summary.errors:
    lines.add appName(apps, id) & ": " & text
  lines.join("\n\n")

proc skippedApps*(summary: UpdateSummary, apps: openArray[App]): seq[App] =
  ## The apps skipped because they run, in library order.
  for app in apps:
    if app.id in summary.skipped: result.add app

# ------------------------------------------------------------------- dialogs

proc runInTurn*(steps: openArray[proc()], gone: proc(): bool) =
  ## Runs each step of a report that asks several things. The app can quit while any of
  ## them waits for an answer, and nothing more is shown then.
  for step in steps:
    if gone(): return
    step()

proc showWaiting*[T](waiting: var seq[T], blocked: proc(): bool, show: proc(item: T)) =
  ## Shows held results, oldest first, while nothing blocks them. One that opens a dialog
  ## of its own leaves the rest waiting until that is answered.
  while waiting.len > 0 and not blocked():
    let item = waiting[0]
    waiting.delete(0)
    show(item)

# ------------------------------------------------------------ order and pins

const
  SortTip* = "Sort A–Z. To set your own order, drag rows by their handle."
  SortWaitTip* = "Wait for the current task to finish, or cancel it."
  PinHint* = "Show first in the library"
  PinRefusedHint* = "The limit of pinned apps is reached. Unpin another app first."

proc canSort*(apps: int, busy: bool): bool = apps > 1 and not busy

proc sortTip*(busy: bool): string =
  if busy: SortWaitTip else: SortTip

proc byName(a, b: App): int = cmp(casefold(a.name), casefold(b.name))

proc alphabeticalOrder*(apps: openArray[App]): seq[string] =
  ## The order Sort A–Z saves.
  for app in sorted(@apps, byName): result.add app.id

proc togglePinned*(pinned: var HashSet[string], appId: string,
                   limit = MaxPinned): bool =
  ## Unpins a pinned app, else pins it. False when the limit refused the pin.
  if appId in pinned:
    pinned.excl appId
  elif pinned.len < limit:
    pinned.incl appId
  else:
    return false
  true

proc pinLimitNote*(limit = MaxPinned): string =
  "You can pin up to " & $limit & " apps."

proc legacyOrder*(mode: string, apps: openArray[App],
                  installed, updates: HashSet[string]): seq[string] =
  ## The order the retired Sort box showed for `mode`.
  var ordered = @apps
  if mode != "added":
    # A stable sort, so apps that compare alike keep the catalog's order.
    ordered.sort(proc (a, b: App): int =
      if mode == "updates":
        result = cmp(ord(a.id notin updates), ord(b.id notin updates))
        if result != 0: return
      if mode in ["installed", "updates"]:
        result = cmp(ord(a.id notin installed), ord(b.id notin installed))
        if result != 0: return
      result = byName(a, b))
  for app in ordered: result.add app.id

proc migrateLegacySort*(settings: var QtIni, apps: openArray[App],
                        inputs: Table[string, StatusInputs]): bool =
  ## Turns a saved Sort choice into the equivalent custom order, unless there is one
  ## already, then forgets the choice. True when the settings changed.
  let mode = legacySort(settings)
  if apps.len == 0 or not settings.contains(SortKey): return false
  if customOrder(settings).len == 0:
    var installed, updates = initHashSet[string]()
    for app in apps:
      let known = inputs.getOrDefault(app.id)
      if known.installed.isNone: continue
      installed.incl app.id
      if app.holdUpdates: continue
      # A known release settles it; only without one does a build still to be chosen count.
      let waiting =
        if known.release.isSome:
          known.release.get.newerThan(known.installed.get.version)
        else:
          waitingVersion(app, known.installed, known.release, known.info).isSome
      if waiting: updates.incl app.id
    setCustomOrder(settings, legacyOrder(mode, apps, installed, updates))
  settings.forgetLegacySort()
  true
