## Tests of github/releaseinfo: both release channels, the catalog cache, the
## cheap checks and the public-page fallback. Every request goes to the fake
## GitHub server.
##
## Ported from test_release_info.py (ReleaseInfoTests), test_builds.py
## (discovery cases), test_prereleases.py and test_github_status.py. Python
## patched `versions.architecture`; these tests pass `arch` instead.
##
## Not ported: the feed, web-listing and latest-tag cases of test_release_info.py
## (tests/thttp.nim), the "oversized answer" case (also thttp) and the library
## install cases (they need the install layer).
## Added: the shape of the saved catalog, the clock rules, `inspectEntries` and
## `unchangedSource` called directly, and the files `discoverReleases` leaves.

import std/[json, options, os, sequtils, strutils, times, unittest]
import nimcrypto/[hash, sha2, utils]
import appglider/core/[cancel, catalog]
import appglider/github/[assets, download, http, releaseinfo, status, versions]
import ./fakegithub
import ./helpers

const arch = "x86_64"

var fake = startFake()
var fakeNow: float = 1000

proc fakeClock(): float {.nimcall, gcsafe.} =
  {.cast(gcsafe).}:
    fakeNow

let
  app = customApp("storytold/photocraft", "PhotoCraft")
  previewApp = customApp("storytold/photocraft", "PhotoCraft", includePrereleases = true)
  apiLatest = "api.github.com/repos/storytold/photocraft/releases/latest"
  apiList = "api.github.com/repos/storytold/photocraft/releases?per_page=20&page=1"
  headLatest = "HEAD github.com/storytold/photocraft/releases/latest"
  feedKey = "github.com/storytold/photocraft/releases.atom"

template withClient(c, dir, body: untyped) =
  ## A fresh fake, a temporary cache folder and a client for them.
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
    when typeof(call) is void: call
    else: discard call
  except CatchableError as e:
    text = e.msg
  text

proc sha256Hex(data: string): string =
  var ctx: sha256
  ctx.init()
  ctx.update(data)
  toHex(ctx.finish().data, true)

proc appimage(extra = "test payload"): string =
  "\x7fELF\x02\x01\x00\x00AI\x02" & extra

proc metadata(version: string, prerelease = false, draft = false,
              who = app): JsonNode =
  ## A release the way the API describes it, with one `x64` AppImage.
  let name = "Vendor-" & version & "-x64.AppImage"
  let payload = appimage()
  %*{
    "tag_name": "v" & version,
    "prerelease": prerelease,
    "draft": draft,
    "assets": [{"name": name,
                "browser_download_url": who.sourceUrl & "/releases/download/v" & version &
                                        "/" & name,
                "size": payload.len, "digest": "sha256:" & sha256Hex(payload)}],
  }

proc withLatest(data: JsonNode): JsonNode =
  result = data.copy()
  result["is_latest"] = %true

# ---------------------------------------------------------------- the world

type World = object
  ## What the fake GitHub's API answers: the stable release and the listing.
  stable: JsonNode
  entries: seq[JsonNode]

proc newWorld(): World =
  let stable = metadata("1.2.3").withLatest
  World(stable: stable, entries: @[metadata("1.3.0-beta.10", true), stable])

proc api(w: World, who = app) =
  ## Routes the API for `who`'s repository; this also forgets the earlier hit counts.
  let prefix = "api.github.com/repos/" & who.repo & "/releases"
  if w.stable == nil: fake.route(prefix & "/latest", reply(404))
  else: fake.route(prefix & "/latest", reply(200, $w.stable))
  fake.route(prefix & "?per_page=20&page=1", reply(200, $(%w.entries)))

proc discoverRaw(c: GitHubClient, dir: string, who = app, force = true, cheap = false,
                 forArch = arch): ReleaseInfo =
  c.discoverReleases(who, nil, dir, force = force, cheap = cheap, arch = forArch)

proc discover(c: GitHubClient, dir: string, w: World, who = app, force = true,
              cheap = false): ReleaseInfo =
  w.api(who)
  c.discoverRaw(dir, who, force, cheap)

proc releaseOf(o: Option[ReleaseOption]): Release = o.get.release.get

proc routeLatestTag(tag: string, repo = "storytold/photocraft") =
  ## `releases/latest` redirects to the tag's page; an empty tag gives no redirect.
  let key = "HEAD github.com/" & repo & "/releases/latest"
  if tag.len == 0:
    fake.route(key, reply(404))
  else:
    fake.route(key, reply(302, "", {"Location": "https://github.com/" & repo &
                                    "/releases/tag/" & tag}))

proc feedXml(tags: openArray[string], repo = "storytold/photocraft"): string =
  result = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n" &
    "<feed xmlns=\"http://www.w3.org/2005/Atom\">\n"
  for tag in tags:
    result.add "<entry><link rel=\"alternate\" type=\"text/html\" href=\"https://github.com/" &
      repo & "/releases/tag/" & tag & "\"/></entry>\n"
  result.add "</feed>"

proc routeFeed(tags: Option[seq[string]]) =
  if tags.isSome: fake.route(feedKey, reply(200, feedXml(tags.get)))
  else: fake.route(feedKey, reply(404))

proc cheap(c: GitHubClient, dir: string, w: World, tag: string): ReleaseInfo =
  ## A forced cheap check of the stable-only app; the Latest page says `tag`.
  routeLatestTag(tag)
  c.discover(dir, w, force = true, cheap = true)

proc withPreviews(c: GitHubClient, dir: string, w: World,
                  tags: Option[seq[string]]): ReleaseInfo =
  ## A forced cheap check of the app that includes previews; the feed lists `tags`.
  routeFeed(tags)
  routeLatestTag("v9.9.9")  # previews never use the Latest page
  result = c.discover(dir, w, previewApp, force = true, cheap = true)
  check fake.hits(headLatest) == 0

proc infoFile(dir: string, who = app): string = infoPath(who, dir, arch)

proc mutate(path: string, change: proc (data: JsonNode)) =
  var data = parseJson(readFile(path))
  change(data)
  writeFile(path, $data)

proc detailsOf(c: GitHubClient): string = c.requestStatus.details

proc deadClient(dir: string): GitHubClient =
  ## A client whose server is gone: every request fails like a lost connection.
  result = newGitHubClient(dir)
  result.setTestOrigin(deadPort())
  result.setRetryDelays(@[0.01, 0.02])

# ----------------------------------------------------------- public pages

proc escapeHtml(s: string): string =
  s.multiReplace(("&", "&amp;"), ("<", "&lt;"), (">", "&gt;"), ("\"", "&quot;"), ("'", "&#x27;"))

proc publicAssets(r: Release): string =
  "<li><a href=\"" & escapeHtml(r.url) & "\">" & escapeHtml(r.name) & "</a>" &
    "<clipboard-copy aria-label=\"Copy to clipboard digest for " & escapeHtml(r.name) &
    "\" value=\"sha256:" & r.sha256 & "\"></clipboard-copy></li>"

proc releaseListHtml(entries: openArray[(string, string)]): string =
  for (tag, label) in entries:
    result.add "<section data-release-anchor=\"release-" & escapeHtml(tag) & "\">" &
      "<a href=\"https://github.com/storytold/photocraft/releases/tag/" & escapeHtml(tag) &
      "\">Release " & escapeHtml(tag) & "</a>" &
      "<span class=\"Label Label--success\">" & label & "</span></section>"

proc pathOf(url: string): string = url["https://".len .. ^1]

proc routePublic(listing: openArray[(string, string)], latestTag: string,
                 releases: openArray[Release]) =
  ## The public pages: the Latest redirect, the listing and each release's files.
  routeLatestTag(latestTag)
  fake.route("github.com/storytold/photocraft/releases/latest", reply(200, "page"))
  fake.route("github.com/storytold/photocraft/releases/tag/" & latestTag, reply(200, "page"))
  fake.route("github.com/storytold/photocraft/releases", reply(200, releaseListHtml(listing)))
  for r in releases:
    fake.route("github.com/storytold/photocraft/releases/expanded_assets/v" & r.version,
               reply(200, publicAssets(r)))
    fake.route("HEAD " & r.url.pathOf, reply(200, "", {"Content-Length": $r.size},
                                              noLength = true))

proc limitsJson(dir: string): JsonNode = parseJson(readFile(dir / "limits.json"))

proc limited(): Reply =
  reply(429, "", {"Retry-After": "300"})

# ------------------------------------------------------------------ bambu

let bambu = customApp("bambulab/BambuStudio", "Bambu Studio")

proc bambuPayload(name: string): string = appimage("test payload " & name)

proc bambuMetadata(version = "02.08.02.61", preview = false,
                   variants: openArray[string] = ["22.04", "24.04"],
                   timestamp = "20260820225108"): JsonNode =
  var items = newJArray()
  for variant in variants:
    let name = "BambuStudio_ubuntu" & variant & "-v" & version & "-" & timestamp & ".AppImage"
    items.add %*{"name": name, "browser_download_url":
                 bambu.sourceUrl & "/releases/download/v" & version & "/" & name,
                 "size": bambuPayload(name).len, "digest": "sha256:" & sha256Hex(bambuPayload(name))}
  %*{"tag_name": "v" & version, "prerelease": preview, "is_latest": not preview,
     "assets": items}

proc chosenBambu(data: JsonNode = nil, index = 1): App =
  let meta = if data != nil: data else: bambuMetadata()
  result = bambu
  result.buildVariant = assetVariant(meta["assets"][index]["name"].getStr,
                                     meta["tag_name"].getStr[1 .. ^1])

proc routeBambu(stable: JsonNode, entries: openArray[JsonNode]) =
  let prefix = "api.github.com/repos/" & bambu.repo & "/releases"
  fake.route(prefix & "/latest", reply(200, $stable))
  fake.route(prefix & "?per_page=20&page=1", reply(200, $(%entries)))

# ================================================================== tests

suite "ReleaseInfo":
  let
    stable = ReleaseOption(version: "1.2.3",
                           release: some(initRelease("1.2.3", "a", "u", 1, "x")))
    preview = ReleaseOption(version: "1.3.0-beta.10")
    newer = ReleaseOption(version: "1.4.0")
    info = ReleaseInfo(stable: some(stable), preview: some(preview),
                       newerStable: some(newer), checkedAt: 1000)

  test "the choice is the newest known version, previews only when asked":
    check info.choice(false) == some(stable)
    check info.choice(true) == some(newer)
    var onlyPreview = info
    onlyPreview.stable = none(ReleaseOption)
    onlyPreview.newerStable = none(ReleaseOption)
    check onlyPreview.choice(false).isNone
    check onlyPreview.choice(true) == some(preview)
    check ReleaseInfo().choice(true).isNone
    # A stable release beats the preview of the same version.
    var same = info
    same.preview = some(ReleaseOption(version: "1.2.3-rc.1"))
    same.newerStable = none(ReleaseOption)
    check same.choice(true) == some(stable)
    # Equal versions keep the first listed option.
    same.preview = some(ReleaseOption(version: "1.2.3", error: "second"))
    check same.choice(true).get.error == ""

  test "the error is the choice's, or the preview hint":
    var broken = info
    broken.stable = some(ReleaseOption(version: "1.2.3", error: "no AppImage"))
    check broken.error(false) == "no AppImage"
    broken.stable = none(ReleaseOption)
    check broken.error(false) ==
      "Only previews are available. Set Release channel to Preview to use them."
    check broken.error(true) == ""

  test "information is fresh for five minutes and never from the future":
    check info.fresh(1000)
    check info.fresh(1299.9)
    check not info.fresh(1300)
    check not info.fresh(999)
    check not info.fresh(5000)
    check ReleaseInfo(checkedAt: epochTime()).fresh()
    check not ReleaseInfo(checkedAt: epochTime() - 600).fresh()

  test "the saved form has the keys and key order of Python's asdict":
    let saved = info.toJson
    check toSeq(saved.keys) == @["stable", "preview", "checked_at", "newer_stable", "build_variant"]
    check toSeq(saved["stable"].keys) == @["version", "release", "error", "build_required"]
    check saved["stable"]["release"].kind == JObject
    check saved["preview"]["release"].kind == JNull
    check saved["preview"]["error"].getStr == ""
    check not saved["preview"]["build_required"].getBool
    check saved["checked_at"].getFloat == 1000.0
    check saved["build_variant"].getStr == ""
    let none = ReleaseInfo(stable: some(stable), checkedAt: 5, buildVariant: "x")
    check none.toJson["preview"].kind == JNull
    check none.toJson["newer_stable"].kind == JNull

suite "discoverReleases":
  test "both channels use two API requests and keep the user's preference":
    withClient(c, dir):
      let w = newWorld()
      let info = c.discover(dir, w, force = false)
      check fake.requests.len == 2
      check fake.requests[0].target.endsWith("/releases/latest")
      check "per_page=20" in fake.requests[1].target
      check info.choice(false).get.version == "1.2.3"
      check info.choice(true).get.version == "1.3.0-beta.10"
      check not app.includePrereleases
      check info.stable.releaseOf.isLatest
      check not info.preview.releaseOf.isLatest
      check info.buildVariant == ""
      check c.cachedInfo(app, dir, arch) == some(info)

  test "a listing too large to read is asked for again with fewer releases":
    withClient(c, dir):
      let w = newWorld()
      c.setMetadataLimit(2000)
      let prefix = "api.github.com/repos/storytold/photocraft/releases"
      fake.route(prefix & "/latest", reply(200, $w.stable))
      fake.route(prefix & "?per_page=20&page=1", reply(200, repeat(' ', 2500)))
      fake.route(prefix & "?per_page=5&page=1", reply(200, $(%w.entries)))
      let info = c.discoverRaw(dir)
      check info.choice(false).get.version == "1.2.3"
      check info.choice(true).get.version == "1.3.0-beta.10"
      check c.cachedInfo(app, dir, arch) == some(info)
      check fake.requests[1 .. ^1].mapIt(it.target.split('?')[^1]) ==
        @["per_page=20&page=1", "per_page=5&page=1"]
      # The size that fitted is remembered, so the next check skips the oversized page.
      fake.route(prefix & "/latest", reply(200, $w.stable))  # forgets the earlier requests too
      let before = fake.requests.len
      discard c.discoverRaw(dir)
      check fake.requests.len - before == 2
      check "per_page=5&page=1" in fake.requests[^1].target

  test "a single release is the last attempt and its error is kept":
    withClient(c, dir):
      let w = newWorld()
      c.setMetadataLimit(2000)
      let prefix = "api.github.com/repos/storytold/photocraft/releases"
      fake.route(prefix & "/latest", reply(200, $w.stable))
      for size in [20, 5]:
        fake.route(prefix & "?per_page=" & $size & "&page=1", reply(200, repeat(' ', 2500)))
      fake.route(prefix & "?per_page=1&page=1", reply(200, $(%w.entries[0 .. 0])))
      let info = c.discoverRaw(dir)
      check info.choice(true).get.version == "1.3.0-beta.10"
      check "per_page=1&page=1" in fake.requests[^1].target
      clearListingSizes()
      fake.route(prefix & "?per_page=1&page=1", reply(200, repeat(' ', 2500)))
      fake.route(prefix & "/latest", reply(200, $w.stable))  # starts the count again
      let before = fake.requests.len
      check "too large" in errorText(c.discoverRaw(dir))
      check fake.requests.len - before == 4

  test "prefixed short versions keep channel ordering and cache":
    withClient(c, dir):
      var w = newWorld()
      var stable = metadata("0.6").withLatest
      var beta = metadata("0.7-beta.10", true)
      for data in [stable, beta]:
        let old = data["tag_name"].getStr
        data["tag_name"] = %("studio-" & old)
        for asset in data["assets"]:
          asset["browser_download_url"] = %asset["browser_download_url"].getStr.replace(
            "/" & old & "/", "/studio-" & old & "/")
      w.stable = stable
      w.entries = @[beta, stable, metadata("0.7-beta.2", true)]
      let info = c.discover(dir, w)
      check info.choice(false).get.version == "0.6"
      check info.choice(true).get.version == "0.7-beta.10"
      check c.cachedInfo(app, dir, arch) == some(info)
      check c.cachedRelease(app, dir, arch) == some(info.stable.releaseOf)
      check info.stable.releaseOf.url.contains("/studio-v0.6/")

  test "unsupported tags keep the actionable discovery error":
    withClient(c, dir):
      var w = newWorld()
      var odd = w.stable.copy()
      odd["tag_name"] = %"nightly"
      w.stable = odd
      w.entries = @[odd]
      let text = errorText(c.discover(dir, w))
      check "AppImage" in text and "version tag" in text
      check not fileExists(infoFile(dir))

  test "a newer stable release replaces the preview and a designated Latest is preserved":
    withClient(c, dir):
      var w = newWorld()
      w.entries.add metadata("1.4.0")  # newer, but GitHub does not call it Latest
      var info = c.discover(dir, w)
      check info.choice(false).get.version == "1.2.3"
      check info.choice(true).get.version == "1.4.0"
      check not info.choice(true).releaseOf.isLatest
      check info.newerStable.get.version == "1.4.0"
      check c.cachedInfo(app, dir, arch) == some(info)
      let stable = metadata("1.3.0").withLatest
      w.stable = stable
      w.entries = @[stable, metadata("1.3.0-beta.10", true)]
      info = c.discover(dir, w)
      check info.choice(true).get.version == "1.3.0"
      check not info.choice(true).releaseOf.prerelease
      check info.newerStable.isNone

  test "only a preview needs the opt-in and an obsolete preview is not selected":
    withClient(c, dir):
      var w = newWorld()
      let beta = metadata("1.3.0-beta.10", true)
      w.stable = nil
      w.entries = @[beta]
      var info = c.discover(dir, w)
      check info.choice(false).isNone
      check "Only previews" in info.error(false)
      check info.choice(true).releaseOf.prerelease
      w = newWorld()
      w.entries = @[w.stable, metadata("1.2.0-beta.1", true)]
      check c.discover(dir, w).choice(true).get.version == "1.2.3"

  test "an unusable new preview is explained without falling back when opted in":
    withClient(c, dir):
      var w = newWorld()
      let broken = metadata("1.3.0-beta.10", true)
      broken["assets"] = newJArray()
      w.entries = @[broken, w.stable]
      let info = c.discover(dir, w)
      check info.choice(false).get.release.isSome
      check info.choice(true).get.release.isNone
      check info.error(true).len > 0
      check c.cachedRelease(previewApp, dir, arch).isNone
      check c.cachedInfo(app, dir, arch) == some(info)

  test "an offline refresh keeps the stale catalog and the download cache expires":
    withClient(c, dir):
      let w = newWorld()
      let info = c.discover(dir, w)
      let stale = epochTime() - 3600
      infoFile(dir).mutate(proc (data: JsonNode) = data["checked_at"] = %stale)
      let contents = readFile(infoFile(dir))
      let known = c.cachedInfo(app, dir, arch)
      check known.isSome
      check not known.get.fresh(c.status.now)
      let offline = deadClient(dir)
      defer: free(offline)
      expect Unreachable:
        discard offline.discoverRaw(dir, force = false)
      check readFile(infoFile(dir)) == contents
      for previews in [false, true]:
        var channel = app
        channel.includePrereleases = previews
        releaseCachePath(channel, dir, arch).mutate(
          proc (data: JsonNode) = data["checked_at"] = %stale)
        check c.cachedRelease(channel, dir, arch).isNone
      check c.cachedInfo(app, dir, arch).get.stable == info.stable

  test "a fresh catalog avoids the network and a manual refresh bypasses it":
    withClient(c, dir):
      let w = newWorld()
      let info = c.discover(dir, w)
      w.api()
      check c.discoverRaw(dir, force = false) == info
      check fake.hits(apiLatest) == 0 and fake.hits(apiList) == 0
      check c.requestStatus.label == "GitHub: cached"
      discard c.discoverRaw(dir, force = true)
      check fake.hits(apiList) == 1

  test "a corrupt or foreign catalog is rejected":
    withClient(c, dir):
      let w = newWorld()
      discard c.discover(dir, w)
      let path = infoFile(dir)
      let original = readFile(path)
      for stamp in ["null", "true", "NaN", "1e100", "\"now\"", "0", "-5", "[]"]:
        checkpoint stamp
        var data = parseJson(original)
        data["checked_at"] = %"STAMP"
        writeFile(path, ($data).replace("\"STAMP\"", stamp))
        check c.cachedInfo(app, dir, arch).isNone
      for channel in ["stable", "preview"]:
        var data = parseJson(original)
        data[channel]["release"]["url"] =
          %"https://github.com/other/app/releases/download/v1/a.AppImage"
        writeFile(path, $data)
        check c.cachedInfo(app, dir, arch).isNone
      writeFile(path, "[]")
      check c.cachedInfo(app, dir, arch).isNone
      writeFile(path, "not json")
      check c.cachedInfo(app, dir, arch).isNone
      writeFile(path, repeat(' ', maxMetadata + 1))
      check c.cachedInfo(app, dir, arch).isNone
      removeFile(path)
      check c.cachedInfo(app, dir, arch).isNone
      writeFile(path, original)
      check c.cachedInfo(app, dir, arch).isSome

  test "a saved catalog may be a few minutes ahead of the clock, not more":
    withClient(c, dir):
      let w = newWorld()
      discard c.discover(dir, w)
      let path = infoFile(dir)
      for (offset, ok) in [(0.0, true), (250.0, true), (400.0, false), (-86400.0, true)]:
        checkpoint $offset
        path.mutate(proc (data: JsonNode) = data["checked_at"] = %(epochTime() + offset))
        check c.cachedInfo(app, dir, arch).isSome == ok

  test "the saved shape is validated item by item":
    withClient(c, dir):
      let w = newWorld()
      discard c.discover(dir, w)
      let path = infoFile(dir)
      let original = readFile(path)
      template bad(label: string, change: untyped) =
        block:
          checkpoint label
          var data {.inject.} = parseJson(original)
          change
          writeFile(path, $data)
          check c.cachedInfo(app, dir, arch).isNone
      bad "no version": data["stable"].delete("version")
      bad "numeric version": data["stable"]["version"] = %5
      bad "bad version text": data["stable"]["version"] = %"nightly"
      bad "long version": data["stable"]["version"] = %("1." & repeat('1', 130))
      bad "version of another release": data["stable"]["version"] = %"9.9.9"
      bad "no error": data["stable"].delete("error")
      bad "error not text": data["stable"]["error"] = %5
      bad "long error": data["stable"]["error"] = %repeat('x', 4097)
      bad "build flag not bool": data["stable"]["build_required"] = %"yes"
      bad "build flag with a release": data["stable"]["build_required"] = %true
      bad "neither release nor error": data["stable"]["release"] = newJNull()
      bad "no release key": data["stable"].delete("release")
      bad "preview saved as stable": data["stable"] = data["preview"]
      bad "stable saved as preview": data["preview"] = data["stable"]
      bad "item not an object": data["preview"] = %[1]
      bad "variant of another build": data["build_variant"] = %"ubuntu24.04"
      bad "variant not text": data["build_variant"] = %5
      bad "nothing known":
        data["stable"] = newJNull()
        data["preview"] = newJNull()
        data["newer_stable"] = newJNull()
      # Older files may lack the optional keys.
      var data = parseJson(original)
      data.delete("newer_stable")
      data.delete("build_variant")
      data["stable"].delete("build_required")
      writeFile(path, $data)
      check c.cachedInfo(app, dir, arch).isSome
      var variant = app
      variant.buildVariant = "ubuntu24.04"
      check c.cachedInfo(variant, dir, arch).isNone  # a different file anyway
      check infoPath(variant, dir, arch) != infoPath(app, dir, arch)
      check infoPath(app, dir, arch) == dir / "photocraft-x86_64-catalog.json"
      check infoPath(variant, dir, arch) ==
        dir / ("photocraft-x86_64" & buildCacheSuffix(variant) & "-catalog.json")

  test "release notes are kept in the catalog and old catalogs still load":
    withClient(c, dir):
      var w = newWorld()
      let stable = w.stable.copy()
      stable["body"] = %"Stable notes"
      stable["published_at"] = %"2026-10-01T10:00:00Z"
      let beta = metadata("1.3.0-beta.10", true)
      beta["body"] = %"Beta notes"
      beta["published_at"] = %"2026-10-10T10:00:00Z"
      w.stable = stable
      w.entries = @[beta, stable]
      let info = c.discover(dir, w)
      check (info.stable.releaseOf.notes, info.stable.releaseOf.published) ==
        ("Stable notes", "2026-10-01")
      check info.preview.releaseOf.notes == "Beta notes"
      check c.cachedInfo(app, dir, arch) == some(info)
      let written = releaseCachePath(app, dir, arch)
      check c.cachedRelease(app, dir, arch) == some(info.stable.releaseOf)
      check "Stable notes" in readFile(written)
      let path = infoFile(dir)
      path.mutate(proc (data: JsonNode) =
        for channel in ["stable", "preview"]:
          data[channel]["release"].delete("notes")
          data[channel]["release"].delete("published"))
      let old = c.cachedInfo(app, dir, arch).get
      var plain = info.stable.releaseOf
      plain.notes = ""
      plain.published = ""
      check old.stable.releaseOf == plain
      check old.preview.releaseOf.notes == ""
      path.mutate(proc (data: JsonNode) = data["stable"]["release"]["notes"] = %*["not text"])
      check c.cachedInfo(app, dir, arch).get.stable.releaseOf.notes == ""
      let remembered = c.rememberRelease(app, info.stable.releaseOf, dir, arch)
      check remembered.get.stable.releaseOf.notes == "Stable notes"
      check c.cachedInfo(app, dir, arch).get.stable.releaseOf.notes == "Stable notes"

  test "the files a discovery leaves are the catalog and one release cache per channel":
    withClient(c, dir):
      let w = newWorld()
      let info = c.discover(dir, w)
      let known = parseJson(readFile(infoFile(dir)))
      check readFile(infoFile(dir)) == pretty(known, 2)
      for (previews, expected) in [(false, info.stable.releaseOf), (true, info.preview.releaseOf)]:
        var channel = app
        channel.includePrereleases = previews
        let saved = parseJson(readFile(releaseCachePath(channel, dir, arch)))
        check saved["checked_at"].getFloat == info.checkedAt
        check saved["release"] == expected.toJson
      check info.checkedAt <= epochTime() and info.checkedAt > epochTime() - 10
      # A channel without a release loses its old cache file.
      let broken = metadata("1.3.0-beta.10", true)
      broken["assets"] = newJArray()
      var w2 = newWorld()
      w2.entries = @[broken, w2.stable]
      let again = c.discover(dir, w2)
      check again.preview.get.release.isNone
      check fileExists(releaseCachePath(app, dir, arch))
      check not fileExists(releaseCachePath(previewApp, dir, arch))

  test "a catalog that cannot be written does not fail the discovery":
    withClient(c, dir):
      let w = newWorld()
      createDir(infoFile(dir))  # a folder where the file belongs
      let info = c.discover(dir, w)
      check info.choice(false).get.version == "1.2.3"
      check not fileExists(releaseCachePath(app, dir, arch))  # the loop stopped at the failure

  test "a rate-limited API is answered by the public pages with the same checksums":
    withClient(c, dir):
      let w = newWorld()
      let info = c.discover(dir, w)
      fake.route(apiLatest, limited())
      routePublic([("v1.3.0-beta.10", "Pre-release"), ("v1.2.3", "Latest")], "v1.2.3",
                  [info.stable.releaseOf, info.preview.releaseOf])
      let found = c.discoverRaw(dir)
      check found.stable == info.stable
      check found.preview == info.preview
      check "Source: Public GitHub pages." in c.detailsOf
      check limitsJson(dir).hasKey("api.github.com")

  test "when the public pages are limited too, both cooldowns are saved":
    withClient(c, dir):
      let w = newWorld()
      let info = c.discover(dir, w)
      fake.route(apiLatest, limited())
      fake.route(headLatest, limited())
      expect RateLimited:
        discard c.discoverRaw(dir)
      let saved = limitsJson(dir)
      check saved.hasKey("api.github.com") and saved.hasKey("github.com")
      check c.cachedInfo(app, dir, arch).get.stable == info.stable  # still the old catalog

  test "a persisted cooldown sends a restarted client to the public pages":
    withClient(c, dir):
      let w = newWorld()
      let info = c.discover(dir, w)
      let until = float(int(epochTime()) + 600)
      c.setRetryUntil("api.github.com", until)
      routePublic([("v1.3.0-beta.10", "Pre-release"), ("v1.2.3", "Latest")], "v1.2.3",
                  [info.stable.releaseOf, info.preview.releaseOf])
      discard c.discoverRaw(dir)
      let restarted = fake.newTestClient(dir)
      defer: free(restarted)
      w.api()
      discard restarted.discoverRaw(dir)
      check fake.hits(apiLatest) == 0 and fake.hits(apiList) == 0
      check "Source: Public GitHub pages." in restarted.detailsOf

  test "new download information updates one channel without faking freshness":
    withClient(c, dir):
      let w = newWorld()
      let info = c.discover(dir, w)
      var release = info.stable.releaseOf
      release.version = "1.3.0"
      release.name = release.name.replace("1.2.3", "1.3.0")
      release.url = release.url.replace("1.2.3", "1.3.0")
      let updated = c.rememberRelease(app, release, dir, arch).get
      check updated.stable.releaseOf == release
      check updated.preview == info.preview
      check updated.checkedAt == info.checkedAt
      check c.cachedInfo(app, dir, arch) == some(updated)
      # A preview and a stable release that is not "Latest" go to their own channels.
      var beta = info.preview.releaseOf
      beta.version = "1.3.0-beta.11"
      beta.name = beta.name.replace("beta.10", "beta.11")
      beta.url = beta.url.replace("beta.10", "beta.11")
      check c.rememberRelease(app, beta, dir, arch).get.preview.releaseOf == beta
      var newer = release
      newer.isLatest = false
      newer.version = "1.4.0"
      newer.name = newer.name.replace("1.3.0", "1.4.0")
      newer.url = newer.url.replace("1.3.0", "1.4.0")
      check c.rememberRelease(app, newer, dir, arch).get.newerStable.releaseOf == newer
      # An older fallback, or the stable release itself, never counts as newer.
      discard c.discover(dir, w)
      let before = c.cachedInfo(app, dir, arch).get
      var older = info.stable.releaseOf
      older.isLatest = false
      let same = c.rememberRelease(app, older, dir, arch).get
      check same.stable.releaseOf == older
      check same.newerStable == before.newerStable
      older.version = "1.1.0"
      older.name = older.name.replace("1.2.3", "1.1.0")
      older.url = older.url.replace("1.2.3", "1.1.0")
      check c.rememberRelease(app, older, dir, arch) == some(same)
      # Nothing saved, nothing to update.
      removeFile(infoFile(dir))
      check c.rememberRelease(app, release, dir, arch).isNone

  test "cancelling stops before any request":
    withClient(c, dir):
      let token = newCancelToken()
      defer: free(token)
      cancel(token)
      expect Cancelled:
        discard c.discoverReleases(app, token, dir, arch = arch)
      check fake.requests.len == 0
      check not fileExists(infoFile(dir))

suite "cheap checks":
  test "the Latest page unchanged reuses the saved information":
    withClient(c, dir):
      fakeNow = 1000
      c.status.setClock(fakeClock)
      let w = newWorld()
      let first = c.discover(dir, w)
      fakeNow += 10
      let info = c.cheap(dir, w, "v1.2.3")
      check fake.hits(apiList) == 0 and fake.hits(apiLatest) == 0
      check fake.hits(headLatest) == 1
      check (info.stable, info.preview, info.newerStable) ==
        (first.stable, first.preview, first.newerStable)
      check info.checkedAt > first.checkedAt
      check c.cachedInfo(app, dir, arch) == some(info)
      check "Source: GitHub release page." in c.detailsOf
      check "Most recent release result: storytold/photocraft" in c.detailsOf

  test "the API is asked when the tag changed or the answer is unclear":
    withClient(c, dir):
      var w = newWorld()
      discard c.discover(dir, w)
      for tag in ["v1.3.0", ""]:
        checkpoint tag
        let newest = metadata("1.3.0").withLatest
        w.stable = newest
        w.entries = @[newest]
        let info = c.cheap(dir, w, tag)
        check fake.hits(apiList) == 1
        check info.stable.get.version == "1.3.0"
      w = newWorld()
      discard c.discover(dir, w)  # back to 1.2.3

  test "a tag that names a different version asks the API, a tag with a prefix matches":
    withClient(c, dir):
      var w = newWorld()
      let stable = metadata("0.6").withLatest
      stable["tag_name"] = %"studio-v0.6"
      for asset in stable["assets"]:
        asset["browser_download_url"] = %asset["browser_download_url"].getStr.replace(
          "/v0.6/", "/studio-v0.6/")
      w.stable = stable
      w.entries = @[stable]
      discard c.discover(dir, w)
      discard c.cheap(dir, w, "studio-v0.6")
      check fake.hits(apiList) == 0
      discard c.cheap(dir, w, "studio-v0.6.1")
      check fake.hits(apiList) == 1

  test "a cheap check is skipped without saved information or when not asked":
    withClient(c, dir):
      let w = newWorld()
      discard c.cheap(dir, w, "v1.2.3")  # nothing saved yet
      check fake.hits(headLatest) == 0
      check fake.hits(apiList) == 1
      routeLatestTag("v1.2.3")
      routeFeed(some(@["v1.2.3"]))
      discard c.discover(dir, w, force = true)  # not asked to be cheap
      check fake.hits(headLatest) == 0 and fake.hits(feedKey) == 0
      check fake.hits(apiList) == 1

  test "a fresh catalog needs no request at all, even when cheap":
    withClient(c, dir):
      let w = newWorld()
      discard c.discover(dir, w)
      routeLatestTag("v1.2.3")
      w.api()
      discard c.discoverRaw(dir, force = false, cheap = true)
      check fake.hits(headLatest) == 0
      check fake.hits(apiLatest) == 0 and fake.hits(apiList) == 0

  test "apps with previews use the feed and skip the API when nothing is newer":
    withClient(c, dir):
      fakeNow = 1000
      c.status.setClock(fakeClock)
      let w = newWorld()
      let first = c.discover(dir, w)  # knows 1.2.3 and 1.3.0-beta.10
      for tags in [@["v1.3.0-beta.10", "v1.2.3"], @["v1.2.3"], @["v1.3.0-beta.2", "v1.2.0"]]:
        checkpoint $tags
        fakeNow += 10
        let info = c.withPreviews(dir, w, some(tags))
        check fake.hits(feedKey) == 1
        check fake.hits(apiList) == 0
        check (info.stable, info.preview) == (first.stable, first.preview)
        check info.checkedAt > first.checkedAt
        check "Source: GitHub release feed." in c.detailsOf
      check fake.hits(apiLatest) == 0

  test "apps with previews ask the API when the feed shows something newer or is unclear":
    withClient(c, dir):
      var w = newWorld()
      discard c.discover(dir, w)
      let newer = metadata("1.3.0-beta.11", true)
      for tags in [some(@["v1.3.0-beta.11", "v1.2.3"]), some(@["v1.3.0"]), none(seq[string]),
                   some(newSeq[string]()), some(@["nightly"])]:
        checkpoint $tags
        w.entries = @[newer, w.stable]
        let info = c.withPreviews(dir, w, tags)
        check fake.hits(apiList) == 1
        check info.preview.get.version == "1.3.0-beta.11"
        w = newWorld()
        discard c.discover(dir, w)

  test "the feed is not used without saved information":
    withClient(c, dir):
      let w = newWorld()
      discard c.withPreviews(dir, w, some(@["v1.2.3"]))
      check fake.hits(feedKey) == 0
      check fake.hits(apiList) == 1

  test "unreachable and server errors during inspection keep the saved catalog":
    withClient(c, dir):
      let w = newWorld()
      let saved = c.discover(dir, w)
      let noDigest = w.stable.copy()
      noDigest["assets"][0]["digest"] = %""
      let sums = "github.com/storytold/photocraft/releases/download/v1.2.3/SHA256SUMS.txt"
      check fileExists(releaseCachePath(app, dir, arch))
      for failure in ["Unreachable", "ServerError"]:
        checkpoint failure
        var broken = newWorld()
        broken.stable = noDigest
        broken.entries = @[noDigest]
        broken.api()
        if failure == "Unreachable": fake.route(sums, reply(raw = "garbage"))
        else: fake.route(sums, reply(503))
        if failure == "Unreachable":
          expect Unreachable:
            discard c.discoverRaw(dir)
        else:
          expect ServerError:
            discard c.discoverRaw(dir)
        check c.cachedInfo(app, dir, arch) == some(saved)
        check c.cachedRelease(app, dir, arch) == some(saved.stable.releaseOf)

  test "options that failed are checked again unless a build choice is required":
    withClient(c, dir):
      var w = newWorld()
      let fullStable = w.stable.copy()
      let fullBeta = w.entries[0].copy()
      let noAssets = fullStable.copy()
      noAssets["assets"] = newJArray()
      w.stable = noAssets
      w.entries = @[noAssets]
      let first = c.discover(dir, w)
      check first.stable.get.release.isNone
      w.stable = fullStable
      w.entries = @[fullBeta, fullStable]
      var info = c.cheap(dir, w, "v1.2.3")
      check fake.hits(apiList) == 1
      check info.stable.get.release.isSome

      let noPreview = fullBeta.copy()
      noPreview["assets"] = newJArray()
      w.entries = @[noPreview, fullStable]
      discard c.discover(dir, w)
      w.entries = @[fullBeta, fullStable]
      info = c.withPreviews(dir, w, some(@["v1.3.0-beta.10", "v1.2.3"]))
      check fake.hits(apiList) == 1
      check info.preview.get.release.isSome

      # Two builds to choose from: nothing a re-check could settle, so no API request.
      let ambiguous = fullStable.copy()
      let base = ambiguous["assets"][0]
      let prefix = base["browser_download_url"].getStr.rsplit('/', 1)[0]
      ambiguous["assets"] = %*[
        {"name": "A-x64.AppImage", "browser_download_url": prefix & "/A-x64.AppImage",
         "size": base["size"], "digest": base["digest"]},
        {"name": "B-x64.AppImage", "browser_download_url": prefix & "/B-x64.AppImage",
         "size": base["size"], "digest": "sha256:" & "0".repeat(64)}]
      w.stable = ambiguous
      w.entries = @[ambiguous]
      let saved = c.discover(dir, w)
      check saved.stable.get.buildRequired
      check saved.stable.get.release.isNone
      info = c.cheap(dir, w, "v1.2.3")
      check fake.hits(headLatest) == 1
      check fake.hits(apiList) == 0
      check info.stable.get.buildRequired

suite "unchangedSource":
  proc known(release = true, buildRequired = false): ReleaseInfo =
    let r = initRelease("1.2.3", "a", "https://github.com/storytold/photocraft/releases/download/v1.2.3/a", 1, "x")
    ReleaseInfo(stable: some(ReleaseOption(version: "1.2.3",
      release: (if release: some(r) else: none(Release)),
      error: (if release: "" else: "no file"), buildRequired: buildRequired)),
      checkedAt: 1)

  test "stable-only apps compare the Latest page":
    withClient(c, dir):
      routeLatestTag("v1.2.3")
      check c.unchangedSource(app, known()) == some(rsReleasePage)
      routeLatestTag("studio-v1.2.3")
      check c.unchangedSource(app, known()) == some(rsReleasePage)
      routeLatestTag("v1.2.4")
      check c.unchangedSource(app, known()).isNone
      routeLatestTag("")
      check c.unchangedSource(app, known()).isNone
      routeLatestTag("nightly")
      check c.unchangedSource(app, known()).isNone

  test "nothing is claimed when the known option has no release and needs no build choice":
    withClient(c, dir):
      routeLatestTag("v1.2.3")
      check c.unchangedSource(app, known(release = false)).isNone
      check c.unchangedSource(app, known(release = false, buildRequired = true)) ==
        some(rsReleasePage)
      check c.unchangedSource(app, ReleaseInfo()).isNone
      check fake.hits(headLatest) == 1

  test "apps with previews compare the feed and never the Latest page":
    withClient(c, dir):
      let info = known()
      for (tags, expected) in [(some(@["v1.2.3"]), true), (some(@["v1.2.0", "v1.1.0"]), true),
                               (some(@["v1.2.4"]), false), (some(newSeq[string]()), false),
                               (none(seq[string]), false), (some(@["nightly", "v1.2.3"]), true)]:
        checkpoint $tags
        routeFeed(tags)
        let source = c.unchangedSource(previewApp, info)
        check source == (if expected: some(rsFeed) else: none(ReleaseSource))
      check fake.hits(headLatest) == 0

  test "cancelling is honoured before the request":
    withClient(c, dir):
      let token = newCancelToken()
      defer: free(token)
      cancel(token)
      expect Cancelled:
        discard c.unchangedSource(app, known(), token)
      expect Cancelled:
        discard c.unchangedSource(previewApp, known(), token)
      check fake.requests.len == 0

suite "inspectEntries":
  proc entries(items: varargs[JsonNode]): seq[JsonNode] = @items

  test "drafts, foreign values and other repositories' flags are ignored":
    withClient(c, dir):
      fake.route(apiLatest, reply(404))
      let stable = metadata("1.2.3").withLatest
      let draft = metadata("1.9.0", draft = true)
      let odd = metadata("1.8.0")
      odd["prerelease"] = %"yes"  # neither true nor false: in no channel
      let info = c.inspectEntries(previewApp, entries(draft, newJInt(5), odd, stable),
                                  arch = arch)
      check info.stable.get.version == "1.2.3"
      check info.preview.isNone
      check info.newerStable.isNone
      check info.buildVariant == ""

  test "a stable release GitHub does not call Latest is the newer-stable channel":
    withClient(c, dir):
      let stable = metadata("1.2.3").withLatest
      let newer = metadata("1.4.0")
      newer["is_latest"] = %false
      let info = c.inspectEntries(previewApp, entries(newer, stable), arch = arch)
      check info.stable.get.version == "1.2.3"
      check info.newerStable.get.version == "1.4.0"
      check info.preview.isNone
      # Older than the stable release, it is not interesting.
      let older = metadata("1.0.0")
      older["is_latest"] = %false
      check c.inspectEntries(previewApp, entries(older, stable), arch = arch).newerStable.isNone
      # Without a designated Latest the newest stable release is the stable channel.
      let plain = c.inspectEntries(previewApp, entries(metadata("1.0.0"), metadata("1.4.0")),
                                   arch = arch)
      check plain.stable.get.version == "1.4.0"
      check plain.newerStable.isNone

  test "problems with one channel are kept with that channel":
    withClient(c, dir):
      let stable = metadata("1.2.3").withLatest
      let beta = metadata("1.3.0-beta.1", true)
      beta["assets"] = %*[{"name": "notes.txt", "browser_download_url": "x", "size": 1}]
      let info = c.inspectEntries(previewApp, entries(beta, stable), arch = arch)
      check info.stable.get.release.isSome
      check info.preview.get.release.isNone
      check info.preview.get.error.len > 0
      check not info.preview.get.buildRequired
      # Long messages are cut to 4096 characters.
      check info.preview.get.error.len <= 4096

  test "a missing checksum is a channel error, not a failure":
    withClient(c, dir):
      let stable = metadata("1.2.3").withLatest
      stable["assets"][0]["digest"] = %""
      fake.route("github.com/storytold/photocraft/releases/download/v1.2.3/SHA256SUMS.txt",
                 reply(404))
      let info = c.inspectEntries(previewApp, entries(stable), arch = arch)
      check info.stable.get.release.isNone
      check "SHA-256" in info.stable.get.error

  test "nothing readable raises the first problem or a general message":
    withClient(c, dir):
      check errorText(c.inspectEntries(previewApp, [], arch = arch)) ==
        "No published release with a supported version was found."
      check errorText(c.inspectEntries(previewApp, entries(metadata("1.0.0", draft = true)),
                                       arch = arch)) ==
        "No published release with a supported version was found."
      let odd = metadata("1.0.0")
      odd["tag_name"] = %"nightly"
      check "version tag" in errorText(c.inspectEntries(previewApp, entries(odd), arch = arch))

  test "network failures and limits propagate instead of becoming channel errors":
    withClient(c, dir):
      let stable = metadata("1.2.3").withLatest
      stable["assets"][0]["digest"] = %""
      let sums = "github.com/storytold/photocraft/releases/download/v1.2.3/SHA256SUMS.txt"
      fake.route(sums, reply(503))
      expect ServerError:
        discard c.inspectEntries(previewApp, entries(stable), arch = arch)
      fake.route(sums, reply(429, "", {"Retry-After": "300"}))
      expect RateLimited:
        discard c.inspectEntries(previewApp, entries(stable), arch = arch)

  test "files of another repository are an error unless GitHub moved the repository":
    withClient(c, dir):
      let stable = metadata("1.2.3").withLatest
      stable["assets"][0]["browser_download_url"] = %"https://github.com/new/home/releases/download/v1.2.3/Vendor-1.2.3-x64.AppImage"
      fake.route("HEAD github.com/storytold/photocraft",
                 reply(301, headers = {"Location": "https://github.com/new/home"}))
      expect RepositoryMoved:
        discard c.inspectEntries(previewApp, entries(stable), arch = arch)
      fake.route("HEAD github.com/storytold/photocraft",
                 reply(301, headers = {"Location": "https://github.com/someone/else"}))
      expect RepositoryMismatch:
        discard c.inspectEntries(previewApp, entries(stable), arch = arch)

  test "cancelling is honoured before the first channel":
    withClient(c, dir):
      let token = newCancelToken()
      defer: free(token)
      cancel(token)
      expect Cancelled:
        discard c.inspectEntries(previewApp, entries(metadata("1.2.3").withLatest), token,
                                 arch = arch)
      check fake.requests.len == 0

suite "builds":
  test "discovery retains both channels and caches the missing-build attention":
    withClient(c, dir):
      let who = chosenBambu()
      let stable = bambuMetadata()
      let beta = bambuMetadata("02.09.00.12", preview = true)
      routeBambu(stable, [stable, beta])
      let info = c.discoverRaw(dir, who, force = false)
      check "ubuntu24.04" in info.choice(false).releaseOf.name
      check info.choice(true).get.version == "02.09.00.12"
      let other = chosenBambu(index = 0)
      let otherInfo = c.discoverRaw(dir, other, force = false)
      check "ubuntu22.04" in otherInfo.stable.releaseOf.name
      check infoPath(who, dir, arch) != infoPath(other, dir, arch)
      check c.cachedInfo(who, dir, arch) == some(info)
      check info.buildVariant == who.buildVariant
      let missing = bambuMetadata("02.10.00.0", variants = ["22.04"])
      routeBambu(missing, [missing])
      let found = c.discoverRaw(dir, who, force = true)
      check found.stable.get.buildRequired
      check found.stable.get.release.isNone
      check found.stable.get.error.len > 0
      check c.cachedInfo(who, dir, arch) == some(found)
      check c.cachedRelease(who, dir, arch).isNone

  test "a renamed preview build asks for confirmation and retains both channels":
    withClient(c, dir):
      let stable = bambuMetadata()
      let preview = bambuMetadata("02.08.04.57", preview = true)
      for asset in preview["assets"]:
        for key in ["name", "browser_download_url"]:
          asset[key] = %asset[key].getStr.replace("ubuntu22.04", "ubu22").replace("ubuntu24.04", "ubu24")
      routeBambu(stable, [stable, preview])
      let first = c.discoverRaw(dir, chosenBambu(), force = false)
      check first.choice(false).get.release.isSome
      check first.choice(true).get.buildRequired
      var wide = bambu
      wide.includePrereleases = true
      var failure: ref BuildChoiceRequired
      try:
        discard selectRelease(wide, preview, arch)
      except BuildChoiceRequired as e:
        failure = e
      check failure != nil
      wide.buildVariant = failure.choices[1].pattern
      let second = c.discoverRaw(dir, wide, force = false)
      check "ubu24" in second.choice(true).releaseOf.name
      check second.stable.get.buildRequired

  test "a newer release without a Linux AppImage falls back to the newest one that has one":
    withClient(c, dir):
      let older = bambuMetadata("02.09.02.62")
      let preview = bambuMetadata("02.08.04.57", preview = true)
      var winOnly = bambuMetadata("02.09.02.65")
      winOnly["assets"] = %*[{
        "name": "Bambu_Studio_v02.09.02.65.exe",
        "browser_download_url": "https://github.com/" & bambu.repo &
          "/releases/download/v02.09.02.65/Bambu_Studio_v02.09.02.65.exe",
        "size": 1000,
      }]
      let who = chosenBambu(older)
      routeBambu(winOnly, [winOnly, older, preview])
      let info = c.discoverRaw(dir, who, force = true)
      check info.stable.isSome
      check info.stable.get.version == "02.09.02.62"
      check info.stable.get.release.isSome
      check info.stable.get.error == ""
      check info.stable.get.skippedVersion == "02.09.02.65"
      check info.newerStable.isNone  # skipped is_latest must not re-appear in newer_stable
      check info.choice(false).get.version == "02.09.02.62"
      check info.choice(true).get.version == "02.09.02.62"
      # Round-trips through the catalog cache and rejects invalid skipped_version
      check c.cachedInfo(who, dir, arch) == some(info)
      let path = infoPath(who, dir, arch)
      let saved = readFile(path)
      check "\"skipped_version\": \"02.09.02.65\"" in saved
      path.mutate(proc (data: JsonNode) = data["stable"]["skipped_version"] = %"not-a-version")
      check c.cachedInfo(who, dir, arch).isNone
      writeFile(path, saved)
      # If NO release in the channel has an AppImage, keep the original error from the newest
      routeBambu(winOnly, [winOnly])
      let noneFound = c.discoverRaw(dir, who, force = true)
      check noneFound.stable.isSome
      check noneFound.stable.get.version == "02.09.02.65"
      check noneFound.stable.get.release.isNone
      check "No supported x86_64 AppImage" in noneFound.stable.get.error
      check noneFound.stable.get.skippedVersion == ""

  test "public page discovery also falls back when the newest release has no AppImage":
    withClient(c, dir):
      let older = metadata("1.2.3")
      let olderRel = selectRelease(app, older, arch)
      fake.route(apiLatest, limited())
      routePublic([("v1.3.0", "Latest"), ("v1.2.3", "")], "v1.3.0", [olderRel])
      fake.route("github.com/" & app.repo & "/releases/expanded_assets/v1.3.0",
        reply(200, "<a href=\"/" & app.repo & "/releases/download/v1.3.0/app-win.exe\">exe</a>"))
      let info = c.discoverRaw(dir, force = true)
      check info.stable.isSome
      check info.stable.get.version == "1.2.3"
      check info.stable.get.release.isSome
      check info.stable.get.skippedVersion == "1.3.0"
      check info.newerStable.isNone

suite "status through discovery":
  test "API, cache failure and public fallback preserve the check times":
    withClient(c, dir):
      let stable = metadata("1.2.3").withLatest
      var w = newWorld()
      w.stable = stable
      w.entries = @[stable]
      let info = c.discover(dir, w, force = false)
      check "Source: GitHub API." in c.detailsOf
      let checked = c.detailsOf.split("Last successful release check:")[1]
      w.api()
      check c.discoverRaw(dir, force = false) == info
      check fake.hits(apiList) == 0
      check c.requestStatus.label == "GitHub: cached"
      let details = c.detailsOf
      check ("Last successful release check:" & checked) in details
      # A failed refresh leaves the report as it was.
      fake.route(apiLatest, reply(500))
      expect ServerError:
        discard c.discoverRaw(dir, force = true)
      check c.detailsOf == details
      # The public pages report themselves.
      fake.route(apiLatest, limited())
      routePublic([("v1.2.3", "Latest")], "v1.2.3", [info.stable.releaseOf])
      discard c.discoverRaw(dir, force = true)
      check "Source: Public GitHub pages." in c.detailsOf
      check c.requestStatus.limited

fake.stopFake()
