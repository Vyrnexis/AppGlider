## Tests of github/download: the release cache, `latestRelease` and the verified
## streaming download. Every request goes to the fake GitHub server.
##
## Ported from the download.py halves of test_releases.py, test_prereleases.py,
## test_builds.py, test_discovery.py and test_github_status.py, including the
## cache and public-page halves that tassets.nim and tpages.nim left for here.
## Python patched `versions.architecture`; these tests pass `arch` instead, so
## they run the same on any CPU.
##
## Not ported: the cases that only exercise `http` (tests/thttp.nim), `pages`
## (tests/tpages.nim) or library installs, which need the install layer.
## Added: the checks Python left to its mocks (digest, size, cancel, fsync'd
## bytes on disk, exact messages, the cache file shapes).

import std/[json, options, os, sequtils, strutils, tables, times, unittest]
import nimcrypto/[hash, sha2, utils]
import appglider/core/[cancel, catalog]
import appglider/github/[assets, download, http, pages, status, versions]
import ./fakegithub
import ./helpers

const arch = "x86_64"

var fake = startFake()

let
  app = customApp("storytold/photocraft", "PhotoCraft")
  previewApp = customApp("storytold/photocraft", "PhotoCraft", includePrereleases = true)
  apiLatest = "api.github.com/repos/storytold/photocraft/releases/latest"
  apiList = "api.github.com/repos/storytold/photocraft/releases?per_page=20&page=1"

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

proc swapCase(s: string): string =
  for c in s:
    result.add (if c in {'a'..'z'}: c.toUpperAscii elif c in {'A'..'Z'}: c.toLowerAscii else: c)

proc appimage(extra = "test payload"): string =
  ## Bytes that look like an AppImage; only their size and digest matter here.
  "\x7fELF\x02\x01\x00\x00AI\x02" & extra

proc releaseFor(version: string, data: string, forArch = arch): Release =
  let name = "photocraft-" & version & "-linux-" & forArch & ".AppImage"
  initRelease(version, name, "https://github.com/storytold/photocraft/releases/download/v" &
              version & "/" & name, data.len, sha256Hex(data))

let release = releaseFor("1.2.3", appimage())

proc releaseJson(r: Release, tag = "", prerelease = false): JsonNode =
  ## The API's form of a release with one AppImage.
  %*{
    "tag_name": (if tag.len > 0: tag else: "v" & r.version),
    "prerelease": prerelease,
    "body": r.notes,
    "published_at": (if r.published.len > 0: r.published & "T10:00:00Z" else: ""),
    "assets": [{"name": r.name, "browser_download_url": r.url, "size": r.size,
                "digest": "sha256:" & r.sha256}],
  }

proc routeApi(r: Release) =
  fake.route(apiLatest, reply(200, $releaseJson(r)))

proc pathOf(url: string): string = url["https://".len .. ^1]

proc escapeHtml(s: string): string =
  s.multiReplace(("&", "&amp;"), ("<", "&lt;"), (">", "&gt;"), ("\"", "&quot;"), ("'", "&#x27;"))

proc publicAssets(r: Release, digest = true): string =
  result = "<li><a href=\"" & escapeHtml(r.url) & "\">" & escapeHtml(r.name) & "</a>"
  if digest:
    result.add "<clipboard-copy aria-label=\"Copy to clipboard digest for " & escapeHtml(r.name) &
      "\" value=\"sha256:" & r.sha256 & "\"></clipboard-copy>"
  result.add "</li>"

proc releaseListHtml(tags: openArray[(string, string)], repo = "storytold/photocraft"): string =
  ## One section per (tag, label); the label is "Latest", "Pre-release" or "".
  for (tag, label) in tags:
    result.add "<section data-release-anchor=\"release-" & escapeHtml(tag) & "\">" &
      "<a href=\"https://github.com/" & repo & "/releases/tag/" & escapeHtml(tag) &
      "\">Release " & escapeHtml(tag) & "</a>" &
      "<span class=\"Label Label--success\">" & label & "</span></section>"

proc routeLatest(repo, tag: string) =
  let page = "https://github.com/" & repo & "/releases/tag/" & tag
  fake.route("HEAD github.com/" & repo & "/releases/latest", reply(302, "", {"Location": page}))
  fake.route(page.pathOf, reply(200, "tag page"))

proc routeSize(url: string, length: string) =
  fake.route("HEAD " & url.pathOf, reply(200, "", {"Content-Length": length}, noLength = true))

proc routePublic(r: Release, tag = "") =
  ## The public pages for a stable release.
  let name = if tag.len > 0: tag else: "v" & r.version
  routeLatest("storytold/photocraft", name)
  fake.route("github.com/storytold/photocraft/releases/expanded_assets/" & quoteComponent(name),
             reply(200, publicAssets(r)))
  routeSize(r.url, $r.size)

proc cacheFile(dir: string, forApp = app, forArch = arch): string =
  releaseCachePath(forApp, dir, forArch)

proc writeCache(dir: string, r: Release, checkedAt = epochTime(), forApp = app,
                forArch = arch) =
  writeFile(cacheFile(dir, forApp, forArch),
            $(%*{"checked_at": checkedAt, "release": r.toJson}))

proc limitsOf(dir: string): JsonNode = parseJson(readFile(dir / "limits.json"))

proc deadClient(dir: string): GitHubClient =
  ## A client whose server is gone: every request fails like a lost connection.
  let gone = startFake()
  let port = gone.port
  stopFake(gone)
  result = newGitHubClient(dir)
  result.setTestOrigin(port)
  result.setRetryDelays(@[0.01, 0.02])

proc assertReleasePaths(c: GitHubClient, dir: string, who: App, data: JsonNode,
                        expected: Release, forArch: string) =
  ## Selection, the API, the public pages and the saved cache agree on one release.
  let tag = data["tag_name"].getStr
  var fallback = expected
  fallback.url = who.sourceUrl & "/releases/download/" & quoteComponent(tag) & "/" & expected.name
  check selectRelease(who, data, forArch) == expected
  fake.clearRoutes()
  fake.route("api.github.com/repos/" & who.repo & "/releases/latest", reply(200, $data))
  check c.apiRelease(who, arch = forArch) == expected
  fake.clearRoutes()
  routeLatest(who.repo, tag)
  fake.route("github.com/" & who.repo & "/releases/expanded_assets/" & quoteComponent(tag),
             reply(200, publicAssets(fallback)))
  routeSize(fallback.url, $expected.size)
  check c.pageRelease(who, arch = forArch) == fallback
  check fake.requests[^1].meth == "HEAD"
  check fake.requests[^1].target == fallback.url["https://github.com".len .. ^1]
  writeCache(dir, expected, forApp = who, forArch = forArch)
  check cacheFile(dir, who, forArch) == dir / (who.id & "-" & forArch & ".json")
  check c.cachedRelease(who, dir, forArch) == some(expected)

proc assetFor(r: Release, name: string): JsonNode =
  %*{"name": name, "browser_download_url": r.url.rsplit('/', 1)[0] & "/" & name,
     "size": r.size, "digest": "sha256:" & r.sha256}

proc cancelSoon(token: CancelToken) {.thread.} =
  sleep(30)
  cancel(token)

suite "the release cache":
  test "the cache file is named and shaped like the Python app's":
    withClient(c, dir):
      check cacheFile(dir) == dir / "photocraft-x86_64.json"
      check releaseCachePath(previewApp, dir, "aarch64") == dir / "photocraft-aarch64-prereleases.json"
      var variant = app
      variant.buildVariant = "ubuntu24.04"
      let suffix = buildCacheSuffix(variant)
      check suffix.startsWith("-build-") and suffix.len == 7 + 16
      check releaseCachePath(variant, dir, arch) == dir / ("photocraft-x86_64" & suffix & ".json")
      check releaseCachePath(app, dir) == dir / ("photocraft-" & architecture() & ".json")
      routeApi(release)
      check c.latestRelease(app, cacheDir = dir, arch = arch) == release
      let saved = parseJson(readFile(cacheFile(dir)))
      check saved.len == 2
      check saved["checked_at"].kind == JFloat
      check abs(saved["checked_at"].getFloat - epochTime()) < 5
      check saved["release"] == release.toJson
      check toSeq(saved["release"].keys) == @["version", "name", "url", "size", "sha256",
        "prerelease", "is_latest", "notes", "published"]

  test "the same release is found by selection, API, public pages and cache":
    withClient(c, dir):
      let data = releaseJson(release)
      assertReleasePaths(c, dir, app, data, release, arch)

  test "prefixed, short and slash tags agree across the discovery paths":
    let cad = customApp("getcadcraft/studio")
    let name = "CadCraft-Studio-0.6-x86_64.AppImage"
    let sum = "0730125c546d3764e4171c445e6f163f6642116f2b2978e7943f232f34d5e12a"
    for (tag, version) in [("studio-v0.6.0", "0.6.0"), ("studio-v0.6", "0.6"),
                           ("studio/v0.6.0", "0.6.0")]:
      withClient(c, dir):
        let url = cad.sourceUrl & "/releases/download/" & quoteComponent(tag) & "/" & name
        let expected = initRelease(version, name, url, 106793464, sum)
        let data = %*{"tag_name": tag, "assets": [{"name": name, "browser_download_url": url,
                      "size": expected.size, "digest": "sha256:" & sum}]}
        assertReleasePaths(c, dir, cad, data, expected, "x86_64")
        # Without a digest the manifest supplies it, from the same quoted tag.
        let without = initRelease(version, name, url, 106793464, "")
        fake.clearRoutes()
        fake.route("github.com/getcadcraft/studio/releases/download/" & quoteComponent(tag) &
                   "/SHA256SUMS.txt", reply(200, sum & " *" & name))
        check c.withChecksum(cad, tag, without) == expected
        check fake.requests.len == 1
        # A link that names another tag is not this release.
        var bad = data
        bad["assets"][0]["browser_download_url"] = %url.replace(quoteComponent(tag), version)
        check "repository" in errorText(selectRelease(cad, bad, "x86_64"))

  test "an unescaped slash in a saved link still loads":
    withClient(c, dir):
      let cad = customApp("getcadcraft/studio")
      let name = "CadCraft-Studio-0.6-x86_64.AppImage"
      let unescaped = initRelease("0.6.0", name,
        cad.sourceUrl & "/releases/download/studio/v0.6.0/" & name, 100, "a".repeat(64))
      writeCache(dir, unescaped, forApp = cad)
      check c.cachedRelease(cad, dir, "x86_64") == some(unescaped)

  test "the Cura asset page, its API answer and the cache agree":
    withClient(c, dir):
      let cura = customApp("https://github.com/Ultimaker/Cura")
      let name = "UltiMaker-Cura-5.13.0-linux-X64.AppImage"
      let url = "https://github.com/Ultimaker/Cura/releases/download/5.13.0/" & name
      let sum = "100f068127b2598167f00ba4db0e0699ded45adf97bbab2d22ff171a1e1ecc40"
      let expected = initRelease("5.13.0", name, url, 334154232, sum)
      let data = %*{"tag_name": "5.13.0", "assets": [
        {"name": name & ".asc", "browser_download_url": url & ".asc", "size": 10,
         "digest": "sha256:" & "0".repeat(64)},
        {"name": name, "browser_download_url": url, "size": expected.size,
         "digest": "sha256:" & sum}]}
      fake.route("api.github.com/repos/" & cura.repo & "/releases/latest", reply(200, $data))
      check c.apiRelease(cura, arch = "x86_64") == expected
      # The API is out of allowance, so the public page answers and is remembered.
      fake.clearRoutes()
      fake.route("api.github.com/repos/" & cura.repo & "/releases/latest", reply(429, "",
        {"Retry-After": "300"}))
      fake.route("HEAD github.com/" & cura.repo & "/releases/latest", reply(302, "",
        {"Location": cura.sourceUrl & "/releases/tag/5.13.0"}))
      fake.route("github.com/" & cura.repo & "/releases/tag/5.13.0", reply(200, "page"))
      fake.route("github.com/" & cura.repo & "/releases/expanded_assets/5.13.0",
                 reply(200, readFixture("cura-release-assets.html")))
      routeSize(url, "334154232")
      let found = c.latestRelease(cura, cacheDir = dir, arch = "x86_64")
      check found == expected
      check fake.hits("github.com/" & cura.repo & "/releases/expanded_assets/5.13.0") == 1
      check fake.requests[^1].meth == "HEAD"
      check c.cachedRelease(cura, dir, "x86_64") == some(found)
      writeCache(dir, expected, forApp = cura)
      check c.cachedRelease(cura, dir, "x86_64") == some(expected)

  test "names without linux work for the API, the public pages and the cache":
    withClient(c, dir):
      for name in ["photocraft-1.2.3-" & arch & ".AppImage", "photocraft-" & arch & ".AppImage"]:
        var named = release
        named.name = name
        named.url = release.url.rsplit('/', 1)[0] & "/" & name
        let data = %*{"tag_name": "v1.2.3", "assets": [{"name": name,
          "browser_download_url": named.url, "size": named.size, "digest": "sha256:" & named.sha256}]}
        assertReleasePaths(c, dir, app, data, named, arch)
        check "AppImage filename" in errorText(selectRelease(app, data, "aarch64"))

  test "mixed-case names keep the actual download name":
    withClient(c, dir):
      let mit = customApp("https://github.com/mitcad/Mitcad")
      let name = "Mitcad-0.13.1-" & arch & ".AppImage"
      let url = "https://github.com/mitcad/Mitcad/releases/download/v0.13.1/" & name
      let expected = initRelease("0.13.1", name, url, release.size, release.sha256)
      var asset = %*{"name": name, "browser_download_url": url, "size": expected.size,
                     "digest": "sha256:" & expected.sha256}
      let data = %*{"tag_name": "v0.13.1", "assets": [newJNull(), {"name": newJNull()}, asset]}
      assertReleasePaths(c, dir, mit, data, expected, arch)
      check "AppImage filename" in errorText(selectRelease(mit, data, "aarch64"))
      data["assets"][2]["browser_download_url"] = %(url.rsplit('/', 1)[0] & "/" & name.toLowerAscii)
      check "repository" in errorText(selectRelease(mit, data, arch))

  test "CPU aliases work for the API, the public pages and the cache":
    withClient(c, dir):
      let earth = customApp("https://github.com/therichronicles/EarthCraft")
      for (forArch, alias) in [("x86_64", "x64"), ("x86_64", "amd64"), ("aarch64", "arm64")]:
        let name = "earthcraft-0.2.0-linux-" & alias & ".AppImage"
        let url = earth.sourceUrl & "/releases/download/v0.2.0/" & name
        let expected = initRelease("0.2.0", name, url, 100, release.sha256)
        let asset = %*{"name": name, "browser_download_url": url, "size": 100,
                       "digest": "sha256:" & release.sha256}
        let data = %*{"tag_name": "v0.2.0", "assets": [asset]}
        assertReleasePaths(c, dir, earth, data, expected, forArch)
        let other = if forArch == "x86_64": "aarch64" else: "x86_64"
        check "AppImage filename" in errorText(selectRelease(earth, data, other))
        var zsync = asset.copy()
        zsync["name"] = %(name & ".zsync")
        zsync["browser_download_url"] = %(url & ".zsync")
        check "AppImage filename" in errorText(
          selectRelease(earth, %*{"tag_name": "v0.2.0", "assets": [zsync]}, forArch))
        var canonical = asset.copy()
        canonical["name"] = %name.replace(alias, forArch)
        canonical["browser_download_url"] = %url.replace(alias, forArch)
        check selectRelease(earth, %*{"tag_name": "v0.2.0", "assets": [asset, canonical]},
                            forArch).name == canonical["name"].getStr

  test "the build chosen for an app has its own cache and agrees with the API":
    withClient(c, dir):
      let bambu = customApp("bambulab/BambuStudio", "Bambu Studio")
      var items = newJArray()
      for variant in ["22.04", "24.04"]:
        let name = "BambuStudio_ubuntu" & variant & "-v02.08.02.61-20260820225108.AppImage"
        let payload = appimage("test payload " & name)
        items.add %*{"name": name, "browser_download_url":
          bambu.sourceUrl & "/releases/download/v02.08.02.61/" & name, "size": payload.len,
          "digest": "sha256:" & sha256Hex(payload)}
      let data = %*{"tag_name": "v02.08.02.61", "prerelease": false, "is_latest": true,
                    "assets": items}
      proc chosen(index: int): App =
        result = bambu
        result.buildVariant = assetVariant(items[index]["name"].getStr, "02.08.02.61")
      let (second, first) = (chosen(1), chosen(0))
      let expected = selectRelease(second, data, arch)
      fake.route("api.github.com/repos/" & bambu.repo & "/releases/latest", reply(200, $data))
      check c.latestRelease(second, cacheDir = dir, arch = arch) == expected
      check "ubuntu22.04" in c.latestRelease(first, cacheDir = dir, arch = arch).name
      check releaseCachePath(second, dir, arch) != releaseCachePath(first, dir, arch)
      check c.cachedRelease(second, dir, arch) == some(expected)
      check "ubuntu22.04" in c.cachedRelease(first, dir, arch).get.name
      # No saved build: nothing to remember, and no cache file for it.
      check c.cachedRelease(bambu, dir, arch).isNone

  test "builds that differ only in case keep separate caches":
    let bambu = customApp("bambulab/BambuStudio", "Bambu Studio")
    let upper = "BambuStudio_ubuntu24.04-v02.08.02.61-20260820225108.AppImage"
    let data = %*{"tag_name": "v02.08.02.61", "assets": [
      {"name": upper, "browser_download_url": bambu.sourceUrl &
        "/releases/download/v02.08.02.61/" & upper, "size": 10, "digest": "sha256:" & "a".repeat(64)},
      {"name": upper.swapCase, "browser_download_url": bambu.sourceUrl &
        "/releases/download/v02.08.02.61/" & upper.swapCase, "size": 10,
        "digest": "sha256:" & "b".repeat(64)}]}
    var failure: ref BuildChoiceRequired
    try:
      discard selectRelease(bambu, data, arch)
    except BuildChoiceRequired as e:
      failure = e
    check failure != nil
    check failure.choices.len == 2
    var chosen: seq[App]
    for (pattern, name) in failure.choices:
      var one = bambu
      one.buildVariant = pattern
      chosen.add one
      check selectRelease(one, data, arch).name == name
    check releaseCachePath(chosen[0], "c", arch) != releaseCachePath(chosen[1], "c", arch)

suite "cachedRelease":
  test "a fresh valid file is read and noted in the status":
    withClient(c, dir):
      writeCache(dir, release)
      check c.cachedRelease(app, dir, arch) == some(release)
      let (label, details, _) = c.requestStatus
      check label == "GitHub: cached"
      check "Source: Cached information." in details

  test "release notes survive and old files without them still load":
    withClient(c, dir):
      var notes = release
      notes.notes = "## What's new\n\n- one"
      notes.published = "2026-10-19"
      writeCache(dir, notes)
      check c.cachedRelease(app, dir, arch) == some(notes)
      var old = release.toJson
      old.delete("notes")
      old.delete("published")
      writeFile(cacheFile(dir), $(%*{"checked_at": epochTime(), "release": old}))
      check c.cachedRelease(app, dir, arch) == some(release)
      check c.cachedRelease(app, dir, arch).get.notes == ""
      for (field, value, expected) in [
          ("notes", %5, ""), ("notes", %*["x"], ""),
          ("notes", %repeat('x', 50_000), repeat('x', MaxNotes)),
          ("published", %"not a date", ""), ("published", %20261019, "")]:
        var item = notes.toJson
        item[field] = value
        writeFile(cacheFile(dir), $(%*{"checked_at": epochTime(), "release": item}))
        let loaded = c.cachedRelease(app, dir, arch).get
        check (if field == "notes": loaded.notes else: loaded.published) == expected

  test "an expired, future or malformed file is not used":
    withClient(c, dir):
      let now = epochTime()
      let good = release.toJson
      template badItem(name: string, node: JsonNode) =
        checkpoint name
        writeFile(cacheFile(dir), $node)
        check c.cachedRelease(app, dir, arch).isNone
      badItem "expired", %*{"checked_at": now - CacheSeconds - 1, "release": good}
      badItem "exactly five minutes", %*{"checked_at": now - CacheSeconds, "release": good}
      badItem "clock set back", %*{"checked_at": now + 120, "release": good}
      badItem "bool time", %*{"checked_at": true, "release": good}
      badItem "text time", %*{"checked_at": "now", "release": good}
      badItem "no time", %*{"release": good}
      badItem "no release", %*{"checked_at": now}
      badItem "release list", %*{"checked_at": now, "release": []}
      badItem "list file", %*[1, 2]
      for (key, value) in [("url", %"https://evil.test/a"), ("sha256", %"bad"), ("size", %0),
                           ("version", %"9.9.9"), ("version", %5), ("name", %5),
                           ("url", %5), ("sha256", %5), ("size", %true),
                           ("prerelease", %"yes")]:
        var item = release.toJson
        item[key] = value
        badItem key & " " & $value, %*{"checked_at": now, "release": item}
      var gone = release.toJson
      gone.delete("sha256")
      badItem "no digest", %*{"checked_at": now, "release": gone}
      writeFile(cacheFile(dir), "not JSON")
      check c.cachedRelease(app, dir, arch).isNone
      writeFile(cacheFile(dir), repeat(' ', maxMetadata + 1))
      check c.cachedRelease(app, dir, arch).isNone
      removeFile(cacheFile(dir))
      check c.cachedRelease(app, dir, arch).isNone

  test "a release saved for another app or CPU is refused":
    withClient(c, dir):
      writeCache(dir, release)
      let other = customApp("other/app")
      copyFile(cacheFile(dir), releaseCachePath(other, dir, arch))
      check c.cachedRelease(other, dir, arch).isNone  # the link names storytold/photocraft
      copyFile(cacheFile(dir), releaseCachePath(app, dir, "aarch64"))
      check c.cachedRelease(app, dir, "aarch64").isNone  # the x86_64 file is not for that CPU

  test "channel caches are separate and the legacy stable file still reads":
    withClient(c, dir):
      let beta = releaseFor("1.3.0-beta.1", appimage("beta"))
      var preview = beta
      preview.prerelease = true
      preview.isLatest = false
      routeApi(release)
      check c.latestRelease(app, cacheDir = dir, arch = arch) == release
      fake.clearRoutes()
      fake.route(apiLatest, reply(404))
      fake.route(apiList, reply(200, $(%*[releaseJson(beta, prerelease = true)])))
      check c.latestRelease(previewApp, cacheDir = dir, arch = arch) == preview
      check releaseCachePath(app, dir, arch) != releaseCachePath(previewApp, dir, arch)
      check c.cachedRelease(app, dir, arch) == some(release)
      check c.cachedRelease(previewApp, dir, arch) == some(preview)
      # A file written before the flags were saved is a stable release.
      var data = parseJson(readFile(cacheFile(dir)))
      data["release"].delete("prerelease")
      data["release"].delete("is_latest")
      writeFile(cacheFile(dir), $data)
      check c.cachedRelease(app, dir, arch) == some(release)
      data["release"] = preview.toJson
      writeFile(cacheFile(dir), $data)
      check c.cachedRelease(app, dir, arch).isNone

suite "latestRelease":
  test "a fresh cache survives a restart and avoids every request":
    withClient(c, dir):
      routeApi(release)
      check c.latestRelease(app, cacheDir = dir, arch = arch) == release
      let again = fake.newTestClient(dir)  # a new process reading the same folder
      defer: free(again)
      check again.latestRelease(app, cacheDir = dir, arch = arch) == release
      check fake.hits(apiLatest) == 1
      check fake.hits("HEAD github.com/storytold/photocraft/releases/latest") == 0

  test "without a cache folder nothing is read or written":
    withClient(c, dir):
      routeApi(release)
      check c.latestRelease(app, arch = arch) == release
      check c.latestRelease(app, arch = arch) == release
      check fake.hits(apiLatest) == 2
      check toSeq(walkDir(dir)).len == 0

  test "an expired or invalid cache is fetched again":
    withClient(c, dir):
      routeApi(release)
      let now = epochTime()
      var wrongUrl = release.toJson
      wrongUrl["url"] = %"https://evil.test/a"
      var badSha = release.toJson
      badSha["sha256"] = %"bad"
      var noSize = release.toJson
      noSize["size"] = %0
      var otherVersion = release.toJson
      otherVersion["version"] = %"9.9.9"
      var fetches = 0
      for data in [%*{"checked_at": now - CacheSeconds - 1, "release": release.toJson},
                   %*{"checked_at": true, "release": release.toJson},
                   %*{"checked_at": now, "release": []},
                   %*{"checked_at": now, "release": wrongUrl},
                   %*{"checked_at": now, "release": badSha},
                   %*{"checked_at": now, "release": noSize},
                   %*{"checked_at": now, "release": otherVersion}]:
        writeFile(cacheFile(dir), $data)
        check c.latestRelease(app, cacheDir = dir, arch = arch) == release
        inc fetches
        check fake.hits(apiLatest) == fetches
      writeFile(cacheFile(dir), "not JSON")
      check c.cachedRelease(app, dir, arch).isNone
      check c.latestRelease(app, cacheDir = dir, arch = arch) == release

  test "an expired cache does not masquerade as success when offline":
    withTempRoot dir:
      let c = deadClient(dir)
      defer: free(c)
      writeFile(cacheFile(dir), $(%*{"checked_at": 0, "release": release.toJson}))
      expect Unreachable:
        discard c.latestRelease(app, cacheDir = dir, arch = arch)
      check errorText(c.latestRelease(app, cacheDir = dir, arch = arch)) == unreachableText

  test "the API result is noted and its cached copy later is too":
    withClient(c, dir):
      routeApi(release)
      check c.latestRelease(app, cacheDir = dir, arch = arch) == release
      check "Source: GitHub API." in c.requestStatus.details
      check c.latestRelease(app, cacheDir = dir, arch = arch) == release
      check c.requestStatus.label == "GitHub: cached"
      check fake.hits(apiLatest) == 1

  test "a cache that cannot be written does not block the lookup":
    withClient(c, dir):
      routeApi(release)
      createDir(cacheFile(dir))  # a folder where the file belongs, so the rename fails
      check c.latestRelease(app, cacheDir = dir, arch = arch) == release
      check dirExists(cacheFile(dir))

  test "an ordinary permission error does not trigger the public fallback":
    withClient(c, dir):
      fake.route(apiLatest, reply(403, "Denied"))
      routePublic(release)
      check "refused this request" in errorText(c.latestRelease(app, cacheDir = dir, arch = arch))
      check fake.hits("HEAD github.com/storytold/photocraft/releases/latest") == 0
      check c.retryTable.len == 0
      check not fileExists(dir / "limits.json")

  test "a used-up API allowance is answered by the public pages":
    withClient(c, dir):
      fake.route(apiLatest, reply(429, "", {"Retry-After": "300"}))
      routePublic(release)
      check c.latestRelease(app, cacheDir = dir, arch = arch) == release
      check "Source: Public GitHub pages." in c.requestStatus.details
      check c.requestStatus.limited
      check c.cachedRelease(app, dir, arch) == some(release)
      check limitsOf(dir).hasKey("api.github.com")

  test "a persisted cooldown uses the public pages after a restart":
    withClient(c, dir):
      let until = float(int(epochTime()) + 600)
      c.setRetryUntil("api.github.com", until)
      routePublic(release)
      check c.latestRelease(app, cacheDir = dir, arch = arch) == release
      check limitsOf(dir)["api.github.com"].getFloat == until
      check fake.hits(apiLatest) == 0
      removeFile(cacheFile(dir))
      let restarted = fake.newTestClient(dir)
      defer: free(restarted)
      check restarted.retryUntil("api.github.com") == 0
      fake.clearRoutes()  # the restart makes no API request, only public ones
      routePublic(release)
      check restarted.latestRelease(app, cacheDir = dir, arch = arch) == release
      check restarted.retryUntil("api.github.com") == until
      check fake.hits(apiLatest) == 0
      check fake.hits("HEAD github.com/storytold/photocraft/releases/latest") == 1

  test "a rate-limited public fallback saves its cooldown too":
    withClient(c, dir):
      let until = float(int(epochTime()) + 600)
      c.setRetryUntil("api.github.com", until)
      fake.route("HEAD github.com/storytold/photocraft/releases/latest",
                 reply(429, "", {"Retry-After": "600"}))
      expect RateLimited:
        discard c.latestRelease(app, cacheDir = dir, arch = arch)
      let saved = limitsOf(dir)
      check saved["api.github.com"].getFloat == until
      check saved["github.com"].getFloat > epochTime() + 500
      check not fileExists(cacheFile(dir))

  test "only previews: the public pages serve the preview user and explain it to the stable one":
    withClient(c, dir):
      let beta = releaseFor("1.0.0-beta.1", appimage("beta"))
      var expected = beta
      expected.prerelease = true
      expected.isLatest = false
      fake.route(apiLatest, reply(404))
      fake.route(apiList, reply(200, $(%*[releaseJson(beta, prerelease = true)])))
      check c.apiRelease(previewApp, arch = arch) == expected
      fake.clearRoutes()
      fake.route(apiLatest, reply(429, "", {"Retry-After": "300"}))
      fake.route("github.com/storytold/photocraft/releases", reply(200,
        releaseListHtml([("v1.0.0-beta.1", "Pre-release")])))
      fake.route("github.com/storytold/photocraft/releases/expanded_assets/v1.0.0-beta.1",
                 reply(200, publicAssets(beta)))
      routeSize(beta.url, $beta.size)
      check c.latestRelease(previewApp, cacheDir = dir, arch = arch) == expected
      check "Only previews" in errorText(c.latestRelease(app, arch = arch))

  test "cancelling stops before any request":
    withClient(c, dir):
      let token = newCancelToken()
      defer: free(token)
      cancel(token)
      expect Cancelled:
        discard c.latestRelease(app, token, dir, arch)
      check fake.requests.len == 0

  test "cancelling after the answer leaves no cache behind":
    withClient(c, dir):
      let token = newCancelToken()
      defer: free(token)
      fake.route(apiLatest, reply(200, $releaseJson(release), delayMs = 200))
      var worker: Thread[CancelToken]
      createThread(worker, cancelSoon, token)
      expect Cancelled:
        discard c.latestRelease(app, token, dir, arch)
      joinThread(worker)
      check not fileExists(cacheFile(dir))

suite "download":
  let
    data = appimage(repeat("0123456789", 20_000))
    big = releaseFor("1.2.3", data)
    key = big.url.pathOf

  proc noProgress(message: string, received, total: int64) = discard

  test "the bytes are streamed to the file, verified and reported":
    withClient(c, dir):
      fake.route(key, reply(200, data))
      var seen: seq[(string, int64, int64)]
      let progress = proc (message: string, received, total: int64) {.closure, gcsafe.} =
        {.cast(gcsafe).}:
          seen.add (message, received, total)
      c.download(big, dir / "download", nil, progress)
      check readFile(dir / "download") == data
      check seen.len >= 2
      check seen[^1] == ("Downloading AppImage", data.len.int64, data.len.int64)
      for (message, received, total) in seen:
        check message == "Downloading AppImage"
        check total == data.len
        check received <= data.len
      var last = 0'i64
      for (_, received, _) in seen:
        check received >= last
        last = received
      check fake.requests[0].meth == "GET"

  test "the download follows GitHub's redirect to its asset host":
    withClient(c, dir):
      fake.route(key, reply(302, "", {"Location":
        "https://release-assets.githubusercontent.com/blob/1?sig=x"}))
      fake.route("release-assets.githubusercontent.com/blob/1", reply(200, data))
      c.download(big, dir / "download", nil, noProgress)
      check readFile(dir / "download") == data
      check fake.requests[1].host == "release-assets.githubusercontent.com"

  test "progress is throttled but always reports completion":
    withClient(c, dir):
      let chunky = appimage(repeat('x', 3 * DownloadChunk))
      let large = releaseFor("1.2.3", chunky)
      fake.route(large.url.pathOf, reply(200, chunky))
      var throttled: seq[int64]
      let keepThrottled = proc (m: string, received, total: int64) {.closure, gcsafe.} =
        {.cast(gcsafe).}:
          throttled.add received
      c.download(large, dir / "download", nil, keepThrottled, progressInterval = 1000.0)
      check throttled[^1] == chunky.len
      check throttled.len <= 2
      var all: seq[int64]
      let keepAll = proc (m: string, received, total: int64) {.closure, gcsafe.} =
        {.cast(gcsafe).}:
          all.add received
      c.download(large, dir / "download", nil, keepAll, progressInterval = 0.0)
      check all[^1] == chunky.len
      check all.len > 2  # without the throttle every chunk is reported
      check readFile(dir / "download") == chunky

  test "a published SHA-256 checksum is required":
    withClient(c, dir):
      fake.route(key, reply(200, data))
      for bad in ["", "abc", "A".repeat(64), big.sha256.toUpperAscii, "g".repeat(64),
                  big.sha256 & "0"]:
        var unsafe = big
        unsafe.sha256 = bad
        check errorText(c.download(unsafe, dir / "download", nil, noProgress)) ==
          "A published SHA-256 checksum is required before downloading."
      check fake.requests.len == 0
      check not fileExists(dir / "download")

  test "a mismatched Content-Length is refused before any byte is written":
    withClient(c, dir):
      fake.route(key, reply(200, data & "x"))
      check errorText(c.download(big, dir / "download", nil, noProgress)) ==
        "The download size did not match the published size."
      check not fileExists(dir / "download")
      check fake.hits(key) == 1

  test "bytes past the published size are refused":
    withClient(c, dir):
      fake.route(key, reply(raw = "HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n" & data & "extra"))
      check errorText(c.download(big, dir / "download", nil, noProgress)) ==
        "The download exceeded its published size."

  test "a checksum that does not match is reported and the caller discards the file":
    withClient(c, dir):
      var wrong = big
      wrong.sha256 = "0".repeat(64)
      fake.route(key, reply(200, data))
      for (installed, kept) in [(true, "Your current version was kept."),
                                (false, "Nothing was installed.")]:
        check errorText(c.download(wrong, dir / "download", nil, noProgress,
                                   versionInstalled = installed)) ==
          "The download did not match the checksum the project published, so it was thrown " &
          "away. " & kept & " Try again; if it keeps failing, let the project know."
      # Same size, different bytes: only the digest can tell.
      fake.route(key, reply(200, data.replace("0123", "0124")))
      check "did not match the checksum" in errorText(
        c.download(big, dir / "download", nil, noProgress))

  test "an interrupted download reports a plain error":
    withClient(c, dir):
      fake.route(key, reply(200, data, cutAfter = data.len div 2))
      for (installed, kept) in [(true, "Your current version"), (false, "Nothing was installed")]:
        let text = errorText(c.download(big, dir / "download", nil, noProgress,
                                        versionInstalled = installed))
        check text == "The download was interrupted. " & kept & (if installed: " was kept." else: ".")
      check fake.hits(key) == 2  # never retried after bytes arrived

  test "a body that ends early is incomplete":
    withClient(c, dir):
      fake.route(key, reply(200, "short", noLength = true))
      check errorText(c.download(big, dir / "download", nil, noProgress,
                                 versionInstalled = false)) ==
        "The download was incomplete. Nothing was installed."
      check errorText(c.download(big, dir / "download", nil, noProgress)) ==
        "The download was incomplete. Your current version was kept."

  test "failures before the first byte are not rewritten":
    withClient(c, dir):
      check "No published release" in errorText(c.download(big, dir / "download", nil, noProgress))
      fake.route(key, reply(302, "", {"Location": "https://evil.test/blob"}))
      check "untrusted" in errorText(c.download(big, dir / "download", nil, noProgress))
      check not fileExists(dir / "download")
    withTempRoot offline:
      let down = deadClient(offline)
      defer: free(down)
      check errorText(down.download(big, offline / "download", nil, noProgress)) ==
        unreachableText

  test "cancelling stops between chunks":
    withClient(c, dir):
      let large = appimage(repeat('x', 3 * DownloadChunk))
      let rel = releaseFor("1.2.3", large)
      fake.route(rel.url.pathOf, reply(200, large))
      let token = newCancelToken()
      defer: free(token)
      var got = 0'i64
      expect Cancelled:
        c.download(rel, dir / "download", token,
          proc (m: string, received, total: int64) =
            got = received
            if received > 100_000: cancel(token),
          progressInterval = 0.0)
      check got < large.len
      check getFileSize(dir / "download") < large.len
      cancel(token)
      expect Cancelled:  # already cancelled: not even a request
        c.download(rel, dir / "other", token, noProgress)
      check fake.hits(rel.url.pathOf) == 1

  test "an empty body is an incomplete download and still creates the file":
    withClient(c, dir):
      fake.route(key, reply(200, "", noLength = true))
      check "incomplete" in errorText(c.download(big, dir / "download", nil, noProgress))
      check fileExists(dir / "download")
      check getFileSize(dir / "download") == 0

  test "a destination that cannot be written is reported":
    withClient(c, dir):
      fake.route(key, reply(200, data))
      expect IOError:
        c.download(big, dir / "missing" / "download", nil, noProgress)

suite "status through download":
  test "install discovery and its cached result are observed":
    withClient(c, dir):
      routeApi(release)
      check c.latestRelease(app, cacheDir = dir, arch = arch) == release
      check "Source: GitHub API" in c.requestStatus.details
      check c.latestRelease(app, cacheDir = dir, arch = arch) == release
      check c.requestStatus.label == "GitHub: cached"
      check fake.hits(apiLatest) == 1
