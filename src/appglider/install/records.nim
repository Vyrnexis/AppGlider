## Installation records and the file checks the library and its mixins share.

import std/[json, options, os, posix, strutils, unicode]
import nimcrypto/[hash, sha2, utils]
import ../core/catalog
import ../github/versions

export catalog.MaxApps  # one limit for every list

type
  Stamp* = object
    ## What a file's identity, size and change time were when it was hashed. Hashing runs
    ## outside the library lock, so the result is trusted under the lock only while the
    ## stamp still matches.
    ino*: uint64
    size*, mtimeNs*: int64

  Installed* = object
    ## One entry of `library.json`. Paths are absolute strings; "" means none.
    path*: string
    version*: Option[string]
    managed*: bool
    previous*: string
    prerelease*, previousPrerelease*: bool
    previousVersion*: Option[string]  ## the kept copy's version when its folder does not say
    retired*: seq[string]
    raw*: JsonNode  ## the entry as read, so fields this code does not know survive a rewrite

proc stampOf(info: Stat): Stamp =
  Stamp(ino: uint64(info.st_ino), size: int64(info.st_size),
        mtimeNs: int64(info.st_mtim.tv_sec) * 1_000_000_000 + int64(info.st_mtim.tv_nsec))

proc hashFile*(path: string): tuple[stamp: Stamp, digest: string] =
  ## The stamp and lowercase SHA-256 of a file; raises OSError if it changed while it was read.
  let fd = posix.open(path.cstring, O_RDONLY or O_CLOEXEC)
  if fd < 0: raiseOSError(osLastError(), path)
  defer: discard posix.close(fd)
  var info: Stat
  if fstat(fd, info) != 0: raiseOSError(osLastError(), path)
  let before = stampOf(info)
  var ctx: sha256
  ctx.init()
  var buffer = newSeq[byte](1024 * 1024)
  while true:
    let n = posix.read(fd, addr buffer[0], buffer.len)
    if n < 0:
      if errno == EINTR: continue
      raiseOSError(osLastError(), path)
    if n == 0: break
    ctx.update(addr buffer[0], uint(n))
  let digest = ctx.finish()
  if fstat(fd, info) != 0: raiseOSError(osLastError(), path)
  if stampOf(info) != before:
    raise newException(OSError, extractFilename(path) & " changed while it was read.")
  (before, toHex(digest.data, true))

proc currentStamp*(path: string): Option[Stamp] =
  ## The path's stamp now, or none when it cannot be read.
  var info: Stat
  if stat(path.cstring, info) == 0: some(stampOf(info)) else: none(Stamp)

proc keptVersion*(record: Installed, manual: bool): Option[string] =
  ## The version to record for a copy that is kept, or none when its folder names it. The
  ## folder of a file added by hand can say something else, also once the app is linked to
  ## its repository, and a folder made by an old bug is not a version at all.
  if manual: return some(record.version.get(""))
  if record.version.isSome and extractFilename(parentDir(record.path)) != record.version.get:
    return record.version

proc sameRecord*(a, b: Installed): bool =
  ## Equal in every field the library keeps (not the raw JSON).
  a.path == b.path and a.version == b.version and a.managed == b.managed and
    a.previous == b.previous and a.prerelease == b.prerelease and
    a.previousPrerelease == b.previousPrerelease and a.previousVersion == b.previousVersion and
    a.retired == b.retired

proc keptPrevious*(old: Option[Installed], destination: string, manual = false
                  ): tuple[path: string, prerelease: bool, version: Option[string]] =
  ## The previous copy to record after activating `destination` over `old`.
  if old.isNone: return ("", false, none(string))
  let o = old.get
  if o.path.fileExists and o.path != destination:
    return (o.path, o.prerelease, keptVersion(o, manual))
  if o.previous.len > 0 and o.previous != destination:
    return (o.previous, o.previousPrerelease, o.previousVersion)
  ("", false, none(string))

# --- JSON ---------------------------------------------------------------------------------

func normalPath(path: string): string =
  ## An absolute path written the way Python's `str(Path(...))` writes it.
  var parts: seq[string]
  for p in path.split('/'):
    if p.len > 0 and p != ".": parts.add p
  let lead = if path.startsWith("//") and not path.startsWith("///"): "//" else: "/"
  lead & parts.join("/")

func absolute(value: JsonNode): bool =
  value.kind == JString and value.getStr.startsWith("/")

proc invalid(): ref ValueError =
  newException(ValueError, "Invalid installation record.")

proc fromJson*(item: JsonNode): Installed =
  ## Reads one record; raises ValueError("Invalid installation record.") for a bad shape.
  if item == nil or item.kind != JObject: raise invalid()
  let location = item.getOrDefault("path")
  let version = item.getOrDefault("version")
  let previous = item.getOrDefault("previous")
  let managed = item.getOrDefault("managed")
  let previousVersion = item.getOrDefault("previous_version")
  if location == nil or not absolute(location) or managed == nil or managed.kind != JBool:
    raise invalid()
  for key in ["prerelease", "previous_prerelease"]:
    if item.hasKey(key) and item[key].kind != JBool: raise invalid()
  if previousVersion != nil and previousVersion.kind != JNull and
      (previousVersion.kind != JString or previousVersion.getStr.runeLen > 128):
    raise invalid()
  if version != nil and version.kind != JNull and
      (version.kind != JString or version.getStr.len > 128 or not isVersion(version.getStr)):
    raise invalid()
  if previous != nil and previous.kind != JNull and not absolute(previous): raise invalid()
  if item.hasKey("retired"):
    let retired = item["retired"]
    if retired.kind != JArray or retired.len > 32: raise invalid()
    for p in retired:
      if not absolute(p): raise invalid()
  result = Installed(
    path: normalPath(location.getStr), managed: managed.getBool, raw: item.copy())
  if version != nil and version.kind == JString: result.version = some(version.getStr)
  if previous != nil and previous.kind == JString: result.previous = normalPath(previous.getStr)
  result.prerelease = item.getOrDefault("prerelease").getBool(false)
  result.previousPrerelease = item.getOrDefault("previous_prerelease").getBool(false)
  if previousVersion != nil and previousVersion.kind == JString:
    result.previousVersion = some(previousVersion.getStr)
  if item.hasKey("retired"):
    for p in item["retired"]: result.retired.add normalPath(p.getStr)

proc toJson*(record: Installed): JsonNode =
  ## The entry to save: the fields of the record over the original, whose other fields stay.
  result = if record.raw != nil and record.raw.kind == JObject: record.raw.copy()
           else: newJObject()
  result["path"] = %record.path
  result["version"] = if record.version.isSome: %record.version.get else: newJNull()
  result["managed"] = %record.managed
  result["previous"] = if record.previous.len > 0: %record.previous else: newJNull()
  result["prerelease"] = %record.prerelease
  result["previous_prerelease"] = %record.previousPrerelease
  if record.previousVersion.isSome: result["previous_version"] = %record.previousVersion.get
  elif result.hasKey("previous_version"): result.delete("previous_version")
  if record.retired.len > 0: result["retired"] = %record.retired
  elif result.hasKey("retired"): result.delete("retired")
