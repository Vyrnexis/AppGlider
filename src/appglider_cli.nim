## Command-line interface for AppGlider.

import std/[options, os, strutils, tables]
import appglider/version
import appglider/core/[catalog, preferences, qtini]
import appglider/github/[assets, http]
import appglider/install/[hooks, library, selfupdate, updateall]

const UsageText = """Usage: appglider <command> [options]

Commands:
  list                                 List applications in the library
  add <owner/repo> [options]           Add a GitHub repository to the library
      --name <name>                    Custom display name
      --preview                        Include prerelease builds
      --build <variant>                Preferred AppImage build variant
      --description <text>             Custom description
  install <id>                         Download and install an application
  update <id>                          Update a single installed application
  update --all                         Update all eligible installed applications
  check [<id>]                         Check for available updates

Options:
  -h, --help                           Show this help message
  -v, --version                        Show version information"""

type
  LineWriter* = proc (s: string) {.closure.}

proc silentProgress(message: string, received, total: int64) {.gcsafe.} =
  discard

proc ignoreStep(appId: string, releases: OrderedTable[string, Release],
                errors: OrderedTable[string, string]) =
  discard

proc describeError(error: ref Exception): string =
  error.msg

proc findApp(lib: Library, query: string): Option[App] =
  let catalogApps = lib.apps
  for app in catalogApps:
    if cmpIgnoreCase(app.id, query) == 0:
      return some(app)
  for app in catalogApps:
    if not app.manual and cmpIgnoreCase(app.repo, query) == 0:
      return some(app)
  none(App)

proc requireApp(lib: Library, query: string): App =
  let found = lib.findApp(query)
  if found.isNone:
    raise newException(ValueError, "Application not found in library: " & query)
  found.get

proc formatCheckLine(app: App, scanned: OrderedTable[string, Installed],
                     release: Release): string =
  if app.id in scanned:
    let item = scanned[app.id]
    if item.version.isSome:
      let current = item.version.get
      if release.newerThan(current):
        return app.id & ": " & current & " -> " & release.version
      return app.id & ": up to date (" & current & ")"
    return app.id & ": installed -> " & release.version
  app.id & ": not installed -> " & release.version

proc cmdList(lib: Library, emitOut: LineWriter): int =
  let catalogApps = lib.apps
  if catalogApps.len == 0:
    emitOut("No applications in library.")
    return 0
  let recs = lib.records
  let installed = lib.scan(recs)
  let missingApps = lib.missing(recs)
  for app in catalogApps:
    let status =
      if app.id in installed:
        installed[app.id].version.get("installed")
      elif app.id in missingApps:
        "missing"
      else:
        "not installed"
    let source = if app.manual: app.file else: app.repo
    var line = app.id & "\t" & app.name & "\t" & status & "\t" & source
    var markers: seq[string]
    if app.includePrereleases:
      markers.add "[preview]"
    if app.holdUpdates:
      markers.add "[held]"
    if markers.len > 0:
      line.add "\t" & markers.join(" ")
    emitOut(line)
  0

proc cmdAdd(args: openArray[string], lib: Library,
            emitOut, emitErr: LineWriter): int =
  var
    nameOpt = none(string)
    preview = false
    buildVariant = ""
    description = ""
    positionals: seq[string]
    afterDoubleDash = false
    i = 0
  while i < args.len:
    let arg = args[i]
    if not afterDoubleDash and arg == "--":
      afterDoubleDash = true
    elif not afterDoubleDash and arg.startsWith("-"):
      if arg == "--preview":
        preview = true
      elif arg == "--name":
        if i + 1 >= args.len:
          emitErr("Missing value for --name")
          return 2
        inc i
        nameOpt = some(args[i])
      elif arg.startsWith("--name="):
        nameOpt = some(arg["--name=".len .. ^1])
      elif arg == "--build":
        if i + 1 >= args.len:
          emitErr("Missing value for --build")
          return 2
        inc i
        buildVariant = args[i]
      elif arg.startsWith("--build="):
        buildVariant = arg["--build=".len .. ^1]
      elif arg == "--description":
        if i + 1 >= args.len:
          emitErr("Missing value for --description")
          return 2
        inc i
        description = args[i]
      elif arg.startsWith("--description="):
        description = arg["--description=".len .. ^1]
      else:
        emitErr("Unknown option for add: " & arg)
        return 2
    else:
      positionals.add arg
    inc i

  if positionals.len != 1:
    emitErr("Usage: appglider add <owner/repo> [--name <name>] [--preview] [--build <variant>] [--description <text>]")
    return 2

  let app = customApp(positionals[0], nameOpt, includePrereleases = preview,
                      buildVariant = buildVariant, description = description)
  lib.addRepository(app)
  emitOut("Added " & app.name & " (" & app.id & ")")
  0

proc cmdInstall(args: openArray[string], lib: Library,
                emitOut, emitErr: LineWriter): int =
  if args.len == 0:
    emitErr("Usage: appglider install <id>")
    return 2
  for arg in args:
    if arg.startsWith("-"):
      emitErr("Unknown option for install: " & arg)
      return 2
  if args.len != 1:
    emitErr("Usage: appglider install <id>")
    return 2

  let app = requireApp(lib, args[0])
  if app.manual:
    raise newException(ValueError,
      app.name & " was added from a local file and cannot be installed from GitHub.")
  var active = app
  let release = lib.followingMoves(app, proc (current: App): Release =
    active = current
    lib.latestRelease(current, nil))
  var warnings: seq[string]
  let installed = lib.install(active, release, nil, silentProgress, warnings)
  emitOut("Installed " & active.name & " " & release.version & " -> " & installed.path)
  for w in warnings:
    emitErr("Warning: " & w)
  0

proc cmdUpdateOne(query: string, lib: Library,
                  emitOut, emitErr: LineWriter): int =
  let app = requireApp(lib, query)
  if app.manual:
    raise newException(ValueError,
      app.name & " was added from a local file and cannot be updated from GitHub.")
  let scanned = lib.scan()
  if app.id notin scanned:
    raise newException(ValueError, app.name & " is not installed.")
  let installed = scanned[app.id]
  var active = app
  let release = lib.followingMoves(app, proc (current: App): Release =
    active = current
    lib.latestRelease(current, nil))
  if release.newerThan(installed.version):
    var warnings: seq[string]
    discard lib.install(active, release, nil, silentProgress, warnings)
    let oldVer = installed.version.get("unknown")
    emitOut("Updated " & active.name & " " & oldVer & " -> " & release.version)
    for w in warnings:
      emitErr("Warning: " & w)
  else:
    let curVer = installed.version.get(release.version)
    emitOut(active.name & " is up to date (" & curVer & ")")
  0

proc cmdUpdateAll(lib: Library, emitOut, emitErr: LineWriter): int =
  let scanned = lib.scan()
  var targets: seq[App]
  var versions = initTable[string, Option[string]]()
  var byId = initTable[string, App]()
  for app in lib.apps:
    byId[app.id] = app
    if not app.manual and not app.holdUpdates and app.id in scanned:
      targets.add app
      versions[app.id] = scanned[app.id].version
  if targets.len == 0:
    emitOut("No installed applications to update.")
    return 0

  let run = runUpdateAll(lib, targets, versions, nil, silentProgress,
                         ignoreStep, describeError)
  for id in run.updated:
    let name = byId[id].name
    let oldVer = versions.getOrDefault(id).get("unknown")
    let newVer = if id in run.releases: run.releases[id].version else: "latest"
    emitOut("Updated " & name & " " & oldVer & " -> " & newVer)
  for id in run.skippedRunning:
    emitOut("Skipped " & byId[id].name & " (running)")
  for id, choice in run.buildChoices:
    emitErr("Build choice required for " & byId[id].name & ": " & choice.msg)
  for id, warning in run.warnings:
    emitErr("Warning (" & byId[id].name & "): " & warning)
  for id, msg in run.errors:
    emitErr("Error (" & byId[id].name & "): " & msg)
  if run.stopped.len > 0:
    emitErr("Stopped: " & run.stopped)
  if run.updated.len == 0 and run.skippedRunning.len == 0 and
      run.buildChoices.len == 0 and run.errors.len == 0 and run.stopped.len == 0:
    emitOut("All applications are up to date.")
  if run.errors.len > 0 or run.stopped.len > 0: 1 else: 0

proc cmdUpdate(args: openArray[string], lib: Library,
               emitOut, emitErr: LineWriter): int =
  var
    allFlag = false
    positionals: seq[string]
  for arg in args:
    if arg == "--all":
      allFlag = true
    elif arg.startsWith("-"):
      emitErr("Unknown option for update: " & arg)
      return 2
    else:
      positionals.add arg
  if (allFlag and positionals.len > 0) or (not allFlag and positionals.len != 1):
    emitErr("Usage: appglider update <id> | appglider update --all")
    return 2
  if allFlag:
    cmdUpdateAll(lib, emitOut, emitErr)
  else:
    cmdUpdateOne(positionals[0], lib, emitOut, emitErr)

proc cmdCheck(args: openArray[string], lib: Library,
              emitOut, emitErr: LineWriter): int =
  var positionals: seq[string]
  for arg in args:
    if arg.startsWith("-"):
      emitErr("Unknown option for check: " & arg)
      return 2
    positionals.add arg
  if positionals.len > 1:
    emitErr("Usage: appglider check [<id>]")
    return 2

  let scanned = lib.scan()
  if positionals.len == 1:
    let app = requireApp(lib, positionals[0])
    if app.manual:
      raise newException(ValueError,
        app.name & " was added from a local file and cannot be checked on GitHub.")
    let release = lib.followingMoves(app, proc (current: App): Release =
      lib.latestRelease(current, nil))
    emitOut(formatCheckLine(app, scanned, release))
    return 0

  var targets: seq[App]
  for app in lib.apps:
    if not app.manual:
      targets.add app
  if targets.len == 0:
    emitOut("No applications to check.")
    return 0

  var hadError = false
  for app in targets:
    try:
      let release = lib.followingMoves(app, proc (current: App): Release =
        lib.latestRelease(current, nil))
      emitOut(formatCheckLine(app, scanned, release))
    except RateLimited, Unreachable:
      emitErr(getCurrentExceptionMsg())
      hadError = true
      break
    except CatchableError as e:
      emitErr(app.id & ": " & e.msg)
      hadError = true
  if hadError: 1 else: 0

proc defaultOut(s: string) =
  stdout.writeLine(s)

proc defaultErr(s: string) =
  stderr.writeLine(s)

proc runCli*(args: openArray[string], lib: Library,
             outLine: proc (s: string) {.closure.} = nil,
             errLine: proc (s: string) {.closure.} = nil): int =
  ## Runs one CLI invocation against `lib` and returns the process exit code.
  let emitOut: LineWriter = if outLine != nil: outLine else: defaultOut
  let emitErr: LineWriter = if errLine != nil: errLine else: defaultErr

  if args.len == 0:
    emitErr(UsageText)
    return 2

  let cmd = args[0]
  if cmd in ["-h", "--help"]:
    if args.len > 1:
      emitErr("Unexpected arguments after " & cmd)
      return 2
    emitOut(UsageText)
    return 0
  if cmd in ["-v", "--version"]:
    if args.len > 1:
      emitErr("Unexpected arguments after " & cmd)
      return 2
    emitOut("AppGlider " & appVersion)
    return 0

  let rest = if args.len > 1: args[1 .. ^1] else: @[]
  try:
    case cmd
    of "list":
      if rest.len > 0:
        emitErr("Usage: appglider list")
        return 2
      return cmdList(lib, emitOut)
    of "add":
      return cmdAdd(rest, lib, emitOut, emitErr)
    of "install":
      return cmdInstall(rest, lib, emitOut, emitErr)
    of "update":
      return cmdUpdate(rest, lib, emitOut, emitErr)
    of "check":
      return cmdCheck(rest, lib, emitOut, emitErr)
    else:
      emitErr("Unknown command: " & cmd)
      return 2
  except CatchableError as e:
    emitErr(e.msg)
    return 1

proc runCliMain*(args: openArray[string]): int =
  let home = getHomeDir()
  var xdgData = getEnv("XDG_DATA_HOME")
  if xdgData.len == 0 or not xdgData.isAbsolute:
    xdgData = home / ".local" / "share"
  var xdgConfig = getEnv("XDG_CONFIG_HOME")
  if xdgConfig.len == 0 or not xdgConfig.isAbsolute:
    xdgConfig = home / ".config"

  let dataDir = xdgData / "appglider"
  let confPath = xdgConfig / "AppGlider" / "AppGlider.conf"
  let prefs = loadQtIni(confPath)
  let appsDir = installFolder(prefs, dataDir / "apps")
  let cmds = installCommands(prefs)

  let lib = newLibrary(dataDir, appsDir)
  let client = newGitHubClient(lib.cacheDir, useToken = true)
  defer:
    free(lib)
    free(client)
  lib.setInstallCommands(hooks.InstallCommands(before: cmds.before, after: cmds.after))
  lib.runningImage = proc (): string = selfupdate.runningImage().get("")
  lib.useClient(client)

  runCli(args, lib)

when isMainModule:
  quit(runCliMain(commandLineParams()))
