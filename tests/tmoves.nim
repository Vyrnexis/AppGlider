## Ported from tests/test_moves.py: LibraryMoveTests (a repository renamed or transferred on
## GitHub keeps its id, install and preferences) and the saved-id case.
##
## Not ported here: DetectionTests, whose cases belong to other modules and live there
## (`moved_to` in thttp.nim, `RepositoryMismatch`/`RepositoryMoved` from `selectRelease` and
## `apiRelease` in tassets.nim, `inspectEntries` in treleaseinfo.nim, the public pages in
## tpages.nim); WindowMoveTests, which are GUI-only.

import std/[json, options, os, sequtils, strutils, tables, unittest]
import appglider/core/[catalog, catalogfile]
import appglider/github/[assets, http, versions]
import appglider/install/library
import ./[fakegithub, libfixture]

var fake = startFake()

template raisesWith(exc: typedesc, part: string, body: untyped) =
  var raised = false
  try:
    body
  except exc as err:
    raised = true
    check part in err.msg
  check raised

const newRepo = "emmertex/chromaforge"
let old = customApp("emmertex/lightcraft-classic", "LightCraft Classic")

proc nameFor(version: string): string =
  "lightcraft-classic-" & version & "-linux-" & architecture() & ".AppImage"

proc releaseAt(repo, version, payload: string): Release =
  initRelease(version, nameFor(version),
              "https://github.com/" & repo & "/releases/download/v" & version & "/" &
              nameFor(version), int64(payload.len), sha256Hex(payload))

suite "library moves":
  setup:
    let e = newLibEnv(fake, stocked = false)
    let lib = e.lib
    lib.addRepository(old)
    proc install(repo, version: string) =
      let payload = appimageBytes(version)
      let release = releaseAt(repo, version, payload)
      fake.serve(release, payload)
      let current = lib.apps.filterIt(it.id == old.id)[0]
      discard lib.install(current, release, nil, noProgress)
  teardown:
    e.close()

  test "the old address of a moved repository is not added again":
    # It would get the id the moved app kept: same preferences, unreadable library.
    lib.setBuildVariant(old.id, "Classic.AppImage")
    discard lib.moveRepository(old.id, newRepo)
    var before: Table[string, string]
    for name in ["repositories.json", "build-preferences.json"]:
      before[name] = readFile(lib.dataDir / name)
    let entry = initEntry(old.repo, "Imported", stableOnly = false, build = "Other.AppImage")
    let plan = lib.importCatalog([entry])
    check plan.new.len == 0
    check plan.existing == @[entry]
    raisesWith(ValueError, "already in the catalog"):
      lib.addRepository(customApp(old.repo, "Again"))
    for name, data in before: check readFile(lib.dataDir / name) == data
    check not fileExists(lib.dataDir / "release-preferences.json")
    let again = e.reopened()
    check again.apps.mapIt(it.repo) == @[newRepo]

  test "a move keeps the id, install and preferences":
    install(old.repo, "26.44.0")
    lib.setUpdateHold(old.id, true)
    let moved = lib.moveRepository(old.id, newRepo)
    check (moved.id, moved.repo, moved.name) == (old.id, newRepo, old.name)
    check moved.description == "AppImage from emmertex/chromaforge"
    check lib.moves() == @[(old.name, old.repo, newRepo)]
    check parseJson(readFile(lib.dataDir / "repositories.json")) ==
      %*[{"repo": newRepo, "name": old.name, "id": old.id}]
    let again = e.reopened()
    let item = again.apps[0]
    check (item.id, item.repo) == (old.id, newRepo)
    check item.holdUpdates
    check old.id in again.scan()
    check newRepo in readFile(lib.appsDir / old.id / ".appglider")
    # Updating from the new address replaces the copy installed from the old one.
    lib.setUpdateHold(old.id, false)
    install(newRepo, "26.44.1")
    check again.scan()[old.id].version == some("26.44.1")
    discard lib.remove(again.apps[0])
    check again.scan().len == 0
    check lib.takeMoves() == @[(old.name, old.repo, newRepo)]
    check lib.moves().len == 0
    check lib.takeMoves().len == 0
    discard lib.moveRepository(old.id, old.repo)
    check lib.moves().len == 1
    lib.clearMoves()
    check lib.moves().len == 0

  test "moving onto a repository already listed is refused":
    lib.addRepository(customApp(newRepo))
    raisesWith(ValueError, "already in your library"):
      discard lib.moveRepository(old.id, newRepo)
    check lib.apps[0].repo == old.repo

  test "moving to the same address changes nothing":
    check lib.moveRepository(old.id, old.repo) == old
    check lib.moves().len == 0

  test "following moves runs again with the new address":
    var seen: seq[string]
    let id = lib.followingMoves(lib.apps[0], proc (item: App): string =
      seen.add item.repo
      if item.repo == old.repo: raise newRepositoryMoved(old.repo, newRepo)
      item.id)
    check id == old.id
    check seen == @[old.repo, newRepo]
    check lib.apps[0].repo == newRepo

  test "a saved id must look like one AppGlider gives":
    let path = lib.dataDir / "repositories.json"
    for badId in [%"../escape", %"photo craft", %"github-x__..", %5]:
      writeFile(path, $(%*[{"repo": newRepo, "name": "X", "id": badId}]))
      raisesWith(ValueError, "preserved"):
        discard loadApps(path)
    writeFile(path, $(%*[{"repo": newRepo, "name": "X", "id": "photocraft"}]))
    check loadApps(path)[0].id == "photocraft"

fake.stopFake()
