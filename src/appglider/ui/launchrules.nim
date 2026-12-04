## Launching an app from AppGlider: what is said, and the look a moment later for one
## that did not stay up. As 1.x's `launch_app`.

import std/[monotimes, options, times]
import ../core/catalog
import ../install/[appimage, library]

const StartupCheckMs* = 1800  ## how long after a launch its process is looked at

type
  LaunchWatch* = object
    ## A launched process waiting for its startup check.
    appId*, name*, log*: string
    pid*: int
    place*: string  ## the page the user launched it from
    due*: MonoTime

  StartupFailure* = object
    ## An app that ended with an error soon after it was launched.
    appId*: string
    place*: string  ## the page the user launched it from
    note*: string  ## the line that says so
    title*, text*: string  ## the dialog, for a user still on that page

proc waitToLaunchNote*(name: string): string =
  "Wait for " & name & " to finish, then launch it."

proc alreadyRunningNote*(name: string): string = name & " is already running."

proc launchedNote*(name: string): string = "Launched " & name & "."

proc launchFailedTitle*(name: string): string = "Couldn't launch " & name

proc exitedNote*(name: string, code: int, log: string): string =
  name & " exited with code " & $code & ". See " & log

proc startFailureText*(code: int, log, tail: string): string =
  ## FUSE advice when the log shows that problem, the exit code, the end of the log and
  ## where the whole of it is.
  let advice = fuseExplanation(tail)
  if advice.isSome: result = advice.get & "\n\n"
  result.add "The application exited with code " & $code & "."
  if tail.len > 0:
    result.add "\n\nThe end of its diagnostic log:\n" & tail
  result.add "\n\nThe full log is:\n" & log

proc newLaunchWatch*(app: App, log: string, pid: int, place: string,
                     now = getMonoTime()): LaunchWatch =
  LaunchWatch(appId: app.id, name: app.name, log: log, pid: pid, place: place,
              due: now + initDuration(milliseconds = StartupCheckMs))

proc takeDue*(watches: var seq[LaunchWatch], now = getMonoTime()): seq[LaunchWatch] =
  ## Removes and returns the watches whose moment has come.
  var waiting: seq[LaunchWatch]
  for watch in watches:
    if watch.due <= now: result.add watch
    else: waiting.add watch
  watches = waiting

proc startupFailure*(lib: Library, watch: LaunchWatch): Option[StartupFailure] =
  ## What to report about a launch: none while the app runs, when it ended cleanly (a
  ## desktop launcher that handed it on does), or when its end is not known.
  let code = lib.takeExit(watch.pid)
  if code.isNone or code.get == 0: return none(StartupFailure)
  some(StartupFailure(
    appId: watch.appId,
    place: watch.place,
    note: exitedNote(watch.name, code.get, watch.log),
    title: watch.name & " could not start",
    text: startFailureText(code.get, watch.log, logTail(watch.log))))
