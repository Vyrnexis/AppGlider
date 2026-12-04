## AppGlider GUI entry point.
## Supports `--demo`, `--smoke`, `--screenshot <path.png>`, `--theme dark|light`,
## `--accent blue|green|amber|teal`, `--page library|updates|app|add|settings`,
## `--settings-section <0..4>`, `--tray`, and `--after-update`.

import std/[json, options, os, sets, strutils, tables, tempfiles, times]
import nimvcl
import appglider_cli
import appglider/[bootstrap, instance, version]
import appglider/core/[catalog, preferences, qtini]
import appglider/github/[assets, http, releaseinfo]
import appglider/install/[library, records, selfupdate, shortcuts]
import appglider/ui/[appstatus, librarywindow, selfrules, theme]

type
  CliOptions = object
    smoke: bool
    demo: bool
    tray: bool
    afterUpdate: bool
    screenshotPath: string
    themeOverride: string
    accentOverride: string
    page: string
    settingsSection: int

proc parseSection(s: string): int =
  try:
    clamp(parseInt(s.strip()), 0, 4)
  except ValueError:
    0

proc parseCli(args: openArray[string]): CliOptions =
  var i = 0
  while i < args.len:
    let arg = args[i]
    case arg
    of "--smoke":
      result.smoke = true
    of "--demo":
      result.demo = true
    of "--tray":
      result.tray = true
    of "--after-update":
      result.afterUpdate = true
    of "--screenshot":
      if i + 1 < args.len:
        inc i
        result.screenshotPath = args[i]
    of "--theme":
      if i + 1 < args.len:
        inc i
        result.themeOverride = args[i]
    of "--accent":
      if i + 1 < args.len:
        inc i
        result.accentOverride = args[i]
    of "--page":
      if i + 1 < args.len:
        inc i
        result.page = args[i]
    of "--settings-section":
      if i + 1 < args.len:
        inc i
        result.settingsSection = parseSection(args[i])
    else:
      if arg.startsWith("--screenshot="):
        result.screenshotPath = arg["--screenshot=".len .. ^1]
      elif arg.startsWith("--theme="):
        result.themeOverride = arg["--theme=".len .. ^1]
      elif arg.startsWith("--accent="):
        result.accentOverride = arg["--accent=".len .. ^1]
      elif arg.startsWith("--page="):
        result.page = arg["--page=".len .. ^1]
      elif arg.startsWith("--settings-section="):
        result.settingsSection = parseSection(arg["--settings-section=".len .. ^1])
    inc i

proc makeDummyAppImage(appsDir: string, app: App, version, filename: string,
                       sizeBytes = 64 * 1024): string =
  let root = appsDir / app.id
  let vdir = root / version
  createDir(vdir)
  writeFile(root / ".appglider", marker(app))
  result = vdir / filename
  let header = "#!/bin/sh\n"
  let padLen = max(0, sizeBytes - header.len)
  writeFile(result, header & repeat('#', padLen))

proc populateDemo(demoRoot: string): tuple[
    lib: Library,
    settings: QtIni,
    settingsPath: string,
    statusMap: Table[string, StatusInputs],
    runningIds: HashSet[string],
] =
  let dataDir = demoRoot / "data"
  let appsDir = dataDir / "apps"
  let desktopDir = demoRoot / "applications"
  let autostartDir = demoRoot / "autostart"
  let confPath = demoRoot / "AppGlider.conf"
  createDir(dataDir)
  createDir(appsDir)
  createDir(desktopDir)
  createDir(autostartDir)

  let lib = newLibrary(dataDir, appsDir, desktopDir, autostartDir)
  let now = epochTime()
  let fakeSha = repeat("a", 64)

  # 7 realistic sample apps covering every showcase state
  let photo = customApp("storytold/photocraft", "PhotoCraft",
                        description = "Non-destructive RAW and raster photo editor")
  let vector = customApp("storytold/vectorcraft", "VectorCraft",
                         description = "Precision vector illustration studio")
  let obsidian = customApp("obsidianmd/obsidian-releases", "Obsidian",
                           description = "Local-first Markdown knowledge base")
  var blender = customApp("blender/studio-app", "Blender Studio",
                          description = "3D creation suite and animation pipeline")
  blender.holdUpdates = true
  var zed = customApp("zed-industries/zed", "Zed Preview",
                      includePrereleases = true,
                      description = "High-performance multiplayer code editor")
  let krita = manualApp("Krita Portable", "Krita-5.2.6-x86_64.AppImage",
                        appId = some("file-a1b2c3d4e5f6"))
  let freecad = customApp("FreeCAD/FreeCAD", "FreeCAD",
                          description = "Parametric 3D CAD modeler")

  let demoApps = @[photo, vector, obsidian, blender, zed, krita, freecad]
  saveApps(dataDir / "repositories.json", demoApps)
  lib.saveUpdateHold(blender.id, true)
  lib.saveReleasePreference(zed.id, true)

  # Create managed AppImage files on disk with varied sizes for Storage view
  let photoPrev = makeDummyAppImage(appsDir, photo, "1.2.9", "PhotoCraft-1.2.9-x86_64.AppImage", 180 * 1024)
  let photoPath = makeDummyAppImage(appsDir, photo, "1.3.2", "PhotoCraft-1.3.2-x86_64.AppImage", 260 * 1024)
  let vectorPath = makeDummyAppImage(appsDir, vector, "2.1.0", "VectorCraft-2.1.0-x86_64.AppImage", 210 * 1024)
  let obsidianPath = makeDummyAppImage(appsDir, obsidian, "1.7.7", "Obsidian-1.7.7.AppImage", 190 * 1024)
  let blenderPath = makeDummyAppImage(appsDir, blender, "4.2.0", "Blender-4.2.0-x86_64.AppImage", 145 * 1024)
  let zedPath = makeDummyAppImage(appsDir, zed, "0.165.0-pre.2", "Zed-0.165.0-pre.2-x86_64.AppImage", 115 * 1024)
  let kritaPath = makeDummyAppImage(appsDir, krita, "5.2.6", "Krita-5.2.6-x86_64.AppImage", 85 * 1024)

  var recs = initOrderedTable[string, Installed]()
  recs[photo.id] = Installed(
    path: photoPath,
    version: some("1.3.2"),
    managed: true,
    previous: photoPrev,
    previousVersion: some("1.2.9"),
  )
  recs[vector.id] = Installed(path: vectorPath, version: some("2.1.0"), managed: true)
  recs[obsidian.id] = Installed(path: obsidianPath, version: some("1.7.7"), managed: true)
  recs[blender.id] = Installed(path: blenderPath, version: some("4.2.0"), managed: true)
  recs[zed.id] = Installed(path: zedPath, version: some("0.165.0-pre.2"),
                           managed: true, prerelease: true)
  recs[krita.id] = Installed(path: kritaPath, version: some("5.2.6"), managed: true)
  lib.saveRecords(recs)

  var settings = initQtIni()
  setPinnedApps(settings, [photo.id, vector.id].toHashSet)
  settings.save(confPath)

  var statusMap = initTable[string, StatusInputs]()

  proc mkRelease(app: App, ver, name: string, pre = false, notes = "",
                 published = "2026-10-19"): Release =
    initRelease(
      version = ver,
      name = name,
      url = "https://github.com/" & app.repo & "/releases/download/v" & ver & "/" & name,
      size = 64_000_000,
      sha256 = fakeSha,
      prerelease = pre,
      isLatest = not pre,
      notes = notes,
      published = published,
    )

  # 1. PhotoCraft: pinned + update available (1.3.2 -> 1.4.0) with rich Markdown notes
  const photoNotes =
    "## Highlights\n" &
    "- Faster RAW demosaicing\n" &
    "- **Improved** color grading pipeline with `LUT` support\n" &
    "- Fixed export crash on HiDPI displays\n" &
    "- See [full changelog](https://github.com/artcraft/photocraft/releases/tag/v1.4.0)\n" &
    "- Added Wayland fractional scaling"
  let photoRel = mkRelease(photo, "1.4.0", "PhotoCraft-1.4.0-x86_64.AppImage",
                           notes = photoNotes)
  let photoBeta = mkRelease(photo, "1.5.0-beta.1", "PhotoCraft-1.5.0-beta.1-x86_64.AppImage",
                            pre = true, published = "2026-11-02")
  statusMap[photo.id] = StatusInputs(
    installed: some(recs[photo.id]),
    release: some(photoRel),
    info: some(ReleaseInfo(
      stable: some(ReleaseOption(version: "1.4.0", release: some(photoRel))),
      preview: some(ReleaseOption(version: "1.5.0-beta.1", release: some(photoBeta))),
      checkedAt: now,
    )),
  )

  # 2. VectorCraft: up to date (2.1.0)
  let vectorRel = mkRelease(vector, "2.1.0", "VectorCraft-2.1.0-x86_64.AppImage")
  statusMap[vector.id] = StatusInputs(
    installed: some(recs[vector.id]),
    release: some(vectorRel),
    info: some(ReleaseInfo(
      stable: some(ReleaseOption(version: "2.1.0", release: some(vectorRel))),
      checkedAt: now,
    )),
  )

  # 3. Obsidian: running (1.7.7)
  let obsRel = mkRelease(obsidian, "1.7.7", "Obsidian-1.7.7.AppImage")
  statusMap[obsidian.id] = StatusInputs(
    installed: some(recs[obsidian.id]),
    release: some(obsRel),
    info: some(ReleaseInfo(
      stable: some(ReleaseOption(version: "1.7.7", release: some(obsRel))),
      checkedAt: now,
    )),
  )

  # 4. Blender Studio: held with newer version out (4.2.0, 4.3.1 out)
  let blenderRel = mkRelease(blender, "4.3.1", "Blender-4.3.1-x86_64.AppImage")
  statusMap[blender.id] = StatusInputs(
    installed: some(recs[blender.id]),
    release: some(blenderRel),
    info: some(ReleaseInfo(
      stable: some(ReleaseOption(version: "4.3.1", release: some(blenderRel))),
      checkedAt: now,
    )),
  )

  # 5. Zed Preview: preview channel (0.165.0-pre.2)
  let zedRel = mkRelease(zed, "0.165.0-pre.2", "Zed-0.165.0-pre.2-x86_64.AppImage", pre = true)
  statusMap[zed.id] = StatusInputs(
    installed: some(recs[zed.id]),
    release: some(zedRel),
    info: some(ReleaseInfo(
      preview: some(ReleaseOption(version: "0.165.0-pre.2", release: some(zedRel))),
      checkedAt: now,
    )),
  )

  # 6. Krita Portable: manual file app
  statusMap[krita.id] = StatusInputs(
    installed: some(recs[krita.id]),
  )

  # 7. FreeCAD: not installed
  statusMap[freecad.id] = StatusInputs()

  let runningIds = [obsidian.id].toHashSet
  (lib, settings, confPath, statusMap, runningIds)

proc findIconsDir(): string =
  let appDir = getEnv("APPDIR")
  var candidates: seq[string]
  if appDir.len > 0:
    candidates.add appDir / "usr" / "share" / "appglider" / "assets" / "icons"
  candidates.add parentDir(getAppDir()) / "share" / "appglider" / "assets" / "icons"
  candidates.add getAppDir() / "src" / "appglider" / "assets" / "icons"
  candidates.add parentDir(getAppDir()) / "src" / "appglider" / "assets" / "icons"
  candidates.add parentDir(currentSourcePath()) / "appglider" / "assets" / "icons"
  for dir in candidates:
    if dir.len > 0 and fileExists(dir / "appglider.png"):
      return dir
  ""

proc wireIcons(lib: Library) =
  let iconsDir = findIconsDir()
  if iconsDir.len == 0: return
  let appIcon = iconsDir / "appglider.png"
  if fileExists(appIcon):
    lib.defaultIcon = appIcon
  let taskbar = iconsDir / "appglider-taskbar.png"
  if fileExists(taskbar):
    try: lib.taskbarIcon = readFile(taskbar)
    except IOError: discard
  lib.bundledIcon = proc(app: App): string =
    let p = iconsDir / (app.id & ".png")
    if fileExists(p): p else: ""

proc tellUser(text, confPath: string) =
  ## A message for a launch that ends without opening the window.
  let (theme, accent) = appearanceChoice(loadQtIni(confPath))
  Application.theme = toNimvclTheme(buildAppTheme(theme, accent))
  Application.init()
  discard messageDlg(text, mtInformation, {mbOK}, title = "AppGlider")
  Application.shutdown()

proc main(): int =
  let rawParams = commandLineParams()
  if rawParams.len > 0 and rawParams[0] in ["--cli", "cli"]:
    return runCliMain(if rawParams.len > 1: rawParams[1 .. ^1] else: @[])
  let opts = parseCli(rawParams)
  let normalMode = not opts.smoke and opts.screenshotPath.len == 0 and not opts.demo
  var demoRoot = ""
  var dataDir = ""
  var lib: Library
  var client: GitHubClient
  var settings: QtIni
  var confPath: string
  var demoStatuses = initTable[string, StatusInputs]()
  var demoRunning = initHashSet[string]()
  var inst: Option[Instance]

  defer:
    if inst.isSome:
      inst.get.release()
    if lib != nil: free(lib)
    if client != nil: free(client)
    if demoRoot.len > 0:
      try: removeDir(demoRoot)
      except OSError: discard

  if opts.demo:
    demoRoot = createTempDir("appglider-demo-", "")
    let demo = populateDemo(demoRoot)
    lib = demo.lib
    settings = demo.settings
    confPath = demo.settingsPath
    demoStatuses = demo.statusMap
    demoRunning = demo.runningIds
  else:
    dataDir = bootstrap.dataDir()
    confPath = settingsPath()

    if normalMode:
      Application.appId = AppId
      inst =
        if opts.afterUpdate: instance.acquireAfterUpdate(dataDir)
        else: instance.acquire(dataDir)
      if inst.isNone:
        let report = secondLaunchReport(dataDir, quiet = opts.tray)
        if report.len > 0:
          tellUser(report, confPath)
        return 0

    if opts.screenshotPath.len == 0:
      try:
        removeReplacedImage(opts.smoke, confPath)
      except CatchableError:
        discard

    settings = loadQtIni(confPath)
    (lib, client) = openLibrary(dataDir, settings)

  wireIcons(lib)
  if normalMode and lib != nil:
    let running = selfupdate.runningImage()
    let packaged = running.isSome
    let cmd =
      if packaged: @[running.get]
      else: @[getAppFilename()]
    try:
      discard lib.shortcuts.refreshLauncherShortcut(cmd, packaged)
      lib.shortcuts.refreshAutostart(cmd, packaged)
    except CatchableError:
      discard
    # Menu entry names and crash leftovers are swept on a worker once the window is up
    # (see `startStartupSweep`).
  let (savedTheme, savedAccent) = appearanceChoice(settings)
  let chosenTheme = if opts.themeOverride.len > 0: opts.themeOverride else: savedTheme
  let chosenAccent = if opts.accentOverride.len > 0: opts.accentOverride else: savedAccent
  let appTheme = buildAppTheme(chosenTheme, chosenAccent)

  Application.theme = toNimvclTheme(appTheme)
  let mainForm = newMainWindow()
  if opts.demo:
    mainForm.statusMap = demoStatuses
    mainForm.demoRunning = demoRunning
  mainForm.configureMainWindow(lib, settings, confPath, appTheme)
  if opts.demo:
    mainForm.setSidebarStatus("Checked 21:56", "GitHub 49/60")
  if opts.page.len > 0:
    mainForm.showPage(opts.page, opts.settingsSection)

  if opts.screenshotPath.len > 0:
    Application.init()
    let ok = mainForm.screenshot(opts.screenshotPath, full = true)
    mainForm.stopBackgroundWork()
    Application.shutdown()
    return if ok: 0 else: 1

  if opts.smoke:
    Application.init()
    mainForm.show()
    Application.processMessages()
    let iconsDir = findIconsDir()
    let updIcon = if iconsDir.len > 0: iconsDir / "appglider-update.png" else: ""
    let report = %*{
      "app": "AppGlider",
      "version": appVersion,
      "appdir": getEnv("APPDIR"),
      "appimage": selfupdate.runningImage().get(""),
      "icon": lib.defaultIcon,
      "update_icon": (if updIcon.len > 0 and fileExists(updIcon): updIcon else: ""),
      "data": lib.dataDir,
      "installed": lib.records().len,
      "catalog": lib.apps().len,
    }
    echo $report
    mainForm.stopBackgroundWork()
    Application.shutdown()
    return 0

  var wakeTimer: Timer = nil
  if normalMode:
    mainForm.setupDesktopIntegration(lib.defaultIcon)
    if opts.afterUpdate:
      mainForm.removeReplacedImageLater()
    if inst.isSome:
      let heldInst = addr inst.get
      wakeTimer = newTimer(mainForm, interval = 200)
      wakeTimer.onTimer = proc(_: Timer) =
        if heldInst[].acceptWake():
          mainForm.bringToFront()
      wakeTimer.enabled = true
    if opts.tray and mainForm.trayAvailable and closeToTray(settings):
      Application.stayAliveWhenHidden = true
      Application.mainForm = mainForm
      Application.run()
      if wakeTimer != nil: wakeTimer.free()
      mainForm.stopBackgroundWork()
      return 0

  Application.run(mainForm)
  if wakeTimer != nil: wakeTimer.free()
  mainForm.stopBackgroundWork()
  0

when isMainModule:
  quit(main())
