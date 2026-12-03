## Library cleanup, stale-stage recovery and retired-file tests split from tlibrary.nim.

import std/[os, tables, times, unittest]
import appglider/core/cancel
import appglider/install/[library, processes, records]
import ./[fakegithub, libfixture]

var fake = startFake()

proc root(installed: Installed): string = parentDir(parentDir(installed.path))

proc ageBy(path: string, seconds: int) =
  setLastModificationTime(path, getTime() - initDuration(seconds = seconds))


suite "cleanup":
  setup:
    let e = newLibEnv(fake)
    let lib = e.lib
  teardown:
    e.close()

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


suite "retirement regressions":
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


fake.stopFake()
