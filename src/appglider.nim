## AppGlider GUI entry point.
## Supports `--demo`, `--smoke`, `--screenshot <path.png>`, `--theme dark|light`,
## `--accent blue|green|amber|teal`, `--page library|updates|app|add|settings`,
## `--settings-section <0..4>`, `--tray`, and `--after-update`.

import std/[json, options, os, sets, strutils, tables, tempfiles, times]
import appglider/ui/toolkit
import appglider_cli
import appglider/[bootstrap, instance, version]
import appglider/core/[catalog, preferences, qtini]
import appglider/github/[assets, http, releaseinfo]
import appglider/install/[library, records, selfupdate, shortcuts]
import appglider/ui/[appstatus, librarywindow, selfrules, theme, viewlogic]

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

proc findIconsDir(): string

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

  # 7 realistic sample apps covering every showcase state, each with a bundled icon
  let photo = customApp("storytold/photocraft", "PhotoCraft",
                        description = "Image editing and photo composition")
  let vector = customApp("storytold/vectorcraft", "VectorCraft",
                         description = "Vector illustration and graphics")
  let film = customApp("storytold/filmcraft", "FilmCraft",
                       description = "Non-linear video editing and grading")
  var solid = customApp("Vyrnexis/SolidCraft", "SolidCraft",
                        description = "Parametric 3D modelling and CAD")
  solid.holdUpdates = true
  var sound = customApp("storytold/soundcraft", "SoundCraft Preview",
                        includePrereleases = true,
                        description = "Multi-track audio recording and mixing")
  let word = manualApp("WordCraft Portable", "WordCraft-0.19.1-x86_64.AppImage",
                       appId = some("file-a1b2c3d4e5f6"))
  let pdf = customApp("storytold/pdfcraft", "PdfCraft",
                      description = "Read, organise and work with PDFs")

  let demoApps = @[photo, vector, film, solid, sound, word, pdf]
  saveApps(dataDir / "repositories.json", demoApps)
  lib.saveUpdateHold(solid.id, true)
  lib.saveReleasePreference(sound.id, true)

  # Give demo apps whose id doesn't match a bundled filename their bundled icons
  let iconsDir = findIconsDir()
  if iconsDir.len > 0:
    createDir(dataDir / "icons")
    for (srcName, appId) in [("wordcraft.png", word.id), ("solidcraft.png", solid.id)]:
      if fileExists(iconsDir / srcName):
        try: copyFile(iconsDir / srcName, dataDir / "icons" / (appId & ".png"))
        except OSError: discard

  # Create managed AppImage files on disk with varied sizes for Storage view
  let photoPrev = makeDummyAppImage(appsDir, photo, "1.2.9", "PhotoCraft-1.2.9-x86_64.AppImage", 180 * 1024)
  let photoPath = makeDummyAppImage(appsDir, photo, "1.3.2", "PhotoCraft-1.3.2-x86_64.AppImage", 260 * 1024)
  let vectorPath = makeDummyAppImage(appsDir, vector, "2.1.0", "VectorCraft-2.1.0-x86_64.AppImage", 210 * 1024)
  let filmPath = makeDummyAppImage(appsDir, film, "1.7.7", "FilmCraft-1.7.7-x86_64.AppImage", 190 * 1024)
  let solidPath = makeDummyAppImage(appsDir, solid, "0.54.1", "SolidCraft-0.54.1-x86_64.AppImage", 145 * 1024)
  let soundPath = makeDummyAppImage(appsDir, sound, "0.16.0-pre.2", "SoundCraft-0.16.0-pre.2-x86_64.AppImage", 115 * 1024)
  let wordPath = makeDummyAppImage(appsDir, word, "0.19.1", "WordCraft-0.19.1-x86_64.AppImage", 85 * 1024)

  var recs = initOrderedTable[string, Installed]()
  recs[photo.id] = Installed(
    path: photoPath,
    version: some("1.3.2"),
    managed: true,
    previous: photoPrev,
    previousVersion: some("1.2.9"),
  )
  recs[vector.id] = Installed(path: vectorPath, version: some("2.1.0"), managed: true)
  recs[film.id] = Installed(path: filmPath, version: some("1.7.7"), managed: true)
  recs[solid.id] = Installed(path: solidPath, version: some("0.54.1"), managed: true)
  recs[sound.id] = Installed(path: soundPath, version: some("0.16.0-pre.2"),
                             managed: true, prerelease: true)
  recs[word.id] = Installed(path: wordPath, version: some("0.19.1"), managed: true)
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

  # 3. FilmCraft: running (1.7.7)
  let filmRel = mkRelease(film, "1.7.7", "FilmCraft-1.7.7-x86_64.AppImage")
  statusMap[film.id] = StatusInputs(
    installed: some(recs[film.id]),
    release: some(filmRel),
    info: some(ReleaseInfo(
      stable: some(ReleaseOption(version: "1.7.7", release: some(filmRel))),
      checkedAt: now,
    )),
  )

  # 4. SolidCraft: held with newer version out (0.54.1, 0.55.0 out)
  let solidRel = mkRelease(solid, "0.55.0", "SolidCraft-0.55.0-x86_64.AppImage")
  statusMap[solid.id] = StatusInputs(
    installed: some(recs[solid.id]),
    release: some(solidRel),
    info: some(ReleaseInfo(
      stable: some(ReleaseOption(version: "0.55.0", release: some(solidRel))),
      checkedAt: now,
    )),
  )

  # 5. SoundCraft Preview: preview channel (0.16.0-pre.2)
  let soundRel = mkRelease(sound, "0.16.0-pre.2", "SoundCraft-0.16.0-pre.2-x86_64.AppImage", pre = true)
  statusMap[sound.id] = StatusInputs(
    installed: some(recs[sound.id]),
    release: some(soundRel),
    info: some(ReleaseInfo(
      preview: some(ReleaseOption(version: "0.16.0-pre.2", release: some(soundRel))),
      checkedAt: now,
    )),
  )

  # 6. WordCraft Portable: manual file app
  statusMap[word.id] = StatusInputs(
    installed: some(recs[word.id]),
  )

  # 7. PdfCraft: not installed
  statusMap[pdf.id] = StatusInputs()

  let runningIds = [film.id].toHashSet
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

proc applyUiScale() =
  ## APPGLIDER_SCALE zooms the whole interface; it must be set before any window size is read.
  let zoom = parseUiScale(getEnv("APPGLIDER_SCALE"))
  if zoom.isSome:
    Application.userZoom = zoom.get

proc tellUser(text, confPath: string) =
  ## A message for a launch that ends without opening the window.
  let (theme, accent) = appearanceChoice(loadQtIni(confPath))
  Application.theme = toNimvclTheme(buildAppTheme(theme, accent))
  applyUiScale()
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
  applyUiScale()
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

  var wakeWatch: FdWatch = nil
  var wakeTimer: Timer = nil  # only when the socket cannot be watched
  mainForm.setupAccessibility()
  if normalMode:
    mainForm.setupDesktopIntegration(lib.defaultIcon)
    if opts.afterUpdate:
      mainForm.removeReplacedImageLater()
    if inst.isSome and inst.get.listenFd >= 0:
      let heldInst = addr inst.get
      let acceptOther = proc() =
        if heldInst[].acceptWake():
          mainForm.bringToFront()
      wakeWatch = watchFd(heldInst[].listenFd, acceptOther)
      if wakeWatch == nil:
        wakeTimer = newTimer(mainForm, interval = 200)
        wakeTimer.onTimer = proc(_: Timer) = acceptOther()
        wakeTimer.enabled = true
    if opts.tray and mainForm.trayAvailable and closeToTray(settings):
      Application.stayAliveWhenHidden = true
      Application.mainForm = mainForm
      Application.run()
      wakeWatch.stop()
      if wakeTimer != nil: wakeTimer.free()
      mainForm.stopBackgroundWork()
      return 0

  Application.run(mainForm)
  wakeWatch.stop()
  if wakeTimer != nil: wakeTimer.free()
  mainForm.stopBackgroundWork()
  0

when isMainModule:
  quit(main())
