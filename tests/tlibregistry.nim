## Library core (lock, client construction) and registry (records, parse cache, orphans,
## ownership) tests split from tlibrary.nim.

import std/[json, monotimes, options, os, sequtils, sets, strutils, tables, times, unittest]
import appglider/core/[catalog, storage]
import appglider/github/versions
import appglider/install/[library, records]
import ./[fakegithub, helpers, libfixture]

var fake = startFake()

proc root(installed: Installed): string = parentDir(parentDir(installed.path))

proc readInWorker(job: (Library, ptr Channel[string])) {.thread.} =
  {.cast(gcsafe).}:
    try: job[1][].send(job[0].entries[app.id]["version"].getStr)
    except CatchableError: job[1][].send(getCurrentExceptionMsg())

proc recordsAt(path, version: string): OrderedTable[string, Installed] =
  result = initOrderedTable[string, Installed]()
  result[app.id] = Installed(path: path, version: some(version), managed: true)

type
  RegistryJob = object
    lib: Library
    path: string
    versions: ptr array[3, string]

proc readThrice(job: RegistryJob) {.thread.} =
  {.cast(gcsafe).}:
    for i in 0 ..< 3:
      job.versions[i] = job.lib.records[app.id].version.get("")

proc writeVersion(job: RegistryJob) {.thread.} =
  {.cast(gcsafe).}:
    job.lib.saveRecords(recordsAt(job.path, "2.0.0"))

suite "the library lock":
  setup:
    let e = newLibEnv(fake)
    let lib = e.lib
  teardown:
    e.close()

  test "the lock waits briefly, then reports another launcher":
    let other = e.reopened()
    var report: Channel[string]
    report.open()
    defer: report.close()
    var worker, holder: Thread[(Library, ptr Channel[string])]
    libLocked(lib):
      createThread(worker, proc (job: (Library, ptr Channel[string])) {.thread.} =
        {.cast(gcsafe).}:
          try:
            libLockedFor(job[0], 0.1):
              job[1][].send("locked")
          except ValueError:
            job[1][].send(getCurrentExceptionMsg()), (other, addr report))
      joinThread(worker)
      check "Another launcher" in report.reported()
    createThread(holder, proc (job: (Library, ptr Channel[string])) {.thread.} =
      {.cast(gcsafe).}:
        libLocked(job[0]):
          job[1][].send("held")
          sleep(50), (lib, addr report))
    var holderJoined = false
    defer:  # runs before the channel closes, even when a step below raises
      if not holderJoined: joinThread(holder)
    check report.reported(5.0) == "held"
    libLockedFor(lib, 3.0):
      discard
    joinThread(holder)
    holderJoined = true

  test "taking the lock again in one thread fails at once":
    let other = e.reopened()
    libLocked(lib):
      let started = getMonoTime()
      expect LibraryLockHeld:
        libLocked(other):
          discard
      check getMonoTime() - started < initDuration(seconds = 1)
    libLocked(lib):  # released normally afterwards
      discard


suite "library construction and client":
  test "lazy client is created on demand over cacheDir and freed cleanly":
    let e = newLibEnv(fake, stocked = false)
    defer: e.close()
    let lib = makeTestLibrary(e.root / "lazy")
    let first = lib.client()
    let second = lib.client()
    check first != nil
    check first == second
    free(lib)


suite "registry and ownership":
  setup:
    let e = newLibEnv(fake)
    let lib = e.lib
  teardown:
    e.close()

  test "unregistered AppImages are not part of the library":
    let outside = e.external / ("photocraft-1.2.0-linux-" & architecture() & ".AppImage")
    writeFile(outside, appimageBytes())
    createDir(lib.appsDir)
    let loose = lib.appsDir / extractFilename(outside)
    writeFile(loose, appimageBytes())
    check lib.scan().len == 0
    check readFile(outside) == appimageBytes()
    check readFile(loose) == appimageBytes()
    check not fileExists(lib.dataDir / "library.json")

  test "a legacy external link is ignored and does not block an own install":
    let location = e.external / "photocraft.AppImage"
    writeFile(location, appimageBytes("original external copy"))
    var records = initOrderedTable[string, Installed]()
    records[app.id] = Installed(path: location, managed: false)
    lib.saveRecords(records)
    check lib.scan().len == 0
    let installed = e.install("1.0.0")
    let again = e.reopened()
    check again.scan()[app.id].path == installed.path
    check again.scan()[app.id].managed
    check readFile(location) == appimageBytes("original external copy")
    discard lib.remove(app)
    check fileExists(location)
    check lib.scan().len == 0


  test "unrecognised entries are preserved until explicitly discarded":
    discard e.install("1.0.0")
    let state = lib.dataDir / "library.json"
    let entries = parseJson(readFile(state))
    let orphan = %*{"path": "/gone/Old.AppImage", "version": "2.0", "managed": true}
    entries["old-app"] = orphan
    atomicJson(state, entries)
    check toSeq(lib.records().keys) == @[app.id]
    check lib.orphans() == @[Orphan(appId: "old-app", path: "/gone/Old.AppImage",
                                    version: "2.0")]
    discard e.install("1.1.0")
    check parseJson(readFile(state))["old-app"] == orphan
    lib.discardOrphans(toHashSet(["unrelated"]))
    check lib.orphans().len == 1
    lib.discardOrphans(toHashSet(["old-app"]))
    check lib.orphans().len == 0
    check toSeq(parseJson(readFile(state)).keys) == @[app.id]
    check lib.records()[app.id].version == some("1.1.0")

  test "malformed entries still fail without rewriting the file":
    let state = lib.dataDir / "library.json"
    createDir(lib.dataDir)
    writeFile(state, """{"old-app": "not an object"}""")
    raisesWith(ValueError, "preserved"):
      discard lib.records()
    check readFile(state) == """{"old-app": "not an object"}"""

  test "corrupt state is preserved and blocks mutation":
    createDir(lib.dataDir)
    let state = lib.dataDir / "library.json"
    writeFile(state, "broken JSON")
    raisesWith(ValueError, "preserved"):
      discard e.install("1.0.0")
    check readFile(state) == "broken JSON"


  test "ownership and running checks protect installed files":
    let installed = e.install("1.0.0")
    lib.runningCheck = proc (path: string): bool = true
    raisesWith(ValueError, "Close"):
      discard lib.remove(app)
    lib.runningCheck = nil
    check fileExists(installed.path)
    writeFile(root(installed) / ".appglider", "not ours")
    raisesWith(ValueError, "not owned"):
      discard lib.remove(app)
    check fileExists(installed.path)


  test "a missing ownership marker gives a clear error and removes nothing":
    discard e.install("1.0.0")
    let installed = e.install("1.1.0")
    removeFile(root(installed) / ".appglider")
    let data = appimageBytes("new release")
    let release = releaseFor(app, "1.1.0", data)
    fake.serve(release, data)
    for action in 0 ..< 3:
      var message = ""
      try:
        case action
        of 0: discard lib.launch(app, installed)
        of 1: lib.rollback(app)
        else: discard lib.install(app, release, nil, noProgress)
      except ValueError: message = getCurrentExceptionMsg()
      check ("not owned" in message or "another application" in message)
    check fileExists(installed.path)


suite "previous copies":
  test "the kept copy is described by version and size or not at all":
    withTempRoot dir:
      let folder = dir / "1.0.0"
      createDir(folder)
      let kept = folder / "app.AppImage"
      writeFile(kept, repeat('x', 1234))
      let current = Installed(path: dir / "1.1.0" / "app.AppImage", version: some("1.1.0"),
                              managed: true, previous: kept, previousPrerelease: true)
      let described = previousCopy(some(current))
      check described.isSome
      check (described.get.path, described.get.version, described.get.size,
             described.get.prerelease) == (kept, "1.0.0", 1234'i64, true)
      check previousCopy(none(Installed)).isNone
      check previousCopy(some(Installed(path: current.path, version: some("1.1.0"),
                                        managed: true))).isNone
      check previousCopy(some(Installed(path: current.path, version: some("1.1.0"),
                                        managed: true, previous: folder))).isNone
      removeFile(kept)
      check previousCopy(some(current)).isNone


suite "parse cache":
  test "library.json is parsed again only when it changes":
    let e = newLibEnv(fake)
    defer: e.close()
    let lib = e.lib
    discard e.install("1.0.0")
    discard lib.records
    let before = lib.libraryParses
    let first = lib.entries
    check lib.records()[app.id].version == some("1.0.0")
    check lib.orphans.len == 0
    check lib.libraryParses == before
    # A caller's copy is its own.
    first[app.id]["version"] = %"9.9.9"
    first.delete(app.id)
    check lib.entries[app.id]["version"].getStr == "1.0.0"

    var records = lib.records
    records[app.id].version = some("1.0.1")
    lib.saveRecords(records)
    check lib.records()[app.id].version == some("1.0.1")
    check lib.libraryParses == before + 1

    # A change made by another process is noticed too.
    let path = lib.dataDir / "library.json"
    atomicJson(path, parseJson(readFile(path).replace("1.0.1", "1.0.2")))
    check lib.records()[app.id].version == some("1.0.2")
    check lib.libraryParses == before + 2

    var outcome: Channel[string]
    outcome.open()
    defer: outcome.close()
    var worker: Thread[(Library, ptr Channel[string])]
    createThread(worker, readInWorker, (lib, addr outcome))
    joinThread(worker)
    check outcome.reported() == "1.0.2"
    check lib.libraryParses == before + 3  # each thread keeps its own

  test "a damaged library.json raises on every call and is never kept":
    let e = newLibEnv(fake)
    defer: e.close()
    let lib = e.lib
    discard e.install("1.0.0")
    let path = lib.dataDir / "library.json"
    for text in ["{broken", "[]", "{}" & " ".repeat(1024 * 1024)]:
      discard lib.entries
      # Written like the app writes it (a new file renamed into place), so the change is
      # seen even where two writes land in the same timestamp tick.
      atomicBytes(path, text)
      for attempt in 1 .. 2:
        raisesWith(ValueError, "preserved"):
          discard lib.entries
        raisesWith(ValueError, "preserved"):
          discard lib.records
      check readFile(path) == text
      atomicBytes(path, "{}")


suite "the parsed registry kept by each thread":
  setup:
    let e = newLibEnv(fake)
    let lib = e.lib
    let registry = lib.dataDir / "library.json"
    let location = e.external / "photocraft.AppImage"
    lib.saveRecords(recordsAt(location, "1.0.0"))
  teardown:
    e.close()

  test "two libraries on one thread each read their own file":
    let other = stock(makeTestLibrary(e.root / "second"))
    defer: free(other)
    other.saveRecords(recordsAt(location, "9.0.0"))
    for _ in 0 ..< 2:
      check lib.records[app.id].version == some("1.0.0")
      check other.records[app.id].version == some("9.0.0")
    # Two names of one file have the same stamp: only the path tells the cache apart.
    let otherRegistry = other.dataDir / "library.json"
    removeFile(otherRegistry)
    createHardlink(registry, otherRegistry)
    discard lib.records
    let before = other.libraryParses
    check other.records[app.id].version == some("1.0.0")
    check other.libraryParses == before + 1

  test "a registry deleted from outside is not answered from the cache":
    check lib.records[app.id].version == some("1.0.0")
    let saved = readFile(registry)
    removeFile(registry)
    check lib.records.len == 0
    check lib.entries.len == 0
    writeFile(registry, saved.replace("1.0.0", "3.0.0"))
    check lib.records[app.id].version == some("3.0.0")

  test "a worker thread parses the registry once for repeated reads":
    check lib.records[app.id].version == some("1.0.0")
    let before = lib.libraryParses
    var versions: array[3, string]
    for round in 1 .. 2:  # a new thread starts with nothing kept
      var worker: Thread[RegistryJob]
      createThread(worker, readThrice, RegistryJob(lib: lib, versions: addr versions))
      joinThread(worker)
      check versions == ["1.0.0", "1.0.0", "1.0.0"]
      check lib.libraryParses == before + round
    check lib.records[app.id].version == some("1.0.0")
    check lib.libraryParses == before + 2  # this thread's copy outlived the workers

  test "a thread with a kept copy sees what another thread saved":
    check lib.records[app.id].version == some("1.0.0")
    let before = lib.libraryParses
    var worker: Thread[RegistryJob]
    createThread(worker, writeVersion, RegistryJob(lib: lib, path: location))
    joinThread(worker)
    let afterWrite = lib.libraryParses
    check afterWrite >= before
    check lib.records[app.id].version == some("2.0.0")
    check lib.libraryParses == afterWrite + 1


fake.stopFake()
