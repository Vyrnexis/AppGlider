## Library launch, process tracking, reaping and force-close tests split from tlibrary.nim.

import std/[monotimes, options, os, osproc, posix, sets, streams, strtabs, strutils, times, unittest]
import appglider/core/catalog
import appglider/install/[desktopentry, launchoptions, library, processes, records, shortcuts]
import ./[fakegithub, helpers, libfixture]

var fake = startFake()

proc root(installed: Installed): string = parentDir(parentDir(installed.path))

proc start(appimage: string, stubborn = false): Process =
  ## A real process that looks started from `appimage`; a stubborn one ignores SIGTERM.
  let env = newStringTable(modeCaseSensitive)
  for k, v in envPairs(): env[k] = v
  env["APPIMAGE"] = appimage
  let command = (if stubborn: "trap '' TERM; " else: "") & "echo ready; exec sleep 60"
  result = startProcess("/bin/sh", args = ["-c", command], env = env, options = {})
  doAssert result.outputStream.readLine() == "ready"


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
