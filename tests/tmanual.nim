## Tests for install/manual: adding, replacing, removing and forgetting apps added from a file.
##
## Python test coverage map:
##
## From tests/test_manual_apps.py (all non-GUI cases deferred from tplace.nim):
## - IdAndStorageTests (4 cases): ported
## - AddFileTests (remaining 5 cases): ported
## - ReplaceTests (5 cases): ported
##
## From tests/test_file_flow.py (all non-GUI cases deferred from tplace.nim):
## - LegacyFolderTests (1 case): ported
## - CancelCopyTests.test_add_and_replace_stop_when_cancelled_and_clean_up: ported
## - IdentifyAfterAddTests (3 cases): ported
##
## From tests/test_install_fixes.py (all non-GUI manual cases deferred from tlibrary.nim):
## - FolderNameTests (2 cases): ported
## - AddFileCommitTests (3 cases): ported
## - ForgetAndRollbackTests (2 cases): ported
##
## Additional unit coverage:
## - Before- and after-install hook behavior on addFile and replaceFile
## - Validation, error handling, icon identification, and removeFileApp edge cases

import std/[algorithm, json, options, os, posix, sequtils, strutils, tables, unittest]
import appglider/core/[cancel, catalog]
import appglider/github/versions
import appglider/install/[desktopentry, hooks, library, manual, place, records]
import ./[helpers, libfixture]

const
  SampleName = "Sketchpad-1.2.0-x86_64.AppImage"
  TinyPng =
    "\x89\x50\x4e\x47\x0d\x0a\x1a\x0a\x00\x00\x00\x0d\x49\x48\x44\x52" &
    "\x00\x00\x00\x01\x00\x00\x00\x01\x08\x06\x00\x00\x00\x1f\x15\xc4" &
    "\x89\x00\x00\x00\x0d\x49\x44\x41\x54\x78\x9c\x63\xb0\xdc\x7c\xfd" &
    "\x3f\x00\x05\xaf\x02\xc3\xa0\xfd\x96\xfa\x00\x00\x00\x00\x49\x45" &
    "\x4e\x44\xae\x42\x60\x82"

type
  ManualEnv = object
    root*, downloads*: string
    lib*: Library

proc newManualEnv(stocked = true): ManualEnv =
  let root = tempRoot("appglider-manual-")
  let downloads = root / "Downloads"
  createDir(downloads)
  let lib = makeTestLibrary(root)
  if stocked:
    discard stock(lib)
  ManualEnv(root: root, downloads: downloads, lib: lib)

proc close(e: ManualEnv) =
  resetManualTestHooks()
  free(e.lib)
  removeDir(e.root)

proc source(e: ManualEnv, name = SampleName, payload = "one"): string =
  result = e.downloads / name
  writeFile(result, appimageBytes(payload))

proc addSample(e: ManualEnv, name = SampleName, payload = "one",
               version = "1.2.0"): tuple[app: App, source: string] =
  let src = e.source(name, payload)
  let app = manualApp("Sketchpad", extractFilename(src))
  discard e.lib.addFile(app, src, version, none(string))
  (app, src)

template withManualEnv(stocked: bool, envName, body: untyped) =
  let envName = newManualEnv(stocked)
  try:
    body
  finally:
    envName.close()

template raisesWith(exc: typedesc, part: string, body: untyped) =
  var raised = false
  try:
    body
  except exc as err:
    raised = true
    check part in err.msg
  check raised

proc subdirs(folder: string): seq[string] =
  for kind, name in walkDir(folder, relative = true):
    if kind == pcDir:
      result.add name
  result.sort()

proc fileMode(path: string): uint32 =
  var st: Stat
  doAssert posix.lstat(path.cstring, st) == 0
  uint32(st.st_mode) and 0o777'u32

proc isManualZeroFolder(name: string): bool =
  name.len == 12 and name.startsWith("0.0+") and
    name[4 .. ^1].allIt(it in {'0'..'9', 'a'..'f'})

# --------------------------------------------------------- IdAndStorageTests

suite "IdAndStorageTests":
  test "ids cannot collide with repository ids":
    let app = manualApp("A", "a.AppImage")
    check isManualId(app.id)
    check app.id != manualApp("A", "a.AppImage").id
    check not validAppId(app.id)  # never a repository id
    check app.manual
    for bad in ["a.txt", "/x/a.AppImage", ".AppImage", ".hidden.AppImage"]:
      expect ValueError:
        discard manualApp("A", bad)
    expect ValueError:
      discard manualApp("A", "a.AppImage", some("github-x__y"))

  test "storage round trip and old data still loads":
    withManualEnv true, env:
      let repoFile = env.lib.dataDir / "repositories.json"
      let before = readFile(repoFile)
      let (app, _) = env.addSample()
      let entries = parseJson(readFile(repoFile))
      check entries[^1] == %*{"id": app.id, "name": "Sketchpad", "file": SampleName}
      let beforeEntries = parseJson(before)
      check entries.len == beforeEntries.len + 1
      for i in 0 ..< beforeEntries.len:
        check entries[i] == beforeEntries[i]
      check loadApps(repoFile)[^1] == app
      let allApps = env.lib.apps
      check allApps[0 ..< allApps.len - 1] == starter
      check allApps[^1] == app

  test "bad file entries are refused and the file preserved":
    withManualEnv true, env:
      let path = env.lib.dataDir / "repositories.json"
      writeFile(path, $(%*[ %*{"id": "github-a__b", "name": "X", "file": SampleName} ]))
      raisesWith(ValueError, "preserved"):
        discard loadApps(path)

  test "export skips manual apps and import ignores them":
    withManualEnv true, env:
      discard env.addSample()
      let exported = env.lib.exportEntries()
      check exported.len == starter.len
      let plan = env.lib.planImport(exported)
      check plan.new.len == 0

# --------------------------------------------------------- AddFileTests

suite "AddFileTests":
  test "add copies the file under the marker and leaves the original":
    withManualEnv true, env:
      let (app, src) = env.addSample()
      let installed = env.lib.records[app.id]
      check installed.managed
      check installed.path == resolved(env.lib.appsDir) / app.id / "1.2.0" / SampleName
      check readFile(installed.path) == readFile(src)
      check (fileMode(installed.path) and 0o100'u32) != 0
      check fileExists(src)
      check installed.version == some("1.2.0")
      check fileExists(parentDir(parentDir(installed.path)) / ".appglider")
      check fileExists(env.lib.desktopDir / ("appglider-" & app.id & ".desktop"))
      check env.lib.scan()[app.id].path == installed.path

  test "unknown version and icon":
    withManualEnv true, env:
      let src = env.source("Odd.AppImage")
      let app = manualApp("Odd", extractFilename(src))
      discard env.lib.addFile(app, src, "", some(TinyPng))
      let installed = env.lib.records[app.id]
      check installed.version.isNone
      check isManualZeroFolder(extractFilename(parentDir(installed.path)))
      check fileExists(env.lib.dataDir / "icons" / (app.id & ".png"))

  test "a bad file is refused and leaves nothing":
    withManualEnv true, env:
      let bad = env.downloads / "bad.AppImage"
      writeFile(bad, "not an appimage")
      let app = manualApp("Bad", extractFilename(bad))
      expect ValueError:
        discard env.lib.addFile(app, bad, "1.0", none(string))
      check app notin env.lib.apps
      check not dirExists(env.lib.appsDir / app.id)

  test "the same file twice is refused":
    withManualEnv true, env:
      discard env.addSample()
      let copy = env.source("Copy-of-it.AppImage")
      let again = manualApp("Again", extractFilename(copy))
      raisesWith(ValueError, "already in the library"):
        discard env.lib.addFile(again, copy, "1.2.0", none(string))
      check env.lib.apps.len == starter.len + 1
      check not dirExists(env.lib.appsDir / again.id)

  test "uninstall removes the app and keeps the original":
    withManualEnv true, env:
      let (app, src) = env.addSample()
      env.lib.runningCheck = proc (path: string): bool = false
      discard env.lib.removeFileApp(app)
      check app notin env.lib.apps
      check not dirExists(env.lib.appsDir / app.id)
      check fileExists(src)

# --------------------------------------------------------- ReplaceTests

suite "ReplaceTests":
  test "replace keeps the old file for roll back":
    withManualEnv true, env:
      let (app, _) = env.addSample()
      let old = env.lib.records[app.id].path
      let newer = env.source("Sketchpad-1.3.0-x86_64.AppImage", "two")
      env.lib.replaceFile(app, newer, "1.3.0")
      let record = env.lib.records[app.id]
      check record.version == some("1.3.0")
      check record.previous == old
      check fileExists(old)
      check env.lib.apps[^1].file == extractFilename(newer)
      let copy = previousCopy(some(record))
      check copy.isSome and copy.get.version == "1.2.0"
      env.lib.rollback(app)
      let back = env.lib.records[app.id]
      check (back.path, back.version) == (old, some("1.2.0"))
      check back.previous == record.path
      let afterBack = previousCopy(some(back))
      check afterBack.isSome and afterBack.get.version == "1.3.0"

  test "a failed replace leaves a file another replace placed":
    withManualEnv true, env:
      let (app, _) = env.addSample()
      let newer = env.source("Sketchpad-1.3.0-x86_64.AppImage", "two")
      let root = parentDir(parentDir(env.lib.records[app.id].path))
      let theirs = root / "1.3.0" / extractFilename(newer)
      testManualFolder = proc (folderRoot, version, digest: string): string =
        result = manualFolder(folderRoot, version, digest)
        createDir(result)
        writeFile(theirs, readFile(newer))
      raisesWith(ValueError, "already exists"):
        env.lib.replaceFile(app, newer, "1.3.0")
      check fileExists(theirs)

  test "replace with the same file or an unknown version":
    withManualEnv true, env:
      let (app, src) = env.addSample()
      raisesWith(ValueError, "already in use"):
        env.lib.replaceFile(app, src, "1.2.0")
      let unknown = env.source("Mystery.AppImage", "three")
      env.lib.replaceFile(app, unknown, "")
      let record = env.lib.records[app.id]
      check record.version.isNone
      let copy = previousCopy(some(record))
      check copy.isSome and copy.get.version == "1.2.0"
      let newer = env.source("Sketchpad-9.AppImage", "four")
      env.lib.replaceFile(app, newer, "")
      check env.lib.records[app.id].version.isNone
      env.lib.rollback(app)
      check env.lib.records[app.id].version.isNone

  test "replace while portable data would move needs the app closed":
    withManualEnv true, env:
      let (app, _) = env.addSample()
      let old = env.lib.records[app.id].path
      createDir(old & ".home")
      let newer = env.source("Sketchpad-1.3.0-x86_64.AppImage", "two")
      env.lib.runningCheck = proc (path: string): bool = true
      expect AppRunning:
        env.lib.replaceFile(app, newer, "1.3.0")
      check env.lib.records[app.id].path == old
      env.lib.runningCheck = proc (path: string): bool = false
      env.lib.replaceFile(app, newer, "1.3.0")
      let moved = env.lib.records[app.id].path
      check dirExists(moved & ".home")

  test "replace when active file is missing keeps the previous copy":
    withManualEnv true, env:
      let (app, _) = env.addSample()
      let first = env.lib.records[app.id].path
      let second = env.source("Sketchpad-1.3.0-x86_64.AppImage", "two")
      env.lib.replaceFile(app, second, "1.3.0")
      removeFile(env.lib.records[app.id].path)
      let third = env.source("Sketchpad-1.4.0-x86_64.AppImage", "three")
      env.lib.replaceFile(app, third, "1.4.0")
      let record = env.lib.records[app.id]
      check fileExists(first)
      check (record.previous, record.previousVersion) == (first, some("1.2.0"))
      let copy = previousCopy(some(record))
      check copy.isSome
      check (copy.get.path, copy.get.version) == (first, "1.2.0")
      env.lib.rollback(env.lib.apps[^1])
      let restored = env.lib.records[app.id]
      check (restored.path, restored.version) == (first, some("1.2.0"))

# --------------------------------------------------------- LegacyFolderTests

suite "LegacyFolderTests":
  test "a folder with two plus signs is still owned but new ones are not made":
    withManualEnv true, env:
      let (app, _) = env.addSample("Old-1.0.0.AppImage", "a", "1.0.0")
      let root = parentDir(parentDir(env.lib.records[app.id].path))
      let legacy = root / "1.0.0+a+b12345678"
      createDir(legacy)
      check env.lib.owned(app, legacy / "x.AppImage") == root
      for bad in ["1.0.0+a+b+c", "nonsense", "1.0.0+"]:
        expect ValueError:
          discard env.lib.owned(app, root / bad / "x.AppImage")
      check validVersionFolder("1.0.0+a+b12345678")
      check not isVersion("1.0.0+a+b12345678")
      let nextFolder = manualFolder(root, "1.0.0+a", repeat("ab", 32))
      check isVersion(extractFilename(nextFolder))
      check extractFilename(nextFolder) == "1.0.0+a"

# --------------------------------------------------------- CancelCopyTests

suite "CancelCopyTests":
  test "add and replace stop when cancelled and clean up":
    withManualEnv true, env:
      let cancel = newCancelToken()
      defer: cancel.free()
      cancel.cancel()
      let src = env.source("Sketchpad-1.2.0.AppImage", repeat('\0', 2 * CopyChunk))
      let app = manualApp("Sketchpad", extractFilename(src))
      expect Cancelled:
        discard env.lib.addFile(app, src, "1.2.0", none(string), cancel)
      check env.lib.records.len == 0
      check not dirExists(env.root / "apps" / app.id)

      let (kept, _) = env.addSample("Kept-1.0.0.AppImage", "k", "1.0.0")
      let before = env.lib.records[kept.id]
      let newer = env.source("Kept-1.1.0.AppImage", repeat('n', 2 * CopyChunk))
      expect Cancelled:
        env.lib.replaceFile(kept, newer, "1.1.0", cancel)
      let after = env.lib.records[kept.id]
      check (after.path, after.version, after.previous) ==
        (before.path, before.version, before.previous)
      check subdirs(parentDir(parentDir(before.path))) == @[extractFilename(parentDir(before.path))]

# --------------------------------------------------------- IdentifyAfterAddTests

suite "IdentifyAfterAddTests":
  test "the real details are read from the placed copy when asked":
    withManualEnv true, env:
      let src = env.source("fancy-x86_64.AppImage")
      let app = manualApp("fancy", extractFilename(src))
      var seen: seq[string]
      testReadIdentity = proc (path: string,
                               environment: seq[(string, string)]): AppImageIdentity =
        seen.add path
        AppImageIdentity(name: "Fancy", version: "3.4.5", icon: none(string))
      discard env.lib.addFile(app, src, "", none(string), identify = true)
      let added = env.lib.apps[^1]
      let record = env.lib.records[added.id]
      check (added.name, record.version) == ("Fancy", some("3.4.5"))
      check seen == @[record.path]  # the copy, never the picked file

  test "a name the user edited is kept and nothing is read unasked":
    withManualEnv true, env:
      let src = env.source("fancy-x86_64.AppImage")
      let app = manualApp("My own name", extractFilename(src))
      testReadIdentity = proc (path: string,
                               environment: seq[(string, string)]): AppImageIdentity =
        AppImageIdentity(name: "Fancy", version: "3.4.5", icon: none(string))
      discard env.lib.addFile(app, src, "", none(string), identify = true)
      check env.lib.apps[^1].name == "My own name"

      let other = env.source("plain-x86_64.AppImage", "2")
      var called = false
      testReadIdentity = proc (path: string,
                               environment: seq[(string, string)]): AppImageIdentity =
        called = true
        AppImageIdentity()
      discard env.lib.addFile(manualApp("plain", extractFilename(other)), other, "", none(string))
      check not called

  test "replace reads the version from the placed copy":
    withManualEnv true, env:
      let (app, _) = env.addSample("A-1.0.0.AppImage", "a", "1.0.0")
      let newer = env.source("A-latest.AppImage", "b")
      testReadIdentity = proc (path: string,
                               environment: seq[(string, string)]): AppImageIdentity =
        AppImageIdentity(name: "Fancy", version: "3.4.5", icon: none(string))
      env.lib.replaceFile(app, newer, "", identify = true)
      check env.lib.records[app.id].version == some("3.4.5")

  test "identify saves embedded icon only when user gave none":
    withManualEnv true, env:
      let src = env.source("iconed-1.0.0.AppImage", "icon1")
      let app = manualApp("iconed", extractFilename(src))
      testReadIdentity = proc (path: string,
                               environment: seq[(string, string)]): AppImageIdentity =
        AppImageIdentity(name: "Iconed", version: "1.0.0", icon: some(TinyPng))
      discard env.lib.addFile(app, src, "", none(string), identify = true)
      check fileExists(env.lib.dataDir / "icons" / (app.id & ".png"))

# --------------------------------------------------------- FolderNameTests

suite "FolderNameTests":
  test "a version with build metadata still gets an owned folder":
    withManualEnv true, env:
      let (first, _) = env.addSample("One-1.0.0.AppImage", "a", "1.0.0+build5")
      let record = env.lib.records[first.id]
      let root = parentDir(parentDir(record.path))
      let folder = manualFolder(root, "1.0.0+build5", repeat("ab", 32))
      check isVersion(extractFilename(folder))
      check extractFilename(folder) == "1.0.0+build5.abababab"
      check env.lib.owned(first, folder / "x.AppImage") == root
      let plain = manualFolder(root, "1.0.0", repeat("cd", 32))
      check extractFilename(plain) == "1.0.0"
      let taken = manualFolder(root, "", repeat("cd", 32))
      check isVersion(extractFilename(taken))
      check extractFilename(taken) == "0.0+cdcdcdcd"

  test "replacing with the same version keeps the file owned":
    withManualEnv true, env:
      let (app, _) = env.addSample("A-1.0.0.AppImage", "a", "1.0.0+x")
      let newer = env.source("A-1.0.0b.AppImage", "b")
      env.lib.replaceFile(app, newer, "1.0.0+x")
      let record = env.lib.records[app.id]
      discard env.lib.owned(app, record.path)
      check isVersion(extractFilename(parentDir(record.path)))

# --------------------------------------------------------- AddFileCommitTests

suite "AddFileCommitTests":
  test "a failing shortcut keeps the committed add and warns":
    withManualEnv true, env:
      let src = env.source("Sketchpad-1.2.0.AppImage")
      let app = manualApp("Sketchpad", extractFilename(src))
      testWriteMenuEntry = proc (lib: Library, a: App, path: string): string =
        raise newException(ValueError, "no menu")
      let warning = env.lib.addFile(app, src, "1.2.0", none(string))
      check "shortcut" in warning
      let record = env.lib.records[app.id]
      check fileExists(record.path)
      check app in env.lib.apps

  test "a late failure after the saves does not delete the file":
    withManualEnv true, env:
      let src = env.source("Sketchpad-1.2.0.AppImage")
      let app = manualApp("Sketchpad", extractFilename(src))
      testUpdateDesktopDatabase = proc (lib: Library) =
        raise newException(OSError, "db")
      discard env.lib.addFile(app, src, "1.2.0", none(string))
      check fileExists(env.lib.records[app.id].path)

  test "cancelling after the saves only skips the database refresh":
    withManualEnv true, env:
      let src = env.source("Sketchpad-1.2.0.AppImage")
      let app = manualApp("Sketchpad", extractFilename(src))
      let tools = env.root / "tools"
      createDir(tools)
      let log = env.root / "database.log"
      let tool = tools / "update-desktop-database"
      writeFile(tool, "#!/bin/sh\necho run >> " & quoteShell(log) & "\n")
      setFilePermissions(tool, {fpUserRead, fpUserWrite, fpUserExec})
      let token = newCancelToken()
      defer: free(token)
      testWriteMenuEntry = proc (lib: Library, a: App, path: string): string =
        token.cancel()  # the app is already saved here
        "Sketchpad"
      let path = getEnv("PATH")
      putEnv("PATH", tools)
      defer: putEnv("PATH", path)
      check env.lib.addFile(app, src, "1.2.0", none(string), token) == ""
      check fileExists(env.lib.records[app.id].path)
      check app in env.lib.apps
      check not fileExists(log)

  test "a failure before the saves leaves nothing":
    withManualEnv true, env:
      let src = env.source("Sketchpad-1.2.0.AppImage")
      let app = manualApp("Sketchpad", extractFilename(src))
      env.lib.testHook = proc (event, path: string) =
        if event == "save":
          raise newException(OSError, "disk")
      expect OSError:
        discard env.lib.addFile(app, src, "1.2.0", none(string))
      check app notin env.lib.apps
      check not dirExists(env.lib.appsDir / app.id)

# --------------------------------------------------------- ForgetAndRollbackTests

suite "ForgetAndRollbackTests":
  test "forgetting a missing manual app removes its owned folder":
    withManualEnv true, env:
      let (app, _) = env.addSample("A-1.0.0.AppImage", "a", "1.0.0")
      let newer = env.source("A-1.1.0.AppImage", "b")
      env.lib.replaceFile(app, newer, "1.1.0")
      let record = env.lib.records[app.id]
      let root = parentDir(parentDir(record.path))
      removeFile(record.path)
      env.lib.forgetMissing(app.id)
      check not dirExists(root)
      check app.id notin env.lib.records

  test "rollback updates the file name the app shows":
    withManualEnv true, env:
      let (app, _) = env.addSample("A-1.0.0.AppImage", "a", "1.0.0")
      env.lib.replaceFile(app, env.source("A-1.1.0.AppImage", "b"), "1.1.0")
      var current: App
      for a in env.lib.apps:
        if a.id == app.id: current = a
      check current.file == "A-1.1.0.AppImage"
      env.lib.rollback(current)
      var shown: App
      for a in env.lib.apps:
        if a.id == app.id: shown = a
      check shown.file == "A-1.0.0.AppImage"
      check extractFilename(env.lib.records[app.id].path) == shown.file

# --------------------------------------------------------- Hooks and edge cases

suite "ManualHooksAndValidationTests":
  test "before-install failure stops addFile and cleans up":
    withManualEnv true, env:
      env.lib.setInstallCommands(InstallCommands(before: "sh -c 'echo blocked; exit 3'"))
      let src = env.source("Blocked-1.0.0.AppImage", "blk")
      let app = manualApp("Blocked", extractFilename(src))
      raisesWith(InstallCommandFailed, "Blocked was not added."):
        discard env.lib.addFile(app, src, "1.0.0", none(string))
      check app notin env.lib.apps
      check not dirExists(env.lib.appsDir / app.id)

  test "before-install failure stops replaceFile and keeps active version":
    withManualEnv true, env:
      let (app, _) = env.addSample("Keep-1.0.0.AppImage", "k1", "1.0.0")
      let before = env.lib.records[app.id]
      env.lib.setInstallCommands(InstallCommands(before: "sh -c 'exit 2'"))
      let newer = env.source("Keep-2.0.0.AppImage", "k2")
      raisesWith(InstallCommandFailed, "Your current version was kept."):
        env.lib.replaceFile(app, newer, "2.0.0")
      check env.lib.records[app.id].path == before.path
      check subdirs(parentDir(parentDir(before.path))) == @[extractFilename(parentDir(before.path))]

  test "after-install failure appends warning on addFile and replaceFile":
    withManualEnv true, env:
      env.lib.setInstallCommands(InstallCommands(after: "sh -c 'echo after-err; exit 4'"))
      let src = env.source("Warn-1.0.0.AppImage", "w1")
      let app = manualApp("Warn", extractFilename(src))
      var warnings: seq[string]
      discard env.lib.addFile(app, src, "1.0.0", none(string), nil, false, nil, warnings)
      check warnings.len == 1
      check "after-install command failed" in warnings[0]
      check app in env.lib.apps

      let newer = env.source("Warn-2.0.0.AppImage", "w2")
      env.lib.replaceFile(app, newer, "2.0.0", nil, false, nil, warnings)
      check warnings.len == 2
      check "after-install command failed" in warnings[1]
      check env.lib.records[app.id].version == some("2.0.0")

  test "validation rejects bad versions, symlinks, mismatched names and non-manual replace":
    withManualEnv true, env:
      raisesWith(ValueError, "not one AppGlider can read"):
        discard manualVersion("not-a-version")
      check manualVersion("") == ""
      check manualVersion("1.2.3") == "1.2.3"

      let src = env.source("Good-1.0.0.AppImage", "g")
      let link = env.downloads / "Link.AppImage"
      createSymlink(src, link)
      raisesWith(ValueError, "not a plain file"):
        discard sourceDigest(link)
      raisesWith(ValueError, "not a plain file"):
        discard sourceDigest(env.downloads)

      let wrongApp = manualApp("Other", "Other.AppImage")
      raisesWith(ValueError, "Invalid file details"):
        discard env.lib.addFile(wrongApp, src, "1.0.0", none(string))

      # Repository app cannot be replaced by a file.
      raisesWith(ValueError, "Only an app added from a file"):
        env.lib.replaceFile(starter[0], src, "1.0.0")

      # Invalid filename on replaceFile is rejected.
      let (added, _) = env.addSample()
      let badName = env.downloads / "nope.txt"
      writeFile(badName, appimageBytes("nope"))
      raisesWith(ValueError, "ends in .AppImage"):
        env.lib.replaceFile(added, badName, "2.0.0")

  test "removeFileApp preserves portable note and drops repository even on cleanup OSError":
    withManualEnv true, env:
      let (app, _) = env.addSample("Port-1.0.0.AppImage", "p1", "1.0.0")
      let installed = env.lib.records[app.id].path
      createDir(installed & ".home")
      env.lib.runningCheck = proc (path: string): bool = false
      let note = env.lib.removeFileApp(app)
      check "portable data was kept" in note
      check app notin env.lib.apps

      # When remove raises OSError during cleanup (after library.json already dropped it),
      # removeFileApp still drops the repository entry and re-raises OSError.
      let (app2, _) = env.addSample("Clean-1.0.0.AppImage", "c1", "1.0.0")
      env.lib.testHook = proc (event, path: string) =
        if event == "unlink":
          raise newException(OSError, "unlink failed")
      expect OSError:
        discard env.lib.removeFileApp(app2)
      check app2 notin env.lib.apps
