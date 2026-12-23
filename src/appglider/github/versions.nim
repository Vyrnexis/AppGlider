## Release tag parsing, version ordering and architecture names.
## Cancellation lives in `core/cancel` and is re-exported here.

import std/[json, options, strutils]
import ../core/[cancel, catalog]

export cancel

const
  VersionPattern* = r"[0-9]+(?:\.[0-9]+){1,3}(?:-[A-Za-z0-9.-]+)?(?:\+[A-Za-z0-9.-]+)?"
    ## The version syntax as a regular expression, for code that scans text.
  Undated* = 99_999_999
    ## Sort date of a prerelease whose suffix carries no date.

proc isDigit(c: char): bool {.inline.} = c in '0'..'9'

proc isTagChar(c: char): bool {.inline.} =
  c in {'A'..'Z', 'a'..'z', '0'..'9', '.', '-'}

proc skipDigits(s: string, i: int): int =
  ## The index after the run of ASCII digits starting at `i`.
  result = i
  while result < s.len and s[result].isDigit: inc result

const UnknownVersion* = "0.0"
  ## Stands for a version AppGlider could not read: older than any release, so an update is
  ## offered. Shown as "unknown". Folders of such files are named `0.0+<digest>`.

proc isUnknownVersion*(version: string): bool =
  ## Whether a recorded version only says that the real one could not be read.
  version.len == 0 or version == UnknownVersion or version.startsWith(UnknownVersion & "+")

proc isVersion*(s: string): bool =
  ## Whole-string match of `VersionPattern`.
  var i = skipDigits(s, 0)
  if i == 0: return false
  var groups = 0
  while groups < 3 and i < s.len and s[i] == '.':
    let j = skipDigits(s, i + 1)
    if j == i + 1: break
    i = j
    inc groups
  if groups == 0: return false
  for lead in ['-', '+']:
    if i < s.len and s[i] == lead:
      var j = i + 1
      while j < s.len and s[j].isTagChar: inc j
      if j == i + 1: return false
      i = j
  i == s.len

proc isPrefix(s: string): bool =
  ## `[A-Za-z][A-Za-z0-9_-]*`, the project name in front of a tag's version.
  if s.len == 0 or s[0] notin {'A'..'Z', 'a'..'z'}: return false
  for c in s:
    if c notin {'A'..'Z', 'a'..'z', '0'..'9', '_', '-'}: return false
  true

proc architectureFor*(machine: string): string =
  ## The canonical name for a machine name such as "amd64" or "arm64".
  ## Raises `ValueError` for any other machine.
  case machine.toLowerAscii
  of "amd64", "x86_64": "x86_64"
  of "arm64", "aarch64": "aarch64"
  else:
    raise newException(ValueError,
      "AppImage downloads are not supported on " & machine.toLowerAscii & " yet.")

proc architecture*(): string =
  ## The CPU this program was built for, as "x86_64" or "aarch64".
  architectureFor(hostCPU)

proc archOrDefault*(arch: string): string =
  if arch.len > 0: arch else: architecture()

proc stems*(appId, assetStem: string): seq[string] =
  ## File name stems that an app's release files may start with.
  let stem = if assetStem.len > 0: assetStem else: appId
  case appId
  of "pdfcraft": return @[stem, "printcraft"]
  of "solidcraft": return @[stem, "solvecraft"]
  else: discard
  # A moved repository keeps its first id, whose name its files often still use.
  var first = ""
  if appId.startsWith("github-"):
    let at = appId.find("__")
    if at >= 0: first = appId[at + 2 .. ^1]
  if first.len > 0 and first != stem: @[stem, first] else: @[stem]

proc stems*(app: App): seq[string] =
  ## File name stems that an app's release files may start with.
  stems(app.id, app.assetStem)

proc releaseVersion*(tag: string): Option[string] =
  ## Extracts a comparable version without changing the tag used in GitHub URLs.
  if tag.len > 128: return none(string)
  if isVersion(tag): return some(tag)
  # Optional "v" or "V" before the version.
  proc withV(rest: string): Option[string] =
    if isVersion(rest): return some(rest)
    if rest.len > 0 and rest[0] in {'v', 'V'} and isVersion(rest[1 .. ^1]):
      return some(rest[1 .. ^1])
    none(string)
  result = withV(tag)
  if result.isSome: return
  for i in 1 ..< tag.len:
    if tag[i] in {'-', '_', '/'} and isPrefix(tag[0 ..< i]):
      result = withV(tag[i + 1 .. ^1])
      if result.isSome: return

proc releaseVersion*(tag: JsonNode): Option[string] =
  ## As above for a JSON value; anything but a string has no version.
  if tag != nil and tag.kind == JString: releaseVersion(tag.getStr)
  else: none(string)

proc asciiDigits*(text: string): bool =
  ## True for a non-empty string of ASCII digits only.
  if text.len == 0: return false
  for c in text:
    if not c.isDigit: return false
  true

proc prereleaseDate*(parts: openArray[string]): int =
  ## The first YYYYMMDD part of a prerelease suffix, or 0 when it has none.
  for part in parts:
    if part.len == 8 and asciiDigits(part):
      let
        year = parseInt(part[0 .. 3])
        month = parseInt(part[4 .. 5])
        day = parseInt(part[6 .. 7])
      if year in 1970 .. 2199 and month in 1 .. 12 and day in 1 .. 31:
        return parseInt(part)
  0

type
  Identifier* = object
    ## One dot-separated part of a prerelease suffix. Numbers (`isText` false)
    ## sort before text; `number` is kept as digits with no leading zeros.
    isText*: bool
    number*: string
    text*: string

  VersionKey* = object
    ## Sort key for a version. Compares like the Python tuple
    ## (major, minor, patch, build, stable, date, identifiers).
    major*, minor*, patch*, build*: string  ## digits with no leading zeros
    stable*: int      ## 1 for a release, 0 for a prerelease
    date*: int
    identifiers*: seq[Identifier]

proc normalDigits(s: string): string =
  ## Strips leading zeros; numbers have no size limit, as in Python.
  var i = 0
  while i < s.len - 1 and s[i] == '0': inc i
  if s.len == 0: "0" else: s[i .. ^1]

proc cmpNumbers(a, b: string): int =
  ## Compares two normalised digit strings by value.
  if a.len != b.len: cmp(a.len, b.len) else: cmp(a, b)

proc cmp*(a, b: Identifier): int =
  result = cmp(a.isText, b.isText)
  if result != 0: return
  result = if a.isText: cmp(a.text, b.text) else: cmpNumbers(a.number, b.number)

proc cmp*(a, b: VersionKey): int =
  for (x, y) in [(a.major, b.major), (a.minor, b.minor), (a.patch, b.patch),
                 (a.build, b.build)]:
    result = cmpNumbers(x, y)
    if result != 0: return
  result = cmp(a.stable, b.stable)
  if result != 0: return
  result = cmp(a.date, b.date)
  if result != 0: return
  # Lists compare element by element; the shorter of two equal prefixes is less.
  for i in 0 ..< min(a.identifiers.len, b.identifiers.len):
    result = cmp(a.identifiers[i], b.identifiers[i])
    if result != 0: return
  result = cmp(a.identifiers.len, b.identifiers.len)

proc `<`*(a, b: VersionKey): bool = cmp(a, b) < 0
proc `<=`*(a, b: VersionKey): bool = cmp(a, b) <= 0
proc `==`*(a, b: VersionKey): bool = cmp(a, b) == 0

proc unknownKey(): VersionKey =
  ## The key of a string that is not a version: all zeros, no identifiers.
  VersionKey(major: "0", minor: "0", patch: "0", build: "0")

proc versionKey*(version: string): VersionKey =
  ## Orders versions; prereleases of one version by date when their tags carry one.
  ##
  ## Labels sort by name (alpha < beta < rc), so a project renaming its test builds,
  ## such as "preview" to "nightly", would otherwise make every newer build look
  ## older. Undated prereleases such as "rc.1" come after dated builds of the same
  ## version: a project that publishes nightlies and then a release candidate means
  ## the candidate to win.
  ##
  ## A string that is not a version gets the all-zero key.
  let s = version
  var nums: array[4, string]
  var i = skipDigits(s, 0)
  if i == 0 or i >= s.len or s[i] != '.': return unknownKey()
  nums[0] = s[0 ..< i]
  var j = skipDigits(s, i + 1)
  if j == i + 1: return unknownKey()
  nums[1] = s[i + 1 ..< j]
  i = j
  for k in 2 .. 3:
    if i < s.len and s[i] == '.':
      j = skipDigits(s, i + 1)
      if j == i + 1: break
      nums[k] = s[i + 1 ..< j]
      i = j
  var suffix = ""
  if i < s.len and s[i] == '-':
    j = i + 1
    while j < s.len and s[j] != '+': inc j
    if j == i + 1: return unknownKey()
    suffix = s[i + 1 ..< j]
    i = j
  if i < s.len:
    # Only a "+" build part may follow, and "." in the pattern skips newlines.
    if s[i] != '+' or '\n' in s[i + 1 .. ^1]: return unknownKey()
  var parts: seq[string]
  for part in suffix.split('.'):
    if part.len > 0: parts.add part
  result = VersionKey(
    major: normalDigits(nums[0]), minor: normalDigits(nums[1]),
    patch: normalDigits(if nums[2].len > 0: nums[2] else: "0"),
    build: normalDigits(if nums[3].len > 0: nums[3] else: "0"),
    stable: ord(suffix.len == 0))
  let date = prereleaseDate(parts)
  result.date = if date != 0: date else: Undated
  for part in parts:
    if asciiDigits(part):
      result.identifiers.add Identifier(number: normalDigits(part))
    else:
      result.identifiers.add Identifier(isText: true, number: "0", text: part)
