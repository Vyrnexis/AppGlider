## Unit tests for install/selfupdate.nim, ported from Python's test_self_update.py
## and test_move_self.py.
##
## Skipped from Python (GUI / other modules):
## - test_self_update.py:
##   - WindowTests (PySide6 LauncherWindow / Settings / About / banner / tray GUI tests)
##   - WaitingForTheLockTests (SingleInstance / app.acquire_instance tests)
##   - CleanupTests.test_startup_skips_the_cleanup_in_smoke_mode (app.remove_replaced_image)
## - test_move_self.py:
##   - PlaceTests (install/place.py)
##   - OwnRepositoryTests (library.add_repository / plan_import / AddPage GUI)
##   - MoveSelfTests UI tests (LauncherWindow / SettingsPage / MessageBox; the two pure
##     record_move + cleanup tests are ported below)

import std/[algorithm, json, options, os, posix, strutils, tables, times, unittest]
import appglider/core/[cancel, catalog, preferences, qtini]
import appglider/github/[assets, download, http, versions]
import appglider/install/selfupdate
import ./[fakegithub, helpers, libfixture]

const
  TagBaseUrl = "https://github.com/Vyrnexis/AppGlider/releases/tag/"
  AssetBaseUrl = "https://github.com/Vyrnexis/AppGlider/releases/download/"
  TestVersion = "0.8.1"

proc appgliderRelease(version = "0.9.1", payload = "", useCustomPayload = false,
                      name = "", prerelease = false, digest = ""): tuple[release: Release, data: string] =
  let data = if useCustomPayload: payload else: appimageBytes("new appglider")
  let file = if name.len > 0: name else: "AppGlider-" & version & "-x86_64.AppImage"
  let sha = if digest.len > 0: digest else: sha256Hex(data)
  let rel = initRelease(
    version,
    file,
    AssetBaseUrl & "v" & version & "/" & file,
    int64(data.len),
    sha,
    prerelease,
  )
  (rel, data)

proc leftovers(folder, keep: string): seq[string] =
  ## Names of every AppGlider file in a folder other than the one that should be there.
  let keepAbs = normalizedPath(absolutePath(keep))
  for _, entry in walkDir(folder):
    let name = extractFilename(entry)
    let stripped = name.toLowerAscii.strip(leading = true, trailing = false, chars = {'.'})
    if stripped.startsWith("appglider") and normalizedPath(absolutePath(entry)) != keepAbs:
      result.add(name)
  result.sort()

proc fileModeBits(path: string): uint32 =
  var st: Stat
  doAssert posix.stat(path.cstring, st) == 0
  uint32(st.st_mode) and 0o777'u32

proc fileMtimeNs(path: string): tuple[sec, nsec: int64] =
  var st: Stat
  doAssert posix.stat(path.cstring, st) == 0
  (int64(st.st_mtim.tv_sec), int64(st.st_mtim.tv_nsec))

proc resetHooks() =
  testRunningHook = nil
  testFreeSpaceHook = nil
  testCheckAppImageHook = nil
  testDownloadHook = nil
  testLatestReleaseHook = nil

template raisesWith(Exc: typedesc, needle: string, body: untyped) =
  var raised = false
  var err = ""
  try:
    body
  except Exc as e:
    raised = true
    err = e.msg
  check raised
  check needle in err

let fake = startFake()

suite "PureTests":
  setup:
    fake.clearRoutes()
    resetHooks()

  test "only a strictly newer stable tag is offered":
    let cases = [
      ("v0.9.1", some("0.9.1")),
      ("0.9.1", some("0.9.1")),
      ("v0.8.2", some("0.8.2")),
      ("v0.8.1.1", some("0.8.1.1")),
      ("v0.10.0", some("0.10.0")),
      ("v1.0", some("1.0")),
      ("v0.8.1", none(string)),
      ("0.8.1", none(string)),
      ("v0.8", none(string)),
      ("v0.8.0", none(string)),
      ("v0.7.9", none(string)),
      ("v0.9.0-beta.1", none(string)),
      ("v1.0.0-rc.1", none(string)),
      ("garbage", none(string)),
      ("", none(string)),
    ]
    for (tag, expected) in cases:
      check newerVersion(tag, TestVersion) == expected

  test "an unreadable running version never offers anything":
    check newerVersion("v9.9.9", "development").isNone

  test "check returns the original tag only when newer":
    let client = fake.newTestClient()
    defer: free(client)
    let cancel = newCancelToken()
    defer: free(cancel)

    fake.route(
      "HEAD github.com/Vyrnexis/AppGlider/releases/latest",
      reply(302, headers = {"Location": TagBaseUrl & "v0.9.1"}),
    )
    check selfupdate.check(client, cancel, TestVersion) == some("v0.9.1")
    check fake.hits("HEAD github.com/Vyrnexis/AppGlider/releases/latest") == 1

    for tag in ["v0.8.1", "v0.7.0"]:
      fake.route(
        "HEAD github.com/Vyrnexis/AppGlider/releases/latest",
        reply(302, headers = {"Location": TagBaseUrl & tag}),
      )
      check selfupdate.check(client, cancel, TestVersion).isNone

  test "check never falls back to the api":
    let client = fake.newTestClient()
    defer: free(client)
    let cancel = newCancelToken()
    defer: free(cancel)

    fake.route("HEAD github.com/Vyrnexis/AppGlider/releases/latest", reply(404))
    raisesWith(CheckFailed, "latest release"):
      discard selfupdate.check(client, cancel, TestVersion)
    for req in fake.requests():
      check req.host != "api.github.com"

  test "a cancelled check raises instead of answering":
    let client = fake.newTestClient()
    defer: free(client)
    let cancel = newCancelToken()
    defer: free(cancel)
    cancel.cancel()

    expect Cancelled:
      discard selfupdate.check(client, cancel, TestVersion)
    check fake.requests().len == 0

  test "state describes itself":
    let dt = dateTime(2026, mMay, 4, 13, 7, 0, zone = local())
    let stamp = dt.toTime.toUnixFloat
    let image = some("/home/a/AppGlider.AppImage")

    check SelfUpdate().hint(image, currentVersion = TestVersion) == "Not checked yet"
    check SelfUpdate(checkedAt: stamp).hint(image, currentVersion = TestVersion) ==
      "Up to date \u00b7 checked 13:07"
    check SelfUpdate(checkedAt: stamp, tag: "v0.8.1").hint(image, currentVersion = TestVersion) ==
      "Up to date \u00b7 checked 13:07"

    let found = SelfUpdate(checkedAt: stamp, tag: "v0.9.1")
    check found.version(TestVersion) == "0.9.1"
    check found.url == TagBaseUrl & "v0.9.1"
    check found.hint(image, currentVersion = TestVersion) == "Version 0.9.1 is available"
    check found.hint(none(string), currentVersion = TestVersion) ==
      "Version 0.9.1 is available \u00b7 " & NoImageHint
    check SelfUpdate(checkedAt: stamp, failed: true).hint(image, currentVersion = TestVersion) ==
      "Couldn't check \u00b7 13:07"
    check SelfUpdate(checkedAt: stamp).hint(none(string), currentVersion = TestVersion) ==
      "Up to date \u00b7 checked 13:07"

  test "the notification key cannot be an app id":
    for (_, id) in KnownIds:
      check NotifyKey != id
    check ':' in NotifyKey
    check ':' notin customApp("owner/repo").id

suite "ImageTests":
  test "running image needs the appimage and an executable inside its mount":
    check runningImage(
      appImage = "/home/a b/G.AppImage",
      appDir = "/tmp/mount",
      exePath = "/tmp/mount/usr/bin/appglider",
    ) == some("/home/a b/G.AppImage")

  test "running image uses boundary-safe prefix matching and resolves symlinks":
    # Sibling folder sharing a string prefix must not match.
    check runningImage(
      appImage = "/home/a/G.AppImage",
      appDir = "/tmp/mount",
      exePath = "/tmp/mount2/usr/bin/appglider",
    ).isNone

    withTempRoot root:
      let realMount = root / "real-mount"
      let binDir = realMount / "usr" / "bin"
      createDir(binDir)
      let exe = binDir / "appglider"
      writeFile(exe, "x")
      let linkMount = root / "link-mount"
      createSymlink(realMount, linkMount)
      check runningImage(
        appImage = root / "AppGlider.AppImage",
        appDir = linkMount,
        exePath = exe,
      ) == some(root / "AppGlider.AppImage")

  test "other ways of starting have no image":
    check runningImage(
      appImage = "/other.AppImage",
      appDir = "/tmp/other",
      exePath = "/project/.venv/bin/appglider",
    ).isNone
    check runningImage(
      appImage = "",
      appDir = "/tmp/mount",
      exePath = "/tmp/mount/usr/bin/appglider",
    ).isNone
    check runningImage(
      appImage = "/a.AppImage",
      appDir = "",
      exePath = "/tmp/mount/usr/bin/appglider",
    ).isNone

  test "canReplace needs a regular file in a writable folder":
    withTempRoot root:
      let folder = root / "apps"
      createDir(folder)
      let image = folder / "AppGlider.AppImage"
      check not canReplace(image)  # missing
      writeFile(image, "x")
      check canReplace(image)
      check not canReplace(folder)  # a folder is not an image
      if posix.geteuid() != 0:
        doAssert posix.chmod(folder.cstring, Mode(0o500)) == 0
        try:
          check not canReplace(image)
        finally:
          discard posix.chmod(folder.cstring, Mode(0o700))
        check canReplace(image)

suite "DownloadTests":
  setup:
    fake.clearRoutes()
    resetHooks()

  template withDownloadEnv(body: untyped) =
    withTempRoot root:
      let folder {.inject.} = root / "apps"
      createDir(folder)
      var image {.inject.} = folder / "AppGlider.AppImage"
      writeFile(image, appimageBytes("running"))
      doAssert posix.chmod(image.cstring, Mode(0o755)) == 0
      var beforeBytes {.inject.} = readFile(image)
      var beforeMtime {.inject.} = fileMtimeNs(image)
      var messages {.inject.}: seq[tuple[msg: string, got, total: int64]]
      let cancel {.inject.} = newCancelToken()
      let client {.inject.} = fake.newTestClient(root / "client-cache")
      var latestCalls {.inject.} = 0
      var lastApp {.inject.}: App
      var lastCache {.inject.} = ""
      try:
        proc fetch(relAndData: tuple[release: Release, data: string],
                   tag = "v0.9.1"): Downloaded {.inject.} =
          let (rel, data) = relAndData
          fake.serve(rel, data)
          testLatestReleaseHook = proc (c: GitHubClient, a: App, tok: CancelToken,
                                        cache: string): Release =
            inc latestCalls
            lastApp = a
            lastCache = cache
            rel
          let progress: Progress = proc (m: string, r, t: int64) {.closure, gcsafe.} =
            {.cast(gcsafe).}:
              messages.add((m, r, t))
          downloadUpdate(client, image, tag, folder / "cache", cancel, progress, TestVersion)

        proc assertUntouched() {.inject.} =
          check readFile(image) == beforeBytes
          check fileMtimeNs(image) == beforeMtime
          check leftovers(folder, image).len == 0

        body
      finally:
        resetHooks()
        free(client)
        free(cancel)

  test "the file lands next to the running image verified and executable":
    withDownloadEnv:
      let (rel, data) = appgliderRelease()
      let done = fetch((rel, data))
      let target = folder / "AppGlider-0.9.1-x86_64.AppImage"
      check done == Downloaded(old: image, new: target, version: "0.9.1")
      check readFile(target) == data
      check fileModeBits(target) == 0o755'u32
      check leftovers(folder, image) == @[extractFilename(target)]
      check readFile(image) == beforeBytes
      check messages.len > 0
      for m in messages:
        check m.msg == "Downloading AppGlider 0.9.1\u2026"
      check lastApp.repo == "vyrnexis/appglider"
      check not lastApp.includePrereleases
      check lastCache == folder / "cache"

  test "end-to-end download through real latestRelease and FakeGitHub":
    withDownloadEnv:
      let (rel, data) = appgliderRelease()
      let app = customApp(SelfUpdateRepo, "AppGlider")
      fake.routeLatest(app, rel)
      fake.serve(rel, data)
      let progress: Progress = proc (m: string, r, t: int64) {.closure, gcsafe.} =
        {.cast(gcsafe).}:
          messages.add((m, r, t))
      let done = downloadUpdate(client, image, "v0.9.1", folder / "cache", cancel, progress, TestVersion)
      let target = folder / "AppGlider-0.9.1-x86_64.AppImage"
      check done == Downloaded(old: image, new: target, version: "0.9.1")
      check readFile(target) == data
      check fileModeBits(target) == 0o755'u32

  test "the release keeps its own name when it follows the pattern":
    withDownloadEnv:
      for (name, expected) in [
        ("appglider-0.9.1-X86_64.appimage", "appglider-0.9.1-X86_64.appimage"),
        ("AppGlider-0.9.1.AppImage", "AppGlider-0.9.1.AppImage"),
        ("Something-else.AppImage", "AppGlider-0.9.1-x86_64.AppImage"),
      ]:
        let rd = appgliderRelease(name = name)
        check extractFilename(fetch(rd).new) == expected
        removeFile(folder / expected)

  test "a wrong checksum leaves nothing behind":
    withDownloadEnv:
      var err = ""
      try:
        discard fetch(appgliderRelease(digest = repeat('0', 64)))
      except ValueError as e:
        err = e.msg
      check "did not match the checksum" in err
      assertUntouched()

  test "a download without an appimage header is refused":
    withDownloadEnv:
      var err = ""
      try:
        discard fetch(appgliderRelease(payload = "not an appimage at all, just text",
                                       useCustomPayload = true))
      except ValueError as e:
        err = e.msg
      check "AppImage" in err
      assertUntouched()

      var header = appimageBytes()
      header[18] = '\x01'
      header[19] = '\x00'
      err = ""
      try:
        discard fetch(appgliderRelease(payload = header, useCustomPayload = true))
      except ValueError as e:
        err = e.msg
      check "architecture" in err
      assertUntouched()

  test "a published checksum is required":
    withDownloadEnv:
      var (rel, data) = appgliderRelease()
      rel.sha256 = ""
      var err = ""
      try:
        discard fetch((rel, data))
      except ValueError as e:
        err = e.msg
      check "checksum" in err
      assertUntouched()

  test "a size that differs from the published one is refused":
    withDownloadEnv:
      let (rel, data) = appgliderRelease()
      raisesWith(ValueError, "size did not match the published size"):
        discard fetch((rel, data & "extra"))
      assertUntouched()

  test "a cancel leaves nothing behind":
    withDownloadEnv:
      cancel.cancel()
      expect Cancelled:
        discard fetch(appgliderRelease())
      assertUntouched()

  test "a cancel after the last byte still leaves nothing":
    withDownloadEnv:
      let rd = appgliderRelease()
      testCheckAppImageHook = proc (path: string) =
        cancel.cancel()
      expect Cancelled:
        discard fetch(rd)
      assertUntouched()

  test "only a newer stable tag is ever downloaded":
    withDownloadEnv:
      for tag in ["v0.8.1", "0.8.1", "v0.8.0", "v0.9.0-beta.1", "garbage", ""]:
        latestCalls = 0
        var err = ""
        try:
          discard fetch(appgliderRelease(), tag = tag)
        except ValueError as e:
          err = e.msg
        check "newer stable" in err
        check latestCalls == 0
        assertUntouched()

  test "the release must be the one the check found":
    withDownloadEnv:
      var err = ""
      try:
        discard fetch(appgliderRelease(version = "0.9.2"), tag = "v0.9.1")
      except ValueError as e:
        err = e.msg
      check "0.9.2 is now the latest" in err
      assertUntouched()

      err = ""
      try:
        discard fetch(appgliderRelease(version = "0.9.1", prerelease = true), tag = "v0.9.1")
      except ValueError as e:
        err = e.msg
      check "0.9.1 is now the latest" in err
      assertUntouched()

  test "an existing file of that name is replaced only after verification":
    withDownloadEnv:
      let target = folder / "AppGlider-0.9.1-x86_64.AppImage"
      writeFile(target, "stale partial copy")
      raisesWith(ValueError, "did not match the checksum"):
        discard fetch(appgliderRelease(digest = repeat('1', 64)))
      check readFile(target) == "stale partial copy"
      raisesWith(ValueError, "AppImage"):
        discard fetch(appgliderRelease(payload = "junk that is not an appimage",
                                       useCustomPayload = true))
      check readFile(target) == "stale partial copy"
      check leftovers(folder, image) == @[extractFilename(target)]
      let (rel, data) = appgliderRelease()
      check readFile(fetch((rel, data)).new) == data
      check leftovers(folder, image) == @[extractFilename(target)]

  test "a symbolic link or folder of that name is left alone":
    withDownloadEnv:
      let elsewhere = folder / "elsewhere"
      writeFile(elsewhere, "precious")
      let link = folder / "AppGlider-0.9.1-x86_64.AppImage"
      createSymlink(elsewhere, link)
      var err = ""
      try:
        discard fetch(appgliderRelease())
      except ValueError as e:
        err = e.msg
      check "plain file" in err
      check readFile(elsewhere) == "precious"
      check symlinkExists(link)
      removeFile(link)

      createDir(link)
      err = ""
      try:
        discard fetch(appgliderRelease())
      except ValueError as e:
        err = e.msg
      check "plain file" in err
      removeDir(link)
      assertUntouched()

  test "the running image is never the target":
    withDownloadEnv:
      removeFile(image)
      let running = folder / "AppGlider-0.9.1-x86_64.AppImage"
      writeFile(running, appimageBytes("running"))
      image = running
      beforeBytes = readFile(running)
      beforeMtime = fileMtimeNs(running)
      var err = ""
      try:
        discard fetch(appgliderRelease())
      except ValueError as e:
        err = e.msg
      check "already called" in err
      assertUntouched()

  test "not enough free space stops before anything is written":
    withDownloadEnv:
      testFreeSpaceHook = proc (path: string): int64 = 10'i64
      var err = ""
      try:
        discard fetch(appgliderRelease())
      except ValueError as e:
        err = e.msg
      check "free disk space" in err
      assertUntouched()

  test "progress and cancel reach the download":
    withDownloadEnv:
      let (rel, _) = appgliderRelease()
      testLatestReleaseHook = proc (c: GitHubClient, a: App, tok: CancelToken,
                                    cache: string): Release = rel
      testDownloadHook = proc (c: GitHubClient, r: Release, dest: string,
                               tok: CancelToken, prog: Progress) =
        writeFile(dest, "partial")
        cancel.cancel()
        checkCancel(tok)
      expect Cancelled:
        discard downloadUpdate(client, image, "v0.9.1", folder, cancel, noProgress, TestVersion)
      assertUntouched()

suite "CleanupTests":
  const
    NewName = "AppGlider-0.9.1-x86_64.AppImage"
    OldName = "AppGlider-0.8.1-x86_64.AppImage"

  setup:
    resetHooks()

  template withCleanupEnv(body: untyped) =
    withTempRoot root:
      let folder {.inject.} = root / "apps"
      createDir(folder)
      var settings {.inject.} = initQtIni()
      proc make(name, extra: string, dir = folder): string {.inject.} =
        let p = dir / name
        writeFile(p, appimageBytes(extra))
        p

      let image {.inject.} = make(NewName, "new")
      let old {.inject.} = make(OldName, "old")
      var isRunningFlag {.inject.} = false
      var runningCalls {.inject.}: seq[string]
      var currentImage {.inject.} = some(image)

      testRunningHook = proc (p: string): bool =
        runningCalls.add(p)
        isRunningFlag

      proc setRec(oldPath, readyPath: string, version = "0.9.1") {.inject.} =
        settings.setSelfReplaced(oldPath)
        settings.setSelfReady(readyPath)
        settings.setSelfVersion(version)

      proc keys(): Table[string, string] {.inject.} =
        for k in [ReplacedKey, ReadyKey, VersionKey]:
          if settings.contains(k):
            result[k] = settings.getStr(k)

      proc refused(oldPath: string) {.inject.} =
        setRec(oldPath, image)
        cleanup(settings, currentImage)
        check symlinkExists(oldPath) or fileExists(oldPath) or dirExists(oldPath)
        check keys().len == 0

      setRec(old, image)
      try:
        body
      finally:
        resetHooks()

  test "the replaced file is deleted once the new one runs":
    withCleanupEnv:
      cleanup(settings, currentImage)
      check not fileExists(old)
      check fileExists(image)
      check keys().len == 0
      var names: seq[string]
      for _, p in walkDir(folder): names.add(extractFilename(p))
      check names == @[NewName]

  test "a name in other case still counts":
    withCleanupEnv:
      let older = make("appglider-0.7.0-X86_64.APPIMAGE", "older")
      setRec(older, image)
      cleanup(settings, currentImage)
      check not fileExists(older)

  test "a file in another folder is kept":
    withCleanupEnv:
      let other = root / "other"
      createDir(other)
      refused(make(OldName, "elsewhere", other))

  test "a file that is not named like a release is kept":
    withCleanupEnv:
      for name in ["notes.AppImage", "AppGlider.AppImage", "AppGlider-0.8.1.txt", "Other-1.AppImage"]:
        refused(make(name, "mine"))

  test "a symbolic link is kept with its target":
    withCleanupEnv:
      let target = make("AppGlider-0.1.0-x86_64.AppImage", "target")
      let link = folder / OldName
      removeFile(old)
      createSymlink(target, link)
      refused(link)
      check fileExists(target)

  test "a file that is not an appimage is kept":
    withCleanupEnv:
      writeFile(old, "my own notes, saved under that name")
      refused(old)
      check readFile(old) == "my own notes, saved under that name"

  test "a folder is kept":
    withCleanupEnv:
      removeFile(old)
      createDir(old)
      refused(old)

  test "a file that is still running is kept and remembered":
    withCleanupEnv:
      isRunningFlag = true
      forget(settings, ReadyKey, selfupdate.VersionKey)
      cleanup(settings, currentImage)
      check fileExists(old)
      check keys()[ReplacedKey] == old
      check runningCalls == @[old]
      isRunningFlag = false
      cleanup(settings, currentImage)  # the next start
      check not fileExists(old)
      check ReplacedKey notin keys()

  test "after a restart the old file still closing is removed on a later try":
    withCleanupEnv:
      isRunningFlag = true
      cleanup(settings, currentImage)
      check fileExists(old)
      check keys() == {ReplacedKey: old}.toTable
      isRunningFlag = false
      cleanup(settings, currentImage)
      check not fileExists(old)
      check keys().len == 0

  test "the running image itself is never deleted":
    withCleanupEnv:
      refused(image)
      check fileExists(image)

  test "without an appimage nothing is touched":
    withCleanupEnv:
      currentImage = none(string)
      let before = keys()
      cleanup(settings, currentImage)
      check fileExists(old)
      check keys() == before

  test "a vanished old file clears its record":
    withCleanupEnv:
      forget(settings, ReadyKey, selfupdate.VersionKey)
      removeFile(old)
      cleanup(settings, currentImage)
      check ReplacedKey notin keys()

  test "a vanished new file forgets everything and deletes nothing":
    withCleanupEnv:
      let ready = folder / "AppGlider-0.9.9-x86_64.AppImage"
      setRec(old, ready)
      cleanup(settings, currentImage)
      check fileExists(old)
      check keys().len == 0

  test "other files are never deleted":
    withCleanupEnv:
      let extra1 = make("AppGlider-0.7.0-x86_64.AppImage", "user's older download")
      let extra2 = make("Other.AppImage", "unrelated")
      cleanup(settings, currentImage)
      check not fileExists(old)
      check fileExists(extra1)
      check fileExists(extra2)

  test "nothing recorded means nothing happens":
    withCleanupEnv:
      forget(settings)
      cleanup(settings, currentImage)
      check fileExists(old)

  test "starting the old image while ready is pending keeps replaced and the old file":
    withCleanupEnv:
      cleanup(settings, some(old))
      check fileExists(old)
      check fileExists(image)
      check keys() == {ReplacedKey: old, ReadyKey: image, VersionKey: "0.9.1"}.toTable

  test "starting the ready image after starting the old one deletes the old file and clears keys":
    withCleanupEnv:
      cleanup(settings, some(old))
      check fileExists(old)
      check keys()[ReplacedKey] == old
      cleanup(settings, some(image))
      check not fileExists(old)
      check fileExists(image)
      check keys().len == 0

  test "a third copy in the same folder while ready is pending deletes nothing":
    withCleanupEnv:
      let third = make("AppGlider-0.7.0-x86_64.AppImage", "third")
      cleanup(settings, some(third))
      check fileExists(old)
      check fileExists(image)
      check fileExists(third)
      check keys() == {ReplacedKey: old, ReadyKey: image, VersionKey: "0.9.1"}.toTable

suite "ReadyTests":
  setup:
    resetHooks()

  template withReadyEnv(body: untyped) =
    withTempRoot root:
      var settings {.inject.} = initQtIni()
      let image {.inject.} = root / "AppGlider-0.8.1-x86_64.AppImage"
      writeFile(image, appimageBytes())
      let newImg {.inject.} = root / "AppGlider-0.9.1-x86_64.AppImage"
      writeFile(newImg, appimageBytes("new"))
      settings.setSelfReplaced(image)
      settings.setSelfReady(newImg)
      settings.setSelfVersion("0.9.1")
      var currentImage {.inject.} = some(image)
      body

  test "a downloaded newer file is ready":
    withReadyEnv:
      check readyUpdate(settings, currentImage, TestVersion) ==
        some(Ready(path: newImg, version: "0.9.1"))

  test "a vanished file clears the records":
    withReadyEnv:
      removeFile(newImg)
      check readyUpdate(settings, currentImage, TestVersion).isNone
      for key in [ReadyKey, ReplacedKey, VersionKey]:
        check not settings.contains(key)

  test "a file that is no longer an appimage or newer is not offered":
    withReadyEnv:
      writeFile(newImg, "garbage")
      check readyUpdate(settings, currentImage, TestVersion).isNone
      check not settings.contains(ReadyKey)
      writeFile(newImg, appimageBytes())
      record(settings, Downloaded(old: image, new: newImg, version: "0.8.1"))
      check readyUpdate(settings, currentImage, TestVersion).isNone

  test "the running file is not its own update":
    withReadyEnv:
      currentImage = some(newImg)
      check readyUpdate(settings, currentImage, TestVersion).isNone

  test "without an appimage nothing is offered and nothing is cleared":
    withReadyEnv:
      currentImage = none(string)
      check readyUpdate(settings, currentImage, TestVersion).isNone
      check settings.contains(ReadyKey)

  test "hint":
    withReadyEnv:
      check SelfUpdate(checkedAt: 1.0, tag: "v0.9.1").hint(
        some(image), "0.9.1", currentVersion = TestVersion
      ) == "Version 0.9.1 is ready \u00b7 restart to use it"

suite "MoveSelfCleanupTests":
  const Name = "AppGlider-0.9.7-x86_64.AppImage"

  setup:
    resetHooks()

  test "the new copy removes the old file from the other folder":
    withTempRoot root:
      let apps = root / "apps"
      let downloads = root / "Downloads"
      createDir(apps)
      createDir(downloads)
      let image = downloads / Name
      writeFile(image, appimageBytes("me"))
      let newCopy = apps / Name
      writeFile(newCopy, appimageBytes("me"))
      let conf = root / "s.ini"
      var settings = initQtIni()
      testRunningHook = proc (p: string): bool = false
      try:
        recordMove(settings, image, newCopy, conf)
        check fileExists(conf)
        cleanup(settings, some(newCopy), conf)
        check not fileExists(image)
        check fileExists(newCopy)
        for key in [ReplacedKey, ReadyKey, MovedKey]:
          check not settings.contains(key)
        let reloaded = loadQtIni(conf)
        for key in [ReplacedKey, ReadyKey, MovedKey]:
          check not reloaded.contains(key)
      finally:
        resetHooks()

  test "a file in another folder is still kept after an update":
    withTempRoot root:
      let apps = root / "apps"
      let downloads = root / "Downloads"
      createDir(apps)
      createDir(downloads)
      let image = downloads / Name
      writeFile(image, appimageBytes("me"))
      let newCopy = apps / Name
      writeFile(newCopy, appimageBytes("me"))
      var settings = initQtIni()
      settings.setSelfReplaced(image)
      settings.setSelfReady(newCopy)
      cleanup(settings, some(newCopy))
      check fileExists(image)

  test "record discards a previous pending update file before overwriting":
    withTempRoot root:
      let apps = root / "apps"
      createDir(apps)
      let running = apps / "AppGlider-0.8.1-x86_64.AppImage"
      let firstNew = apps / "AppGlider-0.9.0-x86_64.AppImage"
      let secondNew = apps / "AppGlider-0.9.1-x86_64.AppImage"
      writeFile(running, appimageBytes("0.8.1"))
      writeFile(firstNew, appimageBytes("0.9.0"))
      writeFile(secondNew, appimageBytes("0.9.1"))
      var settings = initQtIni()
      testRunningHook = proc (p: string): bool = false
      try:
        record(settings, Downloaded(old: running, new: firstNew, version: "0.9.0"))
        record(settings, Downloaded(old: running, new: secondNew, version: "0.9.1"))
        check fileExists(running)
        check not fileExists(firstNew)
        check fileExists(secondNew)
        check selfReady(settings) == secondNew
        check selfVersion(settings) == "0.9.1"
      finally:
        resetHooks()

suite "PendingAndPersistenceTests":
  const
    RunningName = "AppGlider-0.8.1-x86_64.AppImage"
    OlderName = "AppGlider-0.7.0-x86_64.AppImage"
    PendingName = "AppGlider-0.9.0-x86_64.AppImage"
    NextName = "AppGlider-0.9.1-x86_64.AppImage"

  setup:
    resetHooks()
    testRunningHook = proc (p: string): bool = false

  teardown:
    resetHooks()

  template withPendingEnv(body: untyped) =
    withTempRoot root:
      let apps {.inject.} = root / "apps"
      let downloads {.inject.} = root / "Downloads"
      createDir(apps)
      createDir(downloads)
      proc make(path: string): string {.inject.} =
        writeFile(path, appimageBytes(path))
        path
      let image {.inject.} = make(apps / RunningName)
      let conf {.inject.} = root / "s.ini"
      var settings {.inject.} = initQtIni()
      body

  proc stored(conf: string): seq[string] =
    let saved = loadQtIni(conf)
    for key in [ReplacedKey, ReadyKey, selfupdate.VersionKey, MovedKey]:
      if saved.contains(key): result.add key

  test "a new record removes the file an earlier update still had to replace":
    withPendingEnv:
      let older = make(apps / OlderName)
      let next = make(apps / NextName)
      settings.setSelfReplaced(older)
      record(settings, Downloaded(old: image, new: next, version: "0.9.1"))
      check not fileExists(older)
      check fileExists(image)
      check fileExists(next)

  test "after a move the file left in the other folder is removed by the next record":
    withPendingEnv:
      let left = make(downloads / OlderName)
      let next = make(apps / NextName)
      recordMove(settings, left, image)
      record(settings, Downloaded(old: image, new: next, version: "0.9.1"))
      check not fileExists(left)
      check fileExists(image)
      check not settings.contains(MovedKey)

  test "without a move a replaced file in another folder is left alone":
    withPendingEnv:
      let elsewhere = make(downloads / OlderName)
      settings.setSelfReplaced(elsewhere)
      record(settings, Downloaded(old: image, new: make(apps / NextName), version: "0.9.1"))
      check fileExists(elsewhere)

  test "a pending file that is running is not removed":
    withPendingEnv:
      let older = make(apps / OlderName)
      let pending = make(apps / PendingName)
      settings.setSelfReplaced(older)
      settings.setSelfReady(pending)
      testRunningHook = proc (p: string): bool = p == pending
      record(settings, Downloaded(old: image, new: make(apps / NextName), version: "0.9.1"))
      check fileExists(pending)
      check not fileExists(older)

  test "a pending file that is the file being kept under another name is not removed":
    withPendingEnv:
      let next = make(apps / NextName)
      let alias = apps / PendingName
      createHardlink(next, alias)
      settings.setSelfReady(alias)
      record(settings, Downloaded(old: image, new: next, version: "0.9.1"))
      check fileExists(alias)
      check fileExists(next)

  test "recording a move removes an update that was never started":
    withPendingEnv:
      let pending = make(apps / PendingName)
      let moved = make(downloads / RunningName)
      record(settings, Downloaded(old: image, new: pending, version: "0.9.0"))
      recordMove(settings, image, moved, conf)
      check not fileExists(pending)
      check fileExists(image)
      check fileExists(moved)
      check selfReady(loadQtIni(conf)) == moved

  test "cleanup saves the settings when the new file vanished":
    withPendingEnv:
      let older = make(apps / OlderName)
      record(settings, Downloaded(old: older, new: apps / NextName, version: "0.9.1"), conf)
      check stored(conf) == @[ReplacedKey, ReadyKey, selfupdate.VersionKey]
      cleanup(settings, some(image), conf)
      check stored(conf).len == 0
      check fileExists(older)

  test "a dangling link where the new file should be keeps the records":
    withPendingEnv:
      let older = make(apps / OlderName)
      let link = apps / NextName
      createSymlink(root / "nowhere", link)
      record(settings, Downloaded(old: older, new: link, version: "0.9.1"), conf)
      cleanup(settings, some(image), conf)
      check selfReady(settings) == link
      check selfReplaced(settings) == older
      check stored(conf) == @[ReplacedKey, ReadyKey, selfupdate.VersionKey]
      check symlinkExists(link)
      check fileExists(older)

  test "cleanup saves that the update arrived while the old file still runs":
    withPendingEnv:
      let older = make(apps / OlderName)
      record(settings, Downloaded(old: older, new: image, version: "0.9.1"), conf)
      testRunningHook = proc (p: string): bool = p == older
      cleanup(settings, some(image), conf)
      check stored(conf) == @[ReplacedKey]
      check selfReplaced(loadQtIni(conf)) == older
      check fileExists(older)

  test "a symbolic link is not offered as a ready update":
    withPendingEnv:
      let target = make(downloads / NextName)
      let link = apps / NextName
      createSymlink(target, link)
      record(settings, Downloaded(old: image, new: link, version: "0.9.1"), conf)
      check readyUpdate(settings, some(image), TestVersion, conf).isNone
      check not settings.contains(ReadyKey)
      check symlinkExists(link)
      check fileExists(target)

  test "a file not named like an AppGlider release is not offered":
    withPendingEnv:
      let other = make(apps / "Other-0.9.1-x86_64.AppImage")
      record(settings, Downloaded(old: image, new: other, version: "0.9.1"), conf)
      check readyUpdate(settings, some(image), TestVersion, conf).isNone
      check not settings.contains(ReadyKey)
      check fileExists(other)

  test "a ready update that is forgotten is forgotten in the settings file too":
    withPendingEnv:
      let next = make(apps / NextName)
      record(settings, Downloaded(old: image, new: next, version: "0.9.1"), conf)
      check readyUpdate(settings, some(image), TestVersion, conf).isSome
      check stored(conf) == @[ReplacedKey, ReadyKey, selfupdate.VersionKey]
      removeFile(next)
      check readyUpdate(settings, some(image), TestVersion, conf).isNone
      check stored(conf).len == 0

stopFake(fake)
