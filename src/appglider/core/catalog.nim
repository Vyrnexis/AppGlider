## Validated, locally saved GitHub repositories: the `App` record, repository
## addresses, ids, and the JSON files that keep custom apps and preferences.

import std/[json, options, os, sequtils, strutils, sysrand, tables, unicode]
import ./storage

const
  MaxDescription* = 200
  MaxApps* = 100  ## repositories in one list: the saved custom list or a catalog file
  OwnRepo* = "Vyrnexis/AppGlider"
  OwnRepoNote* =
    "AppGlider updates itself and keeps its own menu entry, so it is not added to the library."
  ManualDescription* = "Added from a file"
  GithubHostsSlash* = ["github.com/", "www.github.com/"]
  MaxJsonBytes = 1024 * 1024

type
  App* = object
    id*, name*, description*, repo*: string
    assetStem*: string
    includePrereleases*: bool
    buildVariant*: string
    holdUpdates*: bool
    file*: string  ## the AppImage a manual app was added from; empty for a repository app

  UrlParts* = object
    scheme*, netloc*, path*: string

const
  # Repositories with bundled icons, keeping the id their installs have always used.
  KnownIds* = {
    "storytold/photocraft": "photocraft",
    "storytold/vectorcraft": "vectorcraft",
    "storytold/filmcraft": "filmcraft",
    "storytold/lightcraft": "lightcraft",
    "storytold/pdfcraft": "pdfcraft",
    "storytold/effectcraft": "effectcraft",
    "storytold/designcraft": "designcraft",
    "storytold/figcraft": "figcraft",
    "storytold/wordcraft": "wordcraft",
    "storytold/soundcraft": "soundcraft",
    "storytold/deckcraft": "deckcraft",
    "storytold/cadcraft": "cadcraft",
    "storytold/gridcraft": "gridcraft",
    "tangency-labs/solidcraft": "solidcraft",
  }

func manual*(app: App): bool =
  ## Added from a file on this computer: no repository, so it is never checked.
  app.file.len > 0

func sourceUrl*(app: App): string =
  if app.manual: "" else: "https://github.com/" & app.repo

func hasControl*(text: string): bool =
  ## Whether the text holds an ASCII control character (or DEL).
  for c in text:
    if c < ' ' or c == '\x7f': return true

const PySpaces = block:
  var spaces: seq[Rune]
  for cp in [0x09, 0x0a, 0x0b, 0x0c, 0x0d, 0x1c, 0x1d, 0x1e, 0x1f, 0x20, 0x85, 0xa0,
             0x1680, 0x2000, 0x2001, 0x2002, 0x2003, 0x2004, 0x2005, 0x2006, 0x2007,
             0x2008, 0x2009, 0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000]:
    spaces.add Rune(cp)
  spaces

proc pyStrip*(text: string): string =
  ## Strips white space the way Python's `str.strip` does.
  strip(text, runes = PySpaces)

func isOwnRepo*(repo: string): bool =
  ## Whether a repository address is AppGlider's own, ignoring case.
  repo.toLowerAscii == OwnRepo.toLowerAscii

func defaultDescription*(repo: string): string = "AppImage from " & repo

func validDescription*(value: string): bool =
  value.len > 0 and value.runeLen <= MaxDescription and not hasControl(value)

func knownId(repo: string): string =
  for (r, id) in KnownIds:
    if r == repo: return id

func isIdChar(c: char): bool = c in {'a' .. 'z', '0' .. '9', '_', '.', '-'}

func validRepo*(value: string): bool =
  ## An owner/name GitHub allows; "." and ".." match the pattern but are never names.
  let parts = value.split('/')
  if parts.len != 2: return false
  let (owner, slug) = (parts[0], parts[1])
  if owner.len notin 1 .. 39 or owner[0] notin {'A' .. 'Z', 'a' .. 'z', '0' .. '9'}:
    return false
  for c in owner:
    if c notin {'A' .. 'Z', 'a' .. 'z', '0' .. '9', '-'}: return false
  if slug.len notin 1 .. 100 or slug in [".", ".."]: return false
  for c in slug:
    if c notin {'A' .. 'Z', 'a' .. 'z', '0' .. '9', '_', '.', '-'}: return false
  true

func validBuildVariant*(value: string): bool =
  value.len == 0 or (
    value.runeLen <= 768 and value.toLowerAscii.endsWith(".appimage") and
    not hasControl(value) and '/' notin value and '\\' notin value)

func validAppId*(value: string): bool =
  ## An id AppGlider could have given an app: a bundled one or github-owner__name.
  for (_, id) in KnownIds:
    if id == value: return true
  const prefix = "github-"
  if not value.startsWith(prefix): return false
  var i = prefix.len
  let ownerStart = i
  while i < value.len and value[i] in {'a' .. 'z', '0' .. '9', '-'}: inc i
  let ownerLen = i - ownerStart
  if ownerLen notin 1 .. 39 or value[ownerStart] == '-': return false
  if not value[i .. ^1].startsWith("__"): return false
  let slug = value[i + 2 .. ^1]
  if slug.len notin 1 .. 100 or slug in [".", ".."]: return false
  slug.allIt(isIdChar(it))

func titleCase(text: string): string =
  ## Python's `str.title()` for ASCII text.
  var previousLetter = false
  for c in text:
    if c in {'a' .. 'z', 'A' .. 'Z'}:
      result.add (if previousLetter: c.toLowerAscii else: c.toUpperAscii)
      previousLetter = true
    else:
      result.add c
      previousLetter = false

func urlSplit*(url: string): UrlParts =
  ## Splits a web address into scheme, host part and path, like `urllib.parse.urlsplit`.
  ## The query and fragment are dropped.
  var rest = url
  let colon = rest.find(':')
  if colon > 0 and rest[0] in {'a' .. 'z', 'A' .. 'Z'} and
      rest[0 ..< colon].allIt(it in {'a' .. 'z', 'A' .. 'Z', '0' .. '9', '+', '-', '.'}):
    result.scheme = rest[0 ..< colon].toLowerAscii
    rest = rest[colon + 1 .. ^1]
  if rest.startsWith("//"):
    var stop = rest.len
    for i in 2 ..< rest.len:
      if rest[i] in {'/', '?', '#'}:
        stop = i
        break
    result.netloc = rest[2 ..< stop]
    rest = rest[stop .. ^1]
  for mark in ['#', '?']:
    let at = rest.find(mark)
    if at >= 0: rest = rest[0 ..< at]
  result.path = rest

proc customApp*(repository: string, name: Option[string], includePrereleases = false,
                buildVariant = "", description = "", appId = none(string)): App =
  ## An app for a GitHub repository. `appId` keeps the id of a repository that moved.
  ## Raises `ValueError` with a sentence for the user when something is invalid.
  if not validBuildVariant(buildVariant):
    raise newException(ValueError, "Invalid AppImage build preference.")
  var value = pyStrip(repository)
  if hasControl(value):
    raise newException(ValueError, "The repository address contains control characters.")
  # Addresses as people copy them: without https://, with www., http:// or a page of the
  # repository such as /releases. Only owner/repository is kept; nothing is fetched.
  let lowered = value.toLowerAscii
  if lowered.startsWith(GithubHostsSlash[0]) or lowered.startsWith(GithubHostsSlash[1]):
    value = "https://" & value
  if "://" in value:
    let parsed = urlSplit(value)
    if parsed.scheme notin ["http", "https"] or
        parsed.netloc.toLowerAscii notin ["github.com", "www.github.com"]:
      raise newException(ValueError,
        "Use a public GitHub repository address, such as github.com/owner/app.")
    let parts = parsed.path.split('/')[1 .. ^1]
    if "." in parts or ".." in parts:
      raise newException(ValueError, "The repository address is invalid.")
    value = parts[0 ..< min(2, parts.len)].join("/")
  if value.endsWith(".git"): value.setLen(value.len - 4)
  if not validRepo(value):
    raise newException(ValueError,
      "Enter a GitHub repository URL or owner/repository, without extra paths.")
  let parts = value.toLowerAscii.split('/')
  let (owner, slug) = (parts[0], parts[1])
  let title =
    if name.isSome: pyStrip(name.get)
    else: titleCase(slug.replace("-", " ").replace("_", " "))
  if title.len == 0 or title.runeLen > 128 or hasControl(title):
    raise newException(ValueError,
      "Use an application name of 1–128 characters, without control characters.")
  if description.len > 0 and not validDescription(description):
    raise newException(ValueError, "Use a description of up to 200 plain characters.")
  if appId.isSome and not validAppId(appId.get):
    raise newException(ValueError, "Invalid application id.")
  let repo = owner & "/" & slug
  let id =
    if appId.isSome: appId.get
    elif knownId(repo).len > 0: knownId(repo)
    else: "github-" & owner & "__" & slug
  App(id: id, name: title,
      description: if description.len > 0: description else: defaultDescription(repo),
      repo: repo, assetStem: slug, includePrereleases: includePrereleases,
      buildVariant: buildVariant)

proc customApp*(repository: string, name: string, includePrereleases = false,
                buildVariant = "", description = "", appId = none(string)): App =
  customApp(repository, some(name), includePrereleases, buildVariant, description, appId)

proc customApp*(repository: string): App =
  customApp(repository, none(string))

func nameFits*(name: string): bool =
  ## Whether a file name is within Linux's NAME_MAX, which counts bytes.
  name.len <= 255

func validFileName*(value: string): bool =
  ## A plain AppImage file name: no folders, no control characters.
  nameFits(value) and value.runeLen > 9 and value.toLowerAscii.endsWith(".appimage") and
    not value.startsWith(".") and not hasControl(value) and '/' notin value and
    '\\' notin value

func isManualId*(value: string): bool =
  ## Whether `value` matches `file-<12 lowercase hex digits>`.
  value.len == 17 and value.startsWith("file-") and
    value[5 .. ^1].allIt(it in {'0' .. '9', 'a' .. 'f'})

proc manualApp*(name, file: string, appId = none(string)): App =
  ## An app added from a file. Its id is `file-` and 12 random hex digits.
  ## Repository ids are bundled names or start with `github-`, so the two can never meet.
  let title = pyStrip(name)
  if title.len == 0 or title.runeLen > 128 or hasControl(title):
    raise newException(ValueError,
      "Use an application name of 1–128 characters, without control characters.")
  if not validFileName(file):
    raise newException(ValueError, "Choose a file whose name ends in .AppImage.")
  let id =
    if appId.isSome:
      if not isManualId(appId.get):
        raise newException(ValueError, "Invalid application id.")
      appId.get
    else:
      var raw = urandom(6)
      var hex = newStringOfCap(12)
      for b in raw:
        hex.add toHex(int(b), 2).toLowerAscii
      "file-" & hex
  App(id: id, name: title, file: file)

proc defaultId*(app: App): string =
  ## The id the app's current repository would get, which differs once it has moved.
  if app.manual: app.id else: customApp(app.repo).id

# ------------------------------------------------------------ saved files

proc readJsonFile(path, label: string): JsonNode =
  ## The parsed file, or `nil` when it does not exist. Problems raise `ValueError`
  ## saying the file was preserved.
  if not fileExists(path): return nil
  try:
    if getFileSize(path) > MaxJsonBytes:
      raise newException(ValueError, "The " & label & " is too large.")
    parseJson(readFile(path))
  except OSError, IOError, JsonParsingError, ValueError:
    raise newException(ValueError,
      "Cannot read " & path & ". The file was preserved: " & getCurrentExceptionMsg())

proc preserved(path, problem: string): ref ValueError =
  newException(ValueError, "Cannot read " & path & ". The file was preserved: " & problem)

proc loadBuildPreferences*(path: string): Table[string, string] =
  ## Build preferences by app id. Raises `ValueError` for a file it cannot use.
  let data = readJsonFile(path, "build preferences file")
  if data == nil: return
  if data.kind != JObject: raise preserved(path, "Invalid build preferences.")
  for key, value in data:
    if key.runeLen > 256 or value.kind != JString or not validBuildVariant(value.getStr):
      raise preserved(path, "Invalid build preferences.")
    result[key] = value.getStr

proc loadFlags(path, label, fileLabel: string): Table[string, bool] =
  let data = readJsonFile(path, fileLabel)
  if data == nil: return
  if data.kind != JObject: raise preserved(path, "Invalid " & label & ".")
  for key, value in data:
    if key.runeLen > 256 or value.kind != JBool:
      raise preserved(path, "Invalid " & label & ".")
    result[key] = value.getBool

proc loadReleasePreferences*(path: string): Table[string, bool] =
  ## Which apps follow pre-releases, by app id.
  loadFlags(path, "release preferences", "release preferences file")

proc loadUpdateHolds*(path: string): Table[string, bool] =
  ## Which apps are held back from updates, by app id.
  loadFlags(path, "update holds", "update holds file")

proc loadManual(item: JsonNode): App =
  let (name, file, id) = (item.getOrDefault("name"), item.getOrDefault("file"),
                          item.getOrDefault("id"))
  if name == nil or name.kind != JString or file == nil or file.kind != JString or
      id == nil or id.kind != JString:
    raise newException(ValueError, "Invalid file entry.")
  let title = pyStrip(name.getStr)
  if title.len == 0 or title.runeLen > 128 or hasControl(title):
    raise newException(ValueError,
      "Use an application name of 1–128 characters, without control characters.")
  if not validFileName(file.getStr):
    raise newException(ValueError, "Choose a file whose name ends in .AppImage.")
  let text = id.getStr
  let hex = text.len == 17 and text.startsWith("file-") and
    text[5 .. ^1].allIt(it in {'0' .. '9', 'a' .. 'f'})
  if not hex: raise newException(ValueError, "Invalid application id.")
  App(id: text, name: title, file: file.getStr)

proc loadAppList(path: string): seq[App] =
  let data = readJsonFile(path, "repository list")
  if data == nil: return
  try:
    if data.kind != JArray or data.len > MaxApps:
      raise newException(ValueError, "Expected a list of up to " & $MaxApps & " repositories.")
    for item in data:
      if item.kind == JObject and item.hasKey("file"):
        let app = loadManual(item)
        if result.anyIt(it.id == app.id):
          raise newException(ValueError, "Duplicate file entry: " & app.file & ".")
        result.add app
        continue
      let repo = if item.kind == JObject: item.getOrDefault("repo") else: nil
      let name = if item.kind == JObject: item.getOrDefault("name") else: nil
      if repo == nil or repo.kind != JString or name == nil or name.kind != JString:
        raise newException(ValueError, "Invalid repository entry.")
      let description = item.getOrDefault("description")
      let id = item.getOrDefault("id")
      if (description != nil and description.kind != JString) or
          (id != nil and id.kind != JString):
        raise newException(ValueError, "Invalid repository entry.")
      let app = customApp(repo.getStr, some(name.getStr),
                          description = (if description != nil: description.getStr else: ""),
                          appId = (if id != nil: some(id.getStr) else: none(string)))
      if result.anyIt((not it.manual and it.repo.toLowerAscii == app.repo.toLowerAscii) or
                      it.id == app.id):
        raise newException(ValueError, "Duplicate repository: " & app.repo & ".")
      result.add app
  except ValueError:
    raise preserved(path, getCurrentExceptionMsg())

proc loadApps*(path: string, preferencesPath = "", buildsPath = "",
               holdsPath = ""): seq[App] =
  ## The saved custom apps with their release, build and hold preferences applied.
  ## A missing file gives an empty list; a bad one raises `ValueError` and is left alone.
  result = loadAppList(path)
  let preferences = if preferencesPath.len > 0: loadReleasePreferences(preferencesPath)
                    else: initTable[string, bool]()
  let builds = if buildsPath.len > 0: loadBuildPreferences(buildsPath)
               else: initTable[string, string]()
  let holds = if holdsPath.len > 0: loadUpdateHolds(holdsPath)
              else: initTable[string, bool]()
  for app in result.mitems:
    app.includePrereleases = preferences.getOrDefault(app.id, false)
    app.buildVariant = builds.getOrDefault(app.id, "")
    app.holdUpdates = holds.getOrDefault(app.id, false)

proc repositoryEntry*(app: App): JsonNode =
  ## The record `repositories.json` keeps for an app.
  if app.manual:
    return %*{"id": app.id, "name": app.name, "file": app.file}
  result = %*{"repo": app.repo, "name": app.name}
  if app.id != defaultId(app): result["id"] = %app.id
  if app.description != defaultDescription(app.repo): result["description"] = %app.description

proc saveApps*(path: string, apps: openArray[App]) =
  ## Writes the custom app list. Raises `ValueError` beyond 100 apps.
  if apps.len > MaxApps:
    raise newException(ValueError,
      "The library supports up to " & $MaxApps & " repositories.")
  var list = newJArray()
  for app in apps: list.add repositoryEntry(app)
  atomicJson(path, list)
