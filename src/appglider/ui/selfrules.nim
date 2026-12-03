## The rules of AppGlider's own update, restart, notices, tray hint and second launch.
## Pure Nim with no SDL or nimvcl dependencies so it can be tested headless.

import std/[os, posix, strutils, unicode]
import ../instance
import ../core/[preferences, qtini]
import ../install/[appimage, selfupdate]

const
  WaitTip* = "Wait for the current task to finish, or cancel it."
  ChecksTip* = "Waits for the update check to finish."
  WaitForCheck* = "Wait for the update check to finish, then try again."
  FirstHideTitle* = "AppGlider is still running"
  FirstHideText* =
    "Use the tray icon to open it again, or choose Quit AppGlider there to exit."
  AlreadyRunningText* =
    "AppGlider is already running. Look for its icon in the system tray."
  TrayMessageMs* = 15_000

# ------------------------------------------------------------------- banner

type
  SelfActivity* = tuple[ready, busy, checking: bool]
    ## `ready`: a download waits for a restart. `busy`: a task or AppGlider's own download
    ## runs. `checking`: app releases are being checked.

  SelfBannerView* = object
    ## What AppGlider's own update banner shows.
    lead*: string      ## the bold start of the sentence
    rest*: string      ## what follows it
    button*: string
    notes*: bool       ## whether "What's new ↗" shows
    enabled*: bool     ## whether the button acts
    tip*: string       ## why it does not, or ""

proc selfBannerView*(version: string, activity: SelfActivity,
                     replaceable: bool): SelfBannerView =
  ## The banner for `version`: ready for a restart, else available.
  result.lead = "AppGlider " & version
  if activity.ready:
    result.rest = "is ready. It starts the next time you open AppGlider."
    result.button = "Restart now"
    result.enabled = not activity.busy and not activity.checking
    result.tip =
      if activity.busy: WaitTip
      elif activity.checking: ChecksTip
      else: ""
    return
  result.rest = "is available"
  result.notes = true
  result.button = if replaceable: "Update AppGlider" else: "Releases on GitHub ↗"
  result.enabled = not activity.busy or not replaceable
  if activity.busy and replaceable:
    result.tip = WaitTip

proc restartRefusal*(busy, checking: bool): string =
  ## Why a restart into the downloaded AppGlider must wait, or "".
  if busy: WaitTip
  elif checking: WaitForCheck
  else: ""

proc readyMessage*(version, problem: string): string =
  ## The line after a download; `problem` already starts with it when an entry was not
  ## updated.
  if problem.len > 0: problem
  else: "AppGlider " & version & " is ready."

# ------------------------------------------------------------------ restart

proc startProblem*(path: string): string =
  ## Why `path` must not be started as AppGlider, or "" when it may.
  if not fileExists(path):
    return "A file or folder in " & parentDir(path) &
      " could not be found. It may have been moved or deleted."
  try:
    checkAppImage(path)
  except OSError, ValueError:
    return getCurrentExceptionMsg()
  if posix.access(path.cstring, X_OK) != 0:
    return "The new file is not executable."
  ""

# ----------------------------------------------------------------- schedule

proc automaticSelfCheck*(settings: QtIni): bool =
  ## Whether startup and the schedule check AppGlider itself: not when updates are manual.
  checkIntervalHours(settings) > 0

proc scheduleMs*(hours: int): int =
  ## The scheduled check's timer interval.
  hours * 60 * 60 * 1000

proc restartSchedule*[T](timer: var T, hours: int) =
  ## Applies the chosen schedule: stopped for "only when I choose", else a whole new
  ## interval from now. The timer is turned off first, since setting what it already has
  ## would leave the running interval as it was.
  mixin `enabled=`, `interval=`
  timer.enabled = false
  if hours > 0:
    timer.interval = scheduleMs(hours)
    timer.enabled = true

# --------------------------------------------------------------------- tray

proc takeFirstHideHint*(settings: var QtIni): bool =
  ## True the first time closing only hides the window; the caller then says where
  ## AppGlider went, and saves the settings.
  if firstHideSeen(settings):
    return false
  setFirstHideSeen(settings, true)
  true

# ------------------------------------------------------------------ startup

proc removeReplacedImage*(smoke: bool, confPath: string, image = runningImage()) =
  ## Deletes the file the last update replaced. Never part of a smoke test.
  if smoke:
    return
  var settings = loadQtIni(confPath)
  cleanup(settings, image, confPath)

proc secondLaunchReport*(dataDir: string, quiet: bool,
                         timeoutMs = ConnectTimeoutMs): string =
  ## For a launch that found AppGlider already running: asks it to show its window,
  ## unless `quiet` (a login start must not raise it). Returns what to tell the user
  ## when it did not answer, else "".
  if quiet or wakeOther(dataDir, timeoutMs):
    ""
  else:
    AlreadyRunningText

# --------------------------------------------------------------------- text

type TextWidth* = proc(s: string): float32

proc firstLineWords*(text: string, maxWidth: float32,
                     width: TextWidth): tuple[line, rest: string] =
  ## The leading words of `text` that fit in `maxWidth`, and the words left over.
  let words = strutils.splitWhitespace(text)
  var n = 0
  var line = ""
  while n < words.len:
    let longer = if line.len == 0: words[n] else: line & " " & words[n]
    if width(longer) > maxWidth:
      break
    line = longer
    inc n
  (line, words[n .. ^1].join(" "))

proc wrapLines*(text: string, maxWidth: float32, maxLines: int,
                width: TextWidth): seq[string] =
  ## `text` broken at spaces into at most `maxLines` lines no wider than `maxWidth`; a
  ## word too long for a line is broken inside. What does not fit ends in "…".
  var rest = strutils.splitWhitespace(text).join(" ")
  while rest.len > 0 and result.len < maxLines:
    var (line, left) = firstLineWords(rest, maxWidth, width)
    if line.len == 0:
      var cut = 0
      while cut < rest.len and rest[cut] != ' ':
        let step = runeLenAt(rest, cut)
        if cut > 0 and width(rest[0 ..< cut + step]) > maxWidth:
          break
        cut += step
      line = rest[0 ..< cut]
      left = strutils.strip(rest[cut .. ^1])
    result.add line
    rest = left
  if rest.len > 0 and result.len > 0:
    var last = result[^1]
    while last.len > 0 and width(last & "…") > maxWidth:
      var runes = toRunes(last)
      runes.setLen(runes.len - 1)
      last = strutils.strip($runes, leading = false)
    result[^1] = last & "…"
