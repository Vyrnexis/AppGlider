## The private AppImage library: registry, install, rollback, uninstall, launch and the
## preferences kept beside it.
##
## `library.json`, `repositories.json`, the per-app preference files, the
## `apps/<id>/<version>/` layout, the `.appglider` ownership marker and the staging names
## are shared with the Python app, so formats and messages here match it word for word.
##
## A `Library` is a shared `ptr`, like `GitHubClient`: allocate with `newLibrary`, release
## with `free`, and call it from worker threads. In-memory state sits behind one lock, and
## every change to the files happens under the `library.lock` flock.
##
## Extension points for the file-based apps (`install/manual.nim`): the procs marked
## "extension point" below (`owned`, `marker`, `hasMarker`, `requireClosed`, `commitActive`,
## `removeAppFile`, `retireFiles`, `removeEmptyRoot`, `saveRecords`, `saveRepositories`,
## `writeIcon`, `libLocked`, `inject`) and the `discardManual` field, which `forgetMissing`
## calls for an app added from a file.
##
## This module holds install, roll back, uninstall and release checks, and re-exports the
## parts, which import one another from the bottom up: `librarycore` (type and lock),
## `libraryprefs` (catalog and preferences), `libraryregistry` (`library.json`, ownership),
## `libraryshortcuts`, `librarylaunch` (processes), `libraryretire` (deleting owned files),
## `librarysweep` (stale leftovers), `libraryportable` and `librarycatalog` (repositories).

import std/[options, os, posix, sequtils, sets, strutils, tables]
import ../core/[cancel, catalog]
import ../github/[assets, download, releaseinfo, versions]
import ./[appimage, hooks, librarycatalog, librarycore, librarylaunch, libraryportable,
          libraryprefs, libraryregistry, libraryretire, libraryshortcuts, librarysweep,
          processes, records, shortcuts]

export records.Installed, records.Stamp, processes.running
export librarycore.LockWaitSeconds, librarycore.AppRunning, librarycore.LibraryLockHeld,
  librarycore.Spawner, librarycore.Library, librarycore.resolved,
  librarycore.validVersionFolder, librarycore.newLibrary, librarycore.free, librarycore.inject,
  librarycore.hookTimeouts, librarycore.cacheDir, librarycore.client, librarycore.useClient,
  librarycore.installCommands, librarycore.setInstallCommands, librarycore.moves,
  librarycore.clearMoves, librarycore.takeMoves, librarycore.isRunning,
  librarycore.libLockedFor, librarycore.libLocked
export libraryprefs.apps, libraryprefs.saveBuildVariant, libraryprefs.saveReleasePreference,
  libraryprefs.saveUpdateHold, libraryprefs.setBuildVariant,
  libraryprefs.setReleasePreference, libraryprefs.launchOptions,
  libraryprefs.saveLaunchOptions, libraryprefs.saveRepositories
export libraryregistry.Orphan, libraryregistry.PreviousCopy, libraryregistry.entries,
  libraryregistry.orphans, libraryregistry.records, libraryregistry.saveRecords,
  libraryregistry.discardOrphans, libraryregistry.scan, libraryregistry.missing,
  libraryregistry.previousCopy, libraryregistry.marker, libraryregistry.hasMarker,
  libraryregistry.owned
export libraryshortcuts.iconPath, libraryshortcuts.shortcuts, libraryshortcuts.writeMenuEntry,
  libraryshortcuts.updateDesktopDatabase, libraryshortcuts.setLaunchOptions,
  libraryshortcuts.writeIcon, libraryshortcuts.usesDefaultIcon, libraryshortcuts.setIcon,
  libraryshortcuts.repairShortcut
export librarylaunch.MaxLogBytes, librarylaunch.ForceCloseGraceSeconds,
  librarylaunch.appRunning, librarylaunch.reapProcesses, librarylaunch.takeExit,
  librarylaunch.runningApps,
  librarylaunch.forceClose, librarylaunch.spawnProcess, librarylaunch.trackProcess,
  librarylaunch.forgetProcess, librarylaunch.launchedProcess, librarylaunch.launchedApps,
  librarylaunch.launch, librarylaunch.launchTracked
export libraryretire.removeEmptyRoot, libraryretire.removeAppFile, libraryretire.retireFiles
export librarysweep.StaleStageSeconds, librarysweep.cleanupStale
export libraryportable.PortableSuffixes, libraryportable.portableMoves,
  libraryportable.requireClosed, libraryportable.commitActive
export librarycatalog.ImportPlan, librarycatalog.addRepository, librarycatalog.planImport,
  librarycatalog.importCatalog, librarycatalog.exportEntries, librarycatalog.setUpdateHold,
  librarycatalog.removeRepository, librarycatalog.discardManualFiles,
  librarycatalog.forgetMissing, librarycatalog.moveRepository, librarycatalog.followingMoves,
  librarycatalog.renameManualApp
when defined(appgliderTesting):
  export librarycore.Hook, libraryregistry.libraryParses

type
  InstallPlan = object
    root: string
    old: Option[Installed]
    destination: string
    exists, madeRoot: bool
    stamp: Option[Stamp]  # of `destination` when it existed and was verified

proc mkstemps(tmpl: cstring, suffixLen: cint): cint {.importc, header: "<stdlib.h>".}

proc makeStage(folder, prefix, suffix: string): string =
  ## Creates an empty file named like Python's `mkstemp(prefix=, suffix=, dir=)` and returns it.
  var tmpl = folder / (prefix & "XXXXXX" & suffix)
  let fd = mkstemps(tmpl.cstring, cint(suffix.len))
  if fd < 0: raiseLast(folder)
  discard posix.close(fd)
  tmpl

proc sameRecord(a, b: Installed): bool =
  ## Equal in every field the library keeps (not the raw JSON).
  a.path == b.path and a.version == b.version and a.managed == b.managed and
    a.previous == b.previous and a.prerelease == b.prerelease and
    a.previousPrerelease == b.previousPrerelease and a.previousVersion == b.previousVersion and
    a.retired == b.retired

# --- install -----------------------------------------------------------------------------

proc installChecks(lib: Library, app: App, release: Release
                  ): tuple[records: OrderedTable[string, Installed], old: Option[Installed]] =
  # Settings may change during a download, so use the catalog's current preferences.
  var current = none(App)
  for item in lib.apps:
    if item.id == app.id and item.repo == app.repo: current = some(item)
  if current.isNone or current.get.manual:
    raise newException(ValueError, "Add this app to your library before installing it.")
  if release.prerelease and not current.get.includePrereleases:
    raise newException(ValueError, "Set Release channel to Preview before installing a preview.")
  if not isVersion(release.version) or nameOf(release.name) != release.name or
      suffixOf(release.name).toLowerAscii != ".appimage":  # what `owned` requires later
    raise newException(ValueError, "The release has an unsafe filename or version.")
  result.records = lib.records
  if app.id in result.records:
    let old = result.records[app.id]
    # Ignore legacy links; a successful install replaces only their registry entry.
    if old.managed:
      result.old = some(old)
      if old.version.isSome and versionKey(release.version) < versionKey(old.version.get):
        raise newException(ValueError,
          "The selected release is older than the installed version; it was kept.")

proc prepareInstall(lib: Library, app: App, release: Release): InstallPlan =
  let old = lib.installChecks(app, release).old
  let root = if old.isSome: lib.owned(app, old.get.path) else: resolved(lib.appsDir) / app.id
  if isLink(root): raise newException(ValueError, "The installation folder is a symbolic link.")
  let madeRoot = not lexists(root)
  if madeRoot:
    createDir(root)
    writeFile(root / MarkerFile, marker(app))
  elif not hasMarker(root, app):
    raise newException(ValueError, "The installation folder belongs to another application.")
  try:
    lib.clearStaleStages(root)
    let versionDir = root / release.version
    if isLink(versionDir):
      raise newException(ValueError, "The installation folder is a symbolic link.")
    let destination = versionDir / release.name
    if isLink(destination):
      raise newException(ValueError, "The installed file is a symbolic link.")
    result = InstallPlan(root: root, old: old, destination: destination,
                         exists: exists(destination), madeRoot: madeRoot)
  except CatchableError:
    if madeRoot: lib.removeEmptyRoot(root)
    raise

proc verifyExisting(lib: Library, release: Release, destination: string): Stamp =
  ## Checks a file already at `destination` is this release; runs outside the lock.
  lib.inject("hash", destination)
  let (stamp, digest) = hashFile(destination)
  lib.inject("hashed", destination)
  if digest != release.sha256 or stamp.size != release.size:
    raise newException(ValueError, "The existing version has a different checksum; it was kept.")
  checkAppImage(destination)
  stamp

proc activateInstall(lib: Library, app: App, release: Release, plan: InstallPlan,
                     stage: string): Installed =
  var (records, old) = lib.installChecks(app, release)
  if old.isSome != plan.old.isSome or
      (old.isSome and not sameRecord(old.get, plan.old.get)):
    raise newException(ValueError,
      "The library changed while " & app.name & " was downloading. Try the update again.")
  let destination = plan.destination
  let versionDir = parentDir(destination)
  if isLink(versionDir) or isLink(destination):
    raise newException(ValueError, "The installation folder is a symbolic link.")
  let kept = old.isSome and isFile(old.get.path)
  let previous = keptPrevious(old, destination)
  let madeDir = not lexists(versionDir)
  var created = false
  var done = false
  try:
    createDir(versionDir)
    if exists(destination):
      # Hashed before the lock was taken; only a cheap re-check happens here.
      if not plan.exists:
        raise newException(ValueError,
          "The library changed while " & app.name & " was downloading. Try the update again.")
      if currentStamp(destination) != plan.stamp:
        raise newException(ValueError, "The existing version changed; it was kept.")
      checkAppImage(destination)
    elif stage.len > 0:
      renamePath(stage, destination)
      created = true
    else:
      raise newException(ValueError, "The downloaded file is missing. Try the update again.")
    if old.isSome and kept and old.get.path == destination:
      done = true
      return old.get
    result = Installed(path: destination, version: some(release.version), managed: true,
                       previous: previous.path, prerelease: release.prerelease,
                       previousPrerelease: previous.prerelease,
                       previousVersion: previous.version)
    lib.commitActive(app, records, result, if old.isSome: old.get.path else: "",
                     "the new version")
    done = true
  finally:
    if not done:
      if created:
        try: removeFile(destination)
        except OSError: discard
      if madeDir:
        try: removeDir(versionDir)
        except OSError: discard

proc hookProgress(progress: Progress): hooks.ProgressCallback =
  if progress == nil: return nil
  result = proc (message: string, done, total: int) =
    progress(message, int64(done), int64(total))

proc install*(lib: Library, app: App, release: Release, cancel: CancelToken,
              progress: Progress, warnings: var seq[string]): Installed =
  ## Downloads, verifies and activates a release. A warning about the after-install command
  ## is appended to `warnings`.
  # The download runs outside the library lock so other changes are not blocked by it.
  var plan: InstallPlan
  libLocked(lib):
    plan = lib.prepareInstall(app, release)
  if plan.exists: plan.stamp = some(lib.verifyExisting(release, plan.destination))
  if plan.old.isSome and plan.exists and plan.old.get.path == plan.destination:
    checkCancel(cancel)
    return plan.old.get
  if plan.old.isSome:
    # Asked again on activation; checked now so a running app is not downloaded for.
    lib.requireClosed(app, plan.old.get.path, plan.destination, "the new version")
  let oldVersion = if plan.old.isSome: plan.old.get.version.get("") else: ""
  var stage = ""
  var ok = false
  try:
    block activation:
      if not plan.exists:
        # Named and made executable like the final file, so the before-install command sees
        # the same kind of file as for an app added from a file.
        stage = makeStage(plan.root, ".download-", ".AppImage")
        let free =
          when defined(appgliderTesting):
            if lib.freeSpaceOf != nil: lib.freeSpaceOf(plan.root) else: freeSpace(plan.root)
          else:
            freeSpace(plan.root)
        if free < release.size + FreeSpaceMargin:
          raise newException(ValueError, "There is not enough free disk space for this download.")
        lib.inject("download", stage)
        download(lib.client(), release, stage, cancel, progress, plan.old.isSome)
        checkAppImage(stage)
        setFilePermissions(stage, {fpUserRead, fpUserWrite, fpUserExec, fpGroupRead,
                                   fpGroupExec, fpOthersRead, fpOthersExec})
      let beforeFile = if stage.len > 0: stage else: plan.destination
      let timeouts = lib.hookTimeouts
      runBefore(lib.installCommands, app, beforeFile, release.version, oldVersion, cancel,
                hookProgress(progress),
                if plan.old.isSome: "Your current version was kept."
                else: app.name & " was not installed.", timeouts.before)
      checkCancel(cancel)
      # Reading the menu metadata runs the AppImage's own runtime, so it happens here, on the
      # verified file, rather than while the library lock is held. It is only saved once the
      # install is active, so a failed one leaves the details of the version that stays.
      let ctx = lib.shortcuts
      let metadata = ctx.readDesktopMetadata(app, beforeFile, plan.destination)
      libLocked(lib):
        result = lib.activateInstall(app, release, plan, stage)
        ctx.saveDesktopMetadata(app, metadata)
        if plan.old.isSome:
          let old = plan.old.get
          result = lib.retireFiles(app, result, old.retired & (if old.previous.len > 0: @[old.previous] else: @[]))
        try:
          discard lib.writeMenuEntry(app, result.path)
        except OSError, IOError:
          raise newException(ValueError,
            app.name & " was installed, but its shortcut could not be saved: " &
            getCurrentExceptionMsg())
      lib.updateDesktopDatabase(cancel)
      ok = true
  finally:
    if stage.len > 0:
      try: removeFile(stage)
      except OSError: discard
    if not ok and plan.madeRoot and not plan.exists: lib.removeEmptyRoot(plan.root)
  let warning = runAfter(lib.installCommands, app, result.path, release.version, oldVersion,
                         cancel, hookProgress(progress), lib.hookTimeouts.after)
  if warning.len > 0: warnings.add warning

proc install*(lib: Library, app: App, release: Release, cancel: CancelToken,
              progress: Progress): Installed =
  var warnings: seq[string]
  lib.install(app, release, cancel, progress, warnings)

proc rollback*(lib: Library, app: App, cancel: CancelToken = nil) =
  ## Brings back the previous version, which becomes the one a later update can reuse.
  ## `cancel` only skips or stops the final desktop database refresh; the roll back stays.
  var read = none(DesktopRead)
  try:
    let records = lib.records
    if app.id in records:
      let kept = records[app.id]
      if kept.managed and kept.previous.len > 0:
        discard lib.owned(app, kept.previous)
        checkAppImage(kept.previous)
        read = lib.shortcuts.readDesktopMetadata(app, kept.previous, kept.previous)
  except OSError, IOError, ValueError: discard
  libLocked(lib):
    var records = lib.records
    if app.id notin records or not records[app.id].managed or records[app.id].previous.len == 0:
      raise newException(ValueError, "There is no previous managed version to restore.")
    let old = records[app.id]
    discard lib.owned(app, old.path)
    discard lib.owned(app, old.previous)
    checkAppImage(old.previous)
    let restored =
      if old.previousVersion.isSome: old.previousVersion.get
      else: nameOf(parentDir(old.previous))
    let retired = old.retired.filterIt(it != old.previous and it != old.path)
    let installed = Installed(
      path: old.previous, version: if restored.len > 0: some(restored) else: none(string),
      managed: true, previous: old.path, prerelease: old.previousPrerelease,
      previousPrerelease: old.prerelease,
      previousVersion: if app.manual: some(old.version.get("")) else: none(string),
      retired: retired)
    lib.commitActive(app, records, installed, old.path, "the restored version")
    discard lib.retireFiles(app, installed, retired, addr records)
    lib.shortcuts.saveDesktopMetadata(app, read)
    discard lib.writeMenuEntry(app, old.previous)
  lib.updateDesktopDatabase(cancel)

# --- uninstall ---------------------------------------------------------------------------

proc remove*(lib: Library, app: App): string =
  ## Uninstalls an app's files; returns a note to show when its portable data was kept.
  libLocked(lib):
    var records = lib.records
    if app.id notin records or not records[app.id].managed:
      raise newException(ValueError,
        "Only applications installed by this launcher can be removed.")
    let old = records[app.id]
    let paths = uniquePaths(@[old.path, old.previous] & old.retired)
    let root = lib.owned(app, old.path)
    let busy = lib.runningAmong(paths)
    for path in paths:
      discard lib.owned(app, path)
      if path in busy:
        let error = newException(AppRunning, "Close " & app.name & " before removing it.")
        error.appId = app.id
        raise error
      if exists(path) and not isFile(path):
        raise newException(ValueError, "The AppImage path is not a regular file: " & path)
    # Keep both binaries recoverable until the library change has been saved.
    var staged: seq[(string, string)]
    try:
      for path in paths:
        if not exists(path): continue
        let stage = makeStage(parentDir(path), ".uninstall-", "")
        try:
          lib.inject("rename", path)
          renamePath(path, stage)
        except OSError, IOError:
          try: removeFile(stage)
          except OSError: discard
          raise
        staged.add (path, stage)
      records.del(app.id)
      lib.saveRecords(records)
    except OSError, IOError:
      let failure = getCurrentExceptionMsg()
      var recovery: seq[string]
      for i in countdown(staged.high, 0):
        let (path, stage) = staged[i]
        try:
          lib.inject("rename", stage)
          renamePath(stage, path)
        except OSError, IOError:
          recovery.add stage & " → " & path
      if recovery.len > 0:
        raise oserr("Uninstall failed (" & failure &
                    "). Restore these preserved AppImages manually: " & recovery.join("; "))
      raise
    var errors: seq[string]
    for (path, stage) in staged:
      try: lib.removeFileChecked(stage)
      except OSError, IOError: errors.add stage & ": " & getCurrentExceptionMsg()
      discard rmdir(parentDir(path).cstring)
    lib.removeEmptyRoot(root)
    try: lib.saveUpdateHold(app.id, false)
    except OSError, IOError, ValueError: errors.add getCurrentExceptionMsg()
    lib.discardDesktopFiles(app.id)
    let shortcut = lib.shortcutFile(app)
    try:
      if ownedShortcut(shortcut): removeFile(shortcut)
    except OSError: errors.add shortcut & ": " & getCurrentExceptionMsg()
    errors.add lib.shortcuts.removeDanglingShortcuts(paths)
    if errors.len > 0:
      raise oserr(app.name & " was uninstalled, but cleanup failed: " & errors.join("; "))
    # The app's own home and settings folders are user data, so they stay.
    var kept: seq[string]
    for path in paths:
      for suffix in PortableSuffixes:
        let folder = path & suffix
        if isDir(folder) and not isLink(folder) and parentDir(path) notin kept:
          kept.add parentDir(path)
    result = if kept.len > 0: "Its portable data was kept in " & kept.join(", ") & "." else: ""

# --- release checks ----------------------------------------------------------------------

proc latestRelease*(lib: Library, app: App, cancel: CancelToken = nil): Release =
  ## The newest release of `app`, using the library's release cache.
  download.latestRelease(lib.client(), app, cancel, lib.cacheDir)

proc discoverReleases*(lib: Library, app: App, cancel: CancelToken, force = false,
                       cheap = false): ReleaseInfo =
  ## Finds the releases of an app, using the library's release cache.
  releaseinfo.discoverReleases(lib.client(), app, cancel, lib.cacheDir, force, cheap)
