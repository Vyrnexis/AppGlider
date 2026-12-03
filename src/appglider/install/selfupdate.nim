## Look for a newer AppGlider release, download it next to the running AppImage and tidy up.
##
## The check reads only GitHub's "Latest" release page (a redirect, never the API), so it uses
## none of GitHub's request allowance and only ever sees stable releases. The download is the
## same verified one app installs use.

import std/[options, os, posix, strutils, times]
import ../version
import ../core/[cancel, catalog, preferences, qtini]
import ../github/[assets, download, http, versions]
import ./[appimage, processes]

export preferences.SelfReadyKey, preferences.SelfReplacedKey,
       preferences.SelfVersionKey, preferences.SelfMovedKey

const
  SelfUpdateRepo* = OwnRepo
  ## Key in the announced-versions record; app ids never contain a colon, so it cannot clash.
  NotifyKey* = NotifySelfId
  NoImageHint* = "update it the way you installed it"
  ## The new file waiting to be run, the file it replaces (for the new version to remove) and
  ## the new file's version, so the ready state survives a restart of the old file.
  ReadyKey* = SelfReadyKey
  ReplacedKey* = SelfReplacedKey
  VersionKey* = SelfVersionKey
  ## Set when the replaced file is in another folder because AppGlider was moved, not updated.
  MovedKey* = SelfMovedKey
  AfterUpdateFlag* = "--after-update"

type
  CheckFailed* = object of CatchableError
    ## GitHub's release page gave no clear answer.

  Downloaded* = object
    ## A verified new AppImage in place beside the one that is running.
    old*, new*, version*: string

  Ready* = object
    ## A newer AppGlider that was downloaded earlier and has not been started yet.
    path*, version*: string

  SelfUpdate* = object
    ## What the last check learned. A zero time means no check has finished yet.
    checkedAt*: float
    tag*: string
    failed*: bool

when defined(appgliderTesting):
  var
    testRunningHook*: proc (path: string): bool
    testFreeSpaceHook*: proc (path: string): int64
    testCheckAppImageHook*: proc (path: string)
    testDownloadHook*: proc (client: GitHubClient, release: Release, destination: string,
                             cancel: CancelToken, progress: Progress)
    testLatestReleaseHook*: proc (client: GitHubClient, app: App, cancel: CancelToken,
                                  cacheDir: string): Release

proc isRunning(path: string): bool =
  when defined(appgliderTesting):
    if testRunningHook != nil:
      return testRunningHook(path)
  processes.running(path)

proc availSpace(path: string): int64 =
  when defined(appgliderTesting):
    if testFreeSpaceHook != nil:
      return testFreeSpaceHook(path)
  appimage.freeSpace(path)

proc verifyAppImage(path: string) =
  when defined(appgliderTesting):
    if testCheckAppImageHook != nil:
      testCheckAppImageHook(path)
      return
  appimage.checkAppImage(path)

proc fetchRelease(client: GitHubClient, app: App, cancel: CancelToken,
                  cacheDir: string): Release =
  when defined(appgliderTesting):
    if testLatestReleaseHook != nil:
      return testLatestReleaseHook(client, app, cancel, cacheDir)
  download.latestRelease(client, app, cancel, cacheDir)

proc downloadStage(client: GitHubClient, release: Release, destination: string,
                   cancel: CancelToken, progress: Progress) =
  when defined(appgliderTesting):
    if testDownloadHook != nil:
      testDownloadHook(client, release, destination, cancel, progress)
      return
  download.download(client, release, destination, cancel, progress)

proc resolvePath(path: string): string =
  ## Resolves symlinks on existing ancestors while keeping non-existent tails,
  ## matching Python's `Path.resolve()`.
  let absPath = normalizedPath(absolutePath(path))
  try:
    return expandFilename(absPath)
  except OSError:
    discard
  var cur = absPath
  var tail: seq[string]
  while cur.len > 0:
    let (parent, name) = splitPath(cur)
    if name.len > 0:
      tail.add(name)
    if parent.len == 0 or parent == cur:
      break
    cur = parent
    try:
      var resolved = expandFilename(cur)
      for i in countdown(tail.high, 0):
        resolved = resolved / tail[i]
      return resolved
    except OSError:
      discard
  absPath

proc pathInside(path, base: string): bool =
  ## Boundary-safe check that `path` is equal to or inside `base` (both normalized).
  if path == base:
    return true
  if base == "/":
    return path.startsWith("/")
  path.startsWith(base & "/")

proc c_rename(oldname, newname: cstring): cint {.importc: "rename", header: "<stdio.h>".}

proc lexists(path: string): bool =
  var st: Stat
  posix.lstat(path.cstring, st) == 0

proc releaseUrl*(tag: string): string =
  "https://github.com/" & SelfUpdateRepo & "/releases/tag/" & tag

proc newerVersion*(tag: string, currentVersion = appVersion): Option[string] =
  ## The version a stable tag names when it is strictly newer than this AppGlider.
  let version = releaseVersion(tag)
  let current = releaseVersion(currentVersion)
  if version.isNone or current.isNone or '-' in version.get:
    return none(string)
  if versionKey(version.get) > versionKey(current.get): version else: none(string)

proc check*(client: GitHubClient, cancel: CancelToken,
            currentVersion = appVersion): Option[string] =
  ## The tag of a newer stable release, or none when this version is current.
  ## Raises `CheckFailed` when the release page gives no clear answer.
  let tag = client.latestTag(SelfUpdateRepo, cancel)
  if tag.len == 0:
    raise newException(CheckFailed, "GitHub did not name a latest release.")
  if newerVersion(tag, currentVersion).isSome: some(tag) else: none(string)

proc runningImage*(appImage = getEnv("APPIMAGE"), appDir = getEnv("APPDIR"),
                   exePath = ""): Option[string] =
  ## The AppImage this process was started from, or none for any other kind of start.
  if appImage.len == 0 or appDir.len == 0:
    return none(string)
  let exe = if exePath.len > 0: exePath else: getAppFilename()
  if exe.len == 0:
    return none(string)
  if pathInside(resolvePath(exe), resolvePath(appDir)):
    return some(normalizedPath(absolutePath(appImage)))
  none(string)

proc canReplace*(image: string): bool =
  ## Whether the file can be swapped for a newer one: a regular file in a writable folder.
  if not fileExists(image):
    return false
  let parent = parentDir(absolutePath(image))
  posix.access(parent.cstring, W_OK or X_OK) == 0

proc isImageName*(name: string): bool =
  ## Whether a file name looks like an AppGlider release: `AppGlider-*.AppImage`.
  let folded = name.toLowerAscii
  folded.startsWith("appglider-") and folded.endsWith(".appimage")

proc targetName*(release: Release): string =
  ## The release's own file name when it follows the AppGlider naming, else the usual one.
  if isImageName(release.name) and '/' notin release.name and '\\' notin release.name and
      extractFilename(release.name) == release.name:
    return release.name
  "AppGlider-" & release.version & "-x86_64.AppImage"

proc sameFile*(first, second: string): bool =
  ## True when both paths refer to the same file on disk, falling back to absolute path equality.
  var st1, st2: Stat
  if posix.stat(first.cstring, st1) == 0 and posix.stat(second.cstring, st2) == 0:
    return st1.st_dev == st2.st_dev and st1.st_ino == st2.st_ino
  normalizedPath(absolutePath(first)) == normalizedPath(absolutePath(second))

proc downloadUpdate*(client: GitHubClient, image, tag, cacheDir: string,
                     cancel: CancelToken, progress: Progress,
                     currentVersion = appVersion): Downloaded =
  ## Download and verify the release the check found, next to the running image.
  ##
  ## The file is built under a hidden temporary name in the same folder, checked and made
  ## executable, and only then renamed to its final name, so a failure or a cancel leaves
  ## nothing behind and the running image is never touched.
  let versionOpt = newerVersion(tag, currentVersion)
  if versionOpt.isNone:
    raise newException(ValueError, "That is not a newer stable version of AppGlider.")
  let version = versionOpt.get
  let release = fetchRelease(client, customApp(SelfUpdateRepo, "AppGlider"), cancel, cacheDir)
  if release.prerelease or release.version != version:
    raise newException(
      ValueError,
      "AppGlider " & release.version & " is now the latest release. " &
      "Check for updates, then try again."
    )
  let dir = parentDir(absolutePath(image))
  let name = targetName(release)
  let target = dir / name
  var targetSt: Stat
  if posix.lstat(target.cstring, targetSt) == 0:
    if S_ISLNK(targetSt.st_mode) or not S_ISREG(targetSt.st_mode):
      raise newException(ValueError, name & " already exists and is not a plain file.")
  if sameFile(target, image):
    raise newException(ValueError, "The running file is already called " & name & ".")
  let freeBytes = availSpace(dir)
  if freeBytes < FreeSpaceMargin or (freeBytes - FreeSpaceMargin) < release.size:
    raise newException(ValueError, "There is not enough free disk space for this download.")
  var tmpl = dir / ".AppGlider-update-XXXXXX"
  let fd = mkstemp(tmpl.cstring)
  if fd < 0:
    raiseOSError(osLastError(), dir)
  discard posix.close(fd)
  let stage = tmpl
  try:
    let report: Progress = proc (message: string, received, total: int64) {.closure, gcsafe.} =
      if progress != nil:
        progress("Downloading AppGlider " & version & "\u2026", received, total)
    downloadStage(client, release, stage, cancel, report)
    verifyAppImage(stage)
    if posix.chmod(stage.cstring, Mode(0o755)) != 0:
      raiseOSError(osLastError(), stage)
    checkCancel(cancel)
    if c_rename(stage.cstring, target.cstring) != 0:
      raiseOSError(osLastError(), target)
  finally:
    discard tryRemoveFile(stage)
  Downloaded(old: image, new: target, version: version)

proc eligible*(old, image: string, moved = false): bool =
  ## Whether a replaced file is one an update may delete, apart from whether it still runs.
  ##
  ## An update replaces a file beside the new one; only a move leaves it in another folder.
  let oldAbs = normalizedPath(absolutePath(old))
  let imgAbs = normalizedPath(absolutePath(image))
  if oldAbs == imgAbs:
    return false
  if not moved and parentDir(oldAbs) != parentDir(imgAbs):
    return false
  var st: Stat
  if posix.lstat(old.cstring, st) != 0 or S_ISLNK(st.st_mode) or not S_ISREG(st.st_mode):
    return false
  if not isImageName(extractFilename(old)):
    return false
  try:
    verifyAppImage(old)
  except OSError, ValueError:
    return false
  true

proc discardPending(settings: QtIni, image, keep: string) =
  ## Remove the files an earlier, unfinished update or move left recorded.
  ##
  ## A new record overwrites the old one, so what it named would otherwise stay on disk for good.
  ## Only a file that passes the same checks as `cleanup`, and is not running, is deleted.
  let moved = selfMoved(settings)
  let imgAbs = normalizedPath(absolutePath(image))
  let keepAbs = normalizedPath(absolutePath(keep))
  for (value, allowOtherFolder) in [(selfReplaced(settings), moved), (selfReady(settings), true)]:
    if value.len == 0:
      continue
    let pathAbs = normalizedPath(absolutePath(value))
    if pathAbs == imgAbs or pathAbs == keepAbs or sameFile(value, keep):
      continue
    if eligible(value, image, allowOtherFolder) and not isRunning(value):
      discard tryRemoveFile(value)

proc record*(settings: var QtIni, done: Downloaded, settingsFile = "") =
  discardPending(settings, done.old, done.new)
  recordSelfUpdate(settings, done.old, done.new, done.version)
  if settingsFile.len > 0:
    settings.save(settingsFile)

proc recordMove*(settings: var QtIni, old, newPath: string, settingsFile = "") =
  ## Remember a move to another folder, so the next start removes the file left behind.
  discardPending(settings, old, newPath)
  recordSelfMove(settings, old, newPath)
  if settingsFile.len > 0:
    settings.save(settingsFile)

proc forget*(settings: var QtIni, keys: varargs[string]) =
  forgetSelfUpdate(settings, keys)

proc cleanup*(settings: var QtIni, image = runningImage(), settingsFile = "") =
  ## Remove the file the last update replaced, and drop the records once they are used up.
  ##
  ## Nothing else is ever deleted. A file that cannot go yet (it is still running, say) stays
  ## recorded for the next start, unless it is already gone.
  let ready = selfReady(settings)
  let old = selfReplaced(settings)
  if image.isNone or (ready.len == 0 and old.len == 0):
    return
  let img = image.get
  if ready.len > 0 and not sameFile(ready, img):
    if not lexists(ready):
      forget(settings)  # the new file vanished, so the old one must not be removed for it
      if settingsFile.len > 0:
        settings.save(settingsFile)
    return
  var waiting = false
  let moved = selfMoved(settings)
  if old.len > 0 and eligible(old, img, moved):
    # Only a file that is still running is tried again at the next start.
    waiting = isRunning(old)
    if not waiting:
      discard tryRemoveFile(old)
  var changed = false
  if ready.len > 0 and sameFile(ready, img):
    forget(settings, ReadyKey, VersionKey)
    changed = true
  if old.len > 0 and not waiting:
    forget(settings, ReplacedKey, MovedKey)
    changed = true
  if changed and settingsFile.len > 0:
    settings.save(settingsFile)

proc readyUpdate*(settings: var QtIni, image = runningImage(),
                  currentVersion = appVersion, settingsFile = ""): Option[Ready] =
  ## The downloaded update waiting for a restart, when this is an AppImage that can use it.
  let value = selfReady(settings)
  let version = selfVersion(settings)
  if image.isNone or value.len == 0:
    return none(Ready)
  let img = image.get
  var st: Stat
  let isPlainFile = posix.lstat(value.cstring, st) == 0 and
    not S_ISLNK(st.st_mode) and S_ISREG(st.st_mode)
  let usable =
    newerVersion(version, currentVersion).isSome and
    not sameFile(value, img) and
    isPlainFile and
    isImageName(extractFilename(value))
  if usable:
    try:
      verifyAppImage(value)
      return some(Ready(path: value, version: version))
    except OSError, ValueError:
      discard
  forget(settings)
  if settingsFile.len > 0:
    settings.save(settingsFile)
  none(Ready)

proc version*(u: SelfUpdate, currentVersion = appVersion): string =
  ## The offered version, or an empty string when there is nothing newer.
  if u.tag.len == 0:
    return ""
  let v = newerVersion(u.tag, currentVersion)
  if v.isSome: v.get else: ""

proc url*(u: SelfUpdate): string =
  releaseUrl(u.tag)

proc hint*(u: SelfUpdate, image: Option[string], ready = "",
           currentVersion = appVersion): string =
  ## One line for the About page; `ready` is a downloaded version awaiting a restart.
  if ready.len > 0:
    return "Version " & ready & " is ready \u00b7 restart to use it"
  let whenStr = fromUnixFloat(u.checkedAt).local().format("HH:mm")
  if u.failed:
    return "Couldn't check \u00b7 " & whenStr
  let ver = u.version(currentVersion)
  if ver.len > 0:
    let available = "Version " & ver & " is available"
    return if image.isNone: available & " \u00b7 " & NoImageHint else: available
  if u.checkedAt != 0.0:
    "Up to date \u00b7 checked " & whenStr
  else:
    "Not checked yet"
