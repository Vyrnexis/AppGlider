## Release data, AppImage asset and build selection, checksums and the REST API.

import std/[algorithm, json, locks, options, strutils, tables, times, unicode]
import nimcrypto/[hash, sha2, utils]
import ../core/[cancel, catalog, textutil]
import ./[http, versions]

export textutil.quoteComponent

const
  ListingPageSizes* = [20, 5, 1]
    ## Releases asked for at once. Repositories that attach many files to every release
    ## can exceed the metadata limit at 20, so fewer are requested on retry.
  MaxNotes* = 20_000
  MaxDownload* = 4'i64 * 1024 * 1024 * 1024

  AssetArchitectures* = [
    ("x86_64", @["x86_64", "x86-64", "x64", "amd64"]),
    ("aarch64", @["aarch64", "arm64"]),
    ("x86", @["x86", "i386", "i486", "i586", "i686", "ia32"]),
    ("arm", @["arm", "armhf", "armel", "armv6l", "armv7", "armv7l", "armv7hf"]),
    ("riscv64", @["riscv64"]),
    ("ppc64", @["ppc64", "ppc64le"]),
    ("s390x", @["s390x"]),
  ]

# All architecture aliases sorted longest-first for greedy token-boundary matching.
const SortedArchAliases = block:
  var pairs: seq[tuple[alias, arch: string]]
  for (arch, aliases) in AssetArchitectures:
    for alias in aliases:
      pairs.add (alias: alias, arch: arch)
  pairs.sort(proc (a, b: tuple[alias, arch: string]): int = cmp(b.alias.len, a.alias.len))
  pairs

# Page size that fitted per repository this session, so an oversized page is not fetched again.
var
  listingLock: Lock
  listingSizes: Table[string, int]

initLock(listingLock)

type
  Release* = object
    version*: string
    name*: string
    url*: string
    size*: int64
    sha256*: string
    prerelease*: bool
    isLatest*: bool
    notes*: string
    published*: string

  BuildChoiceRequired* = object of ValueError
    appId*: string
    missing*: bool
    choices*: seq[tuple[pattern, name: string]]

  RepositoryMismatch* = object of ValueError
    ## A release's files belong to another repository, perhaps one this repository moved to.
    repo*: string

  NoAppImageError* = object of ValueError
    ## The release has no matching AppImage asset for the requested architecture.

proc initRelease*(version, name, url: string, size: int64, sha256: string,
                  prerelease = false, isLatest = true, notes = "",
                  published = ""): Release =
  ## Creates a `Release` with Python's defaults (`isLatest = true`).
  Release(
    version: version,
    name: name,
    url: url,
    size: size,
    sha256: sha256,
    prerelease: prerelease,
    isLatest: isLatest,
    notes: notes,
    published: published,
  )

proc toJson*(r: Release): JsonNode =
  ## Cache-compatible JSON shape matching Python's `asdict(Release)`.
  %* {
    "version": r.version,
    "name": r.name,
    "url": r.url,
    "size": r.size,
    "sha256": r.sha256,
    "prerelease": r.prerelease,
    "is_latest": r.isLatest,
    "notes": r.notes,
    "published": r.published,
  }

proc `%`*(r: Release): JsonNode = toJson(r)

proc newerThan*(r: Release, installedVersion: Option[string]): bool =
  installedVersion.isSome and versionKey(r.version) > versionKey(installedVersion.get)

proc newerThan*(r: Release, installedVersion: string): bool =
  versionKey(r.version) > versionKey(installedVersion)

# ------------------------------------------------------------------ helpers

func isAsciiAlnum(c: char): bool {.inline.} =
  c in {'a'..'z', 'A'..'Z', '0'..'9'}

func isDigit(c: char): bool {.inline.} =
  c in {'0'..'9'}

func isHex64(s: string): bool =
  if s.len != 64: return false
  for c in s:
    if c notin {'0'..'9', 'a'..'f', 'A'..'F'}: return false
  true

func hasUrlQueryOrFragment(url: string): bool =
  let hash = url.find('#')
  if hash >= 0 and hash + 1 < url.len:
    return true
  let beforeHash = if hash >= 0: url[0 ..< hash] else: url
  let question = beforeHash.find('?')
  question >= 0 and question + 1 < beforeHash.len

proc isPySpace(r: Rune): bool =
  let cp = int32(r)
  cp in [0x09'i32, 0x0a, 0x0b, 0x0c, 0x0d, 0x1c, 0x1d, 0x1e, 0x1f, 0x20, 0x85, 0xa0,
         0x1680, 0x2000, 0x2001, 0x2002, 0x2003, 0x2004, 0x2005, 0x2006, 0x2007,
         0x2008, 0x2009, 0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000]

proc hasWhitespace(s: string): bool =
  for r in runes(s):
    if isPySpace(r): return true

func posixSuffix(path: string): string =
  ## Matches Python's `PurePosixPath(path).suffix`.
  var last = path.len - 1
  while last >= 0 and path[last] == '/':
    dec last
  if last < 0: return ""
  var start = last
  while start > 0 and path[start - 1] != '/':
    dec start
  let base = path[start .. last]
  let dot = base.rfind('.')
  if dot <= 0 or dot == base.len - 1:
    return ""
  var allDots = true
  for i in 0 ..< dot:
    if base[i] != '.':
      allDots = false
      break
  if allDots: return ""
  base[dot .. ^1]

func hasInvalidNameChars(name: string): bool =
  for c in name:
    if ord(c) < 32 or ord(c) == 127 or c in {'/', '\\'}:
      return true

proc isTruthy*(node: JsonNode): bool =
  if node == nil: return false
  case node.kind
  of JNull: false
  of JBool: node.getBool
  of JInt: node.getBiggestInt != 0
  of JFloat: node.getFloat != 0.0
  of JString: node.getStr.len > 0
  of JArray, JObject: node.len > 0

# ----------------------------------------------------------- architectures

proc archAliases*(arch: string): seq[string] =
  ## Filename aliases for a canonical architecture, or `@[arch]` when unknown.
  for (name, aliases) in AssetArchitectures:
    if name == arch: return aliases
  @[arch]

proc matchedArchitectures*(name: string): seq[string] =
  ## Distinct canonical architectures named at token boundaries in `name`.
  let lower = name.toLowerAscii
  var i = 0
  while i < lower.len:
    if i == 0 or not isAsciiAlnum(lower[i - 1]):
      var matchedLen = 0
      for (alias, arch) in SortedArchAliases:
        let stop = i + alias.len
        if stop <= lower.len and lower.continuesWith(alias, i) and
            (stop == lower.len or not isAsciiAlnum(lower[stop])):
          if arch notin result:
            result.add arch
          matchedLen = alias.len
          break
      if matchedLen > 0:
        i += matchedLen
        continue
    inc i

proc preferredAssetNames*(app: App, version, arch: string): seq[string] =
  ## Expected AppImage filenames in preference order.
  for stem in stems(app):
    for filenameArch in archAliases(arch):
      result.add stem & "-" & version & "-linux-" & filenameArch & ".AppImage"
      result.add stem & "-linux-" & filenameArch & ".AppImage"
      result.add stem & "-" & version & "-" & filenameArch & ".AppImage"
      result.add stem & "-" & filenameArch & ".AppImage"

# ---------------------------------------------------------------- variants

proc assetVariant*(name, version: string, keepTimestamp = false): string =
  ## Replaces the release version (and build timestamp unless `keepTimestamp`) with placeholders.
  var pattern = ""
  if version.len == 0:
    pattern = name
  else:
    var i = 0
    while i < name.len:
      let beforeOk = i == 0 or not isDigit(name[i - 1])
      let stop = i + version.len
      if beforeOk and stop <= name.len and name.continuesWith(version, i) and
          (stop == name.len or not isDigit(name[stop])):
        pattern.add "{version}"
        i = stop
      else:
        pattern.add name[i]
        inc i
  if keepTimestamp:
    return pattern
  var i = 0
  while i < pattern.len:
    if i > 0 and pattern[i - 1] in {'_', '.', '-'} and isDigit(pattern[i]):
      var j = i
      while j < pattern.len and isDigit(pattern[j]):
        inc j
      let runLen = j - i
      if runLen in {8, 14} and (j == pattern.len or pattern[j] in {'_', '.', '-'}):
        result.add "{timestamp}"
        i = j
        continue
    result.add pattern[i]
    inc i

proc variantLabel*(pattern: string): string =
  ## Human-readable label for a build variant pattern.
  let lower = pattern.toLowerAscii
  var stripped = ""
  var i = 0
  while i < pattern.len:
    var k = i
    while k < lower.len and lower[k] in {'_', '.', '-'}:
      inc k
    if lower.continuesWith("v{version}", k):
      i = k + 10
      continue
    if lower.continuesWith("{version}", k):
      i = k + 9
      continue
    if lower.continuesWith("{timestamp}", k):
      i = k + 11
      continue
    if i + 9 == lower.len and lower.continuesWith(".appimage", i):
      i = lower.len
      continue
    stripped.add pattern[i]
    inc i
  let strippedLower = stripped.toLowerAscii
  var spaced = ""
  i = 0
  while i < stripped.len:
    if i + 6 < stripped.len and strippedLower.continuesWith("ubuntu", i) and
        isDigit(stripped[i + 6]):
      spaced.add "Ubuntu "
      i += 6
    else:
      spaced.add stripped[i]
      inc i
  spaced.replace('_', ' ').strip(chars = {'-', ' ', '.'})

proc buildCacheSuffix*(app: App): string =
  ## Cache filename suffix separating distinct saved build variants.
  if app.buildVariant.len == 0:
    return ""
  var ctx: sha256
  ctx.init()
  ctx.update(app.buildVariant)
  let digest = ctx.finish()
  "-build-" & toHex(digest.data, true)[0 ..< 16]

proc newBuildChoiceRequired*(app: App, assets: openArray[JsonNode],
                             version, arch: string,
                             missing = false): ref BuildChoiceRequired =
  var patterns = newSeq[string](assets.len)
  var counts = initCountTable[string]()
  for i, asset in assets:
    let p = assetVariant(asset["name"].getStr, version)
    patterns[i] = p
    counts.inc(casefold(p))
  var choices = newSeq[tuple[pattern, name: string]](assets.len)
  for i, asset in assets:
    let name = asset["name"].getStr
    let pattern = assetVariant(name, version, keepTimestamp = counts[casefold(patterns[i])] > 1)
    choices[i] = (pattern: pattern, name: name)
  var shown: seq[string]
  for i in 0 ..< min(5, assets.len):
    shown.add assets[i]["name"].getStr
  let names = shown.join(", ")
  let msg =
    if missing:
      "The saved build is unavailable. Choose a build again: " & names
    else:
      "Multiple AppImages match " & arch & "; cannot choose safely: " & names
  result = newException(BuildChoiceRequired, msg)
  result.appId = app.id
  result.missing = missing
  result.choices = choices

proc listingBuilds*(app: App): App =
  ## `app` with a build choice no file can match, so looking up its release always raises
  ## `BuildChoiceRequired` with every build for this computer, even when one would be picked.
  result = app
  result.buildVariant = "*"

# --------------------------------------------------------- asset selection

proc oneFile*(candidates: seq[JsonNode]): seq[JsonNode] =
  ## The shortest name when every candidate is the same file, else all of them.
  ##
  ## Only a published SHA-256 and size shared by all candidates show they are one file.
  if candidates.len < 2:
    return candidates
  var sharedDigest = ""
  var sharedSize: int64 = 0
  for i, asset in candidates:
    let digestNode = asset.getOrDefault("digest")
    let sizeNode = asset.getOrDefault("size")
    if digestNode == nil or digestNode.kind != JString or
        sizeNode == nil or sizeNode.kind != JInt:
      return candidates
    let digest = digestNode.getStr.toLowerAscii
    let size = sizeNode.getBiggestInt
    if not digest.startsWith("sha256:") or not isHex64(digest[7 .. ^1]) or size <= 0:
      return candidates
    if i == 0:
      sharedDigest = digest
      sharedSize = size
    elif digest != sharedDigest or size != sharedSize:
      return candidates
  var best = candidates[0]
  var bestName = best["name"].getStr
  var bestLen = bestName.runeLen
  for i in 1 ..< candidates.len:
    let name = candidates[i]["name"].getStr
    let nlen = name.runeLen
    if nlen < bestLen or (nlen == bestLen and name < bestName):
      best = candidates[i]
      bestName = name
      bestLen = nlen
  @[best]

proc selectAsset*(app: App, assets: openArray[JsonNode], version, arch: string): JsonNode =
  ## Selects the single matching AppImage asset for `arch`, or raises `ValueError` /
  ## `BuildChoiceRequired`.
  var labelled: seq[JsonNode]
  var unlabelled: seq[JsonNode]
  for asset in assets:
    if asset == nil or asset.kind != JObject:
      continue
    let nameNode = asset.getOrDefault("name")
    if nameNode == nil or nameNode.kind != JString:
      continue
    let name = nameNode.getStr
    # The same rule as the library's ownership check, so a bare ".AppImage" is skipped.
    if posixSuffix(name).toLowerAscii != ".appimage":
      continue
    if not nameFits(name) or hasInvalidNameChars(name):
      raise newException(ValueError, "The release has an invalid AppImage filename.")
    let architectures = matchedArchitectures(name)
    if architectures.len == 1 and architectures[0] == arch:
      labelled.add asset
    elif architectures.len == 0:
      unlabelled.add asset
  var candidates = if labelled.len > 0: labelled else: unlabelled
  if candidates.len == 0:
    raise newException(NoAppImageError,
      "No supported " & arch & " AppImage filename was found in this release.")
  if app.buildVariant.len > 0:
    var variants = newSeq[tuple[plain, kept: string]](candidates.len)
    for i, asset in candidates:
      let name = asset["name"].getStr
      variants[i] = (
        plain: assetVariant(name, version),
        kept: assetVariant(name, version, keepTimestamp = true),
      )
    var selected: seq[JsonNode]
    for i, asset in candidates:
      if app.buildVariant == variants[i].plain or app.buildVariant == variants[i].kept:
        selected.add asset
    if selected.len == 0:
      let target = casefold(app.buildVariant)
      for i, asset in candidates:
        if target == casefold(variants[i].plain) or target == casefold(variants[i].kept):
          selected.add asset
    if selected.len == 1:
      return selected[0]
    raise newBuildChoiceRequired(app, candidates, version, arch, missing = selected.len == 0)
  for expected in preferredAssetNames(app, version, arch):
    let expectedFold = casefold(expected)
    var preferred: seq[JsonNode]
    for asset in candidates:
      if casefold(asset["name"].getStr) == expectedFold:
        preferred.add asset
    if preferred.len > 0:
      candidates = preferred
      break
  candidates = oneFile(candidates)
  if candidates.len != 1:
    raise newBuildChoiceRequired(app, candidates, version, arch)
  candidates[0]

# ------------------------------------------------------- release selection

proc newRepositoryMismatch*(repo: string): ref RepositoryMismatch =
  result = newException(RepositoryMismatch,
    "The release's AppImage URL does not match its repository.")
  result.repo = repo

func downloadRepository*(url: string): Option[string] =
  ## Extracts `owner/repo` from a GitHub release download URL prefix, else none.
  const prefix = "https://github.com/"
  const suffix = "/releases/download/"
  if not url.startsWith(prefix): return none(string)
  let rest = url[prefix.len .. ^1]
  let slash1 = rest.find('/')
  if slash1 notin 1 .. 39: return none(string)
  let owner = rest[0 ..< slash1]
  if owner[0] notin {'A'..'Z', 'a'..'z', '0'..'9'}: return none(string)
  for c in owner:
    if c notin {'A'..'Z', 'a'..'z', '0'..'9', '-'}: return none(string)
  let afterOwner = rest[slash1 + 1 .. ^1]
  let slash2 = afterOwner.find('/')
  if slash2 notin 1 .. 100: return none(string)
  let repoName = afterOwner[0 ..< slash2]
  for c in repoName:
    if c notin {'A'..'Z', 'a'..'z', '0'..'9', '_', '.', '-'}: return none(string)
  if not afterOwner.continuesWith(suffix, slash2): return none(string)
  some(owner & "/" & repoName)

proc confirmedMove*(client: GitHubClient, app: App,
                    mismatch: ref RepositoryMismatch): ref ValueError =
  ## A `RepositoryMoved` when GitHub redirects this repository to the files' one,
  ## else the original mismatch: files from an unrelated repository are never accepted.
  let target = client.movedTo(app.repo)
  if target.len > 0 and casefold(target) == casefold(mismatch.repo):
    return newRepositoryMoved(app.repo, target)
  mismatch

proc releaseNotes*(value: string): string =
  ## Returns the release description, bounded to `MaxNotes` characters.
  if value.len <= MaxNotes:
    return value
  var count = 0
  var i = 0
  while i < value.len and count < MaxNotes:
    i += runeLenAt(value, i)
    inc count
  value[0 ..< i]

proc releaseNotes*(value: JsonNode): string =
  ## Returns the release description from JSON, bounded; non-strings are ignored.
  if value != nil and value.kind == JString: releaseNotes(value.getStr) else: ""

proc publishedDate*(value: string): string =
  ## Returns the YYYY-MM-DD date of an ISO timestamp, or "" when invalid.
  if value.len < 10 or value.len > 43: return ""
  if value[4] != '-' or value[7] != '-': return ""
  for idx in [0, 1, 2, 3, 5, 6, 8, 9]:
    if not isDigit(value[idx]): return ""
  if value.len > 10:
    if value[10] notin {'T', ' '}: return ""
    let tail = value[11 .. ^1]
    if tail.len > 32: return ""
    for c in tail:
      if c notin {'A'..'Z', 'a'..'z', '0'..'9', '_', ':', '.', '+', '-'}:
        return ""
  let
    year = parseInt(value[0 .. 3])
    month = parseInt(value[5 .. 6])
    day = parseInt(value[8 .. 9])
  if year notin 1 .. 9999 or month notin 1 .. 12:
    return ""
  if day notin 1 .. getDaysInMonth(Month(month), year):
    return ""
  value[0 .. 9]

proc publishedDate*(value: JsonNode): string =
  ## Returns the YYYY-MM-DD date of a JSON ISO timestamp, or "" when invalid.
  if value != nil and value.kind == JString: publishedDate(value.getStr) else: ""

proc selectRelease*(app: App, data: JsonNode, arch: string): Release =
  ## Validates a GitHub release object and picks its AppImage for `arch`.
  if data == nil or data.kind != JObject or isTruthy(data.getOrDefault("draft")):
    raise newException(ValueError, "No published release is available.")
  var prerelease = false
  if data.hasKey("prerelease"):
    let p = data["prerelease"]
    if p.kind != JBool:
      raise newException(ValueError, "GitHub returned invalid release flags.")
    prerelease = p.getBool
  var isLatest = not prerelease
  if data.hasKey("is_latest"):
    let l = data["is_latest"]
    if l.kind != JBool:
      raise newException(ValueError, "GitHub returned invalid release flags.")
    isLatest = l.getBool
  if prerelease and not app.includePrereleases:
    raise newException(ValueError,
      "Only previews are available. Set Release channel to Preview to use them.")
  let tagNode = data.getOrDefault("tag_name")
  let version = releaseVersion(tagNode)
  if version.isNone:
    raise newException(ValueError,
      "This release's version tag is unsupported; expected e.g. v1.2.3 or studio-v0.6.0.")
  let tag = tagNode.getStr
  let assetsNode = data.getOrDefault("assets")
  if assetsNode == nil or assetsNode.kind != JArray:
    raise newException(ValueError, "This release has no downloadable files.")
  let asset = selectAsset(app, assetsNode.elems, version.get, arch)
  let name = asset["name"].getStr
  let urlNode = asset.getOrDefault("browser_download_url")
  let prefix = "https://github.com/" & app.repo & "/releases/download/"
  let urlStr = if urlNode != nil and urlNode.kind == JString: urlNode.getStr else: ""
  if urlNode == nil or urlNode.kind != JString or
      not urlStr.toLowerAscii.startsWith(prefix.toLowerAscii) or
      unquoteBytes(urlStr[prefix.len .. ^1]) != tag & "/" & name or
      hasUrlQueryOrFragment(urlStr) or
      hasWhitespace(urlStr):
    if urlNode != nil and urlNode.kind == JString:
      let other = downloadRepository(urlStr)
      if other.isSome and casefold(other.get) != casefold(app.repo):
        raise newRepositoryMismatch(other.get)
    raise newException(ValueError, "The release's AppImage URL does not match its repository.")
  let sizeNode = asset.getOrDefault("size")
  if sizeNode == nil or sizeNode.kind != JInt:
    raise newException(ValueError, "The AppImage has an invalid download size.")
  let size = sizeNode.getBiggestInt
  if size <= 0 or size > MaxDownload:
    raise newException(ValueError, "The AppImage has an invalid download size.")
  let digestNode = asset.getOrDefault("digest")
  var sha =
    if digestNode != nil and digestNode.kind == JString and
        digestNode.getStr.startsWith("sha256:"):
      digestNode.getStr[7 .. ^1]
    else:
      ""
  if not isHex64(sha):
    sha = ""
  Release(
    version: version.get,
    name: name,
    url: urlStr,
    size: size,
    sha256: sha.toLowerAscii,
    prerelease: prerelease,
    isLatest: isLatest and not prerelease,
    notes: releaseNotes(data.getOrDefault("body")),
    published: publishedDate(data.getOrDefault("published_at")),
  )

# --------------------------------------------------------------- checksums

proc checksums*(text: string): Table[string, string] =
  ## Parses a SHA256SUMS.txt manifest (`digest  name`, leading `*` stripped).
  ## Raises `ValueError` on conflicting digests for the same filename.
  for line in text.splitLines:
    var i = 0
    while i < line.len and line[i] in Whitespace:
      inc i
    let hashStart = i
    while i < line.len and line[i] notin Whitespace:
      inc i
    let hashEnd = i
    while i < line.len and line[i] in Whitespace:
      inc i
    if i >= line.len:
      continue
    let hashPart = line[hashStart ..< hashEnd]
    if not isHex64(hashPart):
      continue
    var nameStart = i
    while nameStart < line.len and line[nameStart] == '*':
      inc nameStart
    let name = line[nameStart .. ^1]
    let digest = hashPart.toLowerAscii
    if name in result and result[name] != digest:
      raise newException(ValueError, "The release publishes conflicting SHA-256 checksums.")
    result[name] = digest

proc withChecksum*(client: GitHubClient, app: App, tag: string,
                   release: Release, cancel: CancelToken = nil): Release =
  ## Ensures `release.sha256` is populated, falling back to `SHA256SUMS.txt`.
  if release.sha256.len > 0:
    return release
  let url = "https://github.com/" & app.repo & "/releases/download/" &
    quoteComponent(tag) & "/SHA256SUMS.txt"
  checkCancel(cancel)
  var raw: string
  try:
    raw = client.readMetadata(url, cancel)
  except MissingResource:
    raise newException(ValueError,
      "No GitHub SHA-256 digest or SHA256SUMS.txt is available for this AppImage.")
  if validateUtf8(raw) != -1:
    raise newException(ValueError, "SHA256SUMS.txt is not valid UTF-8.")
  let manifest = if raw.startsWith("\xEF\xBB\xBF"): raw[3 .. ^1] else: raw
  let table = checksums(manifest)
  if release.name notin table:
    raise newException(ValueError, "No published SHA-256 checksum was found for this AppImage.")
  result = release
  result.sha256 = table[release.name]

# ---------------------------------------------------------------- REST API

proc sameTag(a, b: JsonNode): bool =
  let ta = a.getOrDefault("tag_name")
  let tb = b.getOrDefault("tag_name")
  if ta == nil and tb == nil: true
  elif ta == nil or tb == nil: false
  else: ta == tb

proc orderedReleases*(entries: openArray[JsonNode], includePrereleases: bool): seq[JsonNode] =
  ## Eligible releases with recognised version tags, newest first by `versionKey`,
  ## deduplicated by `tag_name` (keeping an `is_latest` entry when both exist).
  var published: seq[JsonNode]
  for entry in entries:
    if entry != nil and entry.kind == JObject and not isTruthy(entry.getOrDefault("draft")):
      published.add entry
  var eligible: seq[JsonNode]
  for entry in published:
    if includePrereleases or not isTruthy(entry.getOrDefault("prerelease")):
      eligible.add entry
  if eligible.len == 0:
    for entry in published:
      if isTruthy(entry.getOrDefault("prerelease")):
        raise newException(ValueError,
          "Only previews are available. Set Release channel to Preview to use them.")
  var recognised: seq[JsonNode]
  for entry in eligible:
    if releaseVersion(entry.getOrDefault("tag_name")).isSome:
      var existing = -1
      for i, kept in recognised:
        if sameTag(kept, entry):
          existing = i
          break
      if existing < 0:
        recognised.add entry
      elif isTruthy(entry.getOrDefault("is_latest")) and
          not isTruthy(recognised[existing].getOrDefault("is_latest")):
        recognised[existing] = entry
  if recognised.len == 0:
    if eligible.len > 0:
      var hasAppImage = false
      for entry in eligible:
        let assetsNode = entry.getOrDefault("assets")
        if assetsNode != nil and assetsNode.kind == JArray:
          for asset in assetsNode.elems:
            if asset != nil and asset.kind == JObject:
              let nameNode = asset.getOrDefault("name")
              if nameNode != nil and nameNode.kind == JString and
                  nameNode.getStr.toLowerAscii.endsWith(".appimage"):
                hasAppImage = true
                break
        if hasAppImage: break
      let found = if hasAppImage: "An AppImage was found" else: "Published releases were found"
      raise newException(ValueError, found & ", but no release has a supported version tag.")
    raise newException(ValueError, "No published release with a supported version was found.")
  result = recognised
  result.sort(proc (a, b: JsonNode): int =
    cmp(versionKey(releaseVersion(b["tag_name"]).get),
        versionKey(releaseVersion(a["tag_name"]).get)))

proc newestRelease*(entries: openArray[JsonNode], includePrereleases: bool): JsonNode =
  ## Picks the newest eligible release entry by `versionKey`.
  orderedReleases(entries, includePrereleases)[0]

proc rememberedListingSize*(repo: string): int =
  ## The release listing page size currently remembered for `repo`.
  let key = casefold(repo)
  {.cast(gcsafe).}:
    withLock listingLock:
      result = listingSizes.getOrDefault(key, ListingPageSizes[0])

proc setListingSize(repo: string, size: int) =
  let key = casefold(repo)
  {.cast(gcsafe).}:
    withLock listingLock:
      listingSizes[key] = size

proc clearListingSizes*() =
  ## Clears remembered per-repository release listing page sizes.
  {.cast(gcsafe).}:
    withLock listingLock:
      listingSizes.clear()

proc releaseListing*(client: GitHubClient, repo, prefix: string,
                     cancel: CancelToken = nil): JsonNode =
  ## The newest releases in one request, asking for fewer when a page is too large.
  let known = rememberedListingSize(repo)
  var sizes: seq[int]
  for size in ListingPageSizes:
    if size <= known:
      sizes.add size
  for idx, size in sizes:
    checkCancel(cancel)
    var body: string
    try:
      body = client.readMetadata(prefix & "?per_page=" & $size & "&page=1", cancel)
    except MetadataTooLarge:
      if idx < sizes.high:
        continue
      raise
    setListingSize(repo, size)
    try:
      return parseJson(body)
    except JsonParsingError:
      raise newException(ValueError, "GitHub returned an invalid release listing.")
  newJArray()

proc apiEntries*(client: GitHubClient, app: App, cancel: CancelToken = nil): seq[JsonNode] =
  ## Fetches candidate release entries from GitHub's REST API, tagging `is_latest`.
  checkCancel(cancel)
  let prefix = "https://api.github.com/repos/" & app.repo & "/releases"
  var stable: JsonNode = nil
  try:
    let body = client.readMetadata(prefix & "/latest", cancel)
    try:
      stable = parseJson(body)
    except JsonParsingError:
      raise newException(ValueError, "GitHub returned invalid release metadata.")
  except MissingResource:
    stable = nil
  if stable != nil and stable.kind != JObject:
    raise newException(ValueError, "GitHub returned invalid release metadata.")
  if not app.includePrereleases and stable != nil:
    var entry = stable.copy()
    entry["is_latest"] = %true
    return @[entry]
  let items = releaseListing(client, app.repo, prefix, cancel)
  if items == nil or items.kind != JArray:
    raise newException(ValueError, "GitHub returned an invalid release listing.")
  for item in items.elems:
    if item != nil and item.kind == JObject:
      var entry = item.copy()
      let isLatest = stable != nil and stable.len > 0 and sameTag(item, stable)
      entry["is_latest"] = %isLatest
      result.add entry
  if stable != nil:
    var entry = stable.copy()
    entry["is_latest"] = %true
    result.add entry

proc apiRelease*(client: GitHubClient, app: App, cancel: CancelToken = nil,
                 arch = ""): Release =
  ## Fetches, selects and checksum-verifies the newest eligible release from the REST API,
  ## falling back to an earlier release when the newest has no matching AppImage.
  let targetArch = if arch.len > 0: arch else: architecture()
  let initial = apiEntries(client, app, cancel)
  var ordered = orderedReleases(initial, app.includePrereleases)
  var fetchedListing = app.includePrereleases or initial.len != 1
  var firstMissing: ref NoAppImageError = nil
  var idx = 0
  while idx < ordered.len:
    let data = ordered[idx]
    inc idx
    try:
      let release =
        try:
          selectRelease(app, data, targetArch)
        except RepositoryMismatch as mismatch:
          raise confirmedMove(client, app, mismatch)
      return withChecksum(client, app, data["tag_name"].getStr, release, cancel)
    except NoAppImageError as missing:
      if firstMissing == nil:
        firstMissing = missing
      if not fetchedListing:
        fetchedListing = true
        let prefix = "https://api.github.com/repos/" & app.repo & "/releases"
        let items = releaseListing(client, app.repo, prefix, cancel)
        if items != nil and items.kind == JArray:
          var listing: seq[JsonNode]
          for item in items.elems:
            if item != nil and item.kind == JObject and not sameTag(item, data):
              var entry = item.copy()
              entry["is_latest"] = %false
              listing.add entry
          if listing.len > 0:
            try:
              ordered = orderedReleases(listing, app.includePrereleases)
              idx = 0
            except ValueError:
              discard
  if firstMissing != nil:
    raise firstMissing
  raise newException(ValueError, "No published release with a supported version was found.")
