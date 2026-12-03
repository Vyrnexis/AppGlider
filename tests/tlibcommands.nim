## Library install-command hook tests split from tlibrary.nim.

import std/[monotimes, options, os, posix, sequtils, strutils, tables, times, unittest]
import appglider/core/[cancel, catalog]
import appglider/install/[hooks, library, records]
import ./[fakegithub, helpers, libfixture]

var fake = startFake()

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


fake.stopFake()
