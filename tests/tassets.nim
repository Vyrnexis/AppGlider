## Tests of github/assets: asset/CPU/variant selection, one-file rule, checksums,
## release metadata validation, repository moves, listing page sizes and REST API.
##
## Ported from tests/test_releases.py, test_builds.py, test_prereleases.py and
## test_discovery.py (plus the RepositoryMismatch/confirmed_move cases from
## test_moves.py and listing-size fallback from test_release_info.py), skipping
## cases that require the GUI, pages.py, download.py, release_info.py or library.py.

import std/[algorithm, json, options, strutils, tables, unittest]
import nimcrypto/[hash, sha2, utils]
import appglider/core/[cancel, catalog]
import appglider/github/[assets, http, versions]
import ./fakegithub
import ./helpers

const
  sampleSha = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"

let
  appPhoto = customApp("storytold/photocraft", "PhotoCraft")
  appBambu = customApp("bambulab/BambuStudio", "Bambu Studio")

var fake = startFake()

template withClient(c, dir, body: untyped) =
  fake.clearRoutes()
  clearListingSizes()
  withTempRoot dir:
    let c = fake.newTestClient(dir)
    try:
      body
    finally:
      free(c)

template errorText(call: untyped): string =
  var text = "<no error>"
  try:
    discard call
  except CatchableError as e:
    text = e.msg
  text

proc sha256Hex(data: string): string =
  var ctx: sha256
  ctx.init()
  ctx.update(data)
  toHex(ctx.finish().data, true)

proc makeAsset(name: string, app = appPhoto, tag = "v1.2.3", size = 100'i64,
               digest = ""): JsonNode =
  let d = if digest.len > 0: digest else: "sha256:" & sha256Hex(name)
  %* {
    "name": name,
    "browser_download_url": app.sourceUrl & "/releases/download/" & tag & "/" &
      quoteComponent(name),
    "size": size,
    "digest": d,
  }

proc selectNames(names: openArray[string], arch = "x86_64"): Release =
  var items = newJArray()
  for name in names:
    items.add makeAsset(name)
  selectRelease(appPhoto, %*{"tag_name": "v1.2.3", "assets": items}, arch)

proc bambuPayload(name: string): string =
  "test payload " & name

proc bambuMetadata(version = "02.08.02.61", preview = false,
                   variants: openArray[string] = ["22.04", "24.04"],
                   timestamp = "20260820225108"): JsonNode =
  var items = newJArray()
  for v in variants:
    let name = "BambuStudio_ubuntu" & v & "-v" & version & "-" & timestamp & ".AppImage"
    let payload = bambuPayload(name)
    items.add(%*{
      "name": name,
      "browser_download_url": appBambu.sourceUrl & "/releases/download/v" & version & "/" & name,
      "size": payload.len,
      "digest": "sha256:" & sha256Hex(payload),
    })
  %* {
    "tag_name": "v" & version,
    "prerelease": preview,
    "is_latest": not preview,
    "assets": items,
  }

proc chosenBambu(data: JsonNode = nil, index = 1): App =
  let meta = if data != nil: data else: bambuMetadata()
  var tag = meta["tag_name"].getStr
  tag.removePrefix("v")
  let pattern = assetVariant(meta["assets"][index]["name"].getStr, tag)
  result = appBambu
  result.buildVariant = pattern

proc prereleaseMeta(version: string, prerelease = false, draft = false): JsonNode =
  let name = "Vendor-" & version & "-x64.AppImage"
  let payload = "appimage-" & version
  %* {
    "tag_name": "v" & version,
    "prerelease": prerelease,
    "draft": draft,
    "assets": [
      {
        "name": name,
        "browser_download_url": appPhoto.sourceUrl & "/releases/download/v" & version & "/" & name,
        "size": payload.len,
        "digest": "sha256:" & sha256Hex(payload),
      }
    ],
  }

proc swapCase(s: string): string =
  result = newStringOfCap(s.len)
  for c in s:
    if c in {'a'..'z'}: result.add c.toUpperAscii
    elif c in {'A'..'Z'}: result.add c.toLowerAscii
    else: result.add c

proc apiRoute(c: GitHubClient, app: App, stable: JsonNode, entries: JsonNode,
              arch = "x86_64"): Release =
  let prefix = "api.github.com/repos/" & app.repo & "/releases"
  if stable == nil:
    fake.route(prefix & "/latest", reply(404))
  else:
    fake.route(prefix & "/latest", reply(200, $stable))
  fake.route(prefix, reply(200, $entries))
  apiRelease(c, app, arch = arch)

suite "discovery and architecture selection":
  # From test_discovery.py
  test "generic names, extensions, separators and architecture aliases":
    for name in [
      "UltiMaker-Cura-1.2.3-linux-X64.AppImage",
      "Vendor_Tool_amd64_2026.APPIMAGE",
      "Branded Desktop x86-64.AppImage",
      "Branded-x86_64.AppImage",
      "Desktop.AppImage",
      "Unlabelled-64bit.AppImage",
    ]:
      check selectNames([name]).name == name
    check selectNames(["Vendor_ARM64.AppImage"], "aarch64").name == "Vendor_ARM64.AppImage"

  test "wrong architectures and companion files are excluded":
    for name in [
      "Vendor-ARM64.AppImage",
      "Vendor-aarch64.AppImage",
      "Vendor-i686.AppImage",
      "Vendor-x86.AppImage",
      "Vendor-armv7l.AppImage",
      "Vendor-riscv64.AppImage",
      "Vendor-ppc64le.AppImage",
      "Vendor-s390x.AppImage",
      "Vendor-x64-arm64.AppImage",
      "Vendor-x64.AppImage.zsync",
      "Vendor-x64.AppImage.asc",
      "Vendor-x64.AppImage.sha256",
      "Vendor-x64.exe",
    ]:
      check "No supported" in errorText(selectNames([name]))

  test "cpu labels use boundaries and explicit host assets are preferred":
    check selectNames(["armchair.AppImage"]).name == "armchair.AppImage"
    check selectNames(["Vendor.AppImage", "Vendor-arm64.AppImage", "Other_AMD64.AppImage"]).name ==
      "Other_AMD64.AppImage"
    check selectNames(["Vendor.AppImage", "Vendor-arm64.AppImage"]).name == "Vendor.AppImage"

  test "ambiguous candidates do not depend on asset order":
    for names in [
      @["Desktop-x64.AppImage", "Desktop-debug-x64.AppImage"],
      @["Desktop.AppImage", "Other.AppImage"],
      @["photocraft-1.2.3-x86_64.AppImage", "PhotoCraft-1.2.3-x86_64.AppImage"],
    ]:
      var rev = names
      rev.reverse()
      for order in [names, rev]:
        check "Multiple AppImages" in errorText(selectNames(order))

  test "one file under two names needs no build choice":
    let names = ["DBX_1.2.3-beta.20261102.1_amd64.AppImage", "DBX_1.2.3_amd64.AppImage"]
    var same: seq[JsonNode]
    for name in names:
      same.add makeAsset(name, digest = "sha256:" & repeat('B', 64))
    var sameRev = same
    sameRev.reverse()
    for order in [same, sameRev]:
      let selected = selectRelease(appPhoto, %*{"tag_name": "v1.2.3", "assets": order}, "x86_64")
      check selected.name == "DBX_1.2.3_amd64.AppImage"
      check selected.sha256 == repeat('b', 64)
    # Alphabetical tie-breaker when candidate names have equal length
    let tied = @[
      makeAsset("ToolB-x64.AppImage", digest = "sha256:" & sampleSha),
      makeAsset("ToolA-x64.AppImage", digest = "sha256:" & sampleSha),
    ]
    check selectRelease(appPhoto, %*{"tag_name": "v1.2.3", "assets": tied}, "x86_64").name ==
      "ToolA-x64.AppImage"
    # Different size or unpublished digest still raises Multiple AppImages
    var diffSize = @[same[0], same[1].copy()]
    diffSize[1]["size"] = %101
    var unpublished: seq[JsonNode]
    for asset in same:
      var a = asset.copy()
      a["digest"] = %""
      unpublished.add a
    for listing in [diffSize, unpublished]:
      check "Multiple" in errorText(
        selectRelease(appPhoto, %*{"tag_name": "v1.2.3", "assets": listing}, "x86_64"))

  test "builtin and former names keep the existing preference":
    for (repo, appId) in KnownIds:
      let app = customApp(repo)
      let stem =
        case appId
        of "pdfcraft": "printcraft"
        of "solidcraft": "solvecraft"
        else: appId
      let name = stem & "-1.2.3-linux-x86_64.AppImage"
      let selected = selectRelease(
        app,
        %*{
          "tag_name": "v1.2.3",
          "assets": [makeAsset("Other-x64.AppImage", app), makeAsset(name, app)],
        },
        "x86_64",
      )
      check selected.name == name

  test "unsafe names, urls and invalid sizes are rejected":
    for name in ["../Desktop.AppImage", "Desktop\\x64.AppImage", "Desktop\n.AppImage"]:
      check "filename" in errorText(selectNames([name]))
    let asset = makeAsset("Desktop x64.AppImage")
    let baseUrl = asset["browser_download_url"].getStr
    for url in [
      baseUrl & "?other=1",
      baseUrl & "#fragment",
      baseUrl.replace(appPhoto.repo, "someone/else"),
      baseUrl.replace("v1.2.3", "v9.9.9"),
      baseUrl.replace("Desktop", "desktop"),
      baseUrl & " ",
    ]:
      var bad = asset.copy()
      bad["browser_download_url"] = %url
      check "repository" in errorText(
        selectRelease(appPhoto, %*{"tag_name": "v1.2.3", "assets": [bad]}, "x86_64"))
    for size in [%false, %0, %(-1), %(MaxDownload + 1)]:
      var bad = asset.copy()
      bad["size"] = size
      check "size" in errorText(
        selectRelease(appPhoto, %*{"tag_name": "v1.2.3", "assets": [bad]}, "x86_64"))

  test "cura api selection with mixed-case repo url and companion asc":
    withClient(c, dir):
      let app = customApp("https://github.com/Ultimaker/Cura")
      let name = "UltiMaker-Cura-5.13.0-linux-X64.AppImage"
      var asset = makeAsset(name, app, "5.13.0")
      asset["browser_download_url"] = %(asset["browser_download_url"].getStr.replace(
        "ultimaker/cura", "Ultimaker/Cura"))
      asset["size"] = %334154232
      let sha = "100f068127b2598167f00ba4db0e0699ded45adf97bbab2d22ff171a1e1ecc40"
      asset["digest"] = %("sha256:" & sha)
      let expected = initRelease(
        "5.13.0", name, asset["browser_download_url"].getStr, 334154232, sha)
      let data = %*{
        "tag_name": "5.13.0",
        "assets": [makeAsset(name & ".asc", app, "5.13.0"), asset],
      }
      fake.route("api.github.com/repos/" & app.repo & "/releases/latest", reply(200, $data))
      check apiRelease(c, app, arch = "x86_64") == expected

  test "api reports ambiguity consistently":
    withClient(c, dir):
      let listing = %*[makeAsset("Desktop-x64.AppImage"), makeAsset("Portable-x64.AppImage")]
      let data = %*{"tag_name": "v1.2.3", "assets": listing}
      fake.route("api.github.com/repos/" & appPhoto.repo & "/releases/latest", reply(200, $data))
      check "Multiple AppImages" in errorText(apiRelease(c, appPhoto, arch = "x86_64"))

suite "releases and checksums":
  # From test_releases.py
  test "byte order marks and names too long for linux are handled":
    withClient(c, dir):
      let name = appPhoto.id & "-1.2.3-linux-x86_64.AppImage"
      let rel = initRelease(
        "1.2.3", name,
        appPhoto.sourceUrl & "/releases/download/v1.2.3/" & name,
        100, sampleSha)
      var without = rel
      without.sha256 = ""
      let manifest = "\xEF\xBB\xBF" & sampleSha & "  " & name & "\n"
      fake.route(
        "github.com/" & appPhoto.repo & "/releases/download/v1.2.3/SHA256SUMS.txt",
        reply(200, manifest),
      )
      check withChecksum(c, appPhoto, "v1.2.3", without) == rel
      # Under 255 characters, over 255 UTF-8 bytes
      let longName = repeat("\u00e9", 120) & "-x86_64.AppImage"
      let data = %*{"tag_name": "v1.2.3", "assets": [{"name": longName}]}
      check "invalid AppImage filename" in errorText(selectRelease(appPhoto, data, "x86_64"))
      check validFileName("App\u00e9-x86_64.AppImage")

  test "cadcraft prefixed and short tags work across selectRelease, apiRelease and withChecksum":
    withClient(c, dir):
      let app = customApp("getcadcraft/studio")
      let name = "CadCraft-Studio-0.6-x86_64.AppImage"
      let sha = "0730125c546d3764e4171c445e6f163f6642116f2b2978e7943f232f34d5e12a"
      for (tag, version) in [
        ("studio-v0.6.0", "0.6.0"),
        ("studio-v0.6", "0.6"),
        ("studio/v0.6.0", "0.6.0"),
      ]:
        fake.clearRoutes()
        let encodedTag = quoteComponent(tag)
        let url = app.sourceUrl & "/releases/download/" & encodedTag & "/" & name
        let rel = initRelease(version, name, url, 106793464, sha)
        let data = %*{
          "tag_name": tag,
          "assets": [
            {
              "name": name,
              "browser_download_url": url,
              "size": rel.size,
              "digest": "sha256:" & sha,
            }
          ],
        }
        check selectRelease(app, data, "x86_64") == rel
        fake.route("api.github.com/repos/" & app.repo & "/releases/latest", reply(200, $data))
        check apiRelease(c, app, arch = "x86_64") == rel
        var withoutDigest = rel
        withoutDigest.sha256 = ""
        let sumsKey = "github.com/" & app.repo & "/releases/download/" & encodedTag & "/SHA256SUMS.txt"
        fake.route(sumsKey, reply(200, sha & " *" & name))
        check withChecksum(c, app, tag, withoutDigest) == rel
        check fake.hits(sumsKey) == 1
        var badData = data.copy()
        badData["assets"][0]["browser_download_url"] = %(url.replace(encodedTag, version))
        check "repository" in errorText(selectRelease(app, badData, "x86_64"))

  test "unsupported tags report an appimage separately from no releases":
    let data = %*{"tag_name": "nightly", "assets": [{"name": "Tool.AppImage"}]}
    let appMsg = errorText(newestRelease([data], false))
    check "AppImage" in appMsg and "version tag" in appMsg
    check "No published release" in errorText(newestRelease(newSeq[JsonNode](), false))
    for listing in [newJNull(), %"Tool.AppImage", %*[newJNull(), {"name": "Tool.AppImage.asc"}]]:
      var entry = data.copy()
      entry["assets"] = listing
      let msg = errorText(newestRelease([entry], false))
      check "Published releases" in msg and "version tag" in msg

  test "appimage names without linux work for selectRelease and apiRelease":
    withClient(c, dir):
      let arch = architecture()
      let otherArch = if arch == "x86_64": "aarch64" else: "x86_64"
      for name in [appPhoto.id & "-1.2.3-" & arch & ".AppImage",
                   appPhoto.id & "-" & arch & ".AppImage"]:
        let url = appPhoto.sourceUrl & "/releases/download/v1.2.3/" & name
        let rel = initRelease("1.2.3", name, url, 100, sampleSha)
        let data = %*{
          "tag_name": "v1.2.3",
          "assets": [
            {
              "name": name,
              "browser_download_url": url,
              "size": 100,
              "digest": "sha256:" & sampleSha,
            }
          ],
        }
        check selectRelease(appPhoto, data, arch) == rel
        fake.route("api.github.com/repos/" & appPhoto.repo & "/releases/latest", reply(200, $data))
        check apiRelease(c, appPhoto, arch = arch) == rel
        check "AppImage filename" in errorText(selectRelease(appPhoto, data, otherArch))

  test "mixed case appimage names keep the actual download name":
    withClient(c, dir):
      let app = customApp("https://github.com/mitcad/Mitcad")
      let arch = architecture()
      let otherArch = if arch == "x86_64": "aarch64" else: "x86_64"
      let name = "Mitcad-0.13.1-" & arch & ".AppImage"
      let url = "https://github.com/mitcad/Mitcad/releases/download/v0.13.1/" & name
      let rel = initRelease("0.13.1", name, url, 100, sampleSha)
      let asset = %*{
        "name": name,
        "browser_download_url": url,
        "size": 100,
        "digest": "sha256:" & sampleSha,
      }
      let data = %*{"tag_name": "v0.13.1", "assets": [newJNull(), {"name": newJNull()}, asset]}
      check selectRelease(app, data, arch) == rel
      fake.route("api.github.com/repos/" & app.repo & "/releases/latest", reply(200, $data))
      check apiRelease(c, app, arch = arch) == rel
      check "AppImage filename" in errorText(selectRelease(app, data, otherArch))
      var badData = data.copy()
      badData["assets"][2]["browser_download_url"] = %(
        "https://github.com/mitcad/Mitcad/releases/download/v0.13.1/" & name.toLowerAscii)
      check "repository" in errorText(selectRelease(app, badData, arch))

  test "architecture aliases work for selectRelease and apiRelease":
    withClient(c, dir):
      let app = customApp("https://github.com/therichronicles/EarthCraft")
      for (arch, alias) in [("x86_64", "x64"), ("x86_64", "amd64"), ("aarch64", "arm64")]:
        let name = "earthcraft-0.2.0-linux-" & alias & ".AppImage"
        let url = app.sourceUrl & "/releases/download/v0.2.0/" & name
        let rel = initRelease("0.2.0", name, url, 100, sampleSha)
        let asset = %*{
          "name": name,
          "browser_download_url": url,
          "size": 100,
          "digest": "sha256:" & sampleSha,
        }
        let data = %*{"tag_name": "v0.2.0", "assets": [asset]}
        check selectRelease(app, data, arch) == rel
        fake.route("api.github.com/repos/" & app.repo & "/releases/latest", reply(200, $data))
        check apiRelease(c, app, arch = arch) == rel
        let otherArch = if arch == "x86_64": "aarch64" else: "x86_64"
        check "AppImage filename" in errorText(selectRelease(app, data, otherArch))
        var zsync = asset.copy()
        zsync["name"] = %(name & ".zsync")
        zsync["browser_download_url"] = %(url & ".zsync")
        check "AppImage filename" in errorText(
          selectRelease(app, %*{"tag_name": "v0.2.0", "assets": [zsync]}, arch))
        var canonical = asset.copy()
        canonical["name"] = %(name.replace(alias, arch))
        canonical["browser_download_url"] = %(url.replace(alias, arch))
        let selected = selectRelease(
          app, %*{"tag_name": "v0.2.0", "assets": [asset, canonical]}, arch)
        check selected.name == canonical["name"].getStr

  test "checksum manifest strips star, ignores junk and rejects conflicting entries":
    let name = "photocraft-1.2.3-linux-x86_64.AppImage"
    let line = sampleSha & " *" & name & "\n"
    let parsed = checksums("invalid line\n" & line & line)
    check parsed.len == 1 and parsed[name] == sampleSha
    check "conflicting" in errorText(checksums(line & repeat('0', 64) & " " & name & "\n"))

  test "withChecksum reports missing manifest and missing asset entry":
    withClient(c, dir):
      let name = "photocraft-1.2.3-linux-x86_64.AppImage"
      let rel = initRelease(
        "1.2.3", name, appPhoto.sourceUrl & "/releases/download/v1.2.3/" & name, 100, "")
      check errorText(withChecksum(c, appPhoto, "v1.2.3", rel)) ==
        "No GitHub SHA-256 digest or SHA256SUMS.txt is available for this AppImage."
      fake.route(
        "github.com/" & appPhoto.repo & "/releases/download/v1.2.3/SHA256SUMS.txt",
        reply(200, sampleSha & "  Other.AppImage\n"),
      )
      check errorText(withChecksum(c, appPhoto, "v1.2.3", rel)) ==
        "No published SHA-256 checksum was found for this AppImage."

suite "build variants":
  # From test_builds.py
  test "four part versions preserve numeric and preview ordering with build choice":
    var app = chosenBambu()
    app.includePrereleases = true
    let stable = bambuMetadata()
    let preview = bambuMetadata("02.09.00.12", preview = true)
    for (includePreview, version) in [(false, "02.08.02.61"), (true, "02.09.00.12")]:
      var a = app
      a.includePrereleases = includePreview
      let entry = newestRelease([preview, stable], includePreview)
      let selected = selectRelease(a, entry, "x86_64")
      check selected.version == version
      check selected.prerelease == includePreview
      check "ubuntu24.04" in selected.name
    let newerStable = bambuMetadata("02.09.00.13")
    let entry = newestRelease([preview, newerStable, stable], true)
    let selected = selectRelease(app, entry, "x86_64")
    check not selected.prerelease
    check selected.newerThan("02.09.00.12")

  test "multiple candidates require explicit choice and keep cpu filtering":
    let data = bambuMetadata()
    var foreign = data["assets"][0].copy()
    foreign["name"] = %"BambuStudio-arm64.AppImage"
    var allAssets = @[foreign]
    for a in data["assets"].elems:
      allAssets.add a
    var choices: seq[tuple[pattern, name: string]]
    try:
      discard selectAsset(appBambu, allAssets, "02.08.02.61", "x86_64")
      fail()
    except BuildChoiceRequired as e:
      check e.appId == appBambu.id
      check not e.missing
      choices = e.choices
    check choices.len == 2
    for (_, name) in choices:
      check "arm64" notin name
    for (pattern, name) in choices:
      var a = appBambu
      a.buildVariant = pattern
      check selectRelease(a, data, "x86_64").name == name
    let single = bambuMetadata(variants = ["22.04"])
    check selectRelease(appBambu, single, "x86_64").name == single["assets"][0]["name"].getStr

  test "listing builds names every build, whatever is saved or would be picked":
    # The first app's saved choice still fits; the second's only build would be picked.
    for (target, variants) in {chosenBambu(): @["22.04", "24.04"], appBambu: @["22.04"]}:
      let data = bambuMetadata(variants = variants)
      discard selectRelease(target, data, "x86_64")
      var listed: seq[tuple[pattern, name: string]]
      try:
        discard selectRelease(target.listingBuilds, data, "x86_64")
      except BuildChoiceRequired as e:
        listed = e.choices
      check listed.len == variants.len

  test "saved variant survives version and timestamp changes but never switches":
    let app = chosenBambu()
    let newer = bambuMetadata("02.09.00.12", timestamp = "20261025123456")
    check "ubuntu24.04" in selectRelease(app, newer, "x86_64").name
    for (initial, upgraded, distro) in [("2.0", "2.1", "22.04"), ("4.0", "4.1", "24.04")]:
      let first = bambuMetadata(initial)
      let chosen = chosenBambu(first, index = if distro == "22.04": 0 else: 1)
      check ("ubuntu" & distro) in chosen.buildVariant
      check ("Ubuntu " & distro) in variantLabel(chosen.buildVariant)
      let selected = selectRelease(chosen, bambuMetadata(upgraded), "x86_64")
      check ("ubuntu" & distro & "-v" & upgraded) in selected.name
    let missing = bambuMetadata("02.09.00.12", variants = ["22.04"])
    try:
      discard selectRelease(app, missing, "x86_64")
      fail()
    except BuildChoiceRequired as e:
      check "saved build is unavailable" in e.msg
      check e.missing
      check e.choices.len == 1
      check "22.04" in e.choices[0].name

  test "colliding build dates remain selectable without arbitrary matching":
    var data = bambuMetadata(variants = ["24.04"])
    for a in bambuMetadata(variants = ["24.04"], timestamp = "20260821120000")["assets"].elems:
      data["assets"].add a
    var choices: seq[tuple[pattern, name: string]]
    try:
      discard selectRelease(appBambu, data, "x86_64")
      fail()
    except BuildChoiceRequired as e:
      choices = e.choices
    check choices.len == 2
    check choices[0].pattern != choices[1].pattern
    for (pattern, filename) in choices:
      var a = appBambu
      a.buildVariant = pattern
      check selectRelease(a, data, "x86_64").name == filename

  test "case distinct choices stay separate in selection and cache suffix":
    var data = bambuMetadata(variants = ["24.04"])
    let original = data["assets"][0]
    let renamed = swapCase(original["name"].getStr)
    var second = original.copy()
    second["name"] = %renamed
    second["digest"] = %("sha256:" & sha256Hex(bambuPayload(renamed)))
    let baseUrl = original["browser_download_url"].getStr
    second["browser_download_url"] = %(baseUrl[0 .. baseUrl.rfind('/')] & renamed)
    data["assets"].add second
    var choices: seq[tuple[pattern, name: string]]
    try:
      discard selectRelease(appBambu, data, "x86_64")
      fail()
    except BuildChoiceRequired as e:
      choices = e.choices
    var apps: seq[App]
    for (pattern, _) in choices:
      var a = appBambu
      a.buildVariant = pattern
      apps.add a
    check buildCacheSuffix(apps[0]) != buildCacheSuffix(apps[1])
    check buildCacheSuffix(appBambu) == ""
    for i, (_, filename) in choices:
      check selectRelease(apps[i], data, "x86_64").name == filename

  test "api agrees on selected build and distinct cache suffixes":
    withClient(c, dir):
      let data = bambuMetadata()
      let app = chosenBambu(data)
      let other = chosenBambu(data, 0)
      let expected = selectRelease(app, data, "x86_64")
      fake.route("api.github.com/repos/" & app.repo & "/releases/latest", reply(200, $data))
      check apiRelease(c, app, arch = "x86_64") == expected
      check "ubuntu22.04" in apiRelease(c, other, arch = "x86_64").name
      check buildCacheSuffix(app) != buildCacheSuffix(other)

  test "renamed preview build requires confirmation":
    let stable = bambuMetadata()
    var preview = bambuMetadata("02.08.04.57", preview = true)
    for asset in preview["assets"].elems:
      for key in ["name", "browser_download_url"]:
        asset[key] = %(asset[key].getStr.replace("ubuntu22.04", "ubu22").replace(
          "ubuntu24.04", "ubu24"))
    var previewApp = appBambu
    previewApp.includePrereleases = true
    var pattern = ""
    try:
      discard selectRelease(previewApp, preview, "x86_64")
      fail()
    except BuildChoiceRequired as e:
      pattern = e.choices[1].pattern
    previewApp.buildVariant = pattern
    check "ubu24" in selectRelease(previewApp, preview, "x86_64").name
    try:
      discard selectRelease(previewApp, stable, "x86_64")
      fail()
    except BuildChoiceRequired as e:
      check e.missing

suite "prereleases and REST API":
  # From test_prereleases.py
  test "stable default and opted-in selection":
    withClient(c, dir):
      var previewApp = appPhoto
      previewApp.includePrereleases = true
      let stable = prereleaseMeta("1.2.3")
      let entries = %*[
        prereleaseMeta("1.3.0-beta.2", true),
        prereleaseMeta("9.0.0", draft = true),
        prereleaseMeta("1.3.0-beta.10", true),
        stable,
      ]
      check apiRoute(c, appPhoto, stable, entries).version == "1.2.3"
      let selected = apiRoute(c, previewApp, stable, entries)
      check selected.version == "1.3.0-beta.10"
      check selected.prerelease
      check not selected.isLatest
      let stable13 = prereleaseMeta("1.3.0")
      var withStable13 = entries.copy()
      withStable13.add stable13
      let newer = apiRoute(c, previewApp, stable13, withStable13)
      check newer.version == "1.3.0"
      check newer.isLatest
      check newer.newerThan("1.3.0-beta.10")
      check not newer.newerThan(none(string))

  test "only prereleases explains opt-in and never accepts drafts":
    withClient(c, dir):
      var previewApp = appPhoto
      previewApp.includePrereleases = true
      let entries = %*[prereleaseMeta("1.0.0-beta.1", true)]
      check "Only previews" in errorText(apiRoute(c, appPhoto, nil, entries))
      check apiRoute(c, previewApp, nil, entries).prerelease
      let drafts = %*[prereleaseMeta("9.0.0", draft = true)]
      check "No published release" in errorText(apiRoute(c, previewApp, nil, drafts))

  test "latest badge uses designated release not every stable version":
    withClient(c, dir):
      var previewApp = appPhoto
      previewApp.includePrereleases = true
      let selected = apiRoute(c, previewApp, prereleaseMeta("1.0.0"), %*[prereleaseMeta("1.1.0")])
      check selected.version == "1.1.0"
      check not selected.isLatest

  test "release list scan is bounded to one page":
    withClient(c, dir):
      var previewApp = appPhoto
      previewApp.includePrereleases = true
      var items = newJArray()
      for i in 0 ..< 30:
        items.add prereleaseMeta("1.0.0-beta." & $(10 + i), true)
      let prefix = "api.github.com/repos/" & appPhoto.repo & "/releases"
      fake.route(prefix & "/latest", reply(404))
      fake.route(prefix & "?per_page=20&page=1", reply(200, $items))
      check apiRelease(c, previewApp, arch = "x86_64").version == "1.0.0-beta.39"
      check fake.requests.len == 2

  test "build metadata is supported and prerelease opt-in is enforced by selectRelease":
    withClient(c, dir):
      var previewApp = appPhoto
      previewApp.includePrereleases = true
      let betaMeta = prereleaseMeta("1.3.0-beta.1+build.4", true)
      let beta = apiRoute(c, previewApp, nil, %*[betaMeta])
      check beta.version == "1.3.0-beta.1+build.4"
      check "Set Release channel to Preview" in errorText(selectRelease(appPhoto, betaMeta, "x86_64"))

suite "listing page sizes, moves and metadata edges":
  # From test_release_info.py (LISTING_PAGE_SIZES fallback)
  test "oversized listing steps down 20 -> 5 -> 1 and remembers per repo":
    withClient(c, dir):
      var previewApp = appPhoto
      previewApp.includePrereleases = true
      c.setMetadataLimit(500)
      let prefix = "api.github.com/repos/" & appPhoto.repo & "/releases"
      let stable = prereleaseMeta("1.2.3")
      let smallList = %*[prereleaseMeta("1.3.0-beta.10", true)]
      fake.route(prefix & "/latest", reply(200, $stable))
      fake.route(prefix & "?per_page=20&page=1", reply(200, repeat(' ', 600)))
      fake.route(prefix & "?per_page=5&page=1", reply(200, $smallList))
      let entries = apiEntries(c, previewApp)
      check entries.len == 2
      check rememberedListingSize(appPhoto.repo) == 5
      check fake.hits(prefix & "?per_page=20&page=1") == 1
      check fake.hits(prefix & "?per_page=5&page=1") == 1
      # Second call skips per_page=20 because 5 is remembered
      discard apiEntries(c, previewApp)
      check fake.hits(prefix & "?per_page=20&page=1") == 1
      check fake.hits(prefix & "?per_page=5&page=1") == 2
      # Step down to 1, then fail when even 1 is too large
      fake.route(prefix & "?per_page=5&page=1", reply(200, repeat(' ', 600)))
      fake.route(prefix & "?per_page=1&page=1", reply(200, $smallList))
      discard apiEntries(c, previewApp)
      check rememberedListingSize(appPhoto.repo) == 1
      fake.route(prefix & "?per_page=1&page=1", reply(200, repeat(' ', 600)))
      expect MetadataTooLarge:
        discard apiEntries(c, previewApp)

  # From test_moves.py (RepositoryMismatch / confirmedMove)
  test "files from another repository become RepositoryMoved only when GitHub redirects there":
    withClient(c, dir):
      let oldApp = customApp("emmertex/lightcraft-classic")
      let newRepo = "emmertex/chromaforge"
      let newApp = customApp(newRepo)
      let name = "ChromaForge-26.44.1-x86_64.AppImage"
      let data = %*{
        "tag_name": "v26.44.1",
        "assets": [makeAsset(name, newApp, "v26.44.1")],
      }
      try:
        discard selectRelease(oldApp, data, "x86_64")
        fail()
      except RepositoryMismatch as e:
        check e.repo == newRepo
      fake.route("api.github.com/repos/" & oldApp.repo & "/releases/latest", reply(200, $data))
      # Redirect matches -> RepositoryMoved
      fake.route("HEAD github.com/" & oldApp.repo,
                 reply(301, headers = {"Location": "https://github.com/" & newRepo}))
      try:
        discard apiRelease(c, oldApp, arch = "x86_64")
        fail()
      except RepositoryMoved as e:
        check e.oldRepo == oldApp.repo
        check e.newRepo == newRepo
      # Redirect points elsewhere -> original RepositoryMismatch
      fake.route("HEAD github.com/" & oldApp.repo,
                 reply(301, headers = {"Location": "https://github.com/someone/else"}))
      expect RepositoryMismatch:
        discard apiRelease(c, oldApp, arch = "x86_64")
      # Unrelated host -> plain ValueError, not RepositoryMismatch
      var badHost = data.copy()
      badHost["assets"][0]["browser_download_url"] = %"https://example.com/x.AppImage"
      try:
        discard selectRelease(oldApp, badHost, "x86_64")
        fail()
      except RepositoryMismatch:
        fail()
      except ValueError as e:
        check "does not match its repository" in e.msg

  test "Release json shape, notes cap and published date validation":
    let rel = initRelease(
      "1.2.3", "App-x86_64.AppImage",
      appPhoto.sourceUrl & "/releases/download/v1.2.3/App-x86_64.AppImage",
      1234, sampleSha, prerelease = false, isLatest = true,
      notes = "## Changes", published = "2026-10-19")
    let j = toJson(rel)
    check j.kind == JObject
    for key in ["url", "name", "size", "sha256", "version",
                "prerelease", "is_latest", "notes", "published"]:
      check j.hasKey(key)
    check j.len == 9
    check j["is_latest"].getBool == true
    check releaseNotes(repeat('x', 50_000)).len == MaxNotes
    check releaseNotes(%5) == ""
    check releaseNotes(%*["x"]) == ""
    check publishedDate("2026-10-19T12:34:56Z") == "2026-10-19"
    check publishedDate("2026-10-19") == "2026-10-19"
    check publishedDate("2024-02-29T00:00:00Z") == "2024-02-29"
    check publishedDate("2025-02-29T00:00:00Z") == ""
    check publishedDate("not a date") == ""
    check publishedDate(%20261019) == ""

  test "selectRelease and apiEntries validation errors match Python word for word":
    withClient(c, dir):
      check errorText(selectRelease(appPhoto, newJArray(), "x86_64")) ==
        "No published release is available."
      check errorText(selectRelease(appPhoto, %*{"draft": true}, "x86_64")) ==
        "No published release is available."
      check errorText(selectRelease(appPhoto, %*{"prerelease": "no"}, "x86_64")) ==
        "GitHub returned invalid release flags."
      check errorText(selectRelease(appPhoto, %*{"is_latest": 1}, "x86_64")) ==
        "GitHub returned invalid release flags."
      check errorText(selectRelease(appPhoto, %*{"tag_name": "nightly"}, "x86_64")) ==
        "This release's version tag is unsupported; expected e.g. v1.2.3 or studio-v0.6.0."
      check errorText(selectRelease(appPhoto, %*{"tag_name": "v1.2.3", "assets": "bad"}, "x86_64")) ==
        "This release has no downloadable files."
      # Bare ".AppImage" is skipped
      let bare = %*{"tag_name": "v1.2.3", "assets": [{"name": ".AppImage"}]}
      check errorText(selectRelease(appPhoto, bare, "x86_64")) ==
        "No supported x86_64 AppImage filename was found in this release."
      # Invalid digest becomes empty sha256
      var badDigest = makeAsset("App-x86_64.AppImage")
      badDigest["digest"] = %"sha256:not-hex"
      let rel = selectRelease(appPhoto, %*{"tag_name": "v1.2.3", "assets": [badDigest]}, "x86_64")
      check rel.sha256 == ""
      # apiEntries invalid responses
      let prefix = "api.github.com/repos/" & appPhoto.repo & "/releases"
      fake.route(prefix & "/latest", reply(200, "[]"))
      check errorText(apiEntries(c, appPhoto)) == "GitHub returned invalid release metadata."
      fake.route(prefix & "/latest", reply(404))
      fake.route(prefix, reply(200, "{}"))
      check errorText(apiEntries(c, appPhoto)) == "GitHub returned an invalid release listing."

  test "apiRelease falls back to an earlier release only on NoAppImageError":
    withClient(c, dir):
      let prefix = "api.github.com/repos/" & appBambu.repo & "/releases"
      let older = bambuMetadata("02.09.02.62")
      let chosen = chosenBambu(older)
      var winOnly = bambuMetadata("02.09.02.65")
      winOnly["assets"] = %*[{
        "name": "Bambu_Studio_v02.09.02.65.exe",
        "browser_download_url": "https://github.com/" & appBambu.repo &
          "/releases/download/v02.09.02.65/Bambu_Studio_v02.09.02.65.exe",
        "size": 1000,
      }]
      # selectAsset raises NoAppImageError specifically
      expect NoAppImageError:
        discard selectRelease(chosen, winOnly, "x86_64")
      # Stable-only apiRelease fetches /releases/latest first, then falls back to listing
      fake.route(prefix & "/latest", reply(200, $winOnly))
      fake.route(prefix, reply(200, $(%*[winOnly, older])))
      let rel = apiRelease(c, chosen, arch = "x86_64")
      check rel.version == "02.09.02.62"
      check not rel.isLatest
      # All releases missing an AppImage still raises NoAppImageError
      fake.route(prefix, reply(200, $(%*[winOnly])))
      expect NoAppImageError:
        discard apiRelease(c, chosen, arch = "x86_64")
      # BuildChoiceRequired does NOT fall back to an earlier release
      var multiLatest = bambuMetadata("02.09.02.65")
      fake.route(prefix & "/latest", reply(200, $multiLatest))
      fake.route(prefix, reply(200, $(%*[multiLatest, older])))
      expect BuildChoiceRequired:
        discard apiRelease(c, appBambu, arch = "x86_64")

fake.stopFake()
