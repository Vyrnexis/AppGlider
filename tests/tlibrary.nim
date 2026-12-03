## Ported from the non-GUI cases of tests/test_library.py, tests/test_prereleases.py and
## tests/test_builds.py (library parts), tests/test_catalog_import.py, tests/test_icons.py
## and tests/test_repositories.py (library parts), tests/test_launch_options.py (library
## parts) and the cases other test files deferred here (see tshortcuts.nim's header). Moves
## are in tmoves.nim, Update all in tupdateall.nim.
##
## Python patched `http.request`, `running`, `Popen`, `shutil.disk_usage`, `Path.rename`,
## `Path.unlink` and `os.replace`. Here the downloads come from the fake GitHub, and the
## library has test hooks: `runningCheck`, `spawn`, `freeSpaceOf`, `nixosMarker`, `binfmtDir`
## and `testHook`, which is called at "save", "preference", "rename", "unlink", "hash",
## "hashed" and "download" and fails the step by raising an `OSError`.
##
## Not ported here, with the reason:
## - Cases that need `install/manual` or `install/place` (add_file, replace_file, remove_file_app,
##   describe_appimage, place_appimage, the manual-folder names): test_install_fixes.py
##   DescribeTests, FolderNameTests, AddFileCommitTests, ForgetAndRollbackTests, StageNameTests,
##   and the manual parts of test_library.py (waiting for manual.nim).
## - SelfUpdateRecordTests (install/selfupdate), appimagelauncher_folder (tappimage), the
##   ReleaseTests and RunningTests classes (tassets, tprocesses), the launcher, autostart and
##   refresh cases (tshortcuts), `failed_download_does_not_trust_an_incomplete_file` (tdownload).
## - The force-close variants for Python's missing pidfd (`PYTHON_PIDFD`, ENOSYS): Nim has
##   no such split; processes.nim's own tests cover the pidfd fallback.
## - `failed_shortcut_write_preserves_the_previous_entry` patched `os.replace` (see tshortcuts).

import std/[algorithm, json, monotimes, options, os, osproc, posix, sequtils, sets, streams, strtabs,
            strutils, tables, times, typedthreads, unittest]
import appglider/core/[cancel, catalog, catalogfile, storage]
import appglider/github/[assets, versions]
import appglider/core/shlex
import appglider/install/[appimage, desktopentry, hooks, launchoptions, library, processes, records,
                          shortcuts]
import ./[fakegithub, helpers, libfixture]

var fake = startFake()

proc same(a, b: Installed): bool =
  ## Equal in every field the library keeps (not the raw JSON).
  (a.path, a.version, a.managed, a.previous, a.prerelease, a.previousPrerelease,
   a.previousVersion, a.retired) ==
    (b.path, b.version, b.managed, b.previous, b.prerelease, b.previousPrerelease,
     b.previousVersion, b.retired)

template raisesWith(exc: typedesc, part: string, body: untyped) =
  var raised = false
  try:
    body
  except exc as err:
    raised = true
    check part in err.msg
  check raised

proc reported(channel: var Channel[string], seconds = 0.0): string =
  ## What a worker thread of a test sent next, waiting up to `seconds`; "" if nothing came.
  let deadline = getMonoTime() + initDuration(nanoseconds = int64(seconds * 1e9))
  while true:
    let (available, text) = channel.tryRecv()
    if available: return text
    if getMonoTime() >= deadline: return ""
    sleep(5)

proc write(path, text: string) =
  createDir(parentDir(path))
  writeFile(path, text)

proc root(installed: Installed): string = parentDir(parentDir(installed.path))

proc portable(path, content: string): (string, string) =
  ## An AppImage's portable-mode folders, each holding a settings file.
  let folders = (path & ".home", path & ".config")
  for folder in [folders[0], folders[1]]:
    createDir(folder / "app")
    writeFile(folder / "app" / "settings.json", content)
    writeFile(folder / ".hidden", content)
  folders

proc listed(folder, glob: string): seq[string] =
  ## The names in `folder` starting with `glob` (a prefix, as in `.download-`).
  if dirExists(folder):
    for _, path in walkDir(folder, relative = true):
      if path.startsWith(glob): result.add path

proc ageBy(path: string, seconds: int) =
  setLastModificationTime(path, getTime() - initDuration(seconds = seconds))

proc script(dir, name, body: string): string =
  result = dir / name
  writeFile(result, "#!/bin/sh\n" & body)
  setFilePermissions(result, {fpUserRead, fpUserWrite, fpUserExec})

proc failWith(lib: Library, event, message: string, only = "") =
  ## Makes the step `event` fail with an `OSError` (for a path containing `only`, if given).
  lib.testHook = proc (name, path: string) =
    if name == event and (only.len == 0 or only in path): raise newException(OSError, message)

proc start(appimage: string, stubborn = false): Process =
  ## A real process that looks started from `appimage`; a stubborn one ignores SIGTERM.
  let env = newStringTable(modeCaseSensitive)
  for k, v in envPairs(): env[k] = v
  env["APPIMAGE"] = appimage
  let command = (if stubborn: "trap '' TERM; " else: "") & "echo ready; exec sleep 60"
  result = startProcess("/bin/sh", args = ["-c", command], env = env, options = {})
  doAssert result.outputStream.readLine() == "ready"

suite "preferences and the registry":
  setup:
    let e = newLibEnv(fake)
    let lib = e.lib
  teardown:
    e.close()

  test "an update hold is lazy, round trips and is cleared on uninstall":
    let path = lib.dataDir / "update-holds.json"
    lib.setUpdateHold(app.id, false)
    check not fileExists(path)
    raisesWith(ValueError, "installed by AppGlider"):
      lib.setUpdateHold(app.id, true)  # not installed
    discard e.install("1.0.0")
    lib.setUpdateHold(app.id, true)
    check parseJson(readFile(path)) == %*{app.id: true}
    check lib.apps[0].holdUpdates
    lib.setUpdateHold(app.id, false)
    check not lib.apps[0].holdUpdates
    lib.setUpdateHold(app.id, true)
    discard lib.remove(app)
    check not lib.apps[0].holdUpdates
    check parseJson(readFile(path)) == newJObject()

  test "unmanaged installs cannot be held":
    let location = e.external / "photocraft.AppImage"
    writeFile(location, appimageBytes())
    var records = initOrderedTable[string, Installed]()
    records[app.id] = Installed(path: location, managed: false)
    lib.saveRecords(records)
    raisesWith(ValueError, "installed by AppGlider"):
      lib.setUpdateHold(app.id, true)
    lib.setUpdateHold(app.id, false)

  test "corrupt update holds are preserved and block changes":
    discard e.install("1.0.0")
    let path = lib.dataDir / "update-holds.json"
    for text in ["{broken", """{"x": 1}"""]:
      writeFile(path, text)
      raisesWith(ValueError, "preserved"):
        lib.setUpdateHold(app.id, true)
      raisesWith(ValueError, "preserved"):
        lib.setReleasePreference(app.id, true)
      check readFile(path) == text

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

  test "invalid or wrong-architecture AppImages are rejected":
    let location = e.root / "bad.AppImage"
    let good = appimageBytes()
    const NotType2 = "not a type 2 AppImage"
    for (content, reason) in [("not an appimage", NotType2),
                              (good[0 ..< 18] & "\xff\xff", "different CPU architecture"),
                              (good[0 ..< 4] & "\x01\x01" & good[6 .. ^1], NotType2),
                              (good[0 ..< 5] & "\x00" & good[6 .. ^1], NotType2)]:
      writeFile(location, content)
      raisesWith(ValueError, reason):
        checkAppImage(location)
    check not fileExists(e.root / "data" / "library.json")

  test "an unlabelled AppImage with the wrong CPU cannot replace the installed version":
    let current = e.install("1.0.0")
    let records = readFile(lib.dataDir / "library.json")
    var content = appimageBytes()
    content[18] = if architecture() == "x86_64": '\xb7' else: '\x3e'
    let name = "Desktop.AppImage"
    let release = selectRelease(app, %*{
      "tag_name": "v1.1.0",
      "assets": [{"name": name,
                  "browser_download_url": "https://github.com/" & app.repo &
                                          "/releases/download/v1.1.0/" & name,
                  "size": content.len, "digest": "sha256:" & sha256Hex(content)}]},
      architecture())
    fake.serve(release, content)
    raisesWith(ValueError, "different CPU architecture"):
      discard lib.install(app, release, nil, noProgress)
    check readFile(lib.dataDir / "library.json") == records
    check lib.scan()[app.id].path == current.path
    check not fileExists(root(current) / "1.1.0" / name)

  test "install, update, rollback, forward and remove keep the user's files":
    let first = e.install("1.0.0")
    let second = e.install("1.1.0")
    check second.previous == first.path
    check fileExists(first.path)
    check access(second.path.cstring, X_OK) == 0
    lib.rollback(app)
    check lib.scan()[app.id].path == first.path
    # Updating after a rollback should reuse the already verified version, not overwrite it.
    let restored = e.install("1.1.0")
    check restored.path == second.path
    let note = parentDir(second.path) / "user-note.txt"
    writeFile(note, "keep me")
    let document = e.root / "drawing.psd"
    writeFile(document, "my document")
    discard lib.remove(app)
    check app.id notin lib.scan()
    check not fileExists(first.path)
    check not fileExists(second.path)
    check readFile(note) == "keep me"
    check readFile(document) == "my document"

  test "reinstalling when the active file is missing keeps the previous copy":
    lib.setReleasePreference(app.id, true)
    let beta = appimageBytes("1.0.0-beta.1")
    let betaRelease = releaseFor(app, "1.0.0-beta.1", beta, prerelease = true)
    fake.serve(betaRelease, beta)
    let first = lib.install(app, betaRelease, nil, noProgress)
    let second = e.install("1.1.0")
    removeFile(second.path)
    let same = e.install("1.1.0")
    check fileExists(first.path)
    check (same.previous, same.previousPrerelease) == (first.path, true)
    removeFile(same.path)
    let third = e.install("1.2.0")
    check fileExists(first.path)
    check (third.previous, third.previousPrerelease) == (first.path, true)
    let kept = previousCopy(some(lib.records()[app.id]))
    check kept.isSome
    check (kept.get.path, kept.get.version, kept.get.prerelease) ==
      (first.path, "1.0.0-beta.1", true)
    lib.rollback(app)
    let restored = lib.scan()[app.id]
    check (restored.path, restored.version.get, restored.prerelease) ==
      (first.path, "1.0.0-beta.1", true)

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

  test "the catalog is cached but picks up edits and keeps reporting corruption":
    check lib.apps == lib.apps
    let repositories = lib.dataDir / "repositories.json"
    atomicJson(repositories, %*[{"repo": "owner/example-app", "name": "Example"}])
    check lib.apps[^1].repo == "owner/example-app"
    writeFile(repositories, "{broken")
    for _ in 0 ..< 2:
      raisesWith(ValueError, "Cannot read"):
        discard lib.apps
    atomicJson(repositories, newJArray())
    check lib.apps.len == 0
    atomicJson(repositories, %*[{"repo": app.repo, "name": app.name}])
    check lib.apps[0].repo == app.repo
    lib.setReleasePreference(app.id, true)
    check lib.apps[0].includePrereleases

  test "finished processes are reaped":
    let done = startProcess("/bin/sh", args = ["-c", "exit 0"], options = {})
    let doneId = processID(done)
    discard done.waitForExit()
    let lingering = startProcess("/bin/sh", args = ["-c", "exec sleep 30"], options = {})
    defer:
      lingering.kill()
      discard lingering.waitForExit()
    lib.trackProcess("done", doneId)
    lib.trackProcess("running", processID(lingering))
    lib.reapProcesses()
    check lib.launchedApps() == @["running"]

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

suite "install and activation":
  setup:
    let e = newLibEnv(fake)
    let lib = e.lib
  teardown:
    e.close()

  test "portable folders follow updates and roll back":
    let first = e.install("1.0.0")
    discard portable(first.path, "mine")
    let second = e.install("1.1.0")
    for suffix in PortableSuffixes:
      let moved = second.path & suffix
      check readFile(moved / "app/settings.json") == "mine"
      check readFile(moved / ".hidden") == "mine"
      check not dirExists(first.path & suffix)
    writeFile(second.path & ".config" / "app/settings.json", "changed")
    lib.rollback(app)
    check readFile(first.path & ".config" / "app/settings.json") == "changed"  # not a stale copy
    discard e.install("1.1.0")
    let forward = second.path & ".config" / "app/settings.json"
    check readFile(forward) == "changed"
    # Uninstalling removes the AppImages but never the user's data.
    discard lib.remove(app)
    check not fileExists(second.path)
    check readFile(forward) == "changed"

  test "portable folders are never overwritten, and apps without them are unaffected":
    let first = e.install("1.0.0")
    let second = e.install("1.1.0")  # nothing portable: a plain update as before
    check listed(parentDir(second.path), "") == @[extractFilename(second.path)]
    lib.rollback(app)
    discard portable(first.path, "old")
    discard portable(second.path, "existing")
    discard e.install("1.1.0")
    for (path, content) in [(first.path, "old"), (second.path, "existing")]:
      check readFile(path & ".home" / "app/settings.json") == content

  test "a running portable app is not downloaded for or moved":
    let first = e.install("1.0.0")
    let (home, _) = portable(first.path, "mine")
    let data = appimageBytes("1.1.0")
    let release = releaseFor(app, "1.1.0", data)
    fake.serve(release, data)
    lib.runningCheck = proc (path: string): bool = true
    let before = fake.requests().len
    raisesWith(ValueError, "first: its portable data"):
      discard lib.install(app, release, nil, noProgress)
    check fake.requests().len == before
    check lib.scan()[app.id].path == first.path
    check dirExists(home)
    # Without portable folders, a running app updates as before.
    removeDir(home)
    removeDir(first.path & ".config")
    check e.install("1.1.0").version == some("1.1.0")

  test "a running previous copy stays tracked until closed":
    let first = e.install("1.0.0")
    let second = e.install("1.1.0")
    lib.runningCheck = proc (path: string): bool = path == first.path
    let third = e.install("1.2.0")
    check fileExists(first.path)
    check third.retired == @[first.path]
    check lib.records()[app.id].retired == @[first.path]
    var blocked = ""
    try: discard lib.remove(app)
    except AppRunning as error: blocked = error.appId
    check blocked == app.id
    lib.runningCheck = nil
    let fourth = e.install("1.3.0")
    check not fileExists(first.path)
    check not fileExists(second.path)
    check fourth.retired.len == 0
    check lib.records()[app.id].retired.len == 0
    # Also verify uninstall cleans up a retired copy once it has exited.
    let fifth = e.install("1.4.0")
    lib.runningCheck = proc (path: string): bool = path == fourth.path
    discard e.install("1.5.0")
    check fileExists(fourth.path)
    lib.runningCheck = nil
    discard lib.remove(app)
    check not fileExists(fourth.path)
    check not fileExists(fifth.path)
    check not dirExists(lib.appsDir / app.id)

  test "uninstall says where portable data was kept":
    let installed = e.install("1.0.0")
    let home = installed.path & ".home"
    createDir(home)
    lib.runningCheck = proc (path: string): bool = false
    check lib.remove(app) == "Its portable data was kept in " & parentDir(installed.path) & "."
    check dirExists(home)
    removeDir(home)
    discard e.install("1.0.0")
    check lib.remove(app) == ""

  test "a failed save puts the portable folders back":
    let first = e.install("1.0.0")
    let (home, config) = portable(first.path, "mine")
    let data = appimageBytes("1.1.0")
    let release = releaseFor(app, "1.1.0", data)
    fake.serve(release, data)
    lib.failWith("save", "disk full")
    raisesWith(OSError, "disk full"):
      discard lib.install(app, release, nil, noProgress)
    lib.testHook = nil
    check readFile(home / "app/settings.json") == "mine"
    check dirExists(config)
    discard e.install("1.1.0")
    lib.failWith("save", "disk full")
    raisesWith(OSError, "disk full"):
      lib.rollback(app)
    lib.testHook = nil
    let second = lib.scan()[app.id].path
    check dirExists(second & ".home")
    check not dirExists(home)

  test "a bad checksum and cancellation keep the current installation":
    let first = e.install("1.0.0")
    let data = appimageBytes("new release")
    let release = releaseFor(app, "1.1.0", data)
    for cancelled in [false, true]:
      fake.serve(release, repeat('x', data.len))
      let token = newCancelToken()
      if cancelled: cancel(token)
      if cancelled:
        raisesWith(Cancelled, "cancelled"):
          discard lib.install(app, release, token, noProgress)
      else:
        raisesWith(ValueError, "did not match the checksum"):
          discard lib.install(app, release, token, noProgress)
      free(token)
      check lib.scan()[app.id].path == first.path
      check fileExists(first.path)
      check listed(root(first), ".download-").len == 0

  test "a state write failure keeps the old active version":
    let first = e.install("1.0.0")
    let data = appimageBytes("new release")
    let release = releaseFor(app, "1.1.0", data)
    fake.serve(release, data)
    lib.failWith("save", "disk full")
    raisesWith(OSError, "disk full"):
      discard lib.install(app, release, nil, noProgress)
    lib.testHook = nil
    check lib.scan()[app.id].path == first.path
    check fileExists(first.path)

  test "a failed uninstall restores both versions and the shortcut":
    let first = e.install("1.0.0")
    let second = e.install("1.1.0")
    let state = lib.dataDir / "library.json"
    let shortcut = lib.desktopDir / ("appglider-" & app.id & ".desktop")
    var originals: seq[(string, string)]
    for path in [first.path, second.path, state, shortcut]: originals.add (path, readFile(path))
    for failure in ["save", "rename"]:
      let reason = if failure == "save": "disk full" else: "cannot stage previous version"
      if failure == "save": lib.failWith("save", reason)
      else: lib.failWith("rename", reason, only = first.path)
      raisesWith(OSError, reason):
        discard lib.remove(app)
      lib.testHook = nil
      for (path, contents) in originals: check readFile(path) == contents
      check same(lib.scan()[app.id], second)
      check toSeq(walkDirRec(lib.appsDir)).allIt(not extractFilename(it).startsWith(".uninstall-"))

  test "an uninstall preserves recovery files if restoration or cleanup fails":
    let installed = e.install("1.0.0")
    let contents = readFile(installed.path)
    let state = lib.dataDir / "library.json"
    let originalState = readFile(state)
    lib.testHook = proc (event, path: string) =
      if event == "save": raise newException(OSError, "disk full")
      if event == "rename" and extractFilename(path).startsWith(".uninstall-"):
        raise newException(OSError, "cannot restore")
    var message = ""
    try: discard lib.remove(app)
    except OSError: message = getCurrentExceptionMsg()
    lib.testHook = nil
    check "Restore these preserved AppImages manually" in message
    let recoveries = listed(parentDir(installed.path), ".uninstall-")
    check recoveries.len == 1
    let recovery = parentDir(installed.path) / recoveries[0]
    check recovery in message
    check readFile(recovery) == contents
    check readFile(state) == originalState
    moveFile(recovery, installed.path)
    lib.testHook = proc (event, path: string) =
      if event == "unlink" and extractFilename(path).startsWith(".uninstall-"):
        raise newException(OSError, "cannot delete")
    message = ""
    try: discard lib.remove(app)
    except OSError: message = getCurrentExceptionMsg()
    lib.testHook = nil
    check "was uninstalled, but cleanup failed" in message
    let left = listed(parentDir(installed.path), ".uninstall-")
    check left.len == 1
    check parentDir(installed.path) / left[0] in message
    check readFile(parentDir(installed.path) / left[0]) == contents
    check app.id notin lib.records()
    check not fileExists(lib.desktopDir / ("appglider-" & app.id & ".desktop"))

  test "actions blocked by a running app name it":
    discard e.install("1.0.0")
    lib.runningCheck = proc (path: string): bool = true
    var blocked = ""
    try: discard lib.remove(app)
    except AppRunning as error: blocked = error.appId
    check blocked == app.id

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

  test "install refuses an unowned folder and a directory symlink":
    let appDir = lib.appsDir / app.id
    createDir(appDir)
    let sentinel = appDir / "user-file"
    writeFile(sentinel, "keep")
    raisesWith(ValueError, "belongs to another application"):
      discard e.install("1.0.0")
    check readFile(sentinel) == "keep"
    removeFile(sentinel)
    removeDir(appDir)
    let elsewhere = e.root / "elsewhere"
    createDir(elsewhere)
    writeFile(elsewhere / ".appglider", marker(app))
    createSymlink(elsewhere, appDir)
    raisesWith(ValueError, "symbolic"):
      discard e.install("1.0.0")
    check not dirExists(elsewhere / "1.0.0")

  test "install refuses a name the library could not manage later":
    let data = appimageBytes()
    var release = releaseFor(app, "1.0.0", data)
    release.name = ".AppImage"
    fake.serve(release, data)
    let before = fake.requests().len
    raisesWith(ValueError, "unsafe filename"):
      discard lib.install(app, release, nil, noProgress)
    check fake.requests().len == before
    check lib.records().len == 0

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

  test "a cancelled install leaves no empty version folder":
    let first = e.install("1.0.0")
    let data = appimageBytes("new release")
    let release = releaseFor(app, "1.1.0", data)
    fake.serve(release, data)
    let token = newCancelToken()
    cancel(token)
    expect Cancelled:
      discard lib.install(app, release, token, noProgress)
    free(token)
    check not dirExists(root(first) / "1.1.0")
    check fileExists(first.path)

  test "stale download files are cleaned but recent ones and others stay":
    let first = e.install("1.0.0")
    let folder = root(first)
    let (stale, recent, other) = (folder / ".download-old", folder / ".download-new",
                                  folder / "notes.txt")
    for path in [stale, recent, other]: writeFile(path, "x")
    ageBy(stale, 48 * 60 * 60)
    discard e.install("1.1.0")
    check not fileExists(stale)
    check fileExists(recent)
    check fileExists(other)

  test "install needs free space for the download":
    let data = appimageBytes()
    let release = releaseFor(app, "1.0.0", data)
    fake.serve(release, data)
    lib.freeSpaceOf = proc (path: string): int64 = 1024
    let before = fake.requests().len
    raisesWith(ValueError, "not enough free disk space"):
      discard lib.install(app, release, nil, noProgress)
    check fake.requests().len == before
    check app.id notin lib.records()

  test "other changes succeed while a download is in progress":
    let data = appimageBytes("slow")
    let release = releaseFor(app, "1.0.0", data)
    fake.serve(release, data, delayMs = 600)
    var outcome: Channel[string]
    outcome.open()
    defer: outcome.close()
    var worker: Thread[(Library, App, Release, ptr Channel[string])]
    createThread(worker, proc (job: (Library, App, Release, ptr Channel[string])) {.thread.} =
      {.cast(gcsafe).}:
        try:
          let installed = job[0].install(job[1], job[2], nil, noProgress)
          job[3][].send("installed " & installed.version.get)
        except CatchableError:
          job[3][].send("error " & getCurrentExceptionMsg()), (lib, app, release, addr outcome))
    var joined = false
    defer:  # runs before the channel closes, even when a step below raises
      if not joined: joinThread(worker)
    let deadline = getMonoTime() + initDuration(seconds = 5)
    while fake.requests().len == 0 and getMonoTime() < deadline: sleep(10)
    check fake.requests().len > 0
    lib.setReleasePreference(app.id, true)
    lib.setBuildVariant(app.id, "")
    joinThread(worker)
    joined = true
    check outcome.reported() == "installed 1.0.0"
    check lib.scan()[app.id].version == some("1.0.0")

  test "an install aborts if the library changed during the download":
    let first = e.install("1.0.0")
    let data = appimageBytes("new release")
    let release = releaseFor(app, "1.1.0", data)
    fake.serve(release, data)
    let otherData = appimageBytes("other")
    let other = releaseFor(app, "1.0.5", otherData)
    fake.serve(other, otherData)
    var interfered = false
    lib.testHook = proc (event, path: string) =
      if event == "download" and not interfered:
        interfered = true
        # Another launcher activates a different version mid-download.
        let hook = lib.testHook
        lib.testHook = nil
        discard lib.install(app, other, nil, noProgress)
        lib.testHook = hook
    raisesWith(ValueError, "library changed"):
      discard lib.install(app, release, nil, noProgress)
    lib.testHook = nil
    check lib.scan()[app.id].version == some("1.0.5")
    check dirExists(parentDir(first.path))
    check not dirExists(root(first) / "1.1.0")
    check listed(root(first), ".download-").len == 0

  test "existing files are hashed outside the lock and rechecked cheaply":
    discard e.install("1.0.0")
    let second = e.install("1.1.0")
    lib.rollback(app)
    var held: seq[bool]
    let other = e.reopened()
    lib.testHook = proc (event, path: string) =
      if event == "hash":
        try:
          libLockedFor(other, 0.0):
            held.add false
        except ValueError:
          held.add true
    let again = e.install("1.1.0")  # the kept copy is hashed, then reused
    lib.testHook = nil
    check again.path == second.path
    check held == @[false]

  test "an existing file with another checksum is kept":
    discard e.install("1.0.0")
    let second = e.install("1.1.0")
    lib.rollback(app)
    writeFile(second.path, appimageBytes("tampered"))
    raisesWith(ValueError, "different checksum; it was kept"):
      discard e.install("1.1.0")
    check readFile(second.path) == appimageBytes("tampered")

  test "an existing file changed after hashing is not activated":
    let first = e.install("1.0.0")
    let second = e.install("1.1.0")
    lib.rollback(app)
    lib.testHook = proc (event, path: string) =
      if event == "hashed":  # changed between the hash and activation
        setLastModificationTime(path, fromUnix(1))
    raisesWith(ValueError, "existing version changed"):
      discard e.install("1.1.0")
    lib.testHook = nil
    check lib.scan()[app.id].path == first.path
    check fileExists(second.path)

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

type Launched = ref object
  commands: seq[seq[string]]
  environments: seq[seq[(string, string)]]
  folders: seq[string]

proc recordLaunches(lib: Library): Launched =
  ## Replaces the process start by a recorder; the app is then "running" with pid 0.
  result = Launched()
  let launched = result
  lib.spawn = proc (command: seq[string], environment: seq[(string, string)], cwd,
                    logPath: string): int =
    launched.commands.add command
    launched.environments.add environment
    launched.folders.add cwd
    0

proc envValue(pairs: seq[(string, string)], name: string): Option[string] =
  for (key, value) in pairs:
    if key == name: return some(value)

suite "launch":
  setup:
    let e = newLibEnv(fake)
    let lib = e.lib
  teardown:
    e.close()

  test "launch uses the exact argv and clears the bundled environment":
    let installed = e.install("1.0.0")
    let launches = lib.recordLaunches()
    withEnv("APPIMAGE", "/launcher.AppImage"):
      withEnv("QT_PLUGIN_PATH", "/launcher/qt"):
        withEnv("APPDIR", "/launcher"):
          withEnv("SSL_CERT_FILE", "/launcher/certifi/cacert.pem"):
            withEnv("SSL_CERT_DIR", "/etc/ssl/certs"):
              discard lib.launch(app, installed)
    check launches.commands == @[@[installed.path]]
    check launches.folders == @[parentDir(installed.path)]
    let environment = launches.environments[0]
    check environment.envValue("APPIMAGE").isNone
    check environment.envValue("QT_PLUGIN_PATH").isNone
    check environment.envValue("SSL_CERT_FILE").isNone
    check environment.envValue("SSL_CERT_DIR") == some("/etc/ssl/certs")

  test "launch options add arguments and variables":
    let installed = e.install("1.0.0")
    lib.setLaunchOptions(app.id, LaunchOptions(arguments: @["--flag"],
                                               environment: @[("THEME", "dark")]))
    let launches = lib.recordLaunches()
    discard lib.launch(app, installed)
    check launches.commands == @[@[installed.path, "--flag"]]
    check launches.environments[0].envValue("THEME") == some("dark")

  test "launch refuses a legacy external link":
    let path = e.external / "photocraft.AppImage"
    writeFile(path, appimageBytes())
    raisesWith(ValueError, "Only apps installed"):
      discard lib.launch(app, Installed(path: path, managed: false))

  test "launching again while it runs is refused":
    let installed = e.install("1.0.0")
    discard lib.recordLaunches()
    discard lib.launch(app, installed)
    raisesWith(ValueError, "is already running from this launcher."):
      discard lib.launch(app, installed)

  test "NixOS without AppImage support explains the setting instead of failing":
    let installed = e.install("1.0.0")
    let nixos = e.root / "nixos"
    let (marker, binfmt) = (nixos / "NIXOS", nixos / "binfmt_misc")
    createDir(binfmt)
    writeFile(marker, "")
    writeFile(binfmt / "status", "enabled\n")
    writeFile(binfmt / "register", "")
    writeFile(binfmt / "DOSWin", "enabled\ninterpreter /usr/bin/wine\nmagic 4d5a\n")
    lib.nixosMarker = marker
    lib.binfmtDir = binfmt
    let launches = lib.recordLaunches()
    proc launch() =
      lib.forgetProcess(app.id)
      discard lib.launch(app, installed)
    withEnv([("NIX_LD", none(string))]):
      var message = ""
      try: launch()
      except ValueError: message = getCurrentExceptionMsg()
      check "programs.appimage.binfmt = true" in message
      check "nixos-rebuild switch" in message
      check launches.commands.len == 0
      withEnv("NIX_LD", "/run/current-system/sw/share/nix-ld/lib/ld.so"):
        launch()
        check launches.commands.len == 1
      writeFile(binfmt / "appimage-type2",
                "enabled\ninterpreter /nix/store/x-appimage-run\nflags: \noffset 0\n" &
                "magic 7f454c46000000000000414902\n")
      launch()
      check launches.commands.len == 2
      writeFile(binfmt / "appimage-type2",
                "disabled\nmagic 7f454c46000000000000414902\n")
      raisesWith(ValueError, "programs.appimage.binfmt = true"):
        launch()
      removeFile(binfmt / "status")  # binfmt_misc not mounted: unknown, so do not block
      launch()
      check launches.commands.len == 3
      removeFile(marker)
      writeFile(binfmt / "status", "enabled\n")
      launch()
      check launches.commands.len == 4

  test "an oversized launch log is rotated":
    let installed = e.install("1.0.0")
    let log = lib.dataDir / "logs" / (app.id & ".log")
    createDir(parentDir(log))
    writeFile(log, repeat('x', 6 * 1024 * 1024))
    discard lib.recordLaunches()
    discard lib.launch(app, installed)
    check getFileSize(log) == 0
    check getFileSize(log & ".1") == 6 * 1024 * 1024

  test "launching a running app leaves its oversized log alone":
    let installed = e.install("1.0.0")
    let log = lib.dataDir / "logs" / (app.id & ".log")
    discard lib.recordLaunches()
    discard lib.launch(app, installed)
    writeFile(log, repeat('x', 6 * 1024 * 1024))
    raisesWith(ValueError, "already running"):
      discard lib.launch(app, installed)
    check getFileSize(log) == 6 * 1024 * 1024
    check not fileExists(log & ".1")

  test "terminal apps launch through the desktop":
    let installed = e.install("1.0.0")
    lib.setLaunchOptions(app.id, LaunchOptions(arguments: @["--flag"],
                                               environment: @[("THEME", "dark")]))
    let tools = e.root / "tools"
    createDir(tools)
    for tool in ["kioclient", "gio"]: discard script(tools, tool, "exit 0\n")
    let launches = lib.recordLaunches()
    proc launch(desktop: string) =
      withEnv("XDG_CURRENT_DESKTOP", desktop):
        withEnv("PATH", tools):
          lib.forgetProcess(app.id)
          discard lib.launch(app, installed)
    launch("KDE")
    check launches.commands[^1][0] == installed.path  # no metadata
    let groups = keepKnown(parseGroups("[Desktop Entry]\nExec=ms %F\nTerminal=true\n")).get
    lib.shortcuts.saveDesktopMetadata(app, some(DesktopRead(
      stamp: stampOf(installed.path), groups: some(groups))))
    let entry = lib.dataDir / "launch" / (app.id & ".desktop")
    launch("KDE")
    check launches.commands[^1] == @[tools / "kioclient", "exec", entry]
    launch("GNOME")
    check launches.commands[^1] == @[tools / "gio", "launch", entry]
    let text = readFile(entry)
    check "Terminal=true" in text
    check "\"THEME=dark\"" in text
    check "\"" & installed.path & "\" \"--flag\"" in text
    check getFilePermissions(entry) == {fpUserRead, fpUserWrite, fpUserExec}
    lib.forgetProcess(app.id)
    let empty = e.root / "empty"
    createDir(empty)
    withEnv("PATH", empty):
      raisesWith(ValueError, "runs in a terminal"):
        discard lib.launch(app, installed)
    discard lib.remove(app)
    check not fileExists(entry)

  test "a real native executable launches":
    let source = findExe("true")
    check source.len > 0
    var data = readFile(source)
    data[8] = 'A'; data[9] = 'I'; data[10] = '\x02'
    let release = releaseFor(app, "1.0.0", data)
    fake.serve(release, data)
    let installed = lib.install(app, release, nil, noProgress)
    discard lib.launch(app, installed)
    let pid = lib.launchedProcess(app.id).get
    var status: cint
    check waitpid(Pid(pid), status, 0) == Pid(pid)
    check WIFEXITED(status) and WEXITSTATUS(status) == 0
    check fileExists(lib.dataDir / "logs" / (app.id & ".log"))

  test "a launch that cannot start reports the error":
    let installed = e.install("1.0.0")
    discard installed
    var raised = false
    try: discard spawnProcess(@[e.root / "missing"], @[], e.root, e.root / "x.log")
    except OSError as err:
      raised = true
      check err.errorCode == int32(ENOENT)
      check osErrorMsg(OSErrorCode(ENOENT)) in err.msg
    check raised

  test "force close stops every process of the app and nothing else":
    let installed = e.install("1.0.0")
    let polite = start(installed.path)
    let stubborn = start(installed.path, stubborn = true)
    # A copy from an earlier version that was still open when the app was updated.
    let earlier = start(root(installed) / "0.9.0" / "old.AppImage")
    let bystander = start(e.external / "other.AppImage", stubborn = true)
    defer:
      for process in [polite, stubborn, earlier, bystander]:
        if process.running: process.kill()
        discard process.waitForExit()
        process.close()
    check lib.appRunning(app)
    let started = getMonoTime()
    check lib.forceClose(app, 0.3)
    check getMonoTime() - started < initDuration(seconds = 3)
    check polite.waitForExit(5000) == 128 + SIGTERM
    check earlier.waitForExit(5000) == 128 + SIGTERM
    check stubborn.waitForExit(5000) == 128 + SIGKILL
    check bystander.running
    check not lib.appRunning(app)
    check lib.forceClose(app, 0.3)  # nothing left is fine

  test "force close needs an app folder AppGlider made":
    let installed = e.install("1.0.0")
    let process = start(installed.path)
    defer:
      process.kill()
      discard process.waitForExit()
      process.close()
    writeFile(root(installed) / ".appglider", "not ours")
    check not lib.appRunning(app)
    raisesWith(ValueError, "Only apps installed by AppGlider"):
      discard lib.forceClose(app, 0.1)
    check process.running

  test "running apps are found in one pass and exited launches are reaped":
    let installed = e.install("1.0.0")
    # A real program inside the app's own folder, launched the way AppGlider launches apps.
    let sleeper = parentDir(installed.path) / "sleep"
    copyFile(findExe("sleep"), sleeper)
    setFilePermissions(sleeper, {fpUserRead, fpUserWrite, fpUserExec})
    let pid = spawnProcess(@[sleeper, "60"], @[], e.root, e.root / "sleep.log")
    var reaped = false
    defer:
      if not reaped:
        discard kill(Pid(pid), SIGKILL)
        var status: cint
        discard waitpid(Pid(pid), status, 0)
    lib.trackProcess(app.id, pid)
    let other = App(id: "not-installed", name: "Other", repo: "owner/other")
    var deadline = getMonoTime() + initDuration(seconds = 5)
    while app.id notin lib.runningApps([app, other]) and getMonoTime() < deadline: sleep(20)
    let scansBefore = procScans
    let found = lib.runningApps([app, other])
    check found == [app.id].toHashSet
    check procScans - scansBefore == 1
    check lib.launchedApps() == @[app.id]
    check kill(Pid(pid), SIGKILL) == 0
    deadline = getMonoTime() + initDuration(seconds = 5)
    while lib.launchedApps().len > 0 and getMonoTime() < deadline:
      discard lib.runningApps([app])  # reaps the launch once it has exited
      sleep(20)
    reaped = lib.launchedApps().len == 0
    check reaped
    check lib.runningApps([app, other]).len == 0
    var status: cint
    check waitpid(Pid(pid), status, WNOHANG) == -1  # no zombie left behind

suite "cleanup":
  setup:
    let e = newLibEnv(fake)
    let lib = e.lib
  teardown:
    e.close()

  test "cleanup_stale sweeps crash leftovers and restores an interrupted uninstall":
    let first = e.install("1.0.0")
    let second = e.install("1.1.0")
    let folder = root(second)
    let old = 48 * 60 * 60
    # 1. Stale vs recent .download-* and .appglider-*.part inside an owned root.
    let staleDownload = folder / ".download-stale"
    writeFile(staleDownload, "x")
    ageBy(staleDownload, old)
    let recentDownload = folder / ".download-recent"
    writeFile(recentDownload, "x")
    let partDir = folder / "1.2.0"
    createDir(partDir)
    let stalePart = partDir / ".appglider-abc.part"
    writeFile(stalePart, "partial")
    ageBy(stalePart, old)
    ageBy(partDir, old)

    # 2. Interrupted uninstall: the record still points at missing paths: rename back.
    let activeBytes = readFile(second.path)
    let previousBytes = readFile(first.path)
    let activeStage = parentDir(second.path) / ".uninstall-active"
    let previousStage = parentDir(first.path) / ".uninstall-prev"
    moveFile(second.path, activeStage)
    moveFile(first.path, previousStage)
    ageBy(activeStage, old)
    ageBy(previousStage, old)
    # An extra stale .uninstall-* when a version is no longer referenced is deleted.
    let orphanDir = folder / "0.9.0"
    createDir(orphanDir)
    let orphanUninstall = orphanDir / ".uninstall-gone"
    writeFile(orphanUninstall, "leftover")
    ageBy(orphanUninstall, old)
    ageBy(orphanDir, old)

    # 3. A half-copied manual file-* root vs one with a real file vs a recent copy.
    let abandoned = lib.appsDir / "file-0123456789ab"
    createDir(abandoned / "1.0.0")
    writeFile(abandoned / ".appglider", "AppGlider\nfile-0123456789ab\n\n")
    writeFile(abandoned / "1.0.0" / ".appglider-half.part", "half")
    ageBy(abandoned / "1.0.0" / ".appglider-half.part", old)
    ageBy(abandoned / "1.0.0", old)
    ageBy(abandoned / ".appglider", old)

    let hasBinary = lib.appsDir / "file-abcdef012345"
    createDir(hasBinary / "1.0.0")
    writeFile(hasBinary / ".appglider", "AppGlider\nfile-abcdef012345\n\n")
    writeFile(hasBinary / "1.0.0" / "Kept.AppImage", appimageBytes())
    ageBy(hasBinary / "1.0.0" / "Kept.AppImage", old)
    ageBy(hasBinary / "1.0.0", old)
    ageBy(hasBinary / ".appglider", old)

    let inFlight = lib.appsDir / "file-fedcba987654"
    createDir(inFlight / "1.0.0")
    writeFile(inFlight / ".appglider", "AppGlider\nfile-fedcba987654\n\n")
    writeFile(inFlight / "1.0.0" / ".appglider-live.part", "copying")

    # 4. .AppGlider-update-* next to the running AppImage.
    let launcherDir = e.root / "launcher"
    createDir(launcherDir)
    let runningApp = launcherDir / "AppGlider-1.0.2-x86_64.AppImage"
    writeFile(runningApp, appimageBytes())
    let staleSelf = launcherDir / ".AppGlider-update-old"
    writeFile(staleSelf, "partial")
    ageBy(staleSelf, old)
    let recentSelf = launcherDir / ".AppGlider-update-new"
    writeFile(recentSelf, "partial")

    lib.runningImage = proc (): string = runningApp
    let cleaned = lib.cleanupStale()

    check cleaned >= 7
    check not fileExists(staleDownload)
    check fileExists(recentDownload)
    check not fileExists(stalePart)
    check not dirExists(partDir)
    check readFile(second.path) == activeBytes
    check readFile(first.path) == previousBytes
    check not fileExists(activeStage)
    check not fileExists(previousStage)
    check not fileExists(orphanUninstall)
    check not dirExists(orphanDir)
    check not dirExists(abandoned)
    check fileExists(hasBinary / "1.0.0" / "Kept.AppImage")
    check fileExists(inFlight / "1.0.0" / ".appglider-live.part")
    check not fileExists(staleSelf)
    check fileExists(recentSelf)
    check fileExists(runningApp)

  test "a cancelled cleanup does nothing":
    let token = newCancelToken()
    cancel(token)
    check lib.cleanupStale(token) == 0
    free(token)

  test "uninstall removes the empty app folder but keeps unexpected files":
    let installed = e.install("1.0.0")
    let folder = root(installed)
    discard lib.remove(app)
    check not dirExists(folder)
    discard e.install("1.0.0")
    writeFile(folder / "user-data.txt", "keep me")
    discard lib.remove(app)
    check readFile(folder / "user-data.txt") == "keep me"
    check fileExists(folder / ".appglider")

suite "menu entries":
  setup:
    let e = newLibEnv(fake)
    let lib = e.lib
    let shortcut = lib.desktopDir / ("appglider-" & app.id & ".desktop")
    proc menuName(): string =
      for line in readFile(shortcut).splitLines:
        if line.startsWith("Name="): return line
  teardown:
    e.close()

  test "the menu name is plain without a clash":
    discard e.install("1.0.0")
    check menuName() == "Name=PhotoCraft"

  test "the menu name gets a suffix for user and system clashes":
    let system = e.root / "share" / "applications"
    lib.systemDataDirs = @[system]
    write(lib.desktopDir / "other.desktop", "[Desktop Entry]\nName=photocraft\n")
    discard e.install("1.0.0")
    check menuName() == "Name=PhotoCraft (AppGlider)"
    removeFile(lib.desktopDir / "other.desktop")
    check lib.shortcuts.refreshShortcutNames() == 1
    check menuName() == "Name=PhotoCraft"
    write(system / "sys.desktop", "[Desktop Entry]\nName=PHOTOCRAFT\n")
    check lib.shortcuts.refreshShortcutNames() == 1
    check menuName() == "Name=PhotoCraft (AppGlider)"
    check lib.shortcuts.refreshShortcutNames() == 0

  test "the menu name ignores hidden and AppGlider entries":
    let system = e.root / "share" / "applications"
    lib.systemDataDirs = @[system]
    for (name, extra) in [("a", "NoDisplay=true\n"), ("b", "Hidden=true\n")]:
      write(system / (name & ".desktop"), "[Desktop Entry]\nName=PhotoCraft\n" & extra)
    write(lib.desktopDir / "appglider.desktop",
          "[Desktop Entry]\nName=PhotoCraft\nX-AppGlider=true\n")
    discard e.install("1.0.0")
    check menuName() == "Name=PhotoCraft"

  test "the menu name ignores a system entry hidden by a user copy":
    let system = e.root / "share" / "applications"
    lib.systemDataDirs = @[system]
    write(system / "photo.desktop", "[Desktop Entry]\nName=PhotoCraft\n")
    write(lib.desktopDir / "photo.desktop", "[Desktop Entry]\nName=PhotoCraft\nNoDisplay=true\n")
    discard e.install("1.0.0")
    check menuName() == "Name=PhotoCraft"

  test "a name refresh keeps foreign files and actions":
    discard e.install("1.0.0")
    writeFile(shortcut, readFile(shortcut) & "\n[Desktop Action new]\nName=PhotoCraft\nExec=x\n")
    let other = lib.desktopDir / "other.desktop"
    write(other, "[Desktop Entry]\nName=PhotoCraft\n")
    let before = readFile(other)
    check lib.shortcuts.refreshShortcutNames() == 1
    check menuName() == "Name=PhotoCraft (AppGlider)"
    check "[Desktop Action new]\nName=PhotoCraft\nExec=x" in readFile(shortcut)
    check readFile(other) == before

  test "the menu shortcut tracks the active version without duplicates":
    let first = e.install("1.0.0")
    check "Name=PhotoCraft\n" in readFile(shortcut)
    check first.path in readFile(shortcut)
    let second = e.install("1.1.0")
    check listed(lib.desktopDir, "").filterIt(it.endsWith(".desktop")) ==
      @[extractFilename(shortcut)]
    check second.path in readFile(shortcut)
    check first.path notin readFile(shortcut)
    lib.rollback(app)
    check first.path in readFile(shortcut)
    removeFile(shortcut)
    discard lib.shortcuts.createShortcut(app)
    check first.path in readFile(shortcut)
    check listed(lib.desktopDir, "").filterIt(it.endsWith(".desktop")) ==
      @[extractFilename(shortcut)]

  test "reopening preserves the library and shortcut ownership":
    let installed = e.install("1.0.0")
    check readFile(root(installed) / ".appglider") == "AppGlider\n" & app.id & "\n" &
      app.repo & "\n"
    let state = readFile(lib.dataDir / "library.json")
    writeFile(shortcut, readFile(shortcut).replace("Name=PhotoCraft",
                                                   "Name=Outdated application label"))
    let again = e.reopened()
    check same(again.scan()[app.id], installed)
    discard again.shortcuts.createShortcut(app)
    check "Name=PhotoCraft\n" in readFile(shortcut)
    check readFile(lib.dataDir / "library.json") == state
    check listed(lib.desktopDir, "").filterIt(it.endsWith(".desktop")) ==
      @[extractFilename(shortcut)]

  test "shortcut repair and uninstall preserve other shortcuts":
    discard e.install("1.0.0")
    writeFile(shortcut, "[Desktop Entry]\nName=Someone else's shortcut\n")
    let contents = readFile(shortcut)
    raisesWith(OSError, "not owned"):
      discard lib.shortcuts.createShortcut(app)
    let original = lib.desktopDir / "ai.storyteller.photocraft.desktop"
    writeFile(original, "[Desktop Entry]\nName=PhotoCraft from another installer\n")
    discard lib.remove(app)
    check readFile(shortcut) == contents
    check "another installer" in readFile(original)

  test "uninstall removes only own menu entries that launch the removed AppImage":
    let first = e.install("1.0.0")
    let second = e.install("1.1.0")
    let directory = lib.desktopDir
    proc entry(name, execLine: string, own = true): string =
      result = directory / name
      let marker = if own: "X-AppGlider=true\n" else: ""
      writeFile(result, "[Desktop Entry]\nName=" & name & "\n" & execLine & "\n" & marker)
    let oldVersion = entry("old-version.desktop", "Exec=" & first.path & " %U")
    let withEnv = entry("with-env.desktop", "Exec=env A=1 \"" & second.path & "\" %F")
    let foreign = entry("ai.storyteller.photocraft.desktop", "Exec=\"" & second.path & "\" %F",
                        false)
    let otherApp = entry("other.desktop", "Exec=\"/usr/bin/other\" %F")
    let otherEnv = entry("other-env.desktop", "Exec=env A=1 /usr/bin/other %F")
    let noCommand = entry("none.desktop", "Terminal=false")
    let broken = entry("broken.desktop", "Exec=\"unterminated")
    discard lib.remove(app)
    check not fileExists(oldVersion)
    check not fileExists(withEnv)
    for kept in [foreign, otherApp, otherEnv, noCommand, broken]: check fileExists(kept)

  test "shortcut repair preserves existing and dangling symlink targets":
    discard e.install("1.0.0")
    let target = e.external / "foreign.desktop"
    let contents = "[Desktop Entry]\nName=Foreign\nX-AppGlider=true\n"
    for existing in [true, false]:
      if existing: writeFile(target, contents)
      else: removeFile(target)
      removeFile(shortcut)
      createSymlink(target, shortcut)
      raisesWith(OSError, "not owned"):
        discard lib.shortcuts.createShortcut(app)
      check symlinkExists(shortcut)
      check fileExists(target) == existing
      if existing: check readFile(target) == contents

proc versionRelease(version, name: string, data: string, tag = "", prerelease = false): Release =
  ## A release of PhotoCraft whose download URL uses the tag `tag` (default `v<version>`).
  result = releaseNamed(app, version, name, data, prerelease)
  if tag.len > 0:
    result.url = "https://github.com/" & app.repo & "/releases/download/" & tag & "/" & name

suite "release preferences (test_prereleases)":
  setup:
    let e = newLibEnv(fake)
    let lib = e.lib
  teardown:
    e.close()

  test "installation enforces the preview opt-in":
    let data = appimageBytes()
    let beta = versionRelease("1.3.0-beta.1+build.4", "Vendor-1.3.0-beta.1+build.4-x64.AppImage",
                              data, prerelease = true)
    check beta.version == "1.3.0-beta.1+build.4"
    fake.serve(beta, data)
    raisesWith(ValueError, "Set Release channel to Preview"):
      discard lib.install(app, beta, nil, noProgress)
    check lib.scan().len == 0
    check not dirExists(lib.appsDir)

  test "prefixed short versions install, reopen, update and roll back":
    for version in ["0.6", "0.7"]:
      let data = appimageBytes()
      let release = versionRelease(version, "Vendor-" & version & "-x64.AppImage", data,
                                   "studio-v" & version)
      fake.serve(release, data)
      discard lib.install(app, release, nil, noProgress)
      let again = e.reopened()
      check again.scan()[app.id].version == some(version)
    lib.rollback(app)
    check lib.scan()[app.id].version == some("0.6")

  test "preferences for catalog and custom apps preserve existing files":
    let custom = customApp("owner/tool")
    lib.addRepository(custom)
    let path = lib.dataDir / "repositories.json"
    let contents = readFile(path)
    for item in [app, custom]: lib.setReleasePreference(item.id, true)
    check readFile(path) == contents
    let again = e.reopened()
    var found: Table[string, App]
    for item in again.apps: found[item.id] = item
    check found[app.id].includePrereleases
    check found[custom.id].includePrereleases
    lib.removeRepository(custom.id)
    lib.addRepository(custom)
    check not lib.apps.filterIt(it.id == custom.id)[0].includePrereleases

  test "bad preferences are preserved and rejected":
    let path = lib.dataDir / "release-preferences.json"
    createDir(lib.dataDir)
    let contents = $(%*{app.id: "false"})
    writeFile(path, contents)
    raisesWith(ValueError, "preserved"):
      discard lib.apps
    check readFile(path) == contents

  test "a stable install after a beta, a rollback and no silent downgrade":
    lib.setReleasePreference(app.id, true)
    let current = lib.apps.filterIt(it.id == app.id)[0]
    let data = appimageBytes()
    let beta = versionRelease("1.3.0-beta.1", "Vendor-1.3.0-beta.1-x64.AppImage", data,
                              prerelease = true)
    let stable = versionRelease("1.3.0", "Vendor-1.3.0-x64.AppImage", data)
    fake.serve(beta, data)
    fake.serve(stable, data)
    proc install(release: Release): Installed =
      lib.install(current, release, nil, noProgress)
    check install(beta).prerelease
    check not install(stable).prerelease
    lib.rollback(current)
    check lib.scan()[app.id].prerelease
    discard install(stable)
    let before = readFile(lib.dataDir / "library.json")
    raisesWith(ValueError, "older than"):
      discard install(beta)
    check readFile(lib.dataDir / "library.json") == before

suite "build preferences (test_builds)":
  setup:
    let e = newLibEnv(fake)
    let lib = e.lib
    let bambu = customApp("bambulab/BambuStudio", "Bambu Studio")

    proc bambuPayload(name: string): string = appimageBytes("test payload " & name)
    proc bambuMetadata(version = "02.08.02.61", preview = false): JsonNode =
      var list = newJArray()
      for variant in ["22.04", "24.04"]:
        let name = "BambuStudio_ubuntu" & variant & "-v" & version & "-20260820225108.AppImage"
        list.add %*{"name": name,
                    "browser_download_url": "https://github.com/" & bambu.repo &
                                            "/releases/download/v" & version & "/" & name,
                    "size": bambuPayload(name).len,
                    "digest": "sha256:" & sha256Hex(bambuPayload(name))}
      %*{"tag_name": "v" & version, "prerelease": preview, "is_latest": not preview,
         "assets": list}
    proc chosen(data: JsonNode, index = 1): App =
      result = bambu
      result.buildVariant = assetVariant(data["assets"][index]["name"].getStr,
                                         data["tag_name"].getStr[1 .. ^1])
  teardown:
    e.close()

  test "preferences are additive, persist and reject corruption without data loss":
    check lib.apps == starter
    check not fileExists(lib.dataDir / "build-preferences.json")
    let item = chosen(bambuMetadata())
    lib.addRepository(item)
    let repositoryFile = lib.dataDir / "repositories.json"
    let original = readFile(repositoryFile)
    lib.setReleasePreference(item.id, true)
    let other = chosen(bambuMetadata(), index = 0)
    lib.setBuildVariant(item.id, other.buildVariant)
    let again = e.reopened()
    let actual = again.apps.filterIt(it.id == item.id)[0]
    check actual.includePrereleases
    check actual.buildVariant == other.buildVariant
    check readFile(repositoryFile) == original
    let path = lib.dataDir / "build-preferences.json"
    let before = readFile(path)
    lib.failWith("preference", "disk full")
    raisesWith(OSError, "disk full"):
      lib.setBuildVariant(item.id, item.buildVariant)
    lib.testHook = nil
    check readFile(path) == before
    for invalid in ["../bad.AppImage", "bad\n.AppImage", "not an AppImage"]:
      raisesWith(ValueError, "Invalid AppImage build preference"):
        lib.setBuildVariant(item.id, invalid)
    writeFile(path, $(%*{item.id: false}))
    let broken = readFile(path)
    raisesWith(ValueError, "preserved"):
      discard lib.apps
    check readFile(path) == broken
    writeFile(path, before)
    lib.removeRepository(item.id)
    lib.addRepository(bambu)
    check lib.apps[^1].buildVariant.len == 0

  test "a four-part install, update and rollback keep the right build and records":
    var item = chosen(bambuMetadata())
    item.includePrereleases = true
    lib.addRepository(item)
    let stable = selectRelease(item, bambuMetadata(), "x86_64")
    fake.serve(stable, bambuPayload(stable.name))
    let first = lib.install(item, stable, nil, noProgress)
    let preview = selectRelease(item, bambuMetadata("02.09.00.12", preview = true), "x86_64")
    fake.serve(preview, bambuPayload(preview.name))
    let second = lib.install(item, preview, nil, noProgress)
    check second.prerelease
    check second.previous == first.path
    lib.rollback(item)
    var expected = first
    expected.previous = second.path
    expected.previousPrerelease = true
    check same(lib.scan()[item.id], expected)
    check "ubuntu24.04" in extractFilename(first.path)
    discard lib.remove(item)
    check lib.scan().len == 0

proc officeGroups(): Groups =
  keepKnown(parseGroups("[Desktop Entry]\nCategories=Office;\nMimeType=application/pdf;\n" &
                        "Exec=app %F\nActions=new;\n[Desktop Action new]\nName=New\n" &
                        "Exec=app --new\n")).get

proc reads(lib: Library, groups: Option[Groups]): ref seq[string] =
  ## Makes the AppImage runtime report `groups`; the files it was asked to read are listed.
  result = new(seq[string])
  let seen = result
  lib.extract = proc (path: string, a: App, environment: seq[(string, string)]
                     ): Option[Groups] =
    seen[].add path
    groups

suite "menu details and launch options (deferred from tshortcuts)":
  setup:
    let e = newLibEnv(fake)
    let lib = e.lib
    let shortcut = lib.desktopDir / ("appglider-" & app.id & ".desktop")
  teardown:
    e.close()

  test "an install writes the app's own details":
    let seen = lib.reads(some(officeGroups()))
    var lockFree = false
    let inner = lib.extract
    lib.extract = proc (path: string, a: App, environment: seq[(string, string)]
                       ): Option[Groups] =
      libLockedFor(lib, 0.2):  # the library lock is free while reading
        lockFree = true
      inner(path, a, environment)
    let installed = e.install("1.0.0")
    check seen[].len == 1
    check lockFree
    check seen[0] != installed.path  # read from the verified download
    let text = readFile(shortcut)
    for line in ["Categories=Office;\n", "MimeType=application/pdf;\n", "Actions=new;\n",
                 "X-AppGlider-Metadata=2\n"]:
      check line in text
    check "Graphics" notin text

  test "without details the entry is a working utility entry":
    let installed = e.install("1.0.0")
    let text = readFile(shortcut)
    check "Categories=Utility;\n" in text
    check "Exec=\"env\" \"APPIMAGELAUNCHER_DISABLE=1\" \"" & installed.path & "\" %F\n" in text

  test "a failed activation keeps the cache of the active version":
    let installed = e.install("1.0.0")
    lib.shortcuts.collectDesktopMetadata(app, installed.path, installed.path)  # no details yet
    discard lib.reads(some(officeGroups()))
    lib.shortcuts.collectDesktopMetadata(app, installed.path, installed.path)
    let cache = lib.dataDir / "desktop" / (app.id & ".json")
    let before = readFile(cache)
    let other = keepKnown(parseGroups("[Desktop Entry]\nCategories=Game;\n")).get
    discard lib.reads(some(other))
    lib.failWith("save", "disk full")
    let data = appimageBytes("1.1.0")
    let release = releaseFor(app, "1.1.0", data)
    fake.serve(release, data)
    raisesWith(OSError, "disk full"):
      discard lib.install(app, release, nil, noProgress)
    lib.testHook = nil
    check readFile(cache) == before
    discard lib.shortcuts.createShortcut(app)
    check "Categories=Office;" in readFile(shortcut)

  test "a rollback reads the previous version":
    discard e.install("1.0.0")
    discard e.install("1.1.0")
    let seen = lib.reads(some(officeGroups()))
    lib.rollback(app)
    check seen[].len == 1
    check "Categories=Office;" in readFile(shortcut)

  test "an uninstall removes the cache":
    let installed = e.install("1.0.0")
    discard lib.reads(some(officeGroups()))
    lib.shortcuts.collectDesktopMetadata(app, installed.path, installed.path)
    let cache = lib.dataDir / "desktop" / (app.id & ".json")
    check fileExists(cache)
    discard lib.remove(app)
    check not fileExists(cache)

  test "the desktop database is refreshed after changes when available":
    let tools = e.root / "tools"
    createDir(tools)
    let log = e.root / "database.log"
    discard script(tools, "update-desktop-database", "echo \"$@\" >> " & quoteShell(log) & "\n")
    withEnv("PATH", tools):
      discard e.install("1.0.0")
    check readFile(log).strip == lib.desktopDir
    withEnv("PATH", e.root / "none"):
      lib.updateDesktopDatabase()  # nothing to run, nothing raised

  test "a cancelled roll back refresh leaves the roll back done":
    let first = e.install("1.0.0")
    discard e.install("1.1.0")
    let tools = e.root / "tools"
    createDir(tools)
    let log = e.root / "database.log"
    discard script(tools, "update-desktop-database", "echo run >> " & quoteShell(log) & "\n")
    let token = newCancelToken()
    defer: free(token)
    token.cancel()
    withEnv("PATH", tools):
      lib.rollback(app, token)
    check lib.records[app.id].path == first.path
    check not fileExists(log)

  test "options persist per app and clear cleanly":
    let path = lib.dataDir / "launch-options.json"
    check lib.launchOptions(app.id) == LaunchOptions()
    lib.setLaunchOptions(app.id, LaunchOptions())
    check not fileExists(path)
    let options = LaunchOptions(arguments: @["--a", "b c"], environment: @[("X", "1")])
    lib.setLaunchOptions(app.id, options)
    check parseJson(readFile(path)) == %*{app.id: {"args": ["--a", "b c"], "env": {"X": "1"}}}
    check loadLaunchOptions(path)[app.id] == options
    lib.setLaunchOptions(app.id, LaunchOptions())
    check parseJson(readFile(path)) == newJObject()
    raisesWith(ValueError, "not in the catalog"):
      lib.setLaunchOptions("nothing", options)

  test "a corrupt launch options file is preserved and reported":
    let path = lib.dataDir / "launch-options.json"
    createDir(lib.dataDir)
    for text in ["{", """{"a": 1}""", """{"a": {"env": {"1x": "y"}}}""",
                 """{"a": {"args": [1]}}"""]:
      writeFile(path, text)
      raisesWith(ValueError, "file was preserved"):
        lib.setLaunchOptions(app.id, LaunchOptions(arguments: @["x"]))
      check readFile(path) == text

  test "saving rewrites an existing shortcut and never creates one":
    let installed = e.install("1.0.0")
    lib.setLaunchOptions(app.id, LaunchOptions(arguments: @["--x"],
                                               environment: @[("A", "b")]))
    var line = ""
    for item in readFile(shortcut).splitLines:
      if item.startsWith("Exec="): line = item
    check shlexSplit(line[5 .. ^1]) ==
      @["env", "APPIMAGELAUNCHER_DISABLE=1", "A=b", installed.path, "--x", "%F"]
    removeFile(shortcut)
    lib.setLaunchOptions(app.id, LaunchOptions(arguments: @["--y"]))
    check not fileExists(shortcut)

  test "saving leaves a foreign entry alone and reports nothing lost":
    discard e.install("1.0.0")
    writeFile(shortcut, "[Desktop Entry]\nName=Mine\n")
    lib.setLaunchOptions(app.id, LaunchOptions(arguments: @["--y"]))
    check readFile(shortcut) == "[Desktop Entry]\nName=Mine\n"
    check lib.launchOptions(app.id).arguments == @["--y"]

  test "removing a repository forgets its options":
    lib.setLaunchOptions(app.id, LaunchOptions(arguments: @["--x"]))
    lib.removeRepository(app.id)
    check parseJson(readFile(lib.dataDir / "launch-options.json")) == newJObject()

  test "the desktop database refresh can be left to the caller":
    let tools = e.root / "tools"
    createDir(tools)
    let log = e.root / "database.log"
    discard script(tools, "update-desktop-database", "echo run >> " & quoteShell(log) & "\n")
    withEnv("PATH", tools):
      lib.setLaunchOptions(app.id, LaunchOptions(arguments: @["--a"]), false)
      check not fileExists(log)
      lib.setLaunchOptions(app.id, LaunchOptions(arguments: @["--b"]))
      check readFile(log).splitLines.filterIt(it.len > 0).len == 1

  test "options are not part of a catalog export":
    let before = lib.exportEntries()
    lib.setLaunchOptions(app.id, LaunchOptions(arguments: @["--secret"],
                                               environment: @[("TOKEN", "hunter2")]))
    check lib.exportEntries() == before
    check "hunter2" notin $before

suite "install commands (test_install_commands)":
  setup:
    let e = newLibEnv(fake)
    let lib = e.lib
    let scripts = e.root / "scripts"
    createDir(scripts)
    proc command(name, body: string): string =
      quoteShell(script(scripts, name, body & "\n"))
    proc filesUnder(folder: string): seq[string] =
      for path in walkDirRec(folder): result.add path
  teardown:
    e.close()

  test "the file placeholder is replaced inside arguments":
    let output = e.root / "argv.txt"
    lib.setInstallCommands(InstallCommands(
      before: command("rec.sh", "printf \"%s\\n\" \"$@\" > " & quoteShell(output)) &
              " --path={file} extra"))
    let installed = e.install("1.0.0")
    let lines = readFile(output).splitLines.filterIt(it.len > 0)
    check lines.len == 2
    check lines[0].startsWith("--path=")
    check ".download-" in lines[0]  # the staged file, before activation
    check lines[0].endsWith(".AppImage")
    check lines[1] == "extra"
    check fileExists(installed.path)

  test "the staged file is executable for the before command":
    let output = e.root / "mode.txt"
    lib.setInstallCommands(InstallCommands(
      before: command("rec.sh", "test -x \"$1\" && echo yes > " & quoteShell(output))))
    discard e.install("1.0.0")
    check readFile(output) == "yes\n"

  test "the path is appended when there is no placeholder":
    let output = e.root / "argv.txt"
    lib.setInstallCommands(InstallCommands(
      after: command("rec.sh", "printf \"%s\\n\" \"$@\" > " & quoteShell(output)) & " one"))
    let installed = e.install("1.0.0")
    check readFile(output).splitLines.filterIt(it.len > 0) == @["one", installed.path]

  test "the environment is set and AppImage variables are removed":
    let output = e.root / "env.txt"
    let body = "{ echo \"stage=$APPGLIDER_STAGE\"; echo \"file=$APPGLIDER_FILE\"; " &
      "echo \"app=$APPGLIDER_APP\"; echo \"id=$APPGLIDER_APP_ID\"; " &
      "echo \"version=$APPGLIDER_VERSION\"; echo \"old=$APPGLIDER_OLD_VERSION\"; " &
      "echo \"appimage=${APPIMAGE-unset}\"; echo \"appdir=${APPDIR-unset}\"; " &
      "echo \"ld=${LD_LIBRARY_PATH-unset}\"; echo \"cwd=$(pwd)\"; } " &
      "> " & quoteShell(output) & ".$APPGLIDER_STAGE"
    let both = command("env.sh", body)
    lib.setInstallCommands(InstallCommands(before: both, after: both))
    discard e.install("1.0.0")
    var installed: Installed
    withEnv("APPIMAGE", "/x.AppImage"):
      withEnv("APPDIR", "/mnt"):
        withEnv("LD_LIBRARY_PATH", "/mnt/lib"):
          installed = e.install("1.1.0")
    proc read(stage: string): Table[string, string] =
      for line in readFile(output & "." & stage).splitLines:
        let at = line.find('=')
        if at > 0: result[line[0 ..< at]] = line[at + 1 .. ^1]
    let (before, after) = (read("before"), read("after"))
    check before["stage"] == "before"
    check after["stage"] == "after"
    for seen in [before, after]:
      check seen["app"] == app.name
      check seen["id"] == app.id
      check seen["version"] == "1.1.0"
      check seen["old"] == "1.0.0"
      check seen["appimage"] == "unset"
      check seen["appdir"] == "unset"
      check seen["ld"] == "unset"
    check after["file"] == installed.path
    check expandFilename(after["cwd"]) == expandFilename(parentDir(installed.path))

  test "a first install has an empty old version":
    let output = e.root / "old.txt"
    lib.setInstallCommands(InstallCommands(
      before: command("old.sh", "echo \"[$APPGLIDER_OLD_VERSION]\" > " & quoteShell(output))))
    discard e.install("1.0.0")
    check readFile(output).strip == "[]"

  test "rollback and an already active version run no command":
    discard e.install("1.0.0")
    discard e.install("1.1.0")
    let marker = e.root / "ran"
    let touch = command("ran.sh", "touch " & quoteShell(marker))
    lib.setInstallCommands(InstallCommands(before: touch, after: touch))
    lib.rollback(app)
    check not fileExists(marker)
    let active = lib.scan()[app.id]
    let again = e.install("1.0.0")
    check again.path == active.path
    check not fileExists(marker)

  test "a failed before command keeps the old version and leaves no stage":
    let first = e.install("1.0.0")
    lib.setInstallCommands(InstallCommands(
      before: command("fail.sh", "echo not today >&2; exit 3")))
    var message = ""
    try: discard e.install("1.1.0")
    except InstallCommandFailed: message = getCurrentExceptionMsg()
    for part in [app.name, "1.1.0", "exit code 3", "not today"]: check part in message
    check message.endsWith("Your current version was kept.")
    check lib.records()[app.id].path == first.path
    check lib.records()[app.id].version == some("1.0.0")
    let names = filesUnder(e.root / "apps" / app.id)
    check names.filterIt(".download-" in it).len == 0
    check names.filterIt(it.endsWith(".AppImage")).len == 1

  test "a failed first install leaves nothing and records nothing":
    lib.setInstallCommands(InstallCommands(before: command("fail.sh", "exit 1")))
    raisesWith(InstallCommandFailed, app.name & " was not installed."):
      discard e.install("1.0.0")
    check app.id notin lib.records()
    check not dirExists(e.root / "apps" / app.id)

  test "a command that cannot start fails the install":
    lib.setInstallCommands(InstallCommands(before: "/nonexistent/program"))
    raisesWith(InstallCommandFailed, "couldn't start"):
      discard e.install("1.0.0")
    check app.id notin lib.records()

  test "a failure on a reused file keeps the record":
    discard e.install("1.0.0")
    discard e.install("1.1.0")
    lib.rollback(app)  # 1.0.0 active, 1.1.0 still on disk
    lib.setInstallCommands(InstallCommands(before: command("fail.sh", "exit 2")))
    raisesWith(InstallCommandFailed, "exit code 2"):
      discard e.install("1.1.0")
    check lib.records()[app.id].version == some("1.0.0")

  test "a failed after command warns and keeps the install":
    lib.setInstallCommands(InstallCommands(after: command("fail.sh", "echo oops; exit 3")))
    let data = appimageBytes("1.0.0")
    let release = releaseFor(app, "1.0.0", data)
    fake.serve(release, data)
    var warnings: seq[string]
    let installed = lib.install(app, release, nil, noProgress, warnings)
    check warnings.len == 1
    check ("The after-install command failed for " & app.name) in warnings[0]
    check "exit code 3" in warnings[0]
    check "oops" in warnings[0]
    check lib.records()[app.id].path == installed.path
    check fileExists(installed.path)

  test "a good after command adds no warning":
    lib.setInstallCommands(InstallCommands(after: command("ok.sh", "exit 0")))
    let data = appimageBytes("1.0.0")
    let release = releaseFor(app, "1.0.0", data)
    fake.serve(release, data)
    var warnings: seq[string]
    discard lib.install(app, release, nil, noProgress, warnings)
    check warnings.len == 0

  test "a cancel during the after command is a warning":
    let pidfile = e.root / "pid"
    lib.setInstallCommands(InstallCommands(
      after: command("slow.sh", "echo $$ > " & quoteShell(pidfile) & "; sleep 30")))
    let token = newCancelToken()
    var worker: Thread[(string, CancelToken)]
    createThread(worker, proc (job: (string, CancelToken)) {.thread.} =
      let deadline = getMonoTime() + initDuration(seconds = 10)
      while getMonoTime() < deadline:
        if fileExists(job[0]) and readFile(job[0]).strip.len > 0: break
        sleep(20)
      cancel(job[1]), (pidfile, token))
    let data = appimageBytes("1.0.0")
    let release = releaseFor(app, "1.0.0", data)
    fake.serve(release, data)
    var warnings: seq[string]
    let installed = lib.install(app, release, token, noProgress, warnings)
    joinThread(worker)
    free(token)
    check warnings.len == 1
    check "cancelled" in warnings[0]
    check lib.records()[app.id].path == installed.path

  test "a cancel kills the whole process group":
    let pidfile = e.root / "child.pid"
    lib.setInstallCommands(InstallCommands(
      before: command("tree.sh", "sleep 60 &\necho $! > " & quoteShell(pidfile) & "\nwait")))
    let token = newCancelToken()
    var worker: Thread[(string, CancelToken)]
    createThread(worker, proc (job: (string, CancelToken)) {.thread.} =
      let deadline = getMonoTime() + initDuration(seconds = 10)
      while getMonoTime() < deadline:
        if fileExists(job[0]) and readFile(job[0]).strip.len > 0: break
        sleep(20)
      cancel(job[1]), (pidfile, token))
    let data = appimageBytes("1.0.0")
    let release = releaseFor(app, "1.0.0", data)
    fake.serve(release, data)
    expect Cancelled:
      discard lib.install(app, release, token, noProgress)
    joinThread(worker)
    free(token)
    let child = parseInt(readFile(pidfile).strip)
    let deadline = getMonoTime() + initDuration(seconds = 5)
    while getMonoTime() < deadline and kill(Pid(child), 0) == 0: sleep(50)
    check kill(Pid(child), 0) != 0
    check app.id notin lib.records()

  test "a before command that runs too long fails the install":
    lib.setInstallCommands(InstallCommands(before: command("slow.sh", "sleep 60")))
    lib.beforeTimeout = 0.3
    raisesWith(InstallCommandFailed, "timed out"):
      discard e.install("1.0.0")
    check app.id notin lib.records()

  test "an after command that runs too long is a warning":
    lib.setInstallCommands(InstallCommands(after: command("slow.sh", "sleep 60")))
    lib.afterTimeout = 0.3
    let data = appimageBytes("1.0.0")
    let release = releaseFor(app, "1.0.0", data)
    fake.serve(release, data)
    var warnings: seq[string]
    discard lib.install(app, release, nil, noProgress, warnings)
    check warnings.len == 1
    check "timed out" in warnings[0]

  test "the last line of long output is kept":
    let loop = "i=0; while [ $i -lt 500 ]; do echo line$i; i=$((i+1)); done; exit 9"
    lib.setInstallCommands(InstallCommands(before: command("noisy.sh", loop)))
    raisesWith(InstallCommandFailed, "line499"):
      discard e.install("1.0.0")

  test "progress names the commands":
    lib.setInstallCommands(InstallCommands(before: command("ok.sh", "exit 0"),
                                           after: command("ok2.sh", "exit 0")))
    let data = appimageBytes("1.0.0")
    let release = releaseFor(app, "1.0.0", data)
    fake.serve(release, data)
    var messages {.global.}: seq[string]
    messages = @[]
    discard lib.install(app, release, nil, proc (message: string, done, total: int64) {.gcsafe.} =
      {.cast(gcsafe).}: messages.add message)
    check ("Checking " & app.name & " with your before-install command…") in messages
    check "Running your after-install command…" in messages

let custom = customApp("https://github.com/emmertex/lightcraft-classic", "LightCraft Classic")

proc customRelease(version: string, payload: string): Release =
  releaseNamed(custom, version, custom.assetStem & "-" & version & "-linux-" & architecture() &
               ".AppImage", payload)

suite "catalog and repositories (test_repositories)":
  setup:
    let e = newLibEnv(fake, stocked = false)
    let lib = e.lib
    proc installCustom(version: string): Installed =
      let payload = appimageBytes(version)
      let release = customRelease(version, payload)
      fake.serve(release, payload)
      lib.install(custom, release, nil, noProgress)
  teardown:
    e.close()

  test "the catalog persists without altering the library":
    check lib.apps.len == 0
    check not dirExists(lib.dataDir)
    lib.addRepository(custom)
    check lib.apps == @[custom]
    let again = e.reopened()
    check again.apps[^1] == custom
    check not fileExists(lib.dataDir / "library.json")
    check starter.len == 14
    lib.removeRepository(custom.id)
    check again.apps.len == 0

  test "known repositories keep their established ids and icons":
    check toHashSet(starter.mapIt(it.id)) == toHashSet(["photocraft", "vectorcraft", "filmcraft",
      "lightcraft", "pdfcraft", "effectcraft", "designcraft", "figcraft", "wordcraft",
      "soundcraft", "deckcraft", "cadcraft", "gridcraft", "solidcraft"])
    lib.bundledIcon = proc (item: App): string =
      let path = e.root / "bundled" / (item.id & ".png")
      if fileExists(path): path else: ""
    for item in starter:
      check customApp(item.repo).id == item.id
      write(e.root / "bundled" / (item.id & ".png"), "\x89PNG\r\n\x1a\nicon")
      check lib.iconPath(item) != lib.defaultIcon
    check customApp("someone/photocraft").id == "github-someone__photocraft"
    check lib.iconPath(customApp("someone/photocraft")) == lib.defaultIcon

  test "duplicates are rejected and every repository can be removed":
    discard stock(lib)
    lib.addRepository(custom)
    for item in [custom, customApp("EMMERTEX/LIGHTCRAFT-CLASSIC", "Other name"),
                 customApp(starter[0].repo)]:
      raisesWith(ValueError, "already"):
        lib.addRepository(item)
    lib.removeRepository(starter[0].id)
    check starter[0].id notin lib.apps.mapIt(it.id)
    raisesWith(ValueError, "not in the library"):
      lib.removeRepository(starter[0].id)
    var escaping = custom
    escaping.id = "../../escape"
    raisesWith(ValueError, "Invalid"):
      lib.addRepository(escaping)

  test "removing or re-adding a repository clears a stale update hold":
    lib.addRepository(custom)
    let holds = lib.dataDir / "update-holds.json"
    writeFile(holds, $(%*{custom.id: true}))
    check lib.apps[^1].holdUpdates
    lib.removeRepository(custom.id)
    check parseJson(readFile(holds)) == newJObject()
    writeFile(holds, $(%*{custom.id: true}))
    lib.addRepository(custom)
    check not lib.apps[^1].holdUpdates

  test "a corrupt catalog is preserved and blocks mutations":
    lib.addRepository(custom)
    let path = lib.dataDir / "repositories.json"
    for content in ["broken JSON", "{}", """[{"repo": "owner/app"}]""",
                    """[{"repo": "../app", "name": "Bad"}]"""]:
      writeFile(path, content)
      raisesWith(ValueError, "preserved"):
        lib.addRepository(custom)
      check readFile(path) == content
    writeFile(path, $(%*[{"repo": custom.repo, "name": custom.name},
                         {"repo": custom.repo, "name": custom.name}]))
    raisesWith(ValueError, "Duplicate"):
      discard loadApps(path)

  test "a failed catalog save keeps the original file":
    lib.addRepository(custom)
    let path = lib.dataDir / "repositories.json"
    let original = readFile(path)
    if geteuid() == 0:
      echo "  [SKIP] running as root, which can write into a read-only folder"
      skip()
    else:
      setFilePermissions(lib.dataDir, {fpUserRead, fpUserExec})  # no new files can be made
      try:
        var raised = false
        try: lib.addRepository(customApp("other/another-app"))
        except OSError as err:
          raised = true
          check err.errorCode == int32(EACCES)
          check osErrorMsg(OSErrorCode(EACCES)) in err.msg
        check raised
      finally:
        setFilePermissions(lib.dataDir, {fpUserRead, fpUserWrite, fpUserExec})
      check readFile(path) == original

  test "a custom install, update, rollback, restart and remove preserve ownership":
    raisesWith(ValueError, "Add this app to your library"):
      discard installCustom("0.9.3")
    lib.addRepository(custom)
    let first = installCustom("0.9.3")
    let second = installCustom("0.9.4")
    check first.path != second.path
    check extractFilename(root(second)) == custom.id
    check fileExists(root(second) / ".appglider")
    raisesWith(ValueError, "Uninstall"):
      lib.removeRepository(custom.id)
    lib.rollback(custom)
    let again = e.reopened()
    check again.scan()[custom.id].path == first.path
    let shortcut = lib.desktopDir / ("appglider-" & custom.id & ".desktop")
    check "Name=LightCraft Classic\n" in readFile(shortcut)
    discard lib.remove(custom)
    lib.removeRepository(custom.id)
    check again.scan().len == 0
    check again.apps.len == 0
    check not fileExists(shortcut)

  test "a record whose file was moved away does not block removal":
    lib.addRepository(custom)
    let installed = installCustom("0.9.4")
    let shortcut = lib.desktopDir / ("appglider-" & custom.id & ".desktop")
    check fileExists(shortcut)
    # AppImageLauncher, for one, moves an AppImage it integrates into ~/Applications.
    let moved = e.root / "Applications" / extractFilename(installed.path)
    createDir(parentDir(moved))
    moveFile(installed.path, moved)
    check lib.scan().len == 0
    lib.removeRepository(custom.id)
    check lib.apps.len == 0
    check parseJson(readFile(lib.dataDir / "library.json")) == newJObject()
    check not fileExists(shortcut)
    check fileExists(moved)
    lib.addRepository(custom)
    check installCustom("0.9.4").path == installed.path

  test "only a missing copy can be forgotten":
    lib.addRepository(custom)
    let installed = installCustom("0.9.4")
    check lib.missing().len == 0
    raisesWith(ValueError, "missing"):
      lib.forgetMissing(custom.id)
    removeFile(installed.path)
    check toSeq(lib.missing().keys) == @[custom.id]
    lib.forgetMissing(custom.id)
    check lib.missing().len == 0
    check custom in lib.apps
    check not fileExists(lib.desktopDir / ("appglider-" & custom.id & ".desktop"))

suite "importing catalogs (test_catalog_import)":
  setup:
    let e = newLibEnv(fake, stocked = false)
    let lib = e.lib
    proc saved(name: string): JsonNode = parseJson(readFile(lib.dataDir / name))
  teardown:
    e.close()

  test "an import adds new entries with their preferences":
    let plan = lib.importCatalog([initEntry("owner/one", "One"),
      initEntry("owner/two", "Two", "Does two things", false, "Two.AppImage")])
    check plan.new.mapIt(it.repo) == @["owner/one", "owner/two"]
    check plan.existing.len == 0
    var byRepo: Table[string, App]
    for item in lib.apps: byRepo[item.repo] = item
    let two = byRepo["owner/two"]
    check (two.name, two.description, two.includePrereleases, two.buildVariant) ==
      ("Two", "Does two things", true, "Two.AppImage")
    check byRepo["owner/one"].description.startsWith("AppImage from ")
    check saved("repositories.json") == %*[{"repo": "owner/one", "name": "One"},
      {"repo": "owner/two", "name": "Two", "description": "Does two things"}]
    check saved("release-preferences.json") == %*{two.id: true}
    check saved("build-preferences.json") == %*{two.id: "Two.AppImage"}

  test "existing apps are left unchanged and reported":
    discard stock(lib)
    let mine = customApp("owner/mine", "My name", true, "Mine.AppImage")
    lib.addRepository(mine)
    let before = lib.apps
    let plan = lib.importCatalog([initEntry("OWNER/Mine", "Renamed", "Other", true, ""),
      initEntry(starter[0].repo, "Different name"), initEntry("owner/fresh", "Fresh"),
      initEntry("owner/fresh", "Fresh again")])
    check plan.new.mapIt(it.repo) == @["owner/fresh"]
    check plan.existing.len == 3  # includes the repeated entry
    let after = lib.apps
    check after[0 ..< before.len] == before
    check after.len == before.len + 1
    check after.filterIt(it.repo == "owner/mine")[0] == mine

  test "nothing new writes nothing":
    discard stock(lib)
    let path = lib.dataDir / "repositories.json"
    let before = readFile(path)
    let plan = lib.importCatalog([initEntry(starter[0].repo, starter[0].name)])
    check plan.new.len == 0
    check plan.existing.len == 1
    check readFile(path) == before

  test "an import respects the library limit without partial writes":
    discard stock(lib)
    let room = 100 - starter.len
    var entries: seq[CatalogEntry]
    for i in 0 .. room: entries.add initEntry("owner/app" & $i, "App " & $i)
    let before = readFile(lib.dataDir / "repositories.json")
    raisesWith(ValueError, "up to 100"):
      discard lib.importCatalog(entries)
    check lib.apps == starter
    check readFile(lib.dataDir / "repositories.json") == before
    discard lib.importCatalog(entries[0 ..< room])
    check lib.apps.len == 100

  test "installs made with the old built-in ids match again after importing":
    discard stock(lib)
    discard e.install("1.0.0")
    removeFile(lib.dataDir / "repositories.json")  # as in a 0.4.0 library
    let fresh = e.reopened()
    check fresh.apps.len == 0
    check fresh.scan().len == 0
    check fresh.orphans().mapIt(it.appId) == @[app.id]
    discard fresh.importCatalog(starterEntries())
    check fresh.orphans().len == 0
    check fresh.scan()[app.id].version == some("1.0.0")

  test "the bundled example catalog imports cleanly":
    let parsed = catalogfile.read(ExampleCatalog)
    check parsed.skipped.len == 0
    check parsed.ignored.len == 0
    let plan = lib.importCatalog(parsed.entries)
    check plan.new.len == 14
    check toHashSet(lib.apps.mapIt(it.id)) == toHashSet(starter.mapIt(it.id))

  test "an invalid entry is refused before anything is written":
    raisesWith(ValueError, "GitHub repository address"):
      discard lib.importCatalog([initEntry("owner/good", "Good"),
                                 initEntry("https://evil.test/a/b", "Bad")])
    check not fileExists(lib.dataDir / "repositories.json")

  test "a description survives a restart and old files still load":
    lib.addRepository(customApp("owner/described", "D", description = "About D"))
    let again = e.reopened()
    check again.apps.filterIt(it.repo == "owner/described")[0].description == "About D"
    writeFile(lib.dataDir / "repositories.json", """[{"repo": "owner/old", "name": "Old"}]""")
    let old = e.reopened()
    check old.apps[^1].description == "AppImage from owner/old"

  test "a bad saved description keeps the file untouched":
    let path = lib.dataDir / "repositories.json"
    createDir(lib.dataDir)
    writeFile(path, """[{"repo": "owner/x", "name": "X", "description": 5}]""")
    let broken = e.reopened()
    raisesWith(ValueError, "file was preserved"):
      discard broken.apps
    check """"description": 5""" in readFile(path)

  test "exporting then importing into an empty library reproduces the catalog":
    discard lib.importCatalog([initEntry("owner/one", "One", "About one", false, "One.AppImage")])
    let text = catalogfile.render(lib.exportEntries(), "Backup")
    let otherRoot = e.root / "other"
    let other = makeTestLibrary(otherRoot)
    defer: free(other)
    let parsed = catalogfile.parse(text)
    check parsed.skipped.len == 0
    discard other.importCatalog(parsed.entries)
    var mine, theirs: Table[string, App]
    for item in lib.apps: mine[item.repo] = item
    for item in other.apps: theirs[item.repo] = item
    check toSeq(mine.keys).sorted == toSeq(theirs.keys).sorted
    check mine["owner/one"] == theirs["owner/one"]

suite "icons (test_icons)":
  setup:
    let e = newLibEnv(fake, stocked = false)
    let lib = e.lib
    let svg = "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"64\" height=\"64\">" &
              "<path d=\"M0 0H64V64H0Z\" fill=\"#39b3d7\"/></svg>"
    let item = customApp("owner/example-app")
  teardown:
    e.close()

  test "a saved icon survives a restart and a failed replacement":
    lib.addRepository(item)
    lib.setIcon(item, some(svg))
    let path = lib.iconPath(item)
    let original = readFile(path)
    check path != lib.defaultIcon
    let again = e.reopened()
    check again.iconPath(item) == path
    check again.apps[^1] == item
    again.failWith("icon", "Disk full")
    raisesWith(OSError, "Disk full"):
      again.setIcon(item, some(svg.replace("39b3d7", "112233")))
    again.testHook = nil
    raisesWith(ValueError, "image"):
      again.setIcon(item, some("not an image"))
    check readFile(path) == original
    lib.setIcon(item, none(string))
    check not fileExists(path)
    check lib.iconPath(item) == lib.defaultIcon
    lib.removeRepository(item.id)
    check not fileExists(path)

  test "unknown and symlinked icon locations are preserved":
    raisesWith(ValueError, "not in the library"):
      lib.setIcon(item, some(svg))
    lib.addRepository(item)
    createDir(e.root / "outside")
    createDir(lib.dataDir)
    createSymlink(e.root / "outside", lib.dataDir / "icons")
    raisesWith(ValueError, "symbolic link"):
      lib.setIcon(item, some(svg))
    check lib.iconPath(item) == lib.defaultIcon
    check listed(e.root / "outside", "").len == 0

  test "changing or resetting an icon refreshes an installed app's menu shortcut":
    let e2 = newLibEnv(fake)
    defer: e2.close()
    let lib2 = e2.lib
    discard e2.install("1.0.0")
    let shortcut = lib2.desktopDir / ("appglider-" & app.id & ".desktop")
    check fileExists(shortcut)
    lib2.setIcon(app, some(svg), refreshDatabase = false)
    let customPath = lib2.iconPath(app)
    let customBytes = readFile(customPath)
    check ("Icon=" & customPath) in readFile(shortcut)
    check not lib2.usesDefaultIcon(app)
    lib2.setIcon(app, none(string), refreshDatabase = false)
    check ("Icon=" & customPath) in readFile(shortcut)
    check readFile(customPath) != customBytes
    check readFile(customPath) == readFile(lib2.defaultIcon)
    check lib2.usesDefaultIcon(app)

proc readInWorker(job: (Library, ptr Channel[string])) {.thread.} =
  {.cast(gcsafe).}:
    try: job[1][].send(job[0].entries[app.id]["version"].getStr)
    except CatchableError: job[1][].send(getCurrentExceptionMsg())

suite "review regressions":
  test "lazy client is created on demand over cacheDir and freed cleanly":
    let e = newLibEnv(fake, stocked = false)
    defer: e.close()
    let lib = makeTestLibrary(e.root / "lazy")
    let first = lib.client()
    let second = lib.client()
    check first != nil
    check first == second
    free(lib)

  test "cleanupStale retiring files for two apps keeps both retired lists updated":
    let e = newLibEnv(fake)
    defer: e.close()
    let lib = e.lib
    let second = starter[1]
    let a1 = e.install("1.0.0", target = app)
    let b1 = e.install("1.0.0", target = second)
    lib.runningCheck = proc (path: string): bool = path == a1.path or path == b1.path
    discard e.install("1.1.0", target = app)
    discard e.install("1.2.0", target = app)
    discard e.install("1.1.0", target = second)
    discard e.install("1.2.0", target = second)
    check lib.records[app.id].retired == @[a1.path]
    check lib.records[second.id].retired == @[b1.path]
    lib.runningCheck = proc (path: string): bool = false
    check lib.cleanupStale() >= 2
    check lib.records[app.id].retired.len == 0
    check lib.records[second.id].retired.len == 0
    check not fileExists(a1.path)
    check not fileExists(b1.path)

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

  test "uninstalling and retiring look through the processes once":
    let e = newLibEnv(fake)
    defer: e.close()
    let lib = e.lib
    let first = e.install("1.0.0")
    lib.runningCheck = proc (path: string): bool = path == first.path
    discard e.install("1.1.0")
    let third = e.install("1.2.0")
    check lib.records()[app.id].retired == @[first.path]
    lib.runningCheck = nil
    procScans = 0
    check lib.cleanupStale() >= 1
    check procScans == 1
    check not fileExists(first.path)
    procScans = 0
    discard lib.remove(app)
    check procScans == 1
    check not fileExists(third.path)

  test "setIcon accepts a copy of the app taken before it changed":
    let e = newLibEnv(fake)
    defer: e.close()
    let lib = e.lib
    discard e.install("1.0.0")
    let old = lib.apps.filterIt(it.id == app.id)[0]
    lib.setReleasePreference(app.id, not old.includePrereleases)
    let svg = "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"64\" height=\"64\">" &
              "<path d=\"M0 0H64V64H0Z\" fill=\"#39b3d7\"/></svg>"
    lib.setIcon(old, some(svg), refreshDatabase = false)
    check not lib.usesDefaultIcon(old)
    lib.setIcon(old, none(string), refreshDatabase = false)
    check lib.usesDefaultIcon(old)
    discard lib.moveRepository(app.id, "someone/moved-" & app.id)
    lib.setIcon(old, some(svg), refreshDatabase = false)
    let shortcut = lib.desktopDir / ("appglider-" & app.id & ".desktop")
    check ("Icon=" & lib.iconPath(old)) in readFile(shortcut)
    check not lib.usesDefaultIcon(old)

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

suite "running apps across a library":
  setup:
    let e = newLibEnv(fake)
    let lib = e.lib
    var children: seq[Process]
  teardown:
    for child in children:
      child.kill()
      discard child.waitForExit()
      child.close()
    e.close()

  test "running and idle apps are told apart in one pass":
    let first = e.install("1.0.0", target = starter[0])
    discard e.install("1.0.0", target = starter[1])
    let third = e.install("1.0.0", target = starter[2])
    children.add start(first.path)
    children.add start(third.path)
    procScans = 0
    check lib.runningApps([starter[0], starter[1], starter[2]]) ==
      [starter[0].id, starter[2].id].toHashSet
    check procScans == 1
    procScans = 0
    check lib.runningApps([starter[1]]).len == 0
    check procScans == 1

  test "no installed app to ask about means no pass over the processes":
    procScans = 0
    check lib.runningApps(newSeq[App]()).len == 0
    check lib.runningApps([starter[0], starter[1]]).len == 0
    check procScans == 0

  test "an app listed twice is answered once":
    let installed = e.install("1.0.0")
    children.add start(installed.path)
    procScans = 0
    check lib.runningApps([app, app]) == [app.id].toHashSet
    check procScans == 1

  test "an app whose ownership marker is missing or wrong is not reported":
    let first = e.install("1.0.0", target = starter[0])
    let second = e.install("1.0.0", target = starter[1])
    children.add start(first.path)
    children.add start(second.path)
    let both = [starter[0], starter[1]]
    check lib.runningApps(both) == [starter[0].id, starter[1].id].toHashSet
    let marker = root(first) / ".appglider"
    for damaged in ["", "not ours", "AppGlider\n" & starter[0].id & "\nsomeone/else\n"]:
      writeFile(marker, damaged)
      check lib.runningApps(both) == [starter[1].id].toHashSet
    removeFile(marker)
    check lib.runningApps(both) == [starter[1].id].toHashSet
    procScans = 0
    check lib.runningApps([starter[0]]).len == 0
    check procScans == 0

fake.stopFake()
