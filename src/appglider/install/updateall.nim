## Update all's walk through the apps: each one's turn, and what makes it stop early.

import std/[options, tables]
import ../core/[cancel, catalog]
import ../github/[assets, download, http]
import ./library

export download.Progress

type
  Step* = proc (appId: string, releases: OrderedTable[string, Release],
                errors: OrderedTable[string, string]) {.closure.}
    ## Told as each app's turn ends: its id, the release found for it and why it failed.

  Describe* = proc (error: ref Exception): string {.closure.}
    ## Words an error for the person using the window.

  UpdateRun* = object
    ## What one Update all found and did; everything is by app id.
    releases*: OrderedTable[string, Release]
    errors*: OrderedTable[string, string]
    warnings*: OrderedTable[string, string]  ## an after-install command failed
    buildChoices*: OrderedTable[string, ref BuildChoiceRequired]
    listed*: seq[string]  ## the apps the run was asked to bring up to date
    updated*: seq[string]  ## brought up to date
    upToDate*: seq[string]  ## left alone: the latest release was not newer
    skippedRunning*: seq[string]
    stopped*: string  ## why it stopped early (offline, GitHub's allowance)
    cancelled*: bool

  UpdateOps* = object
    ## What a run asks of the library; `opsFor` gives the real ones and tests give their own.
    following*: proc (app: App, run: proc (app: App): Release {.closure.}): Release {.closure.}
    latest*: proc (app: App, cancel: CancelToken): Release {.closure.}
    install*: proc (app: App, release: Release, cancel: CancelToken, progress: Progress,
                    warnings: var seq[string]) {.closure.}

proc opsFor*(lib: Library): UpdateOps =
  ## The library's own moves-following, release lookup and install.
  result.following = proc (app: App, run: proc (app: App): Release {.closure.}): Release =
    lib.followingMoves(app, run)
  result.latest = proc (app: App, cancel: CancelToken): Release =
    lib.latestRelease(app, cancel)
  result.install = proc (app: App, release: Release, cancel: CancelToken, progress: Progress,
                         warnings: var seq[string]) =
    discard lib.install(app, release, cancel, progress, warnings)

proc runUpdateAll*(ops: UpdateOps, apps: openArray[App],
                   versions: Table[string, Option[string]], cancel: CancelToken,
                   progress: Progress, step: Step, describe: Describe): UpdateRun =
  ## Brings `apps` up to date in turn; `versions` holds what each has installed now.
  ##
  ## One app's failure is recorded, worded by `describe`, and the next one goes on.
  proc installed(appId: string): Option[string] = versions.getOrDefault(appId)

  proc update(app: App, found: var seq[string]): Release =
    result = ops.latest(app, cancel)
    if result.newerThan(installed(app.id)):
      let name = app.name
      ops.install(app, result, cancel,
        proc (message: string, done, total: int64) {.gcsafe.} =
          progress(name & " · " & message, done, total), found)

  for app in apps: result.listed.add app.id
  for app in apps:
    if cancel.isCancelled:
      result.cancelled = true
      break
    progress("Checking " & app.name & "…", 0, 0)
    var releases: OrderedTable[string, Release]
    var errors: OrderedTable[string, string]
    var found: seq[string]
    try:
      let release = ops.following(app, proc (current: App): Release = update(current, found))
      releases[app.id] = release
      if release.newerThan(installed(app.id)): result.updated.add app.id
      else: result.upToDate.add app.id
    except Cancelled:
      result.cancelled = true
      step(app.id, releases, errors)
      break
    except BuildChoiceRequired as error:
      result.buildChoices[app.id] = error
    except AppRunning:
      result.skippedRunning.add app.id
    except RateLimited, Unreachable:
      # The next apps would fail the same way: stop, and say so once.
      result.stopped = getCurrentExceptionMsg()
      step(app.id, releases, errors)
      break
    except CatchableError:
      errors[app.id] = describe(getCurrentException())
    for id, release in releases: result.releases[id] = release
    for id, text in errors: result.errors[id] = text
    if found.len > 0: result.warnings[app.id] = found[0]
    step(app.id, releases, errors)

proc runUpdateAll*(lib: Library, apps: openArray[App],
                   versions: Table[string, Option[string]], cancel: CancelToken,
                   progress: Progress, step: Step, describe: Describe): UpdateRun =
  ## `runUpdateAll` over the library's own operations.
  runUpdateAll(opsFor(lib), apps, versions, cancel, progress, step, describe)
