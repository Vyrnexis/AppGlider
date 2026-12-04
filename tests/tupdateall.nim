## Ported from tests/test_update_all.py (the rules for going on and stopping, with fake
## library operations), plus runs over a real library and the fake GitHub: an update of two
## apps, the build choice that is recorded, a held-back running app, GitHub's request limit and
## cancelling between apps.

import std/[json, options, os, sequtils, strutils, tables, unittest]
import appglider/core/[cancel, catalog]
import appglider/github/[assets, http]
import appglider/install/[library, updateall]
import ./[fakegithub, libfixture]

var fake = startFake()

proc example(name: string): App =
  App(id: name, repo: "example/" & name, name: name.capitalizeAscii)

let apps = ["one", "two", "three"].mapIt(example(it))

type Fail = ref object
  failures: Table[string, ref Exception]

proc fakeOps(failures: Fail): UpdateOps =
  ## Library operations that fail as told; every app has release 2.0.0 available.
  result.following = proc (item: App, run: proc (item: App): Release {.closure.}): Release =
    run(item)
  result.latest = proc (item: App, cancel: CancelToken): Release =
    releaseFor(item, "2.0.0", "payload")
  result.install = proc (item: App, release: Release, cancel: CancelToken, progress: Progress,
                         warnings: var seq[string]) =
    if item.id in failures.failures: raise failures.failures[item.id]

proc ignoreStep(id: string, releases: OrderedTable[string, Release],
                errors: OrderedTable[string, string]) = discard

proc describeText(error: ref Exception): string = error.msg

proc installedVersions(ids: openArray[string], version = "1.0.0"): Table[string, Option[string]] =
  for id in ids: result[id] = some(version)

proc runWith(failures: Table[string, ref Exception], token: CancelToken = nil
            ): (UpdateRun, seq[string]) =
  let holder = Fail(failures: failures)
  var steps: seq[string]
  let step = proc (id: string, releases: OrderedTable[string, Release],
                   errors: OrderedTable[string, string]) = steps.add id
  let run = runUpdateAll(fakeOps(holder), apps, installedVersions(["one", "two", "three"]),
                         token, noProgress, step, describeText)
  (run, steps)

suite "the rules for going on and stopping":
  test "a running or failing app does not stop the others":
    var failures: Table[string, ref Exception]
    let running = newException(AppRunning, "Close it.")
    running.appId = "one"
    failures["one"] = running
    failures["two"] = newException(OSError, "No")
    let (run, steps) = runWith(failures)
    check run.skippedRunning == @["one"]
    check toSeq(run.errors.pairs) == @[("two", "No")]
    check run.updated == @["three"]
    check steps == @["one", "two", "three"]

  test "an unreachable GitHub stops the run once":
    var failures: Table[string, ref Exception]
    failures["two"] = newUnreachable()
    let (run, steps) = runWith(failures)
    check run.stopped == unreachableText
    check run.updated == @["one"]
    check run.errors.len == 0
    check steps == @["one", "two"]

  test "a request limit stops the run once":
    var failures: Table[string, ref Exception]
    failures["one"] = newRateLimited("api.github.com", 1000.0, 940.0)
    let (run, steps) = runWith(failures)
    check "request limit" in run.stopped
    check run.updated.len == 0
    check steps == @["one"]

  test "cancelling before a turn leaves the rest alone":
    let token = newCancelToken()
    cancel(token)
    let (run, steps) = runWith(initTable[string, ref Exception](), token)
    free(token)
    check run.cancelled
    check run.updated.len == 0
    check steps.len == 0

  test "a cancel during an app's turn stops the run after telling the step":
    var failures: Table[string, ref Exception]
    failures["two"] = newException(Cancelled, "Operation cancelled.")
    let (run, steps) = runWith(failures)
    check run.cancelled
    check run.updated == @["one"]
    check steps == @["one", "two"]

  test "a build choice is recorded and the run goes on":
    var failures: Table[string, ref Exception]
    let choice = newException(BuildChoiceRequired, "Multiple AppImages match x86_64")
    choice.appId = "one"
    failures["one"] = choice
    let (run, steps) = runWith(failures)
    check "one" in run.buildChoices
    check run.updated == @["two", "three"]
    check steps == @["one", "two", "three"]

  test "an app that is up to date is not installed again":
    var installs: seq[string]
    var ops = fakeOps(Fail())
    ops.install = proc (item: App, release: Release, cancel: CancelToken, progress: Progress,
                        warnings: var seq[string]) = installs.add item.id
    let run = runUpdateAll(ops, apps, installedVersions(["one", "two", "three"], "2.0.0"),
                           nil, noProgress, ignoreStep, describeText)
    check installs.len == 0
    check run.updated.len == 0
    check run.upToDate == @["one", "two", "three"]
    check toSeq(run.releases.keys) == @["one", "two", "three"]

  test "only an app with nothing newer is recorded as up to date":
    var failures: Table[string, ref Exception]
    failures["two"] = newException(OSError, "No")
    var versions = installedVersions(["one", "two", "three"])
    versions["three"] = some("2.0.0")
    let run = runUpdateAll(fakeOps(Fail(failures: failures)), apps, versions, nil,
                           noProgress, ignoreStep, describeText)
    check run.updated == @["one"]
    check run.upToDate == @["three"]
    check run.listed == @["one", "two", "three"]

  test "an after-install warning is kept for the app":
    var ops = fakeOps(Fail())
    ops.install = proc (item: App, release: Release, cancel: CancelToken, progress: Progress,
                        warnings: var seq[string]) =
      if item.id == "two": warnings.add "The after-install command failed for Two: exit code 3."
    let run = runUpdateAll(ops, apps, installedVersions(["one", "two", "three"]), nil,
                           noProgress, ignoreStep, describeText)
    check toSeq(run.warnings.pairs) == @[("two", "The after-install command failed for Two: exit code 3.")]

suite "over a real library":
  setup:
    let e = newLibEnv(fake)
    let lib = e.lib
    let second = starter[1]  # VectorCraft
    let steps = new(seq[string])
    var messages: seq[string]
    proc run(items: seq[App], versions: Table[string, Option[string]],
             token: CancelToken = nil): UpdateRun =
      let progress = proc (message: string, done, total: int64) {.gcsafe.} =
        {.cast(gcsafe).}: messages.add message
      let step = proc (id: string, releases: OrderedTable[string, Release],
                       errors: OrderedTable[string, string]) = steps[].add id
      runUpdateAll(lib, items, versions, token, progress, step, describeText)
    proc offer(target: App, version: string): string =
      ## Makes `version` the latest release of `target`; returns what it downloads.
      let data = appimageBytes(target.id & version)
      let release = releaseFor(target, version, data)
      fake.serve(release, data)
      fake.routeLatest(target, release)
      data
  teardown:
    e.close()

  test "two apps are brought up to date in turn":
    let firstOld = e.install("1.0.0")
    discard e.install("1.0.0", target = second)
    let newFirst = offer(app, "1.1.0")
    discard offer(second, "1.1.0")
    let result = run(@[app, second], {app.id: some("1.0.0"), second.id: some("1.0.0")}.toTable)
    check result.updated == @[app.id, second.id]
    check result.errors.len == 0
    check steps[] == @[app.id, second.id]
    check lib.scan()[app.id].version == some("1.1.0")
    check lib.scan()[second.id].version == some("1.1.0")
    check readFile(lib.scan()[app.id].path) == newFirst
    check lib.scan()[app.id].previous == firstOld.path
    check "Checking PhotoCraft…" in messages
    check messages.anyIt(it.startsWith("PhotoCraft · "))

  test "a running portable app is skipped and the others continue":
    let installed = e.install("1.0.0")
    discard e.install("1.0.0", target = second)
    writeFile(installed.path & ".home", "")  # a file is not a portable folder
    createDir(installed.path & ".config")
    discard offer(app, "1.1.0")
    discard offer(second, "1.1.0")
    lib.runningCheck = proc (path: string): bool = path == installed.path
    let result = run(@[app, second], {app.id: some("1.0.0"), second.id: some("1.0.0")}.toTable)
    check result.skippedRunning == @[app.id]
    check result.updated == @[second.id]
    check lib.scan()[app.id].version == some("1.0.0")

  test "a request limit from GitHub stops the run":
    discard e.install("1.0.0")
    fake.route("api.github.com/repos/" & app.repo & "/releases/latest",
               reply(429, "", [("Retry-After", "600")]))
    fake.route("github.com/" & app.repo & "/releases", reply(429, "", [("Retry-After", "600")]))
    let result = run(@[app, second], {app.id: some("1.0.0"), second.id: some("1.0.0")}.toTable)
    check result.stopped.startsWith("GitHub's request limit was reached.")
    check steps[] == @[app.id]
    check lib.scan()[app.id].version == some("1.0.0")

  test "cancelling before the run installs nothing":
    discard e.install("1.0.0")
    discard offer(app, "1.1.0")
    let token = newCancelToken()
    cancel(token)
    let result = run(@[app], {app.id: some("1.0.0")}.toTable, token)
    free(token)
    check result.cancelled
    check lib.scan()[app.id].version == some("1.0.0")

fake.stopFake()
