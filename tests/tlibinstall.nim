## Library install, rollback, remove and portable-folder tests split from tlibrary.nim.

import std/[json, monotimes, options, os, posix, sequtils, strutils, tables, times, unittest]
import appglider/core/[cancel, catalog, paths]
import appglider/github/[assets, versions]
import appglider/install/[appimage, library, records]
import ./[fakegithub, libfixture]

var fake = startFake()

proc root(installed: Installed): string = parentDir(parentDir(installed.path))

proc portable(path, content: string): (string, string) =
  ## An AppImage's portable-mode folders, each holding a settings file.
  let folders = (path & ".home", path & ".config")
  for folder in [folders[0], folders[1]]:
    createDir(folder / "app")
    writeFile(folder / "app" / "settings.json", content)
    writeFile(folder / ".hidden", content)
  folders


suite "install, rollback and remove":
  setup:
    let e = newLibEnv(fake)
    let lib = e.lib
  teardown:
    e.close()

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

  test "rolling back to a folder named by an old bug keeps the library readable":
    let first = e.install("1.0.0")
    let folder = root(first) / "1.0.0+a+b12345678"
    moveDir(parentDir(first.path), folder)
    var saved = lib.records
    saved[app.id].path = folder / extractFilename(first.path)
    saved[app.id].version = none(string)
    lib.saveRecords(saved)
    let second = e.install("1.1.0")
    saved = lib.records
    saved[app.id].previousVersion = none(string)  # as older versions of AppGlider saved it
    lib.saveRecords(saved)
    check second.previous == folder / extractFilename(first.path)
    lib.rollback(app)
    check e.reopened().records[app.id].version == some(UnknownVersion)

  test "a repository move that cannot be saved leaves the install owned":
    let installed = e.install("1.0.0")
    setFilePermissions(lib.dataDir, {fpUserRead, fpUserExec})
    try:
      expect CatchableError:
        discard lib.moveRepository(app.id, "someone/moved")
    finally:
      setFilePermissions(lib.dataDir, {fpUserRead, fpUserWrite, fpUserExec})
    check lib.apps.anyIt(it.id == app.id and it.repo == app.repo)
    check lib.owned(app, installed.path) == root(installed)

  test "an empty or relative XDG_DATA_HOME falls back to the home folder":
    let old = getEnv("XDG_DATA_HOME")
    defer: putEnv("XDG_DATA_HOME", old)
    for value in ["", "share"]:
      putEnv("XDG_DATA_HOME", value)
      let other = newLibrary(e.root / "other", e.root / "apps")
      check other.desktopDir == homeDirectory() / ".local/share/applications"
      free(other)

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


suite "portable mode":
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


fake.stopFake()
