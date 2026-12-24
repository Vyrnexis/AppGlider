## Discovery of both release channels, kept on disk for offline cards.
##
## The catalog cache is `<id>-<arch>[-build-<hash>]-catalog.json`, shared with
## the Python app. Every proc that depends on the CPU takes `arch` (default:
## this machine's).

import std/[json, options, os, times, unicode]
import ../core/[cancel, catalog, storage]
import ./[assets, download, http, pages, status, versions]

type
  ReleaseOption* = object
    version*: string
    release*: Option[Release]
    error*: string
    buildRequired*: bool
    skippedVersion*: string
      ## Newest release in this channel that had no matching AppImage, when an earlier
      ## release was used instead.

  ReleaseInfo* = object
    stable*, preview*, newerStable*: Option[ReleaseOption]
    checkedAt*: float
    buildVariant*: string

const
  onlyPreviewsText = "Only previews are available. Set Release channel to Preview to use them."
  futureSlack = 300.0
    ## A catalog saved up to this many seconds ahead of now is still accepted.

proc choice*(info: ReleaseInfo, includePreviews: bool): Option[ReleaseOption] =
  ## The newest known option; a stable-only app looks at the stable channel alone.
  var candidates = @[info.stable]
  if includePreviews: candidates.add [info.preview, info.newerStable]
  for candidate in candidates:
    if candidate.isNone: continue
    if result.isNone or
        versionKey(candidate.get.version) > versionKey(result.get.version):
      result = candidate

proc error*(info: ReleaseInfo, includePreviews: bool): string =
  let chosen = info.choice(includePreviews)
  if chosen.isSome: chosen.get.error else: onlyPreviewsText

proc fresh*(info: ReleaseInfo, now = epochTime()): bool =
  ## Whether the information is under five minutes old.
  let age = now - info.checkedAt
  age >= 0 and age < CacheSeconds

proc toJson*(option: ReleaseOption): JsonNode =
  result = %*{
    "version": option.version,
    "release": (if option.release.isSome: option.release.get.toJson else: newJNull()),
    "error": option.error,
    "build_required": option.buildRequired,
  }
  if option.skippedVersion.len > 0:
    result["skipped_version"] = %option.skippedVersion

proc toJson*(info: ReleaseInfo): JsonNode =
  ## The saved form (the key order of Python's `asdict`).
  proc side(option: Option[ReleaseOption]): JsonNode =
    if option.isSome: option.get.toJson else: newJNull()
  %*{
    "stable": side(info.stable),
    "preview": side(info.preview),
    "checked_at": info.checkedAt,
    "newer_stable": side(info.newerStable),
    "build_variant": info.buildVariant,
  }

proc infoPath*(app: App, cacheDir: string, arch = ""): string =
  cacheDir / (app.id & "-" & archOrDefault(arch) & buildCacheSuffix(app) & "-catalog.json")

proc missing(): ref ValueError =
  newException(ValueError, "Invalid cached release information.")

proc truncateText(text: string, limit: int): string =
  ## At most `limit` characters.
  let cut = text.runeOffset(limit)
  if cut < 0: text else: text[0 ..< cut]

proc cachedInfo*(c: GitHubClient, app: App, cacheDir: string,
                 arch = ""): Option[ReleaseInfo] =
  ## The saved catalog, or none when it is missing, damaged or not this app's.
  try:
    let path = infoPath(app, cacheDir, arch)
    if getFileSize(path) > maxMetadata: return none(ReleaseInfo)
    let data = parseJson(readFile(path))
    if data.kind != JObject: return none(ReleaseInfo)
    let variant = data.getOrDefault("build_variant")
    if variant != nil and not (variant.kind == JString and variant.getStr == app.buildVariant):
      return none(ReleaseInfo)
    if variant == nil and app.buildVariant.len > 0: return none(ReleaseInfo)
    let stamp = data.getOrDefault("checked_at")
    if stamp == nil or stamp.kind notin {JInt, JFloat}: return none(ReleaseInfo)
    let checkedAt = stamp.getFloat
    if not (checkedAt > 0 and checkedAt <= c.status.now + futureSlack):
      return none(ReleaseInfo)
    var options: array[3, Option[ReleaseOption]]
    for slot, (channel, prerelease) in [("stable", false), ("preview", true),
                                        ("newer_stable", false)]:
      let item = data.getOrDefault(channel)
      if item == nil or item.kind == JNull: continue
      if item.kind != JObject or not item.hasKey("version") or not item.hasKey("error") or
          not item.hasKey("release"):
        raise missing()
      let version = item["version"]
      let error = item["error"]
      let required = item.getOrDefault("build_required")
      let skippedNode = item.getOrDefault("skipped_version")
      if version.kind != JString or version.getStr.len > 128 or
          not isVersion(version.getStr) or error.kind != JString or
          error.getStr.runeLen > 4096 or
          (required != nil and required.kind != JBool) or
          (skippedNode != nil and (skippedNode.kind != JString or
            skippedNode.getStr.len > 128 or
            (skippedNode.getStr.len > 0 and not isVersion(skippedNode.getStr)))):
        return none(ReleaseInfo)
      let buildRequired = required != nil and required.getBool
      let skippedVersion = if skippedNode != nil: skippedNode.getStr else: ""
      var release = none(Release)
      if item["release"].kind != JNull:
        var wide = app
        wide.includePrereleases = true
        release = some(releaseFromCache(wide, item["release"], arch))
      if release.isNone and error.getStr.len == 0: return none(ReleaseInfo)
      if release.isSome and (release.get.version != version.getStr or
                             release.get.prerelease != prerelease):
        return none(ReleaseInfo)
      if release.isSome and buildRequired: return none(ReleaseInfo)
      options[slot] = some(ReleaseOption(version: version.getStr, release: release,
                                         error: error.getStr, buildRequired: buildRequired,
                                         skippedVersion: skippedVersion))
    if options[0].isNone and options[1].isNone and options[2].isNone:
      return none(ReleaseInfo)
    some(ReleaseInfo(stable: options[0], preview: options[1], newerStable: options[2],
                     checkedAt: checkedAt, buildVariant: app.buildVariant))
  except CatchableError:
    none(ReleaseInfo)

proc floorKey(stable: ReleaseOption): auto =
  ## What a stable release must be above to count as newer than `stable`.
  result = versionKey(stable.version)
  if stable.skippedVersion.len > 0:
    result = max(result, versionKey(stable.skippedVersion))

proc rememberRelease*(c: GitHubClient, app: App, release: Release, cacheDir: string,
                      arch = ""): Option[ReleaseInfo] =
  ## Puts a release found by a download check into its channel of the saved catalog.
  ## The catalog's own time stays, so this never makes old information look fresh.
  ## A stable release that is not "Latest" counts as newer only above the stable one, as in
  ## `inspectEntries`; an older one changes nothing.
  let saved = c.cachedInfo(app, cacheDir, arch)
  if saved.isNone: return none(ReleaseInfo)
  var info = saved.get
  var option = some(ReleaseOption(version: release.version, release: some(release)))
  if release.prerelease: info.preview = option
  elif release.isLatest or info.stable.isNone: info.stable = option
  else:
    let stable = info.stable.get
    if release.version == stable.version:
      option.get.skippedVersion = stable.skippedVersion
      info.stable = option
    elif versionKey(release.version) > stable.floorKey: info.newerStable = option
  try:
    atomicJson(infoPath(app, cacheDir, arch), info.toJson)
  except CatchableError:
    discard
  some(info)

proc inspectEntries*(c: GitHubClient, app: App, entries: openArray[JsonNode],
                     cancel: CancelToken = nil, public = false,
                     arch = ""): ReleaseInfo =
  ## Reads every channel from the release entries: stable, preview and a newer
  ## stable release that GitHub does not designate "Latest". With `public`, the
  ## assets come from the public pages. Raises when nothing could be read.
  var options: array[3, Option[ReleaseOption]]
  var versionErrors: seq[string]
  for slot, channel in ["stable", "preview", "newer_stable"]:
    let prerelease = channel == "preview"
    var candidates: seq[JsonNode]
    for entry in entries:
      if entry == nil or entry.kind != JObject or isTruthy(entry.getOrDefault("draft")):
        continue
      let flag = entry.getOrDefault("prerelease")
      let matches =
        if flag == nil: not prerelease
        else: flag.kind == JBool and flag.getBool == prerelease
      if not matches: continue
      if channel == "newer_stable" and isTruthy(entry.getOrDefault("is_latest")):
        continue
      candidates.add entry
    if candidates.len == 0: continue
    var ordered: seq[JsonNode]
    try:
      ordered = orderedReleases(candidates, true)
    except ValueError as failure:
      versionErrors.add failure.msg
      continue
    if channel == "stable":
      var designated, rest: seq[JsonNode]
      for entry in ordered:
        if isTruthy(entry.getOrDefault("is_latest")): designated.add entry
        else: rest.add entry
      if designated.len > 0:
        let latestKey = versionKey(releaseVersion(designated[0]["tag_name"]).get)
        var older: seq[JsonNode]
        for entry in rest:
          if versionKey(releaseVersion(entry["tag_name"]).get) < latestKey:
            older.add entry
        ordered = designated & older
    if channel == "newer_stable":
      if options[0].isNone:
        continue
      let floor = options[0].get.floorKey
      var newer: seq[JsonNode]
      for entry in ordered:
        if versionKey(releaseVersion(entry["tag_name"]).get) > floor:
          newer.add entry
      if newer.len == 0:
        continue
      ordered = newer
    let limit = if public: min(ordered.len, MaxPageFallbacks) else: ordered.len
    var firstVersion = ""
    var firstError = ""
    var skippedVersion = ""
    for i in 0 ..< limit:
      let data = ordered[i]
      let version = releaseVersion(data["tag_name"]).get  # orderedReleases keeps recognised tags
      try:
        checkCancel(cancel)
        var release: Release
        if public:
          release = c.pageReleaseAsset(app, data, cancel, arch)
        else:
          release = selectRelease(app, data, archOrDefault(arch))
          release = c.withChecksum(app, data["tag_name"].getStr, release, cancel)
        options[slot] = some(ReleaseOption(version: version, release: some(release),
                                           skippedVersion: skippedVersion))
        break
      except RateLimited, Unreachable, ServerError:
        raise
      except RepositoryMismatch as mismatch:
        raise confirmedMove(c, app, mismatch)
      except BuildChoiceRequired as failure:
        options[slot] = some(ReleaseOption(version: version,
          error: truncateText(failure.msg, 4096), buildRequired: true,
          skippedVersion: skippedVersion))
        break
      except NoAppImageError as failure:
        if firstError.len == 0:
          firstVersion = version
          firstError = truncateText(failure.msg, 4096)
        if skippedVersion.len == 0:
          skippedVersion = version
      except ValueError as failure:
        options[slot] = some(ReleaseOption(version: version,
                                           error: truncateText(failure.msg, 4096),
                                           skippedVersion: skippedVersion))
        break
    if options[slot].isNone and firstError.len > 0:
      options[slot] = some(ReleaseOption(version: firstVersion, error: firstError))
  if options[0].isNone and options[1].isNone and options[2].isNone:
    if versionErrors.len > 0:
      raise newException(ValueError, versionErrors[0])
    raise newException(ValueError, "No published release with a supported version was found.")
  ReleaseInfo(stable: options[0], preview: options[1], newerStable: options[2],
              checkedAt: c.status.now, buildVariant: app.buildVariant)

proc unchangedSource*(c: GitHubClient, app: App, cached: ReleaseInfo,
                      cancel: CancelToken = nil): Option[ReleaseSource] =
  ## Says how we know nothing new was published, or none when that cannot be shown.
  ##
  ## A stable-only app compares GitHub's "Latest" page with the stable release we
  ## know. An app that includes previews compares the newest version in the public
  ## release feed with the newest version we know. Neither uses the API allowance.
  let known = cached.choice(app.includePrereleases)
  if known.isNone or (known.get.release.isNone and not known.get.buildRequired):
    return none(ReleaseSource)
  if not app.includePrereleases:
    let tag = c.latestTag(app.repo, cancel)
    if tag.len > 0 and releaseVersion(tag) == some(known.get.version):
      return some(rsReleasePage)
    return none(ReleaseSource)
  let tags = c.feedTags(app.id, app.repo, cancel)
  var newest = none(string)
  if tags.isSome:
    for tag in tags.get:
      let version = releaseVersion(tag)
      if version.isSome and (newest.isNone or versionKey(version.get) > versionKey(newest.get)):
        newest = version
  if newest.isSome and versionKey(newest.get) <= versionKey(known.get.version):
    return some(rsFeed)
  none(ReleaseSource)

proc discoverReleases*(c: GitHubClient, app: App, cancel: CancelToken,
                       cacheDir: string, force = false, cheap = false,
                       arch = ""): ReleaseInfo =
  ## Finds the releases of an app.
  ##
  ## With `cheap`, an app whose release information is already saved is first
  ## checked without the API: stable-only apps by where GitHub's "Latest" page
  ## redirects, apps with previews by GitHub's public release feed. The API is
  ## asked only when something newer appeared or the answer was unclear.
  checkCancel(cancel)
  let cached = c.cachedInfo(app, cacheDir, arch)
  if not force and cached.isSome and cached.get.fresh(c.status.now):
    c.status.releaseResult(rsCached, app.repo, cached.get.checkedAt)
    return cached.get
  let source = if cheap and cached.isSome: c.unchangedSource(app, cached.get, cancel)
               else: none(ReleaseSource)
  if cached.isSome and source.isSome:
    var info = cached.get
    info.checkedAt = c.status.now
    c.status.releaseResult(source.get, app.repo, info.checkedAt)
    try:
      atomicJson(infoPath(app, cacheDir, arch), info.toJson)
    except CatchableError:
      discard
    return info
  c.restoreRateLimits()
  var wide = app
  wide.includePrereleases = true
  var info: ReleaseInfo
  try:
    info = c.inspectEntries(wide, c.apiEntries(wide, cancel), cancel, arch = arch)
    c.status.releaseResult(rsApi, app.repo, info.checkedAt)
  except RateLimited:
    c.saveRateLimits()
    try:
      info = c.inspectEntries(wide, c.pageEntries(wide, cancel), cancel, public = true,
                              arch = arch)
    except RateLimited:
      c.saveRateLimits()  # the public pages' cooldown too
      raise
    c.status.releaseResult(rsPublicPages, app.repo, info.checkedAt)
  checkCancel(cancel)
  try:
    atomicJson(infoPath(wide, cacheDir, arch), info.toJson)
    # Keep the existing download cache format and its five-minute safety window.
    for withPreviews in [false, true]:
      var channel = wide
      channel.includePrereleases = withPreviews
      let path = releaseCachePath(channel, cacheDir, arch)
      let known = info.choice(withPreviews)
      if known.isSome and known.get.release.isSome:
        atomicJson(path, %*{"checked_at": info.checkedAt,
                            "release": known.get.release.get.toJson})
      else:
        discard tryRemoveFile(path)
  except CatchableError:
    discard
  info
