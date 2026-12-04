## The catalog (`repositories.json`) and the per-app preference files beside it. Part of
## `install/library`.

import std/[importutils, json, locks, os, tables]
import ../core/[catalog, storage]
import ./[launchoptions, librarycore]

privateAccess(LibraryState)

# --- the catalog and its preferences -----------------------------------------------------

proc apps*(lib: Library): seq[App] =
  ## The library's apps with their preferences. The answer is kept until a file changes;
  ## a corrupt file raises `ValueError` every time.
  let paths = [lib.dataDir / "repositories.json", lib.dataDir / "release-preferences.json",
               lib.dataDir / "build-preferences.json", lib.dataDir / "update-holds.json"]
  var stamps: seq[FileStamp]
  for path in paths: stamps.add fileStamp(path)
  withLock lib.memLock:
    if lib.catalogLoaded and lib.catalogStamps == stamps: return lib.catalogApps
  # Failures raise before anything is stored, so a corrupt file is reported every time.
  let loaded = loadApps(paths[0], paths[1], paths[2], paths[3])
  withLock lib.memLock:
    lib.catalogStamps = stamps
    lib.catalogApps = loaded
    lib.catalogLoaded = true
  loaded

proc inCatalog*(lib: Library, appId: string): bool =
  for app in lib.apps:
    if app.id == appId: return true

proc readObject(path: string): JsonNode =
  ## The preference file as saved (so key order stays), or an empty object.
  if fileExists(path): parseJson(readFile(path)) else: newJObject()

proc savePreference(lib: Library, file: string, check: proc (path: string) {.closure.},
                    appId: string, value: JsonNode, set: bool) =
  ## Keeps one app's choice in a preference file; a false or empty one is the default.
  let path = lib.dataDir / file
  check(path)  # a corrupt file raises "preserved" and is left alone
  var preferences = readObject(path)
  if set: preferences[appId] = value
  elif preferences.hasKey(appId): preferences.delete(appId)
  if preferences.len > 0 or exists(path):
    lib.inject("preference", path)
    atomicJson(path, preferences)

proc saveBuildVariant*(lib: Library, appId, variant: string) =
  ## Writes the build preference without taking the lock (extension point).
  if not validBuildVariant(variant):
    raise newException(ValueError, "Invalid AppImage build preference.")
  lib.savePreference("build-preferences.json",
                     proc (path: string) = discard loadBuildPreferences(path), appId,
                     %variant, variant.len > 0)

proc saveReleasePreference*(lib: Library, appId: string, included: bool) =
  lib.savePreference("release-preferences.json",
                     proc (path: string) = discard loadReleasePreferences(path), appId,
                     %included, included)

proc saveUpdateHold*(lib: Library, appId: string, held: bool) =
  lib.savePreference("update-holds.json",
                     proc (path: string) = discard loadUpdateHolds(path), appId, %held, held)

proc notInCatalog*(): ref ValueError =
  newException(ValueError, "This application is not in the catalog.")

proc setBuildVariant*(lib: Library, appId, variant: string) =
  libLocked(lib):
    if not lib.inCatalog(appId): raise notInCatalog()
    lib.saveBuildVariant(appId, variant)

proc setReleasePreference*(lib: Library, appId: string, included: bool) =
  libLocked(lib):
    if not lib.inCatalog(appId): raise notInCatalog()
    lib.saveReleasePreference(appId, included)

proc launchOptions*(lib: Library, appId: string): LaunchOptions =
  loadLaunchOptions(lib.dataDir / "launch-options.json").getOrDefault(appId)

proc saveLaunchOptions*(lib: Library, appId: string, options: LaunchOptions) =
  setLaunchOptions(lib.dataDir / "launch-options.json", appId, options)

proc saveRepositories*(lib: Library, apps: openArray[App]) =
  ## Writes the custom app list. Extension point.
  saveApps(lib.dataDir / "repositories.json", apps)
