## Library catalog, repository, import, release preference and build preference tests split
## from tlibrary.nim.

import std/[algorithm, json, options, os, posix, sequtils, sets, strutils, tables, unittest]
import appglider/core/[catalog, catalogfile, storage]
import appglider/github/[assets, versions]
import appglider/install/[library, records]
import ./[fakegithub, libfixture]

var fake = startFake()

proc root(installed: Installed): string = parentDir(parentDir(installed.path))

suite "preferences and catalog cache":
  setup:
    let e = newLibEnv(fake)
    let lib = e.lib
  teardown:
    e.close()

  test "an update hold is lazy, round trips and is cleared on uninstall":
    let path = lib.dataDir / "update-holds.json"
    lib.setUpdateHold(app.id, false)
    check not fileExists(path)
    raisesWith(ValueError, "installed by AppGlider"):
      lib.setUpdateHold(app.id, true)  # not installed
    discard e.install("1.0.0")
    lib.setUpdateHold(app.id, true)
    check parseJson(readFile(path)) == %*{app.id: true}
    check lib.apps[0].holdUpdates
    lib.setUpdateHold(app.id, false)
    check not lib.apps[0].holdUpdates
    lib.setUpdateHold(app.id, true)
    discard lib.remove(app)
    check not lib.apps[0].holdUpdates
    check parseJson(readFile(path)) == newJObject()

  test "unmanaged installs cannot be held":
    let location = e.external / "photocraft.AppImage"
    writeFile(location, appimageBytes())
    var records = initOrderedTable[string, Installed]()
    records[app.id] = Installed(path: location, managed: false)
    lib.saveRecords(records)
    raisesWith(ValueError, "installed by AppGlider"):
      lib.setUpdateHold(app.id, true)
    lib.setUpdateHold(app.id, false)

  test "corrupt update holds are preserved and block changes":
    discard e.install("1.0.0")
    let path = lib.dataDir / "update-holds.json"
    for text in ["{broken", """{"x": 1}"""]:
      writeFile(path, text)
      raisesWith(ValueError, "preserved"):
        lib.setUpdateHold(app.id, true)
      raisesWith(ValueError, "preserved"):
        lib.setReleasePreference(app.id, true)
      check readFile(path) == text


  test "the catalog is cached but picks up edits and keeps reporting corruption":
    check lib.apps == lib.apps
    let repositories = lib.dataDir / "repositories.json"
    atomicJson(repositories, %*[{"repo": "owner/example-app", "name": "Example"}])
    check lib.apps[^1].repo == "owner/example-app"
    writeFile(repositories, "{broken")
    for _ in 0 ..< 2:
      raisesWith(ValueError, "Cannot read"):
        discard lib.apps
    atomicJson(repositories, newJArray())
    check lib.apps.len == 0
    atomicJson(repositories, %*[{"repo": app.repo, "name": app.name}])
    check lib.apps[0].repo == app.repo
    lib.setReleasePreference(app.id, true)
    check lib.apps[0].includePrereleases


proc versionRelease(version, name: string, data: string, tag = "", prerelease = false): Release =
  ## A release of PhotoCraft whose download URL uses the tag `tag` (default `v<version>`).
  result = releaseNamed(app, version, name, data, prerelease)
  if tag.len > 0:
    result.url = "https://github.com/" & app.repo & "/releases/download/" & tag & "/" & name

suite "release preferences (test_prereleases)":
  setup:
    let e = newLibEnv(fake)
    let lib = e.lib
  teardown:
    e.close()

  test "installation enforces the preview opt-in":
    let data = appimageBytes()
    let beta = versionRelease("1.3.0-beta.1+build.4", "Vendor-1.3.0-beta.1+build.4-x64.AppImage",
                              data, prerelease = true)
    check beta.version == "1.3.0-beta.1+build.4"
    fake.serve(beta, data)
    raisesWith(ValueError, "Set Release channel to Preview"):
      discard lib.install(app, beta, nil, noProgress)
    check lib.scan().len == 0
    check not dirExists(lib.appsDir)

  test "prefixed short versions install, reopen, update and roll back":
    for version in ["0.6", "0.7"]:
      let data = appimageBytes()
      let release = versionRelease(version, "Vendor-" & version & "-x64.AppImage", data,
                                   "studio-v" & version)
      fake.serve(release, data)
      discard lib.install(app, release, nil, noProgress)
      let again = e.reopened()
      check again.scan()[app.id].version == some(version)
    lib.rollback(app)
    check lib.scan()[app.id].version == some("0.6")

  test "preferences for catalog and custom apps preserve existing files":
    let custom = customApp("owner/tool")
    lib.addRepository(custom)
    let path = lib.dataDir / "repositories.json"
    let contents = readFile(path)
    for item in [app, custom]: lib.setReleasePreference(item.id, true)
    check readFile(path) == contents
    let again = e.reopened()
    var found: Table[string, App]
    for item in again.apps: found[item.id] = item
    check found[app.id].includePrereleases
    check found[custom.id].includePrereleases
    lib.removeRepository(custom.id)
    lib.addRepository(custom)
    check not lib.apps.filterIt(it.id == custom.id)[0].includePrereleases

  test "bad preferences are preserved and rejected":
    let path = lib.dataDir / "release-preferences.json"
    createDir(lib.dataDir)
    let contents = $(%*{app.id: "false"})
    writeFile(path, contents)
    raisesWith(ValueError, "preserved"):
      discard lib.apps
    check readFile(path) == contents

  test "a stable install after a beta, a rollback and no silent downgrade":
    lib.setReleasePreference(app.id, true)
    let current = lib.apps.filterIt(it.id == app.id)[0]
    let data = appimageBytes()
    let beta = versionRelease("1.3.0-beta.1", "Vendor-1.3.0-beta.1-x64.AppImage", data,
                              prerelease = true)
    let stable = versionRelease("1.3.0", "Vendor-1.3.0-x64.AppImage", data)
    fake.serve(beta, data)
    fake.serve(stable, data)
    proc install(release: Release): Installed =
      lib.install(current, release, nil, noProgress)
    check install(beta).prerelease
    check not install(stable).prerelease
    lib.rollback(current)
    check lib.scan()[app.id].prerelease
    discard install(stable)
    let before = readFile(lib.dataDir / "library.json")
    raisesWith(ValueError, "older than"):
      discard install(beta)
    check readFile(lib.dataDir / "library.json") == before

suite "build preferences (test_builds)":
  setup:
    let e = newLibEnv(fake)
    let lib = e.lib
    let bambu = customApp("bambulab/BambuStudio", "Bambu Studio")

    proc bambuPayload(name: string): string = appimageBytes("test payload " & name)
    proc bambuMetadata(version = "02.08.02.61", preview = false): JsonNode =
      var list = newJArray()
      for variant in ["22.04", "24.04"]:
        let name = "BambuStudio_ubuntu" & variant & "-v" & version & "-20260820225108.AppImage"
        list.add %*{"name": name,
                    "browser_download_url": "https://github.com/" & bambu.repo &
                                            "/releases/download/v" & version & "/" & name,
                    "size": bambuPayload(name).len,
                    "digest": "sha256:" & sha256Hex(bambuPayload(name))}
      %*{"tag_name": "v" & version, "prerelease": preview, "is_latest": not preview,
         "assets": list}
    proc chosen(data: JsonNode, index = 1): App =
      result = bambu
      result.buildVariant = assetVariant(data["assets"][index]["name"].getStr,
                                         data["tag_name"].getStr[1 .. ^1])
  teardown:
    e.close()

  test "preferences are additive, persist and reject corruption without data loss":
    check lib.apps == starter
    check not fileExists(lib.dataDir / "build-preferences.json")
    let item = chosen(bambuMetadata())
    lib.addRepository(item)
    let repositoryFile = lib.dataDir / "repositories.json"
    let original = readFile(repositoryFile)
    lib.setReleasePreference(item.id, true)
    let other = chosen(bambuMetadata(), index = 0)
    lib.setBuildVariant(item.id, other.buildVariant)
    let again = e.reopened()
    let actual = again.apps.filterIt(it.id == item.id)[0]
    check actual.includePrereleases
    check actual.buildVariant == other.buildVariant
    check readFile(repositoryFile) == original
    let path = lib.dataDir / "build-preferences.json"
    let before = readFile(path)
    lib.failWith("preference", "disk full")
    raisesWith(OSError, "disk full"):
      lib.setBuildVariant(item.id, item.buildVariant)
    lib.testHook = nil
    check readFile(path) == before
    for invalid in ["../bad.AppImage", "bad\n.AppImage", "not an AppImage"]:
      raisesWith(ValueError, "Invalid AppImage build preference"):
        lib.setBuildVariant(item.id, invalid)
    writeFile(path, $(%*{item.id: false}))
    let broken = readFile(path)
    raisesWith(ValueError, "preserved"):
      discard lib.apps
    check readFile(path) == broken
    writeFile(path, before)
    lib.removeRepository(item.id)
    lib.addRepository(bambu)
    check lib.apps[^1].buildVariant.len == 0

  test "a four-part install, update and rollback keep the right build and records":
    var item = chosen(bambuMetadata())
    item.includePrereleases = true
    lib.addRepository(item)
    let stable = selectRelease(item, bambuMetadata(), "x86_64")
    fake.serve(stable, bambuPayload(stable.name))
    let first = lib.install(item, stable, nil, noProgress)
    let preview = selectRelease(item, bambuMetadata("02.09.00.12", preview = true), "x86_64")
    fake.serve(preview, bambuPayload(preview.name))
    let second = lib.install(item, preview, nil, noProgress)
    check second.prerelease
    check second.previous == first.path
    lib.rollback(item)
    var expected = first
    expected.previous = second.path
    expected.previousPrerelease = true
    check same(lib.scan()[item.id], expected)
    check "ubuntu24.04" in extractFilename(first.path)
    discard lib.remove(item)
    check lib.scan().len == 0


let custom = customApp("https://github.com/emmertex/lightcraft-classic", "LightCraft Classic")

proc customRelease(version: string, payload: string): Release =
  releaseNamed(custom, version, custom.assetStem & "-" & version & "-linux-" & architecture() &
               ".AppImage", payload)

suite "catalog and repositories (test_repositories)":
  setup:
    let e = newLibEnv(fake, stocked = false)
    let lib = e.lib
    proc installCustom(version: string): Installed =
      let payload = appimageBytes(version)
      let release = customRelease(version, payload)
      fake.serve(release, payload)
      lib.install(custom, release, nil, noProgress)
  teardown:
    e.close()

  test "the catalog persists without altering the library":
    check lib.apps.len == 0
    check not dirExists(lib.dataDir)
    lib.addRepository(custom)
    check lib.apps == @[custom]
    let again = e.reopened()
    check again.apps[^1] == custom
    check not fileExists(lib.dataDir / "library.json")
    check starter.len == 14
    lib.removeRepository(custom.id)
    check again.apps.len == 0

  test "known repositories keep their established ids and icons":
    check toHashSet(starter.mapIt(it.id)) == toHashSet(["photocraft", "vectorcraft", "filmcraft",
      "lightcraft", "pdfcraft", "effectcraft", "designcraft", "figcraft", "wordcraft",
      "soundcraft", "deckcraft", "cadcraft", "gridcraft", "solidcraft"])
    lib.bundledIcon = proc (item: App): string =
      let path = e.root / "bundled" / (item.id & ".png")
      if fileExists(path): path else: ""
    for item in starter:
      check customApp(item.repo).id == item.id
      write(e.root / "bundled" / (item.id & ".png"), "\x89PNG\r\n\x1a\nicon")
      check lib.iconPath(item) != lib.defaultIcon
    check customApp("someone/photocraft").id == "github-someone__photocraft"
    check lib.iconPath(customApp("someone/photocraft")) == lib.defaultIcon

  test "duplicates are rejected and every repository can be removed":
    discard stock(lib)
    lib.addRepository(custom)
    for item in [custom, customApp("EMMERTEX/LIGHTCRAFT-CLASSIC", "Other name"),
                 customApp(starter[0].repo)]:
      raisesWith(ValueError, "already"):
        lib.addRepository(item)
    lib.removeRepository(starter[0].id)
    check starter[0].id notin lib.apps.mapIt(it.id)
    raisesWith(ValueError, "not in the library"):
      lib.removeRepository(starter[0].id)
    var escaping = custom
    escaping.id = "../../escape"
    raisesWith(ValueError, "Invalid"):
      lib.addRepository(escaping)

  test "removing or re-adding a repository clears a stale update hold":
    lib.addRepository(custom)
    let holds = lib.dataDir / "update-holds.json"
    writeFile(holds, $(%*{custom.id: true}))
    check lib.apps[^1].holdUpdates
    lib.removeRepository(custom.id)
    check parseJson(readFile(holds)) == newJObject()
    writeFile(holds, $(%*{custom.id: true}))
    lib.addRepository(custom)
    check not lib.apps[^1].holdUpdates

  test "a corrupt catalog is preserved and blocks mutations":
    lib.addRepository(custom)
    let path = lib.dataDir / "repositories.json"
    for content in ["broken JSON", "{}", """[{"repo": "owner/app"}]""",
                    """[{"repo": "../app", "name": "Bad"}]"""]:
      writeFile(path, content)
      raisesWith(ValueError, "preserved"):
        lib.addRepository(custom)
      check readFile(path) == content
    writeFile(path, $(%*[{"repo": custom.repo, "name": custom.name},
                         {"repo": custom.repo, "name": custom.name}]))
    raisesWith(ValueError, "Duplicate"):
      discard loadApps(path)

  test "a failed catalog save keeps the original file":
    lib.addRepository(custom)
    let path = lib.dataDir / "repositories.json"
    let original = readFile(path)
    if geteuid() == 0:
      echo "  [SKIP] running as root, which can write into a read-only folder"
      skip()
    else:
      setFilePermissions(lib.dataDir, {fpUserRead, fpUserExec})  # no new files can be made
      try:
        var raised = false
        try: lib.addRepository(customApp("other/another-app"))
        except OSError as err:
          raised = true
          check err.errorCode == int32(EACCES)
          check osErrorMsg(OSErrorCode(EACCES)) in err.msg
        check raised
      finally:
        setFilePermissions(lib.dataDir, {fpUserRead, fpUserWrite, fpUserExec})
      check readFile(path) == original

  test "a custom install, update, rollback, restart and remove preserve ownership":
    raisesWith(ValueError, "Add this app to your library"):
      discard installCustom("0.9.3")
    lib.addRepository(custom)
    let first = installCustom("0.9.3")
    let second = installCustom("0.9.4")
    check first.path != second.path
    check extractFilename(root(second)) == custom.id
    check fileExists(root(second) / ".appglider")
    raisesWith(ValueError, "Uninstall"):
      lib.removeRepository(custom.id)
    lib.rollback(custom)
    let again = e.reopened()
    check again.scan()[custom.id].path == first.path
    let shortcut = lib.desktopDir / ("appglider-" & custom.id & ".desktop")
    check "Name=LightCraft Classic\n" in readFile(shortcut)
    discard lib.remove(custom)
    lib.removeRepository(custom.id)
    check again.scan().len == 0
    check again.apps.len == 0
    check not fileExists(shortcut)

  test "a record whose file was moved away does not block removal":
    lib.addRepository(custom)
    let installed = installCustom("0.9.4")
    let shortcut = lib.desktopDir / ("appglider-" & custom.id & ".desktop")
    check fileExists(shortcut)
    # AppImageLauncher, for one, moves an AppImage it integrates into ~/Applications.
    let moved = e.root / "Applications" / extractFilename(installed.path)
    createDir(parentDir(moved))
    moveFile(installed.path, moved)
    check lib.scan().len == 0
    lib.removeRepository(custom.id)
    check lib.apps.len == 0
    check parseJson(readFile(lib.dataDir / "library.json")) == newJObject()
    check not fileExists(shortcut)
    check fileExists(moved)
    lib.addRepository(custom)
    check installCustom("0.9.4").path == installed.path

  test "only a missing copy can be forgotten":
    lib.addRepository(custom)
    let installed = installCustom("0.9.4")
    check lib.missing().len == 0
    raisesWith(ValueError, "missing"):
      lib.forgetMissing(custom.id)
    removeFile(installed.path)
    check toSeq(lib.missing().keys) == @[custom.id]
    lib.forgetMissing(custom.id)
    check lib.missing().len == 0
    check custom in lib.apps
    check not fileExists(lib.desktopDir / ("appglider-" & custom.id & ".desktop"))

suite "importing catalogs (test_catalog_import)":
  setup:
    let e = newLibEnv(fake, stocked = false)
    let lib = e.lib
    proc saved(name: string): JsonNode = parseJson(readFile(lib.dataDir / name))
  teardown:
    e.close()

  test "an import adds new entries with their preferences":
    let plan = lib.importCatalog([initEntry("owner/one", "One"),
      initEntry("owner/two", "Two", "Does two things", false, "Two.AppImage")])
    check plan.new.mapIt(it.repo) == @["owner/one", "owner/two"]
    check plan.existing.len == 0
    var byRepo: Table[string, App]
    for item in lib.apps: byRepo[item.repo] = item
    let two = byRepo["owner/two"]
    check (two.name, two.description, two.includePrereleases, two.buildVariant) ==
      ("Two", "Does two things", true, "Two.AppImage")
    check byRepo["owner/one"].description.startsWith("AppImage from ")
    check saved("repositories.json") == %*[{"repo": "owner/one", "name": "One"},
      {"repo": "owner/two", "name": "Two", "description": "Does two things"}]
    check saved("release-preferences.json") == %*{two.id: true}
    check saved("build-preferences.json") == %*{two.id: "Two.AppImage"}

  test "existing apps are left unchanged and reported":
    discard stock(lib)
    let mine = customApp("owner/mine", "My name", true, "Mine.AppImage")
    lib.addRepository(mine)
    let before = lib.apps
    let plan = lib.importCatalog([initEntry("OWNER/Mine", "Renamed", "Other", true, ""),
      initEntry(starter[0].repo, "Different name"), initEntry("owner/fresh", "Fresh"),
      initEntry("owner/fresh", "Fresh again")])
    check plan.new.mapIt(it.repo) == @["owner/fresh"]
    check plan.existing.len == 3  # includes the repeated entry
    let after = lib.apps
    check after[0 ..< before.len] == before
    check after.len == before.len + 1
    check after.filterIt(it.repo == "owner/mine")[0] == mine

  test "nothing new writes nothing":
    discard stock(lib)
    let path = lib.dataDir / "repositories.json"
    let before = readFile(path)
    let plan = lib.importCatalog([initEntry(starter[0].repo, starter[0].name)])
    check plan.new.len == 0
    check plan.existing.len == 1
    check readFile(path) == before

  test "an import respects the library limit without partial writes":
    discard stock(lib)
    let room = 100 - starter.len
    var entries: seq[CatalogEntry]
    for i in 0 .. room: entries.add initEntry("owner/app" & $i, "App " & $i)
    let before = readFile(lib.dataDir / "repositories.json")
    raisesWith(ValueError, "up to 100"):
      discard lib.importCatalog(entries)
    check lib.apps == starter
    check readFile(lib.dataDir / "repositories.json") == before
    discard lib.importCatalog(entries[0 ..< room])
    check lib.apps.len == 100

  test "installs made with the old built-in ids match again after importing":
    discard stock(lib)
    discard e.install("1.0.0")
    removeFile(lib.dataDir / "repositories.json")  # as in a 0.4.0 library
    let fresh = e.reopened()
    check fresh.apps.len == 0
    check fresh.scan().len == 0
    check fresh.orphans().mapIt(it.appId) == @[app.id]
    discard fresh.importCatalog(starterEntries())
    check fresh.orphans().len == 0
    check fresh.scan()[app.id].version == some("1.0.0")

  test "the bundled example catalog imports cleanly":
    let parsed = catalogfile.read(ExampleCatalog)
    check parsed.skipped.len == 0
    check parsed.ignored.len == 0
    let plan = lib.importCatalog(parsed.entries)
    check plan.new.len == 14
    check toHashSet(lib.apps.mapIt(it.id)) == toHashSet(starter.mapIt(it.id))

  test "an invalid entry is refused before anything is written":
    raisesWith(ValueError, "GitHub repository address"):
      discard lib.importCatalog([initEntry("owner/good", "Good"),
                                 initEntry("https://evil.test/a/b", "Bad")])
    check not fileExists(lib.dataDir / "repositories.json")

  test "a description survives a restart and old files still load":
    lib.addRepository(customApp("owner/described", "D", description = "About D"))
    let again = e.reopened()
    check again.apps.filterIt(it.repo == "owner/described")[0].description == "About D"
    writeFile(lib.dataDir / "repositories.json", """[{"repo": "owner/old", "name": "Old"}]""")
    let old = e.reopened()
    check old.apps[^1].description == "AppImage from owner/old"

  test "a bad saved description keeps the file untouched":
    let path = lib.dataDir / "repositories.json"
    createDir(lib.dataDir)
    writeFile(path, """[{"repo": "owner/x", "name": "X", "description": 5}]""")
    let broken = e.reopened()
    raisesWith(ValueError, "file was preserved"):
      discard broken.apps
    check """"description": 5""" in readFile(path)

  test "exporting then importing into an empty library reproduces the catalog":
    discard lib.importCatalog([initEntry("owner/one", "One", "About one", false, "One.AppImage")])
    let text = catalogfile.render(lib.exportEntries(), "Backup")
    let otherRoot = e.root / "other"
    let other = makeTestLibrary(otherRoot)
    defer: free(other)
    let parsed = catalogfile.parse(text)
    check parsed.skipped.len == 0
    discard other.importCatalog(parsed.entries)
    var mine, theirs: Table[string, App]
    for item in lib.apps: mine[item.repo] = item
    for item in other.apps: theirs[item.repo] = item
    check toSeq(mine.keys).sorted == toSeq(theirs.keys).sorted
    check mine["owner/one"] == theirs["owner/one"]


fake.stopFake()
