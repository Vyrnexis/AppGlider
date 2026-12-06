## The Settings, entry point and AppGlider-file rules of tests/test_app.py, test_gui.py,
## test_add_settings_ux.py, test_polish.py, test_move_self.py and test_self_update.py that
## need no window. Test names are the Python ones in words.

import std/[monotimes, options, os, osproc, posix, strutils, tables, times, unittest]
import appglider/bootstrap
import appglider/core/[cancel, catalog, catalogfile, preferences, qtini]
import appglider/github/[http, versions]
import appglider/install/[hooks, library, processes, records, selfupdate, shortcuts]
import appglider/ui/viewlogic
import appglider/ui/mainwindow/settingshelpers
import ./[fakegithub, helpers, libfixture]

var fake = startFake()

const imageName = "AppGlider-0.9.7-x86_64.AppImage"

template withLib(e, body: untyped) =
  let e = newLibEnv(fake)
  try:
    body
  finally:
    e.close()

proc packagedEnv(image: string): seq[(string, Option[string])] =
  ## The variables of a start from `image`: this test binary then lies in its mount.
  @[("APPIMAGE", some(image)), ("APPDIR", some(parentDir(getAppFilename())))]

proc waitFor(path: string, seconds = 10.0): bool =
  let deadline = getMonoTime() + initDuration(nanoseconds = int64(seconds * 1e9))
  while not fileExists(path) and getMonoTime() < deadline:
    sleep(10)
  fileExists(path)

type Move = object
  source, apps: string

proc moveFixture(root: string): Move =
  result = Move(source: root / "Downloads" / imageName, apps: root / "Apps")
  createDir(parentDir(result.source))
  createDir(result.apps)
  writeFile(result.source, appimageBytes("me"))

suite "entry points":
  test "packaged shortcut points at the original image with spaces":
    withEnv(packagedEnv("/home/a b/AppGlider.AppImage")):
      check launcherCommand() == @["/home/a b/AppGlider.AppImage"]

  test "foreign AppImage environment does not replace the development command":
    withEnv([("APPIMAGE", some("/other.AppImage")), ("APPDIR", some("/tmp/other"))]):
      check launcherCommand() == @[getAppFilename()]

suite "install folder":
  test "a folder inside AppImageLauncher's own shows a warning":
    withTempRoot dir:
      let theirs = dir / "Applications"
      createDir(theirs / "appglider")
      createDir(dir / "elsewhere")
      createDir(dir / "bin")
      discard script(dir / "bin", "AppImageLauncher", "exit 0\n")
      writeFile(dir / "appimagelauncher.cfg",
                "[AppImageLauncher]\ndestination = " & theirs & "\n")
      withEnv([("PATH", some(dir / "bin")), ("XDG_CONFIG_HOME", some(dir))]):
        check "AppImageLauncher" in sharedFolderWarning(theirs / "appglider")
        check "AppImageLauncher" in sharedFolderWarning(theirs)
        check sharedFolderWarning(dir / "elsewhere") == ""

  test "an invalid folder shows an error and keeps the previous one":
    withTempRoot dir:
      writeFile(dir / "settings.ini", "")
      for (path, message) in [("", "Enter an absolute path"),
                              ("relative/path", "Enter an absolute path"),
                              ("/bad\npath", "control characters"),
                              (dir / "settings.ini", "is a file")]:
        let checked = checkedFolder(path)
        check checked.folder == ""
        check message in checked.problem
      createDir(dir / "good-apps")
      check checkedFolder(dir / "good-apps") == (dir / "good-apps", "")

  test "a missing folder is not applied and says why":
    withTempRoot dir:
      let checked = checkedFolder(dir / "nowhere")
      check checked.problem == ""
      check "does not exist" in folderChangeProblem(checked.folder, false, false, false)

  test "an existing folder is applied":
    withTempRoot dir:
      createDir(dir / "elsewhere")
      let checked = checkedFolder("  " & dir / "elsewhere" & "/  ")
      check checked == (dir / "elsewhere", "")
      check folderChangeProblem(checked.folder, false, false, false) == ""

  test "folder changes wait for a running task":
    withTempRoot dir:
      check "install or update" in folderChangeProblem(dir, true, false, false)
      check "update check" in folderChangeProblem(dir, false, true, false)
      check "current task" in folderChangeProblem(dir, false, false, true)
      check folderChangeProblem(dir, false, false, false) == ""

  test "an unwritable folder is refused":
    withTempRoot dir:
      let folder = dir / "locked"
      createDir(folder)
      setFilePermissions(folder, {fpUserRead, fpUserExec})
      try:
        if posix.access(folder.cstring, posix.W_OK) == 0:
          skip()  # permissions are not enforced for this user
        else:
          let refused = checkedFolder(folder / "apps" / "deeper")
          check refused.folder == ""
          check "can't write" in refused.problem
          check checkedFolder(dir / "new" / "apps").folder == dir / "new" / "apps"
      finally:
        setFilePermissions(folder, {fpUserRead, fpUserWrite, fpUserExec})

suite "space used":
  test "storage space used with an empty library":
    withLib e:
      check computeSpaceEntries(e.lib).len == 0
      check computeSpaceEntries(nil).len == 0
      check formatBytes(0) == "0 B"

  test "storage space used order and sizes with rollback":
    withLib e:
      let single = starter[1]
      let oldData = "v1" & repeat('x', 200_000)
      let newData = "v2" & repeat('y', 100_000)
      let singleData = "v3" & repeat('z', 500_000)
      discard e.install("1.0.0", oldData)
      discard e.install("1.1.0", newData)
      # Roll back: 1.0.0 is in use and the newer 1.1.0 is the kept copy.
      e.lib.rollback(app)
      let rolled = e.lib.scan()[app.id]
      check rolled.version == some("1.0.0")
      check previousCopy(some(rolled)).get.version == "1.1.0"
      discard e.install("1.0.0", singleData, target = single)
      let entries = computeSpaceEntries(e.lib)
      check entries.len == 2
      check entries[0].name == single.name  # the largest total first
      check entries[0].activeBytes == appimageBytes(singleData).len
      check entries[0].prevBytes == 0
      check entries[1].name == app.name
      check entries[1].activeBytes == appimageBytes(oldData).len
      check entries[1].prevBytes == appimageBytes(newData).len

suite "install commands":
  test "refused commands say not saved and that the old one is used":
    let before = preferences.InstallCommands(before: "echo old")
    let quotes = planInstallCommand(before, ckBefore, "echo 'open")
    check quotes.outcome.problem ==
      "Not saved: check the quotes. The previous command is still used."
    check not quotes.outcome.changed
    check quotes.commands == before
    check planInstallCommand(before, ckBefore, "nosuchprogram-xyz {file}").outcome.problem ==
      "Not saved: nosuchprogram-xyz was not found. The previous command is still used."

  test "a saved command is reported once":
    let first = planInstallCommand(preferences.InstallCommands(), ckBefore, "echo {file}")
    check first.outcome.changed
    check first.outcome.problem == ""
    let again = planInstallCommand(first.commands, ckBefore, "echo {file}")
    check not again.outcome.changed  # nothing changed: no new "Saved"

  test "command rows save and apply":
    withLib e:
      var settings = initQtIni()
      proc enter(kind: CommandKind, text: string) =
        let (outcome, commands) = planInstallCommand(
          preferences.installCommands(settings), kind, text)
        if outcome.changed:
          setInstallCommands(settings, commands)
          e.lib.setInstallCommands(
            hooks.InstallCommands(before: commands.before, after: commands.after))
      enter(ckBefore, "  echo {file}  ")
      enter(ckAfter, "echo done")
      check preferences.installCommands(settings) ==
        preferences.InstallCommands(before: "echo {file}", after: "echo done")
      check e.lib.installCommands.before == "echo {file}"
      check e.lib.installCommands.after == "echo done"
      enter(ckAfter, "")
      check e.lib.installCommands.after == ""

  test "an invalid command shows the problem and keeps the old one":
    var commands = planInstallCommand(preferences.InstallCommands(), ckBefore,
                                      "echo {file}").commands
    let bad = planInstallCommand(commands, ckBefore, "echo 'unclosed")
    check bad.outcome.problem.len > 0
    check bad.commands.before == "echo {file}"
    let good = planInstallCommand(commands, ckBefore, "echo again")
    check good.outcome.problem == ""
    check good.commands.before == "echo again"

  test "the install commands reader ignores bad values":
    check preferences.installCommands(initQtIni()) == preferences.InstallCommands()
    let settings = parseQtIni("[install]\nbefore-command=a, b\nafter-command=\"  x  \"\n")
    check preferences.installCommands(settings) == preferences.InstallCommands(after: "x")

  test "saved commands apply at startup":
    withTempRoot dir:
      var settings = initQtIni()
      settings.setStr("install/before-command", " echo {file} ")
      settings.setStr("install/after-command", "echo hi")
      let (lib, client) = openLibrary(dir / "data", settings)
      defer:
        free(lib)
        free(client)
      check lib.installCommands.before == "echo {file}"
      check lib.installCommands.after == "echo hi"

suite "window size":
  test "the preferred window size is limited to the screen":
    check fitSize(1040, 816, 1366, 728) == (1040, 655)
    check fitSize(1040, 816, 1024, 700) == (921, 630)
    check fitSize(1040, 816, 2560, 1400) == (1040, 816)
    check startWindowSize("", some((width: 1366, height: 728))) == (1040, 655)
    check startWindowSize("") == (1040, 816)

  test "a saved size is restored within the screen and never below the minimum":
    check startWindowSize("1800,1200", some((width: 1366, height: 728))) == (1366, 728)
    check startWindowSize("900,600", some((width: 1366, height: 728))) == (900, 600)
    check startWindowSize("1800,1200", some((width: 800, height: 500))) == (860, 560)
    check startWindowSize("", some((width: 800, height: 500))) == (860, 560)

  test "the window size is remembered between launches":
    withTempRoot dir:
      var settings = initQtIni()
      settings.setStr("window/nim-rect", windowSizeText(860, 600).get)
      settings.save(dir / "settings.ini")
      let saved = savedWindowSize(loadQtIni(dir / "settings.ini").getStr("window/nim-rect"))
      check saved.get == (860, 600)
      check windowSizeText(640, 480).isNone
      check savedWindowSize("100,100").get == (860, 560)
      check savedWindowSize("nonsense").isNone
      check savedWindowSize("").isNone

  test "window geometry restores normal size and maximized state separately":
    let hd = some((width: 1920, height: 1080))
    check startWindowGeometry("1100,720", false, hd) == (1100, 720, false)
    check startWindowGeometry("1100,720", true, hd) == (1100, 720, true)
    let fallback = fitSize(PreferredWidth, PreferredHeight, 1920, 1080)
    check startWindowGeometry("1920,1080", false, hd) ==
      (fallback.width, fallback.height, true)
    check startWindowGeometry("1920,1080", false) == (1920, 1080, false)

suite "interface scale":
  test "APPGLIDER_SCALE accepts a number and keeps it within 0.5 to 3":
    check parseUiScale("1.5").get == 1.5'f32
    check parseUiScale("  2 \n").get == 2.0'f32
    check parseUiScale("0.25").get == 0.5'f32
    check parseUiScale("8").get == 3.0'f32
    check parseUiScale("0.5").get == 0.5'f32
    check parseUiScale("3").get == 3.0'f32

  test "APPGLIDER_SCALE ignores anything that is not a positive number":
    for raw in ["", "   ", "abc", "1.5x", "0", "-1", "nan", "NaN", "inf", "-inf", "Infinity"]:
      check parseUiScale(raw).isNone

suite "moving AppGlider":
  test "the action shows only for a packaged image outside the folder":
    withTempRoot dir:
      let move = moveFixture(dir)
      withEnv(packagedEnv(move.source)):
        check movableImageFolder(move.apps) == parentDir(move.source)
      withEnv(packagedEnv(move.apps / imageName)):
        check movableImageFolder(move.apps) == ""
      withEnv([("APPIMAGE", none(string)), ("APPDIR", none(string))]):
        check movableImageFolder(move.apps) == ""

  test "changing the folder updates the action":
    withTempRoot dir:
      let move = moveFixture(dir)
      withEnv(packagedEnv(move.source)):
        check movableImageFolder(parentDir(move.source)) == ""
        check movableImageFolder(move.apps) == parentDir(move.source)

  test "moving asks first and says what will happen":
    let image = "/home/a/Downloads/" & imageName
    let question = moveSelfQuestion("/home/a/Apps", image, targetExists = false)
    check "restarts" in question
    check image in question
    check "removed" in question
    check "replaced" notin question
    check "is replaced" in moveSelfQuestion("/home/a/Apps", image, targetExists = true)

  test "moving copies and records the new file":
    withTempRoot dir:
      let move = moveFixture(dir)
      let placed = copySelfInto(move.source, move.apps)
      check placed == move.apps / imageName
      check fileExists(move.source)
      var settings = initQtIni()
      selfupdate.recordMove(settings, move.source, placed)
      check selfReplaced(settings) == move.source
      check selfReady(settings) == placed

  test "moving replaces an older copy already in the folder":
    withTempRoot dir:
      let move = moveFixture(dir)
      writeFile(move.apps / imageName, appimageBytes("older"))
      let placed = copySelfInto(move.source, move.apps)
      check readFile(placed) == readFile(move.source)

  test "cancelling the move changes nothing":
    withTempRoot dir:
      let move = moveFixture(dir)
      let token = newCancelToken()
      defer: free(token)
      token.cancel()
      expect(Cancelled):
        discard copySelfInto(move.source, move.apps, token)
      check listed(move.apps, "").len == 0

  test "a running copy in the folder is not replaced":
    withTempRoot dir:
      let move = moveFixture(dir)
      let target = move.apps / imageName
      # A real program carrying the AppImage mark in the ELF header's unused bytes.
      var sleeper = findExe("sleep", followSymlinks = false)
      if sleeper.len == 0: sleeper = "/bin/sleep"
      var program = readFile(sleeper)
      program[8] = 'A'
      program[9] = 'I'
      program[10] = '\x02'
      copyFileWithPermissions(sleeper, target)
      writeFile(target, program)
      let child = startProcess(target, args = ["60"])
      try:
        let deadline = getMonoTime() + initDuration(seconds = 5)
        while not processes.running(target) and getMonoTime() < deadline:
          sleep(10)
        check processes.running(target)
        var message = ""
        try:
          discard copySelfInto(move.source, move.apps)
        except ValueError as err:
          message = err.msg
        check "is running" in message
        check readFile(target) == program
      finally:
        child.kill()
        discard child.waitForExit()
        child.close()

  test "a refused move says so":
    withTempRoot dir:
      let move = moveFixture(dir)
      writeFile(move.apps / imageName, "other")
      raisesWith(ValueError, "already exists"):
        discard copySelfInto(move.source, move.apps)
      check readFile(move.apps / imageName) == "other"

suite "AppGlider's entries and restart":
  test "an existing login entry follows the update":
    withLib e:
      let old = e.root / "AppGlider.AppImage"
      let new = e.root / "AppGlider-0.9.1-x86_64.AppImage"
      let entry = e.lib.shortcuts.enableAutostart([old])
      check updateSelfShortcuts(e.lib.shortcuts, new).len == 0
      let lines = readFile(entry).splitLines
      check "Exec=\"env\" \"APPIMAGELAUNCHER_DISABLE=1\" \"" & new & "\" \"--tray\"" in lines
      check "X-AppGlider=true" in lines
      let menuEntry = readFile(e.lib.desktopDir / "appglider.desktop").splitLines
      check "Exec=\"env\" \"APPIMAGELAUNCHER_DISABLE=1\" \"" & new & "\"" in menuEntry

  test "a foreign login entry is left alone":
    withLib e:
      let entry = e.lib.autostartDir / "appglider.desktop"
      write(entry, "[Desktop Entry]\nExec=something-else\n")
      check updateSelfShortcuts(e.lib.shortcuts, e.root / "new.AppImage").len == 0
      check readFile(entry) == "[Desktop Entry]\nExec=something-else\n"

  test "a foreign menu entry is left alone and reported":
    withLib e:
      let entry = e.lib.desktopDir / "appglider.desktop"
      write(entry, "[Desktop Entry]\nExec=theirs\n")
      let problems = updateSelfShortcuts(e.lib.shortcuts, e.root / "new.AppImage")
      check problems.len == 1
      check "The menu shortcut was not updated" in problems[0]
      check readFile(entry) == "[Desktop Entry]\nExec=theirs\n"

  test "a downloaded update with a foreign menu entry says what was not updated":
    withLib e:
      let entry = e.lib.desktopDir / "appglider.desktop"
      write(entry, "[Desktop Entry]\nExec=theirs\n")
      var settings = initQtIni()
      let done = Downloaded(old: e.root / "AppGlider.AppImage",
                            new: e.root / "AppGlider-0.9.1-x86_64.AppImage", version: "0.9.1")
      let note = takeDownloadedSelf(e.lib.shortcuts, settings, "", done)
      check note.startsWith("AppGlider 0.9.1 is ready. The menu shortcut was not updated: ")
      check readFile(entry) == "[Desktop Entry]\nExec=theirs\n"
      check selfReady(settings) == done.new

  test "a downloaded update with nothing to report restarts at once":
    withLib e:
      var settings = initQtIni()
      let done = Downloaded(old: e.root / "AppGlider.AppImage",
                            new: e.root / "AppGlider-0.9.1-x86_64.AppImage", version: "0.9.1")
      check takeDownloadedSelf(e.lib.shortcuts, settings, e.root / "settings.ini", done) == ""
      check selfReplaced(loadQtIni(e.root / "settings.ini")) == done.old

  test "restart starts the new image in a clean environment":
    withTempRoot dir:
      let image = script(dir, "new.AppImage",
        "{ echo \"args=$*\"; echo \"cwd=$(pwd)\"; env; } > \"" & dir / "seen.part\"\n" &
        "mv \"" & dir / "seen.part\" \"" & dir / "seen\"\n")
      withEnv([("APPIMAGE", some("/old.AppImage")), ("APPDIR", some("/old")),
               ("HOME", some(dir))]):
        startImage(image)
        check waitFor(dir / "seen")
      let seen = readFile(dir / "seen").splitLines
      check "args=--after-update" in seen
      check "cwd=" & expandFilename(dir) in seen
      check "HOME=" & dir in seen
      for line in seen:
        check not line.startsWith("APPIMAGE=")
        check not line.startsWith("APPDIR=")

  test "restart starts a real detached process":
    withTempRoot dir:
      let marker = dir / "started"
      startImage(script(dir, "new.AppImage", "touch \"" & marker & "\"\n"))
      check waitFor(marker)

  test "restart fails when the new image cannot start":
    withTempRoot dir:
      expect(CatchableError):
        startImage(dir / "gone.AppImage")

suite "catalog export":
  test "export writes a catalog that imports back":
    withLib e:
      e.lib.addRepository(customApp("owner/one", some("One"), true, "One.AppImage"))
      let (dest, entries) = exportCatalog(e.lib, e.root / "out")
      check dest == e.root / "out.toml"
      check entries == starter.len + 1
      let text = readFile(dest)
      check text.startsWith("# AppGlider catalog")
      check "repo = \"owner/one\"" in text
      check "stable_only = false" in text
      let other = makeTestLibrary(e.root / "other")
      defer: free(other)
      check other.importCatalog(catalogfile.read(dest).entries).new.len == entries
      createDir(e.root / "blocked.toml")  # a folder cannot be written as a file
      expect(CatchableError):
        discard exportCatalog(e.lib, e.root / "blocked.toml")
