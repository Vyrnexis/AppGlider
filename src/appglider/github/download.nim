## Cached release lookup and verified, cancellable AppImage downloads.
##
## The release cache is `<id>-<arch>[-prereleases][-build-<hash>].json` with
## `{"checked_at", "release"}`, shared with the Python app. Every proc that
## depends on the CPU takes `arch` (default: this machine's), so tests can
## exercise other architectures.

import std/[json, monotimes, options, os, posix, strutils, times]
import nimcrypto/[hash, sha2, utils]
import ../core/[cancel, catalog, storage]
import ./[assets, http, pages, status, versions]

const
  CacheSeconds* = 5.0 * 60
    ## How long a saved release answer is trusted.
  DownloadChunk* = 1024 * 1024
  ProgressInterval* = 0.1
    ## Seconds between progress reports (the last one is always sent).
  ProgressText* = "Downloading AppImage"

type
  Progress* = proc (message: string, received, total: int64) {.closure, gcsafe.}

proc archOrDefault(arch: string): string =
  if arch.len > 0: arch else: architecture()

func unquote(text: string): string =
  ## Percent-decoding like Python's `urllib.parse.unquote`.
  func hexVal(c: char): int =
    case c
    of '0'..'9': ord(c) - ord('0')
    of 'a'..'f': ord(c) - ord('a') + 10
    of 'A'..'F': ord(c) - ord('A') + 10
    else: -1
  var i = 0
  while i < text.len:
    if text[i] == '%' and i + 2 < text.len and hexVal(text[i + 1]) >= 0 and
        hexVal(text[i + 2]) >= 0:
      result.add char((hexVal(text[i + 1]) shl 4) or hexVal(text[i + 2]))
      i += 3
    else:
      result.add text[i]
      inc i

proc required(item: JsonNode, key: string): JsonNode =
  ## The member `key`, or a `ValueError` when the item has no such member.
  if item.kind != JObject or not item.hasKey(key):
    raise newException(ValueError, "Invalid cached release.")
  item[key]

proc orDefault(node, fallback: JsonNode): JsonNode =
  if node == nil: fallback else: node

proc releaseFromCache*(app: App, item: JsonNode, arch = ""): Release =
  ## Rebuilds a release from its saved form, checking it as strictly as a fresh one.
  ## Raises `ValueError` for anything that does not belong to this app.
  let prefix = "https://github.com/" & app.repo & "/releases/download/"
  let urlNode = item.required("url")
  if urlNode.kind != JString or
      not urlNode.getStr.toLowerAscii.startsWith(prefix.toLowerAscii):
    raise newException(ValueError, "Invalid cached download URL.")
  let url = urlNode.getStr
  let rest = url[prefix.len .. ^1]
  let cut = rest.rfind('/')
  let tag = unquote(if cut >= 0: rest[0 ..< cut] else: rest)
  let shaNode = item.required("sha256")
  if shaNode.kind != JString:
    raise newException(ValueError, "Invalid cached release.")
  let data = %*{
    "tag_name": tag,
    "prerelease": item.getOrDefault("prerelease").orDefault(%false),
    "is_latest": item.getOrDefault("is_latest").orDefault(%true),
    "body": item.getOrDefault("notes").orDefault(%""),
    "published_at": item.getOrDefault("published").orDefault(%""),
    "assets": [{
      "name": item.required("name"),
      "browser_download_url": url,
      "size": item.required("size"),
      "digest": "sha256:" & shaNode.getStr,
    }],
  }
  result = selectRelease(app, data, archOrDefault(arch))
  let version = item.required("version")
  if result.sha256.len == 0 or version.kind != JString or result.version != version.getStr:
    raise newException(ValueError, "Invalid cached release.")

proc releaseCachePath*(app: App, cacheDir: string, arch = ""): string =
  ## `<id>-<arch>[-prereleases][-build-<hash>].json` inside `cacheDir`.
  let suffix = if app.includePrereleases: "-prereleases" else: ""
  cacheDir / (app.id & "-" & archOrDefault(arch) & suffix & buildCacheSuffix(app) & ".json")

proc cachedRelease*(c: GitHubClient, app: App, cacheDir: string, arch = ""): Option[Release] =
  ## The saved release when it is under five minutes old and still valid.
  ## A saved time in the future (a clock set back) is not trusted.
  try:
    let path = releaseCachePath(app, cacheDir, arch)
    if getFileSize(path) > maxMetadata: return none(Release)
    let data = parseJson(readFile(path))
    if data.kind != JObject: return none(Release)
    let stamp = data.getOrDefault("checked_at")
    if stamp == nil or stamp.kind notin {JInt, JFloat}: return none(Release)
    let checkedAt = stamp.getFloat
    let age = c.status.now - checkedAt
    if not (age >= 0 and age < CacheSeconds): return none(Release)
    let release = releaseFromCache(app, data.required("release"), arch)
    c.status.releaseResult(rsCached, app.repo, checkedAt)
    some(release)
  except CatchableError:
    none(Release)

proc latestRelease*(c: GitHubClient, app: App, cancel: CancelToken = nil,
                    cacheDir = "", arch = ""): Release =
  ## The newest release of `app`: the saved answer, else the API, else the public
  ## pages when the API allowance is used up. With an empty `cacheDir` nothing is
  ## read or saved. Rate-limit pauses are kept in the client's own cache folder.
  checkCancel(cancel)
  if cacheDir.len > 0:
    let cached = c.cachedRelease(app, cacheDir, arch)
    if cached.isSome: return cached.get
    c.restoreRateLimits()
  try:
    result = c.apiRelease(app, cancel, arch)
    c.status.releaseResult(rsApi, app.repo, c.status.now)
  except RateLimited:
    if cacheDir.len > 0: c.saveRateLimits()
    try:
      result = c.pageRelease(app, cancel, arch)
    except RateLimited:
      if cacheDir.len > 0: c.saveRateLimits()  # the public pages' cooldown too
      raise
    c.status.releaseResult(rsPublicPages, app.repo, c.status.now)
  checkCancel(cancel)
  if cacheDir.len > 0:
    try:
      atomicJson(releaseCachePath(app, cacheDir, arch),
                 %*{"checked_at": c.status.now, "release": result.toJson})
    except CatchableError:
      discard  # the cache is only an optimisation

proc isSha256(text: string): bool =
  if text.len != 64: return false
  for ch in text:
    if ch notin {'0'..'9', 'a'..'f'}: return false
  true

proc download*(c: GitHubClient, release: Release, destination: string,
               cancel: CancelToken, progress: Progress, versionInstalled = true,
               progressInterval = ProgressInterval) =
  ## Fetches `release` into `destination` and verifies size and SHA-256.
  ## `versionInstalled` says what a failure message promises.
  if not isSha256(release.sha256):
    raise newException(ValueError,
      "A published SHA-256 checksum is required before downloading.")
  let kept = if versionInstalled: "Your current version was kept."
             else: "Nothing was installed."
  var
    ctx: sha256
    output: File
    opened = false
    received = 0'i64
    reported = false
    lastReport: MonoTime
  ctx.init()
  let sink = proc (data: openArray[char]) {.closure, gcsafe.} =
    if not opened:
      output = open(destination, fmWrite)
      opened = true
    received += data.len
    if received > release.size or received > MaxDownload:
      raise newException(ValueError, "The download exceeded its published size.")
    if data.len == 0: return
    ctx.update(data)
    if output.writeBuffer(unsafeAddr data[0], data.len) != data.len:
      raise newException(IOError, "Could not write the download.")
  let onProgress = proc (got, total: int64) {.closure, gcsafe.} =
    let now = getMonoTime()
    if not reported or float((now - lastReport).inNanoseconds) / 1e9 >= progressInterval:
      reported = true
      lastReport = now
      progress(ProgressText, got, release.size)
  try:
    try:
      discard http.download(c, release.url, sink, release.size, cancel, onProgress)
    except DownloadInterrupted:
      raise newException(ValueError, "The download was interrupted. " & kept)
    if not opened:
      output = open(destination, fmWrite)
      opened = true
    progress(ProgressText, received, release.size)
    output.flushFile()
    if fsync(getFileHandle(output)) != 0:
      raiseOSError(osLastError(), destination)
  finally:
    if opened: output.close()
  checkCancel(cancel)
  if received != release.size:
    raise newException(ValueError, "The download was incomplete. " & kept)
  if toHex(ctx.finish().data, true) != release.sha256:
    raise newException(ValueError,
      "The download did not match the checksum the project published, so it was " &
      "thrown away. " & kept & " Try again; if it keeps failing, let the project know.")
