## Linking an app added from a file to the GitHub repository it is published on, so it gets
## updates like any other app.
##
## `inspectLink` asks GitHub and reads the installed file, on a worker; `linkApp` then
## changes the library, once the user agreed. The app keeps its id, and with it the install,
## the kept copy, the icon, the launch options and its place in the list.

import std/[json, options, os, strutils, tables]
import ../core/[cancel, catalog]
import ../github/[assets, http, releaseinfo, versions]
import ./[library, librarycatalog, librarycore, place, records]

type
  FileMatch* = enum
    fmUnchecked  ## GitHub's list of releases could not be read
    fmNone  ## none of the releases has this file
    fmFound

  LinkFinding* = object
    ## What a repository offers an app added from a file.
    app*: App  ## the app as it is
    target*: App  ## the same app, linked
    installed*: Installed
    latest*: ReleaseOption
    match*: FileMatch
    version*: string  ## the installed version; the matching release's when there is one
    prerelease*: bool  ## the installed file is a published preview
    replaces*: Option[App]  ## an entry for the same repository that linking takes away
    stamp: Stamp

proc known(lib: Library, target: App): Option[App] =
  ## Another app that already follows this repository.
  for app in lib.apps:
    if app.id != target.id and not app.manual and cmpIgnoreCase(app.repo, target.repo) == 0:
      return some(app)

proc checkTarget(lib: Library, target: App): Option[App] =
  ## Refuses a repository that cannot be linked to. An app that already follows it but has
  ## nothing installed, such as one from a catalog, is returned: linking replaces it.
  if isOwnRepo(target.repo): raise newException(ValueError, OwnRepoNote)
  result = lib.known(target)
  if result.isSome and result.get.id in lib.records:
    raise newException(ValueError,
      "You already have " & result.get.name & " installed from this project. To link this " &
      "app instead, uninstall that copy and remove it from your library first.")

proc publishedAs(entries: openArray[JsonNode], digest: string
                ): Option[tuple[version: string, prerelease: bool]] =
  ## The release that published an AppImage with this SHA-256.
  for entry in entries:
    if entry == nil or entry.kind != JObject or isTruthy(entry.getOrDefault("draft")): continue
    let version = releaseVersion(entry.getOrDefault("tag_name"))
    let files = entry.getOrDefault("assets")
    if version.isNone or files == nil or files.kind != JArray: continue
    for file in files:
      if file.kind == JObject and
          cmpIgnoreCase(file.getOrDefault("digest").getStr, "sha256:" & digest) == 0:
        return some((version.get, isTruthy(entry.getOrDefault("prerelease"))))

proc matchFile(lib: Library, finding: var LinkFinding, info: ReleaseInfo, digest: string,
               cancel: CancelToken) =
  ## Finds the release the installed file came from.
  for option in [info.stable, info.preview, info.newerStable]:
    if option.isSome and option.get.release.isSome and option.get.release.get.sha256 == digest:
      finding.match = fmFound
      finding.version = option.get.version
      finding.prerelease = option.get.release.get.prerelease
      return
  var wide = finding.target
  wide.includePrereleases = true
  try:
    let release = publishedAs(lib.client().apiEntries(wide, cancel), digest)
    finding.match = if release.isSome: fmFound else: fmNone
    if release.isSome: (finding.version, finding.prerelease) = release.get
  except Cancelled:
    raise
  except CatchableError:
    finding.match = fmUnchecked  # only a help to the user; the link does not need it

proc isFinished(version, preview: string): bool =
  ## Whether `version` is the finished form of `preview`, as 0.2.0 is of 0.2.0-dev.3.
  let (a, b) = (versionKey(version), versionKey(preview))
  a.stable == 1 and b.stable == 0 and
    (a.major, a.minor, a.patch, a.build) == (b.major, b.minor, b.patch, b.build)

proc inspectLink*(lib: Library, app: App, address: string,
                  cancel: CancelToken = nil): LinkFinding =
  ## Looks up the repository at `address` for an app added from a file. Raises with a
  ## sentence for the user when the app cannot be linked to it. Changes nothing in the
  ## library. Blocking: runs on a worker.
  var target = customApp(address, some(app.name), appId = some(app.id))
  var replaces = lib.checkTarget(target)
  let saved = lib.records
  if not app.manual or app.id notin saved or not saved[app.id].managed or
      not fileExists(saved[app.id].path):
    raise newException(ValueError, "Only an installed app added from a file can be linked.")
  var info: ReleaseInfo
  try:
    info = lib.discoverReleases(target, cancel, force = true)
  except RepositoryMoved as moved:
    target = customApp(moved.newRepo, some(app.name), appId = some(app.id))
    replaces = lib.checkTarget(target)
    info = lib.discoverReleases(target, cancel, force = true)
  var latest = info.choice(false)
  if latest.isNone:  # only previews are published, so that is the channel to follow
    target.includePrereleases = true
    latest = info.choice(true)
  if latest.isNone:
    raise newException(ValueError, "No published release with a supported version was found.")
  if latest.get.release.isNone and not latest.get.buildRequired:
    raise newException(ValueError, latest.get.error)
  let installed = saved[app.id]
  result = LinkFinding(app: app, target: target, installed: installed, latest: latest.get,
                       version: fullVersion(installed.version.get(""),
                                            extractFilename(installed.path)),
                       replaces: replaces)
  result.installed.raw = nil  # crosses threads, and a JsonNode must not be shared
  checkCancel(cancel)
  let hashed = hashFile(installed.path)
  result.stamp = hashed.stamp
  lib.matchFile(result, info, hashed.digest, cancel)
  if result.match != fmFound and result.version.len > 0 and
      versionKey(result.version) > versionKey(latest.get.version):
    if isFinished(result.version, latest.get.version):
      # No such finished version is published, or it would be the latest: the file most likely
      # leaves out the ending of the release's tag (`-dev.3`, `-insider`).
      result.version = ""
    else:
      raise newException(ValueError,
        "Your version (" & result.version & ") looks newer than the latest release there (" &
        latest.get.version & "). AppGlider never replaces an app with an older version, so " &
        "it would get no updates.")
  checkCancel(cancel)

proc linkApp*(lib: Library, finding: LinkFinding, refreshDatabase = true): App =
  ## Makes the app follow the repository that was found. No file of the app is touched.
  ## The list of apps is saved last: until then the app is a working manual one.
  var target = finding.target
  libLocked(lib):
    let apps = lib.apps
    var current = none(App)
    for app in apps:
      if app.id == target.id: current = some(app)
    var saved = lib.records
    if current.isNone or not current.get.manual or target.id notin saved or
        not sameRecord(saved[target.id], finding.installed) or
        currentStamp(finding.installed.path) != some(finding.stamp):
      raise newException(ValueError, "The library changed in the meantime. Look it up again.")
    let other = lib.checkTarget(target)
    if other.isSome and (finding.replaces.isNone or finding.replaces.get.id != other.get.id):
      # Added since the lookup, so the user has not agreed to lose it.
      raise newException(ValueError, "The library changed in the meantime. Look it up again.")
    target = customApp(target.repo, some(current.get.name), target.includePrereleases,
                       appId = some(target.id))
    let before = saved[target.id]
    discard lib.owned(target, before.path)
    saved[target.id].version =
      some(if finding.version.len > 0: finding.version else: UnknownVersion)
    saved[target.id].prerelease = finding.prerelease
    if before.previous.len > 0:
      # Rolling back makes this the installed version, which has to be one for updates.
      let kept = before.previousVersion.get(extractFilename(parentDir(before.previous)))
      if not isVersion(kept): saved[target.id].previousVersion = some(UnknownVersion)
    var renewed: seq[App]
    for app in apps:
      if other.isNone or app.id != other.get.id:
        renewed.add(if app.id == target.id: target else: app)
    proc savePreferences(app: App) =
      lib.saveReleasePreference(app.id, app.includePrereleases)
      lib.saveBuildVariant(app.id, app.buildVariant)
      lib.saveUpdateHold(app.id, app.holdUpdates)
    try:
      savePreferences(target)
      lib.saveRecords(saved)
      lib.inject("linking")
      lib.saveRepositories(renewed)
    except CatchableError:
      let failure = getCurrentException()
      try:
        saved[target.id] = before
        lib.saveRecords(saved)
        savePreferences(current.get)
      except CatchableError: discard
      raise failure
    if other.isSome: lib.discardSettings(other.get.id)
    try:
      discard lib.writeMenuEntry(target, before.path)
    except OSError, IOError, ValueError: discard  # the old entry still works
  if refreshDatabase: lib.updateDesktopDatabase()
  target
