## The registry (`library.json`) and ownership of the folders it points into. Part of
## `install/library`.

import std/[importutils, json, options, os, posix, sets, strutils, tables]
import ../core/[catalog, storage]
import ./[librarycore, libraryprefs, records]

when defined(appgliderTesting):
  import std/locks  # only the parse counter takes the memory lock here

privateAccess(LibraryState)

type
  Orphan* = object
    ## A library entry for an application this catalog does not currently know.
    appId*, path*, version*: string

  PreviousCopy* = object
    path*, version*: string
    prerelease*: bool
    size*: int64

# library.json as this thread last parsed it. A `JsonNode` is counted without atomics, so
# each thread keeps its own and the shared `LibraryState` never holds one.
var
  parsedEntries {.threadvar.}: tuple[path: string, stamp: FileStamp, data: JsonNode]
  parsedCleanupRegistered {.threadvar.}: bool

# --- the registry ------------------------------------------------------------------------

proc libraryPath(lib: Library): string = lib.dataDir / "library.json"

proc forgetParsedEntries() {.gcsafe, raises: [].} =
  parsedEntries = (path: "", stamp: FileStamp(), data: JsonNode(nil))

proc keepParsedEntries(path: string, stamp: FileStamp, data: JsonNode) =
  if not parsedCleanupRegistered:
    parsedCleanupRegistered = true
    onThreadDestruction(forgetParsedEntries)  # workers are short-lived
  parsedEntries = (path: path, stamp: stamp, data: data)

when defined(appgliderTesting):
  proc libraryParses*(lib: Library): int =
    ## How many times library.json was parsed (it is read again only when it changes).
    withLock lib.memLock: result = lib.parses

proc sharedEntries*(lib: Library): JsonNode =
  ## `entries` without the copy: the node kept for this thread, which must not be changed.
  let path = lib.libraryPath
  if not exists(path):
    # A file written in its place later may get the same inode, size and (on coarse
    # clocks) time, so nothing of the old one may be kept.
    if parsedEntries.path == path: forgetParsedEntries()
    return newJObject()
  let stamp = fileStamp(path)  # taken before reading, so a later write is noticed
  if stamp.ok and parsedEntries.data != nil and parsedEntries.path == path and
      parsedEntries.stamp == stamp:
    return parsedEntries.data
  try:
    if getFileSize(path) > 1024 * 1024:
      raise newException(ValueError, "The library file is too large.")
    when defined(appgliderTesting):
      withLock lib.memLock: inc lib.parses
    result = parseJson(readFile(path))
    if result.kind != JObject:
      raise newException(ValueError, "Invalid library records.")
  except OSError, IOError, ValueError:
    raise newException(ValueError,
      "Cannot read " & path & ". The file was preserved: " & getCurrentExceptionMsg())
  if stamp.ok: keepParsedEntries(path, stamp, result)

proc entries*(lib: Library): JsonNode =
  ## `library.json` as saved; raises `ValueError` naming the file when it cannot be used.
  ## The answer is the caller's own copy.
  lib.sharedEntries.copy()

proc orphanEntries(lib: Library): seq[(string, JsonNode)] =
  var known = initHashSet[string]()
  for app in lib.apps: known.incl app.id
  let data = lib.sharedEntries
  for appId, item in data:
    if appId notin known and item.kind == JObject: result.add (appId, item)

proc orphans*(lib: Library): seq[Orphan] =
  ## Entries for apps the catalog does not know; they are kept until discarded.
  func clip(text: string, limit: int): string =
    if text.len <= limit: text else: text[0 ..< limit]
  for (appId, item) in lib.orphanEntries:
    let location = item.getOrDefault("path")
    let version = item.getOrDefault("version")
    result.add Orphan(
      appId: appId,
      path: if location == nil: "" else: clip(if location.kind == JString: location.getStr
                                               else: $location, 512),
      version: if version == nil or version.kind == JNull: ""
               else: clip(if version.kind == JString: version.getStr else: $version, 128))

proc records*(lib: Library): OrderedTable[string, Installed] =
  ## The installations of the apps the catalog knows. A damaged file is never rewritten:
  ## `ValueError` says it was preserved.
  let path = lib.libraryPath
  let data = lib.sharedEntries
  result = initOrderedTable[string, Installed]()
  try:
    var known = initHashSet[string]()
    for app in lib.apps: known.incl app.id
    for appId, item in data:
      if item.kind != JObject: raise newException(ValueError, "Invalid library entry.")
      if appId notin known: continue  # kept in the file by saveRecords until discarded
      result[appId] = fromJson(item)
  except OSError, IOError, ValueError:
    raise newException(ValueError,
      "Cannot read " & path & ". The file was preserved: " & getCurrentExceptionMsg())

proc saveRecords*(lib: Library, records: OrderedTable[string, Installed],
                  drop: HashSet[string] = initHashSet[string]()) =
  ## Writes the registry atomically, keeping entries of unknown apps. Extension point.
  lib.inject("save", lib.libraryPath)
  var saved = newJObject()
  for (appId, item) in lib.orphanEntries:
    if appId notin drop: saved[appId] = item
  for appId, item in records: saved[appId] = item.toJson
  atomicJson(lib.libraryPath, saved)
  forgetParsedEntries()

proc discardOrphans*(lib: Library, appIds: HashSet[string]) =
  ## Forgets the listed unrecognised entries; their files on disk are never touched.
  libLocked(lib):
    lib.saveRecords(lib.records, appIds)

proc scan*(lib: Library, records: OrderedTable[string, Installed]
          ): OrderedTable[string, Installed] =
  ## The records of installations AppGlider made whose file is there.
  result = initOrderedTable[string, Installed]()
  for appId, item in records:
    if item.managed and isFile(item.path): result[appId] = item

proc scan*(lib: Library): OrderedTable[string, Installed] = lib.scan(lib.records)

proc missing*(lib: Library, records: OrderedTable[string, Installed]
             ): OrderedTable[string, Installed] =
  ## Installations AppGlider made whose AppImage was since moved or deleted.
  result = initOrderedTable[string, Installed]()
  for appId, item in records:
    if item.managed and not isFile(item.path): result[appId] = item

proc missing*(lib: Library): OrderedTable[string, Installed] = lib.missing(lib.records)

proc previousCopy*(installed: Option[Installed]): Option[PreviousCopy] =
  ## Describes the kept previous copy, or none when there is none or it is not a file.
  if installed.isNone or installed.get.previous.len == 0: return none(PreviousCopy)
  let item = installed.get
  var info: Stat
  if stat(item.previous.cstring, info) != 0 or not S_ISREG(info.st_mode):
    return none(PreviousCopy)
  some(PreviousCopy(
    path: item.previous,
    version: if item.previousVersion.isSome: item.previousVersion.get
             else: nameOf(parentDir(item.previous)),
    prerelease: item.previousPrerelease, size: int64(info.st_size)))

# --- ownership ---------------------------------------------------------------------------

proc marker*(app: App): string =
  ## The text of the `.appglider` ownership marker. Extension point.
  ## An app added from a file has an id of its own, so its marker never names a repository.
  ## Linking the app then leaves the marker alone, and a link cut short cannot cost AppGlider
  ## the ownership of the files.
  "AppGlider\n" & app.id & "\n" & (if isManualId(app.id): "" else: app.repo) & "\n"

proc hasMarker*(root: string, app: App): bool =
  ## Whether `root` carries this app's ownership marker. Extension point.
  try: readFile(root / MarkerFile) == marker(app)
  except IOError, OSError: false

proc owned*(lib: Library, app: App, path: string): string =
  ## The app's folder when AppGlider owns `path`; raises `ValueError` otherwise.
  ## Extension point.
  let folder = parentDir(path)
  let root = parentDir(folder)
  if nameOf(root) != app.id or isLink(root) or isLink(folder) or isLink(path) or
      not validVersionFolder(nameOf(folder)) or suffixOf(nameOf(path)).toLowerAscii != ".appimage" or
      not hasMarker(root, app):
    raise newException(ValueError, "This path is not owned by AppGlider; it was left untouched.")
  root

proc appFolder*(lib: Library, app: App): string =
  ## The app's own folder, only when AppGlider made it; "" otherwise.
  let root = lib.appsDir / app.id
  if isLink(root) or not isDir(root) or not hasMarker(root, app): "" else: root
