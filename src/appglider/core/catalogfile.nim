## Plain-text TOML catalogs: read, validate and write lists of GitHub repositories.

import std/[algorithm, options, os, sequtils, strutils, tables, unicode]
import ./[catalog, toml]

const
  ExampleCatalog* = currentSourcePath().parentDir.parentDir / "assets" / "catalogs" /
    "artcraft.toml"  ## path of the bundled example catalog (for tests and tools)
  ExampleCatalogText* = staticRead("../assets/catalogs/artcraft.toml")
  Format* = 1
  MaxBytes* = 256 * 1024
  MaxName = 128
  RawHost = "raw.githubusercontent.com"
  FileLinkHint =
    "Link to the catalog file itself, such as github.com/owner/repo/blob/main/apps.toml."
  TopKeys = ["format", "name", "app"]
  AppKeys = ["repo", "name", "description", "stable_only", "build"]

type
  CatalogError* = object of ValueError
    ## The file as a whole cannot be used; nothing from it should be imported.

  CatalogEntry* = object
    repo*, name*: string
    description*: string
    stableOnly*: bool
    build*: string

  ParsedCatalog* = object
    name*: string
    entries*: seq[CatalogEntry]
    skipped*: seq[string]  ## entries left out, each with the reason
    ignored*: seq[string]  ## unknown keys

func initEntry*(repo, name: string, description = "", stableOnly = true,
                build = ""): CatalogEntry =
  CatalogEntry(repo: repo, name: name, description: description,
               stableOnly: stableOnly, build: build)

proc fileError(message: string): ref CatalogError =
  newException(CatalogError, message)

func printable(text: string): string =
  ## Text from the file with control characters (terminal escapes, line breaks) shown as ?.
  for r in text.runes:
    let cp = int(r)
    if cp < 32 or cp in 127 ..< 160: result.add '?' else: result.add $r

func plain(value: string, limit: int): bool =
  value.len > 0 and value.runeLen <= limit and not hasControl(value)

# ------------------------------------------------------------- addresses

func validUtf8*(text: string): bool =
  ## Strict UTF-8: no overlong forms, surrogates or values above U+10FFFF.
  var i = 0
  while i < text.len:
    let b = ord(text[i])
    var extra = 0
    var minimum = 0
    var cp = 0
    if b < 0x80:
      inc i
      continue
    elif b in 0xC2 .. 0xDF: (extra = 1; minimum = 0x80; cp = b and 0x1F)
    elif b in 0xE0 .. 0xEF: (extra = 2; minimum = 0x800; cp = b and 0x0F)
    elif b in 0xF0 .. 0xF4: (extra = 3; minimum = 0x10000; cp = b and 0x07)
    else: return false
    if i + extra > text.high: return false
    for k in 1 .. extra:
      let c = ord(text[i + k])
      if (c and 0xC0) != 0x80: return false
      cp = (cp shl 6) or (c and 0x3F)
    if cp < minimum or cp > 0x10FFFF or cp in 0xD800 .. 0xDFFF: return false
    i += extra + 1
  true

func lossyUtf8(bytes: string): string =
  ## Valid UTF-8 from arbitrary bytes, each bad byte becoming U+FFFD.
  if validUtf8(bytes): return bytes
  var i = 0
  while i < bytes.len:
    var n = 1
    let b = ord(bytes[i])
    if b >= 0xC2:
      let want = if b < 0xE0: 2 elif b < 0xF0: 3 else: 4
      if i + want <= bytes.len and validUtf8(bytes[i ..< i + want]): n = want
    if n == 1 and b >= 0x80: result.add "\xEF\xBF\xBD" else: result.add bytes[i ..< i + n]
    i += n

func unquote(text: string): string =
  ## Percent-decodes, like `urllib.parse.unquote`.
  var raw = ""
  var i = 0
  while i < text.len:
    if text[i] == '%' and i + 2 < text.len and text[i + 1] in HexDigits and
        text[i + 2] in HexDigits:
      raw.add char(parseHexInt(text[i + 1 .. i + 2]))
      i += 3
    else:
      raw.add text[i]
      inc i
  lossyUtf8(raw)

func quote(text: string): string =
  ## Percent-encodes everything but letters, digits and `_.-~`.
  for c in text:
    if c in {'A' .. 'Z', 'a' .. 'z', '0' .. '9', '_', '.', '-', '~'}: result.add c
    else: result.add '%' & toHex(ord(c), 2)

proc catalogAddress*(text: string): string =
  ## The raw.githubusercontent.com address of a catalog file linked on GitHub.
  ## Takes a file's page on github.com (`/blob/` or `/raw/`) or its raw address,
  ## with or without the scheme. Nothing is fetched; a query or fragment is dropped.
  ## Raises `ValueError` with a sentence for the user.
  var value = pyStrip(text)
  if value.len == 0:
    raise newException(ValueError, "Enter the address of a catalog file on GitHub.")
  if hasControl(value):
    raise newException(ValueError, "The address contains control characters.")
  let lowered = value.toLowerAscii
  if lowered.startsWith(GithubHostsSlash[0]) or lowered.startsWith(GithubHostsSlash[1]) or
      lowered.startsWith(RawHost & "/"):
    value = "https://" & value
  let parsed = urlSplit(value)
  let host = parsed.netloc.toLowerAscii
  if parsed.scheme notin ["http", "https"] or
      host notin ["github.com", "www.github.com", RawHost]:
    raise newException(ValueError,
      "Use a link to a file on github.com or raw.githubusercontent.com. " & FileLinkHint)
  let parts = parsed.path.split('/')[1 .. ^1]
  if parts.len < 2 or not validRepo(parts[0] & "/" & parts[1]):
    raise newException(ValueError,
      "The address does not name a GitHub repository. " & FileLinkHint)
  var rest = parts[2 .. ^1]
  if host != RawHost:
    if rest.len < 3 or rest[0] notin ["blob", "raw"]:
      raise newException(ValueError, FileLinkHint)
    rest = rest[1 .. ^1]
  if rest.len < 2:
    raise newException(ValueError, FileLinkHint)
  let decoded = rest.mapIt(unquote(it))
  for i in 0 ..< rest.len:
    let text = decoded[i]
    if rest[i].len == 0 or text in [".", ".."] or hasControl(text) or '/' in text or
        '\\' in text:
      raise newException(ValueError, "The address is invalid.")
  # Browsers show spaces and accented letters decoded; send them encoded.
  "https://" & RawHost & "/" & parts[0] & "/" & parts[1] & "/" & decoded.mapIt(quote(it)).join("/")

# ---------------------------------------------------------------- parsing

proc toEntry(number: int, table: TomlValue, seen: var seq[string]):
    tuple[entry: Option[CatalogEntry], problem: string] =
  var label = "app " & $number
  if table.kind != tkTable:
    return (none(CatalogEntry), label & ": expected a table")
  let repoValue = table.get("repo")
  if repoValue == nil or repoValue.kind != tkString:
    return (none(CatalogEntry), label & ": repo is required and must be text")
  let repo = repoValue.str
  label &= " (" & runeSubStr(repo, 0, min(80, repo.runeLen)) & ")"
  let nameValue = table.get("name")
  let descriptionValue = table.get("description")
  let stableValue = table.get("stable_only")
  let buildValue = table.get("build")
  if nameValue != nil and nameValue.kind != tkString:
    return (none(CatalogEntry), label & ": name must be text")
  var description = ""
  if descriptionValue != nil:
    if descriptionValue.kind != tkString or
        (descriptionValue.str.len > 0 and not plain(descriptionValue.str, MaxDescription)):
      return (none(CatalogEntry), label & ": description must be plain text of at most " &
              $MaxDescription & " characters")
    description = descriptionValue.str
  var stableOnly = true
  if stableValue != nil:
    if stableValue.kind != tkBool:
      return (none(CatalogEntry), label & ": stable_only must be true or false")
    stableOnly = stableValue.flag
  var build = ""
  if buildValue != nil:
    if buildValue.kind != tkString:
      return (none(CatalogEntry), label & ": build must be text")
    build = buildValue.str
  var app: App
  try:
    app = customApp(repo, (if nameValue != nil: some(nameValue.str) else: none(string)),
                    not stableOnly, build, description)
  except ValueError:
    return (none(CatalogEntry), label & ": " & getCurrentExceptionMsg())
  if app.repo.toLowerAscii in seen:
    return (none(CatalogEntry), label & ": listed more than once")
  seen.add app.repo.toLowerAscii
  (some(initEntry(app.repo, app.name, description, stableOnly, build)), "")

proc parse*(data: string): ParsedCatalog =
  ## Validates a catalog. File-level problems raise `CatalogError`; bad entries are
  ## skipped and reported.
  if data.len > MaxBytes:
    raise fileError("The catalog is larger than 256 KiB.")
  if not validUtf8(data):
    raise fileError("The catalog is not valid UTF-8 text.")
  var document: TomlValue
  try:
    document = parseToml(data)
  except TomlError:
    raise fileError("The catalog is not valid TOML: " & getCurrentExceptionMsg())
  let version = document.get("format")
  if version == nil or version.kind != tkInt:
    raise fileError("The catalog needs a format number, such as: format = 1")
  if version.num != Format:
    raise fileError(
      if version.num < Format:
        "This catalog uses format " & $version.num & "; this AppGlider reads format " &
          $Format & "."
      else:
        "This catalog uses format " & $version.num & ", which needs a newer AppGlider.")
  let titleValue = document.get("name")
  if titleValue != nil:
    if titleValue.kind != tkString or
        (titleValue.str.len > 0 and not plain(titleValue.str, MaxName)):
      raise fileError("The catalog name must be plain text of at most 128 characters.")
    result.name = titleValue.str
  let appValue = document.get("app")
  var tables: seq[TomlValue]
  if appValue != nil:
    if appValue.kind != tkArray:
      raise fileError("Entries must be written as [[app]] tables.")
    tables = appValue.items
  if tables.len > MaxApps:
    raise fileError("The catalog lists more than " & $MaxApps & " apps.")
  var topIgnored: seq[string]
  for key in document.fields.keys:
    if key notin TopKeys: topIgnored.add printable(key)
  topIgnored.sort()
  result.ignored = topIgnored
  var seen: seq[string]
  for i, table in tables:
    let number = i + 1
    if table.kind == tkTable:
      var unknown: seq[string]
      for key in table.fields.keys:
        if key notin AppKeys: unknown.add key
      unknown.sort()
      for key in unknown: result.ignored.add "app " & $number & ": " & printable(key)
    let (entry, problem) = toEntry(number, table, seen)
    if entry.isSome: result.entries.add entry.get
    else: result.skipped.add printable(problem)

proc read*(path: string): ParsedCatalog =
  ## Reads a catalog file without loading more than the size limit.
  var raw = ""
  try:
    if dirExists(path): raise newException(IOError, "Is a directory")
    var source: File
    if not open(source, path, fmRead):
      raise newException(IOError, osErrorMsg(osLastError()))
    try:
      raw = newString(MaxBytes + 1)
      raw.setLen(source.readBuffer(addr raw[0], MaxBytes + 1))
    finally:
      close(source)
  except IOError, OSError:
    raise fileError("Cannot read " & path & ": " & getCurrentExceptionMsg())
  parse(raw)

# ---------------------------------------------------------------- writing

func quoted(value: string): string =
  result = "\""
  for c in value:
    case c
    of '\\': result.add "\\\\"
    of '"': result.add "\\\""
    of '\b': result.add "\\b"
    of '\t': result.add "\\t"
    of '\n': result.add "\\n"
    of '\f': result.add "\\f"
    of '\r': result.add "\\r"
    else:
      if c < ' ' or c == '\x7f': result.add "\\u" & toHex(ord(c), 4)
      else: result.add c
  result.add '"'

proc render*(entries: openArray[CatalogEntry], name = ""): string =
  ## Writes a catalog that `parse` reads back unchanged.
  var lines = @[
    "# AppGlider catalog: a list of GitHub repositories whose AppImages AppGlider can manage.",
    "# Edit it with any text editor. Importing adds these entries; nothing is installed.",
    "format = " & $Format]
  if name.len > 0: lines.add "name = " & quoted(name)
  let sorted = entries.sortedByIt((it.name.toLower, it.repo))
  for entry in sorted:
    lines.add ""
    lines.add "[[app]]"
    lines.add "repo = " & quoted(entry.repo)
    lines.add "name = " & quoted(entry.name)
    if entry.description.len > 0: lines.add "description = " & quoted(entry.description)
    lines.add "stable_only = " & (if entry.stableOnly: "true" else: "false")
    if entry.build.len > 0: lines.add "build = " & quoted(entry.build)
  lines.join("\n") & "\n"

func entryFor*(app: App): CatalogEntry =
  ## Describes a library app as a catalog entry.
  initEntry(app.repo, app.name,
            if app.description == defaultDescription(app.repo): "" else: app.description,
            not app.includePrereleases, app.buildVariant)
