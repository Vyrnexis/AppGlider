## Tests of github/pages, ported from test_discovery.py, test_releases.py,
## test_prereleases.py, test_builds.py and test_moves.py. The requests the
## Python tests faked go to the fake GitHub server.
##
## Not ported: the API halves of the "API, fallback and cache agree" cases and
## the `download.latest_release` quota-fallback wrappers (they belong to assets
## and download); `test_github_status`, which only patches `page_entries`; the
## cases that need another CPU than the host's (marked where they are skipped).
## Added: the tag, size, UTF-8, cancel and URL-joining checks Python left to
## `urllib`.

import std/[json, strutils, tables, unittest]
import appglider/core/[cancel, catalog]
import appglider/github/[assets, http, pages, versions]
import ./fakegithub
import ./helpers

var fake = startFake()

let
  app = customApp("storytold/photocraft", "PhotoCraft")
  previewApp = customApp("storytold/photocraft", "PhotoCraft", includePrereleases = true)
  repoUrl = "https://github.com/storytold/photocraft"
  sha = "ab".repeat(32)

template withClient(c, dir, body: untyped) =
  ## A fresh fake, a temporary cache folder and a client for them.
  fake.clearRoutes()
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

proc escapeHtml(s: string): string =
  s.multiReplace(("&", "&amp;"), ("<", "&lt;"), (">", "&gt;"), ("\"", "&quot;"), ("'", "&#x27;"))

proc releaseFor(version: string, repo = "storytold/photocraft"): Release =
  let name = "photocraft-" & version & "-linux-" & architecture() & ".AppImage"
  initRelease(version, name, "https://github.com/" & repo & "/releases/download/v" & version &
              "/" & name, 4096, sha)

proc publicAssets(r: Release, digest = true): string =
  result = "<li><a href=\"" & escapeHtml(r.url) & "\">" & escapeHtml(r.name) & "</a>"
  if digest:
    result.add "<clipboard-copy aria-label=\"Copy to clipboard digest for " & escapeHtml(r.name) &
      "\" value=\"sha256:" & r.sha256 & "\"></clipboard-copy>"
  result.add "</li>"

proc releaseListHtml(entries: openArray[tuple[tag: string, prerelease, draft: bool]],
                     latest = "", repo = "storytold/photocraft"): string =
  for e in entries:
    let label = if e.draft: "Draft" elif e.prerelease: "Pre-release"
                elif e.tag == latest: "Latest" else: ""
    result.add "<section data-release-anchor=\"release-" & escapeHtml(e.tag) & "\">" &
      "<a href=\"https://github.com/" & repo & "/releases/tag/" & escapeHtml(e.tag) &
      "\">Release " & escapeHtml(e.tag) & "</a>" &
      "<span class=\"Label Label--success\">" & label & "</span>" &
      "<div class=\"markdown-body\"><span class=\"Label\">Latest</span>" &
      "<span class=\"Label\">Pre-release</span></div></section>"

proc pathOf(url: string): string = url["https://".len .. ^1]

proc routeLatest(repo, tag: string) =
  ## `releases/latest` redirects to the tag's page.
  let page = "https://github.com/" & repo & "/releases/tag/" & tag
  fake.route("HEAD github.com/" & repo & "/releases/latest", reply(302, "", {"Location": page}))
  fake.route(page.pathOf, reply(200, "tag page"))

proc routeSize(url: string, length: string) =
  fake.route("HEAD " & url.pathOf, reply(200, "", {"Content-Length": length}, noLength = true))

proc routeAssets(repo, tag, html: string) =
  fake.route("github.com/" & repo & "/releases/expanded_assets/" & quoteComponent(tag),
             reply(200, html))

proc sameRelease(a, b: Release) =
  check a == b

suite "public asset parser":
  test "conflicting digests are rejected and foreign links ignored":
    let release = releaseFor("1.2.3")
    var parser = newReleaseAssetsParser(release.url[0 .. release.url.rfind('/')])
    parser.feed(publicAssets(release))
    check parser.digests[release.name] == "sha256:" & release.sha256
    var other = release
    other.sha256 = "0".repeat(64)
    expect ValueError:
      parser.feed(publicAssets(other))
    check errorText(parser.feed(publicAssets(other))) ==
      "GitHub returned conflicting SHA-256 digests for an asset."
    var foreign = newReleaseAssetsParser(release.url[0 .. release.url.rfind('/')])
    foreign.feed(publicAssets(initRelease(release.version, release.name,
      release.url.replace("storytold/photocraft", "other/repo"), 1, sha)))
    check foreign.assets.len == 0

  test "conflicting download links are rejected":
    let release = releaseFor("1.2.3")
    var parser = newReleaseAssetsParser(release.url[0 .. release.url.rfind('/')])
    parser.feed("<a href=\"" & release.url & "\">x</a>")
    parser.feed("<a href=\"" & release.url & "\">x</a>")  # the same link twice is fine
    check parser.assets.len == 1
    check errorText(parser.feed("<a href=\"" & release.url.toUpperAscii.replace("HTTPS", "https") &
                                "\">x</a>")) == "<no error>"
    check errorText(parser.feed("<a href=\"/" & "storytold/PHOTOCRAFT/releases/download/v1.2.3/" &
                                release.name & "\">x</a>")) ==
      "GitHub returned conflicting asset download links."

  test "asset links match slash tags in either form":
    let other = customApp("getcadcraft/studio")
    let name = "CadCraft-Studio-0.6-x86_64.AppImage"
    let prefix = other.sourceUrl & "/releases/download/" & quoteComponent("studio/v0.6.0") & "/"
    for href in [prefix & name, other.sourceUrl & "/releases/download/studio/v0.6.0/" & name]:
      var parser = newReleaseAssetsParser(prefix)
      parser.feed("<a href=\"" & href & "\">" & name & "</a>")
      var names: seq[string]
      for key in parser.assets.keys: names.add key
      check names == @[name]
    var parser = newReleaseAssetsParser(prefix)
    parser.feed("<a href=\"" & other.sourceUrl & "/releases/download/studio/v9.9.9/" & name &
                "\">x</a>")
    check parser.assets.len == 0

  test "relative links, entities and a digest on another file":
    var parser = newReleaseAssetsParser("https://github.com/o/r/releases/download/v1/")
    parser.feed("""<a href="/o/r/releases/download/v1/a%20b.AppImage?x=1&amp;y">a b</a>
      <a href="/o/r/releases/download/v1/../v1/c.AppImage">c</a>
      <clipboard-copy aria-label="Copy to clipboard digest for c.AppImage" value="SHA256:""" &
      "ab".repeat(32) & """"></clipboard-copy>
      <clipboard-copy aria-label="Copy to clipboard digest for c.AppImage" value="sha256:""" &
      "AB".repeat(32) & """"></clipboard-copy>""")
    check parser.assets["a b.AppImage?x=1&y"] ==
      "https://github.com/o/r/releases/download/v1/a%20b.AppImage?x=1&y"
    check parser.assets["c.AppImage"] == "https://github.com/o/r/releases/download/v1/c.AppImage"
    check parser.digests["c.AppImage"] == "sha256:" & "ab".repeat(32)
    check parser.digests.len == 1

suite "public release list parser":
  test "only releases linking their own tag count":
    var parser = newReleaseListParser(app)
    let beta = [(tag: "v1.3.0-beta.10", prerelease: true, draft: false)]
    parser.feed(releaseListHtml(beta).replace("storytold/photocraft", "other/repository"))
    check parser.entries.len == 0
    var good = newReleaseListParser(app)
    good.feed(releaseListHtml(beta))
    check good.entries.len == 1
    check good.entries[0]["tag_name"].getStr == "v1.3.0-beta.10"
    check good.entries[0]["prerelease"].getBool
    check not good.entries[0]["is_latest"].getBool

  test "labels in the header count, labels in the notes do not":
    var parser = newReleaseListParser(app)
    parser.feed(releaseListHtml([(tag: "v1.2.3", prerelease: false, draft: false),
                                 (tag: "v1.1.0", prerelease: false, draft: true)], "v1.2.3"))
    check parser.entries.len == 2
    check parser.entries[0]["is_latest"].getBool
    check not parser.entries[0]["prerelease"].getBool
    check parser.entries[1]["draft"].getBool
    check not parser.entries[1]["is_latest"].getBool

  test "nested sections stay inside the release and rel=next is noticed":
    var parser = newReleaseListParser(app)
    parser.feed("<section data-release-anchor=\"release-v1\"><section>x</section>" &
                "<a href=\"/storytold/photocraft/releases/tag/v1\">v1</a></section>" &
                "<a rel=\"next\" href=\"?page=2\">Next</a>")
    check parser.entries.len == 1
    check parser.nextPage

  test "a tag link is matched in any case and in percent-encoded form":
    var parser = newReleaseListParser(app)
    parser.feed("<section data-release-anchor=\"release-app/v1\"><a href=\"/Storytold/PhotoCraft" &
                "/releases/tag/app%2Fv1\">x</a></section>")
    check parser.entries.len == 1

suite "page_release":
  test "the Cura asset page, as GitHub sends it":
    if architecture() != "x86_64":
      skip()  # the fixture's file is for x86_64 only
    else:
      withClient(c, dir):
        let cura = customApp("https://github.com/Ultimaker/Cura")
        let name = "UltiMaker-Cura-5.13.0-linux-X64.AppImage"
        let url = "https://github.com/Ultimaker/Cura/releases/download/5.13.0/" & name
        let expected = initRelease("5.13.0", name, url, 334154232,
          "100f068127b2598167f00ba4db0e0699ded45adf97bbab2d22ff171a1e1ecc40")
        routeLatest(cura.repo, "5.13.0")
        routeAssets(cura.repo, "5.13.0", readFixture("cura-release-assets.html"))
        routeSize(url, "334154232")
        sameRelease(c.pageRelease(cura), expected)
        check fake.hits("github.com/" & cura.repo & "/releases/expanded_assets/5.13.0") == 1
        check fake.requests[^1].meth == "HEAD"
        check fake.requests[^1].target == "/Ultimaker/Cura/releases/download/5.13.0/" & name

  test "a digest must name the selected asset":
    withClient(c, dir):
      let release = releaseFor("1.2.3")
      routeLatest("storytold/photocraft", "v1.2.3")
      routeAssets("storytold/photocraft", "v1.2.3", publicAssets(release, false) &
        "<clipboard-copy aria-label=\"Copy to clipboard digest for " & release.name &
        ".asc\" value=\"sha256:" & release.sha256 & "\"></clipboard-copy>")
      check "No GitHub SHA-256 digest" in errorText(c.pageRelease(app))

  test "escaped names and download URLs are preserved":
    withClient(c, dir):
      var release = releaseFor("1.2.3")
      release.name = "Desktop & Design x64.APPIMAGE"
      release.url = release.url[0 .. release.url.rfind('/')] & quoteComponent(release.name)
      routeLatest("storytold/photocraft", "v1.2.3")
      routeAssets("storytold/photocraft", "v1.2.3", publicAssets(release))
      routeSize(release.url, $release.size)
      sameRelease(c.pageRelease(app), release)

  test "public and API report ambiguity consistently":
    withClient(c, dir):
      let base = releaseFor("1.2.3")
      var html = ""
      for name in ["Desktop-x64.AppImage", "Portable-x64.AppImage"]:
        var r = base
        r.name = name
        r.url = base.url[0 .. base.url.rfind('/')] & name
        r.sha256 = (if name[0] == 'D': "dd" else: "ee").repeat(32)
        html.add publicAssets(r)
      routeLatest("storytold/photocraft", "v1.2.3")
      routeAssets("storytold/photocraft", "v1.2.3", html)
      if architecture() == "x86_64":
        check "Multiple AppImages" in errorText(c.pageRelease(app))
        for seen in fake.requests:
          check "/releases/download/" notin seen.target
        check fake.requests[0].target == "/storytold/photocraft/releases/latest"
        check fake.requests[0].meth == "HEAD"

  test "changed markup fails without guessing":
    withClient(c, dir):
      routeLatest("storytold/photocraft", "v1.2.3")
      routeAssets("storytold/photocraft", "v1.2.3", "<div>sha256:1234</div>")
      check "public asset listing" in errorText(c.pageRelease(app))

  test "the SHA256SUMS.txt fallback and the exact size":
    withClient(c, dir):
      let release = releaseFor("1.2.3")
      routeLatest("storytold/photocraft", "v1.2.3")
      routeAssets("storytold/photocraft", "v1.2.3", publicAssets(release, false))
      fake.route("github.com/storytold/photocraft/releases/download/v1.2.3/SHA256SUMS.txt",
                 reply(200, release.sha256 & " *" & release.name & "\n"))
      routeSize(release.url, $release.size)
      sameRelease(c.pageRelease(app), release)
      check fake.hits("HEAD github.com/storytold/photocraft/releases/download/v1.2.3/" &
                      release.name) == 1
      check fake.hits("github.com/storytold/photocraft/releases/download/v1.2.3/SHA256SUMS.txt") == 1

  test "a wrong repository, a missing listing or a bad size is rejected":
    let release = releaseFor("1.2.3")
    let tagPage = "https://github.com/storytold/photocraft/releases/tag/v1.2.3"
    for (location, listing, length) in [
        ("https://github.com/someone/else/releases/tag/v1.2.3", publicAssets(release), "1"),
        (tagPage, "", "1"), (tagPage, publicAssets(release), ""),
        (tagPage, publicAssets(release), "0"), (tagPage, publicAssets(release), "not a number"),
        (tagPage, publicAssets(release), "1".repeat(13)),
        (tagPage, publicAssets(release), $(MaxDownload + 1))]:
      withClient(c, dir):
        fake.route("HEAD github.com/storytold/photocraft/releases/latest",
                   reply(302, "", {"Location": location}))
        fake.route(location.pathOf, reply(200, "page"))
        routeAssets("storytold/photocraft", "v1.2.3", listing)
        routeSize(release.url, length)
        expect ValueError:
          discard c.pageRelease(app)

  test "sizes at the limits are accepted":
    for (length, ok) in [("1", true), ($MaxDownload, true), ("00000000042", true)]:
      withClient(c, dir):
        let release = releaseFor("1.2.3")
        routeLatest("storytold/photocraft", "v1.2.3")
        routeAssets("storytold/photocraft", "v1.2.3", publicAssets(release))
        routeSize(release.url, length)
        check c.pageRelease(app).size == parseBiggestInt(length)
        check ok

  test "prefixed, short and slash tags agree with the API path":
    let cad = customApp("getcadcraft/studio")
    let name = "CadCraft-Studio-0.6-x86_64.AppImage"
    if architecture() != "x86_64":
      skip()  # the file name is for x86_64 only
    else:
      for (tag, version) in [("studio-v0.6.0", "0.6.0"), ("studio-v0.6", "0.6"),
                             ("studio/v0.6.0", "0.6.0")]:
        withClient(c, dir):
          let url = cad.sourceUrl & "/releases/download/" & quoteComponent(tag) & "/" & name
          let release = initRelease(version, name, url, 106793464,
            "0730125c546d3764e4171c445e6f163f6642116f2b2978e7943f232f34d5e12a")
          routeLatest("getcadcraft/studio", tag)
          routeAssets("getcadcraft/studio", tag, publicAssets(release))
          routeSize(url, "106793464")
          sameRelease(c.pageRelease(cad), release)

  test "names without linux, mixed-case names and CPU aliases":
    let arch = architecture()
    var cases: seq[(App, string, string, string)]  # app, tag, name, repo in the release URLs
    for name in ["photocraft-1.2.3-" & arch & ".AppImage", "photocraft-" & arch & ".AppImage"]:
      cases.add (app, "v1.2.3", name, "storytold/photocraft")
    cases.add (customApp("https://github.com/mitcad/Mitcad"), "v0.13.1",
               "Mitcad-0.13.1-" & arch & ".AppImage", "mitcad/Mitcad")
    for alias in (if arch == "x86_64": ["x64", "amd64"] else: ["arm64", "arm64"]):
      cases.add (customApp("https://github.com/therichronicles/EarthCraft"), "v0.2.0",
                 "earthcraft-0.2.0-linux-" & alias & ".AppImage", "therichronicles/EarthCraft")
    for (who, tag, name, repo) in cases:
      withClient(c, dir):
        let url = "https://github.com/" & repo & "/releases/download/" & tag & "/" & name
        let version = tag[1 .. ^1]
        let release = initRelease(version, name, url, 100, sha)
        routeLatest(who.repo, tag)
        routeAssets(who.repo, tag, publicAssets(release))
        routeSize(url, "100")
        sameRelease(c.pageRelease(who), release)

  test "the selected build survives the public path":
    if architecture() != "x86_64":
      skip()  # the build names are for x86_64 only
    else:
      let bambu = customApp("bambulab/BambuStudio", "Bambu Studio")
      var listing = newJArray()
      var html = ""
      for variant in ["22.04", "24.04"]:
        let name = "BambuStudio_ubuntu" & variant & "-v02.08.02.61-20260820225108.AppImage"
        let url = bambu.sourceUrl & "/releases/download/v02.08.02.61/" & name
        listing.add %*{"name": name, "browser_download_url": url, "size": 5000 + variant.len,
                       "digest": "sha256:" & sha}
        html.add publicAssets(initRelease("02.08.02.61", name, url, 5000, sha))
      let data = %*{"tag_name": "v02.08.02.61", "prerelease": false, "is_latest": true,
                    "assets": listing}
      let pattern = assetVariant(listing[1]["name"].getStr, "02.08.02.61")
      let chosen = customApp("bambulab/BambuStudio", "Bambu Studio", buildVariant = pattern)
      var expected = selectRelease(chosen, data, "x86_64")
      withClient(c, dir):
        routeLatest(chosen.repo, "v02.08.02.61")
        routeAssets(chosen.repo, "v02.08.02.61", html)
        routeSize(expected.url, $expected.size)
        sameRelease(c.pageRelease(chosen), expected)
        check fake.requests[^1].target.endsWith(expected.name)

  test "a stable page with an unreadable tag is rejected":
    for tag in ["v" & "1".repeat(128), "v1%202", "v1%092", "v1%C2%A02", "v1%012"]:
      withClient(c, dir):
        routeLatest("storytold/photocraft", tag)
        checkpoint tag
        check "invalid release tag" in errorText(c.pageEntries(app))
    withClient(c, dir):  # 128 characters is still fine
      routeLatest("storytold/photocraft", "v" & "1".repeat(127))
      check c.pageEntries(app)[0]["tag_name"].getStr == "v" & "1".repeat(127)

  test "a tag with a query or fragment is rejected":
    for tag in ["v1.2.3?x=1", "v1.2.3#top"]:
      withClient(c, dir):
        fake.route("HEAD github.com/storytold/photocraft/releases/latest", reply(302, "",
          {"Location": "https://github.com/storytold/photocraft/releases/tag/" & tag}))
        fake.route("github.com/storytold/photocraft/releases/tag/" & tag.split({'?', '#'})[0],
                   reply(200, "page"))
        check "invalid release tag" in errorText(c.pageEntries(app))

  test "a page that is not UTF-8 is an error, not garbage":
    withClient(c, dir):
      routeLatest("storytold/photocraft", "v1.2.3")
      routeAssets("storytold/photocraft", "v1.2.3", "<a href=\"x\">\xff\xfe</a>")
      check "UTF-8" in errorText(c.pageRelease(app))

  test "cancelling stops before any request":
    withClient(c, dir):
      let token = newCancelToken()
      defer: free(token)
      cancel(token)
      expect Cancelled:
        discard c.pageEntries(app, token)
      check fake.requests.len == 0

suite "page_entries":
  test "stable users read only the latest tag":
    withClient(c, dir):
      routeLatest("storytold/photocraft", "v1.2.3")
      let entries = c.pageEntries(app)
      check entries.len == 1
      check entries[0]["tag_name"].getStr == "v1.2.3"
      check entries[0]["is_latest"].getBool
      check not entries[0]["prerelease"].getBool
      check fake.hits("github.com/storytold/photocraft/releases") == 0

  test "the listing redirect to /releases means no stable release":
    withClient(c, dir):
      fake.route("HEAD github.com/storytold/photocraft/releases/latest", reply(302, "",
        {"Location": repoUrl & "/releases/"}))
      fake.route("github.com/storytold/photocraft/releases/", reply(200, "list"))
      fake.route("github.com/storytold/photocraft/releases", reply(200, releaseListHtml(
        [(tag: "v1.0.0-beta.1", prerelease: true, draft: false)])))
      check c.pageEntries(previewApp).len == 1

  test "preview selection agrees with the API path":
    withClient(c, dir):
      let beta = releaseFor("1.3.0-beta.10")
      var expected = beta
      expected.prerelease = true
      expected.isLatest = false
      routeLatest("storytold/photocraft", "v1.2.3")
      fake.route("github.com/storytold/photocraft/releases", reply(200, releaseListHtml([
        (tag: "v1.3.0-beta.2", prerelease: true, draft: false),
        (tag: "v1.2.3", prerelease: false, draft: false),
        (tag: "v1.3.0-beta.10", prerelease: true, draft: false)], "v1.2.3")))
      routeAssets("storytold/photocraft", "v1.3.0-beta.10", publicAssets(beta))
      routeSize(beta.url, $beta.size)
      sameRelease(c.pageRelease(previewApp), expected)

  test "only previews: explained to stable users, accepted by preview users":
    let beta = releaseFor("1.0.0-beta.1")
    var expected = beta
    expected.prerelease = true
    expected.isLatest = false
    for who in [app, previewApp]:
      withClient(c, dir):
        fake.route("HEAD github.com/storytold/photocraft/releases/latest", reply(404))
        fake.route("github.com/storytold/photocraft/releases", reply(200, releaseListHtml(
          [(tag: "v1.0.0-beta.1", prerelease: true, draft: false)])))
        routeAssets("storytold/photocraft", "v1.0.0-beta.1", publicAssets(beta))
        routeSize(beta.url, $beta.size)
        if who.includePrereleases:
          sameRelease(c.pageRelease(who), expected)
        else:
          check "Only previews" in errorText(c.pageRelease(who))

  test "more listing pages are read, up to the limit":
    withClient(c, dir):
      let stable = releaseFor("1.2.3")
      let beta = releaseFor("1.3.0-beta.10")
      var expected = beta
      expected.prerelease = true
      expected.isLatest = false
      routeLatest("storytold/photocraft", "v1.2.3")
      fake.route("github.com/storytold/photocraft/releases", reply(200,
        releaseListHtml([(tag: "v1.2.3", prerelease: false, draft: false)], "v1.2.3") &
        "<a rel=\"next\" href=\"?page=2\">Next</a>"))
      fake.route("github.com/storytold/photocraft/releases?page=2", reply(200, releaseListHtml(
        [(tag: "v1.3.0-beta.10", prerelease: true, draft: false)])))
      routeAssets("storytold/photocraft", "v1.3.0-beta.10", publicAssets(beta))
      routeSize(beta.url, $beta.size)
      sameRelease(c.pageRelease(previewApp), expected)
      discard stable
      check fake.requests.len > 2
      var listing: seq[string]
      for seen in fake.requests:
        if seen.target.contains("/releases?page") or seen.target.endsWith("/releases"):
          listing.add seen.target
      check listing == @["/storytold/photocraft/releases", "/storytold/photocraft/releases?page=2"]

  test "an endless chain of next pages stops at three":
    withClient(c, dir):
      routeLatest("storytold/photocraft", "v1.2.3")
      let page = releaseListHtml([(tag: "v1.2.3", prerelease: false, draft: false)], "v1.2.3") &
        "<a rel=\"next\" href=\"?page=9\">Next</a>"
      for key in ["", "?page=2", "?page=3", "?page=4"]:
        fake.route("github.com/storytold/photocraft/releases" & key, reply(200, page))
      let entries = c.pageEntries(previewApp)
      check entries.len == 4  # three listing entries and the latest tag
      check fake.hits("github.com/storytold/photocraft/releases?page=4") == 0

  test "an unreadable listing is reported":
    withClient(c, dir):
      routeLatest("storytold/photocraft", "v1.2.3")
      fake.route("github.com/storytold/photocraft/releases", reply(200, "<p>changed</p>"))
      check "public release listing" in errorText(c.pageEntries(previewApp))

suite "moved repositories":
  let
    old = customApp("emmertex/lightcraft-classic", "LightCraft Classic")
    moved = "emmertex/chromaforge"

  test "a redirect to the new repository is reported":
    withClient(c, dir):
      fake.route("HEAD github.com/emmertex/lightcraft-classic/releases/latest", reply(302, "",
        {"Location": "https://github.com/emmertex/chromaforge/releases/tag/v26.44.1"}))
      fake.route("github.com/emmertex/chromaforge/releases/tag/v26.44.1", reply(200, "page"))
      fake.route("HEAD github.com/emmertex/lightcraft-classic", reply(301, "",
        {"Location": "https://github.com/" & moved}))
      try:
        discard c.pageEntries(old)
        check false
      except RepositoryMoved as e:
        check (e.oldRepo, e.newRepo) == (old.repo, moved)
      fake.route("HEAD github.com/emmertex/lightcraft-classic", reply(404))
      check "stable release" in errorText(c.pageEntries(old))

  test "a listing that links to the new repository is reported":
    withClient(c, dir):
      fake.route("HEAD github.com/emmertex/lightcraft-classic/releases/latest", reply(404))
      fake.route("github.com/emmertex/lightcraft-classic/releases", reply(200,
        "<section data-release-anchor=\"release-v1.0.0\">" &
        "<a href=\"https://github.com/" & moved & "/releases/tag/v1.0.0\">v1.0.0</a></section>"))
      fake.route("HEAD github.com/emmertex/lightcraft-classic", reply(301, "",
        {"Location": "https://github.com/" & moved}))
      expect RepositoryMoved:
        discard c.pageEntries(old)
      fake.route("HEAD github.com/emmertex/lightcraft-classic", reply(404))
      check "public release listing" in errorText(c.pageEntries(old))

  test "an asset page that links to the new repository is reported":
    withClient(c, dir):
      fake.route("HEAD github.com/emmertex/lightcraft-classic/releases/latest", reply(302, "",
        {"Location": "https://github.com/emmertex/lightcraft-classic/releases/tag/v1.0.0"}))
      fake.route("github.com/emmertex/lightcraft-classic/releases/tag/v1.0.0", reply(200, "page"))
      routeAssets("emmertex/lightcraft-classic", "v1.0.0",
        "<a href=\"https://github.com/" & moved & "/releases/download/v1.0.0/x.AppImage\">x</a>")
      fake.route("HEAD github.com/emmertex/lightcraft-classic", reply(301, "",
        {"Location": "https://github.com/" & moved}))
      expect RepositoryMoved:
        discard c.pageRelease(old)

suite "URL helpers":
  test "joinGithub follows urllib.parse.urljoin":
    for (href, expected) in [
    ("/Owner/App/releases/tag/v1", "https://github.com/Owner/App/releases/tag/v1"),
    ("https://github.com/o/r", "https://github.com/o/r"),
    ("//evil.com/x", "https://evil.com/x"),
    ("releases/tag/v1", "https://github.com/releases/tag/v1"),
    ("?page=2", "https://github.com?page=2"),
    ("#top", "https://github.com#top"),
    ("?", "https://github.com?"),
    ("/o/r?x=1#f", "https://github.com/o/r?x=1#f"),
    ("../../x", "https://github.com/x"),
    ("/a/./b/../c", "https://github.com/a/c"),
    ("/a/b/..", "https://github.com/a/"),
    ("a//b", "https://github.com/a/b"),
    ("  /o/r  ", "https://github.com/o/r  "),
    ("/o/\tr", "https://github.com/o/r"),
    ("javascript:alert(1)", "javascript:alert(1)"),
    ("http://github.com/o", "http://github.com/o"),
    ("HTTPS://GitHub.com/O", "https://GitHub.com/O"),
    ("", "https://github.com"),
    ("/", "https://github.com/"),
    ("mailto:a@b", "mailto:a@b"),
    ("/o/r/releases/download/v1/a%20b", "https://github.com/o/r/releases/download/v1/a%20b"),
    ("///x", "https://github.com/x"),
    ("/o/r/releases/download/v1/../v2/x", "https://github.com/o/r/releases/download/v2/x"),
    ("//[::1]/x", "https://[::1]/x"),
    ("//[x/y", "ERR")]:
      checkpoint href
      if expected == "ERR":
        expect ValueError:
          discard joinGithub(href)
      else:
        check joinGithub(href) == expected

  test "unquoteText follows urllib.parse.unquote":
    for (text, expected) in [
    ("v1%202", "v1 2"),
    ("a%E2%82b", "a\ufffdb"),
    ("%ff%fe", "\ufffd\ufffd"),
    ("100%", "100%"),
    ("%zz%41", "%zzA"),
    ("%C3%A9", "é"),
    ("%E2%82%AC", "€"),
    ("%F0%9F%98%80", "😀"),
    ("%ED%A0%80", "\ufffd\ufffd\ufffd"),
    ("a%2Fb", "a/b")]:
      checkpoint text
      check unquoteText(text) == expected

fake.stopFake()
