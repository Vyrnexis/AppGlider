## Shared fixtures for the library tests: the example catalog as apps, a library whose every
## folder is under a temporary root, fake AppImages and releases served by the fake GitHub.
## Nothing here touches the real HOME, menu entries or library.

import std/[json, monotimes, options, os, strutils, tempfiles, times]
import nimcrypto/[hash, sha2, utils]
import appglider/core/[catalog, catalogfile]
import appglider/github/[assets, http, versions]
import appglider/install/[desktopentry, library, records]
import ./fakegithub

proc appimageBytes*(extra = "test payload"): string =
  ## Enough of a type 2 AppImage for `checkAppImage`: ELF64 header, `AI\x02` and the CPU.
  var head = newString(20)
  for i, c in "\x7fELF\x02\x01": head[i] = c
  head[8] = 'A'; head[9] = 'I'; head[10] = '\x02'
  head[18] = if architecture() == "x86_64": '\x3e' else: '\xb7'
  head & extra

proc sha256Hex*(data: string): string =
  var ctx: sha256
  ctx.init()
  if data.len > 0: ctx.update(data)
  toHex(ctx.finish().data, true).toLowerAscii

proc releaseNamed*(app: App, version, name, data: string, prerelease = false): Release =
  initRelease(version, name,
              "https://github.com/" & app.repo & "/releases/download/v" & version & "/" & name,
              int64(data.len), sha256Hex(data), prerelease)

proc releaseFor*(app: App, version, data: string, prerelease = false): Release =
  ## The release of `version` with the file `data`, named like a real one.
  releaseNamed(app, version, app.id & "-" & version & "-linux-" & architecture() & ".AppImage",
               data, prerelease)

proc serve*(fake: FakeGitHub, release: Release, data: string, delayMs = 0) =
  ## Makes the fake GitHub answer a download of `release` with `data`.
  let key = release.url["https://".len .. ^1]
  fake.route(key, reply(200, data, delayMs = delayMs))

proc releaseJson*(release: Release, prerelease = false): JsonNode =
  ## The API's form of a release with one AppImage.
  %*{"tag_name": "v" & release.version, "prerelease": prerelease,
     "assets": [{"name": release.name, "browser_download_url": release.url,
                 "size": release.size, "digest": "sha256:" & release.sha256}]}

proc routeLatest*(fake: FakeGitHub, target: App, release: Release) =
  ## Makes `releases/latest` of the app's repository answer with `release`.
  fake.route("api.github.com/repos/" & target.repo & "/releases/latest",
             reply(200, $releaseJson(release)))

proc starterEntries*(): seq[CatalogEntry] =
  ## The example catalog's entries for the apps with an established id, in `KnownIds` order.
  let parsed = catalogfile.read(ExampleCatalog)
  for (repo, _) in KnownIds:
    for entry in parsed.entries:
      if entry.repo == repo: result.add entry

proc starterApps*(): seq[App] =
  for entry in starterEntries():
    result.add customApp(entry.repo, entry.name, not entry.stableOnly, entry.build,
                         entry.description)

let
  starter* = starterApps()
  app* = starter[0]  ## PhotoCraft, the app most tests install

proc makeTestLibrary*(root: string, dataDir = "", appsDir = "", desktopDir = ""): Library =
  ## An empty library whose every folder is under `root`, so no test reads or writes the real
  ## ~/.local/share/applications, ~/.config/autostart or /usr/share/applications.
  result = newLibrary(if dataDir.len > 0: dataDir else: root / "data",
                      if appsDir.len > 0: appsDir else: root / "apps",
                      if desktopDir.len > 0: desktopDir else: root / "desktop",
                      root / "autostart")
  result.systemDataDirs = @[]
  result.defaultIcon = root / "appglider-icon.png"
  createDir(root)
  writeFile(result.defaultIcon, "\x89PNG\r\n\x1a\nAppGlider default icon")
  result.taskbarIcon = "taskbar icon bytes"
  result.runningImage = proc (): string = ""
  # The AppImage runtime is never started: the fake AppImages have no menu details.
  result.extract = proc (path: string, app: App,
                         environment: seq[(string, string)]): Option[Groups] = none(Groups)

proc stock*(lib: Library): Library =
  ## Fills a fresh library with the example apps, as importing the starter catalog does.
  lib.systemDataDirs = @[]  # never read the real /usr/share
  discard lib.importCatalog(starterEntries())
  lib

proc reopen*(lib: Library): Library =
  ## A second library over the same folders, as a restart would open it.
  result = newLibrary(lib.dataDir, lib.appsDir, lib.desktopDir, lib.autostartDir)
  result.systemDataDirs = lib.systemDataDirs
  result.defaultIcon = lib.defaultIcon
  result.taskbarIcon = lib.taskbarIcon
  result.runningImage = lib.runningImage
  result.extract = lib.extract
  result.useClient(lib.client)

proc noProgress*(message: string, received, total: int64) {.gcsafe.} = discard

type
  LibEnv* = ref object
    ## A stocked library over a temporary root, wired to the fake GitHub.
    root*, external*: string
    lib*: Library
    client*: GitHubClient
    fake*: FakeGitHub
    extra*: seq[Library]

proc newLibEnv*(fake: FakeGitHub, stocked = true): LibEnv =
  fake.clearRoutes()
  let root = createTempDir("appglider-library-", "")
  result = LibEnv(root: root, external: root / "external", fake: fake)
  createDir(result.external)
  result.lib = makeTestLibrary(root)
  if stocked: discard stock(result.lib)
  result.client = fake.newTestClient(root / "client")
  result.lib.useClient(result.client)

proc reopened*(e: LibEnv): Library =
  ## A library over the same folders, freed with the environment.
  result = reopen(e.lib)
  e.extra.add result

proc close*(e: LibEnv) =
  for other in e.extra: free(other)
  free(e.lib)
  free(e.client)
  removeDir(e.root)

proc install*(e: LibEnv, version: string, extra = "", target = app): Installed =
  ## Installs `version` of PhotoCraft (or `target`) from the fake GitHub.
  let data = appimageBytes(if extra.len > 0: extra else: version)
  let release = releaseFor(target, version, data)
  e.fake.serve(release, data)
  e.lib.install(target, release, nil, noProgress)

proc same*(a, b: Installed): bool =
  ## Equal in every field the library keeps (not the raw JSON).
  (a.path, a.version, a.managed, a.previous, a.prerelease, a.previousPrerelease,
   a.previousVersion, a.retired) ==
    (b.path, b.version, b.managed, b.previous, b.prerelease, b.previousPrerelease,
     b.previousVersion, b.retired)

proc reported*(channel: var Channel[string], seconds = 0.0): string =
  ## What a worker thread of a test sent next, waiting up to `seconds`; "" if nothing came.
  let deadline = getMonoTime() + initDuration(nanoseconds = int64(seconds * 1e9))
  while true:
    let (available, text) = channel.tryRecv()
    if available: return text
    if getMonoTime() >= deadline: return ""
    sleep(5)

proc write*(path, text: string) =
  createDir(parentDir(path))
  writeFile(path, text)

proc listed*(folder, glob: string): seq[string] =
  ## The names in `folder` starting with `glob` (a prefix, as in `.download-`).
  if dirExists(folder):
    for _, path in walkDir(folder, relative = true):
      if path.startsWith(glob): result.add path

proc script*(dir, name, body: string): string =
  result = dir / name
  writeFile(result, "#!/bin/sh\n" & body)
  setFilePermissions(result, {fpUserRead, fpUserWrite, fpUserExec})

proc failWith*(lib: Library, event, message: string, only = "") =
  ## Makes the step `event` fail with an `OSError` (for a path containing `only`, if given).
  lib.testHook = proc (name, path: string) =
    if name == event and (only.len == 0 or only in path): raise newException(OSError, message)

template raisesWith*(exc: typedesc, part: string, body: untyped) =
  ## Runs `body` and checks it raises `exc` with `part` in its message.
  var raised = false
  try:
    body
  except exc as err:
    raised = true
    check part in err.msg
  check raised
