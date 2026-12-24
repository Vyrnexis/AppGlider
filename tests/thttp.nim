## Tests of github/http: allowlist, redirects, retries, rate limits, the ETag
## cache and the web resources. The Python tests patched `urlopen`; here every
## answer comes from the fake GitHub server in fakegithub.nim.
##
## Not ported (they belong to other modules or to the GUI): the catalog
## preview/import/launch-option/self-update cases that only patch
## `http.request`, the `_opener` sharing test (no opener cache exists here),
## `describe_error` (ui/errors), and the discover/assets/pages/download cases of
## test_releases, test_release_info and test_discovery that call http only as a
## collaborator (they return with those modules).

import std/[httpcore, json, options, os, strutils, tables, unittest]
import appglider/core/cancel
import appglider/github/http
import appglider/version
import ./fakegithub
import ./helpers

const
  apiRoot = "https://api.github.com"
  latestUrl = apiRoot & "/repos/owner/app/releases/latest"
  latestKey = "api.github.com/repos/owner/app/releases/latest"
  v1 = """{"tag_name": "v1"}"""

var
  fake = startFake()
  fakeNow: float = 1000

proc clock(): float {.nimcall, gcsafe.} =
  {.cast(gcsafe).}:
    fakeNow

proc refused(cacheDir = ""): GitHubClient =
  ## A client whose server is not there.
  result = newGitHubClient(cacheDir)
  result.setTestOrigin(deadPort())
  result.setRetryDelays(@[0.01, 0.02])

template errorText(call: untyped): string =
  ## The message of the error `call` raises.
  var text = "<no error>"
  try:
    discard call
  except CatchableError as e:
    text = e.msg
  text

template withClient(c, dir, body: untyped) =
  ## A fresh cache folder and a client for it; both go away afterwards.
  fake.clearRoutes()
  fakeNow = 1000
  withTempRoot dir:
    let c = fake.newTestClient(dir)
    c.status.setClock(clock)
    try:
      body
    finally:
      free(c)

proc cancelLater(args: (CancelToken, int)) {.thread.} =
  sleep(args[1])
  cancel(args[0])

proc etagReply(body: string, etag = "\"abc\""): Reply =
  reply(200, body, {"ETag": etag})

proc rateHeaders(remaining, reset: string): seq[(string, string)] =
  @[("X-RateLimit-Remaining", remaining), ("X-RateLimit-Limit", "60"),
    ("X-RateLimit-Reset", reset)]

proc listingPage(items: string): string =
  """{"payload": {"codeViewTreeRoute": {"tree": {"items": """ & items & "}}}}"

suite "allowlist":
  test "only the six GitHub hosts over https are valid":
    for host in ["api.github.com", "github.com", "raw.githubusercontent.com",
                 "release-assets.githubusercontent.com", "objects.githubusercontent.com",
                 "github-releases.githubusercontent.com"]:
      check validUrl("https://" & host & "/o/r")
    for url in ["https://raw.githubusercontent.com.evil.test/o/r/HEAD/a.png",
                "http://raw.githubusercontent.com/o/r/HEAD/a.png",
                "https://user@raw.githubusercontent.com/o/r/HEAD/a.png",
                "https://user:pw@github.com/o/r",
                "https://github.com:443/o/r",
                "https://GitHub.com/o/r",
                "https://example.com/o/r",
                "https://github.com.evil.test/",
                "https://evil.test/https://github.com/",
                "https://github.com@evil.test/",
                "https://github.com\\@evil.test/",
                "https://github.com /o/r",
                "https://github.com/o/r\r\nX: y",
                "ftp://github.com/o/r",
                "//github.com/o/r", "github.com/o/r", ""]:
      check not validUrl(url)

  test "an untrusted address is refused before any request":
    withClient(c, dir):
      check errorText(c.request("https://example.com/x")) ==
        "Refusing an untrusted download location."
      check errorText(c.catalogBytes("https://example.com/apps.toml")) ==
        "Refusing an untrusted download location."
      check errorText(c.readMetadata("http://api.github.com/x")) ==
        "Refusing an untrusted download location."
      check fake.requests.len == 0

suite "messages":
  test "rate limit rounds minutes up and reassures":
    let text = $newRateLimited("api.github.com", 1000.0 + 61, 1000.0).msg
    check "about 2 minutes" in text
    check "installed keep working" in text
    check "about 1 minute." in newRateLimited("api.github.com", 1030, 1000).msg
    check "about 1 minute." in newRateLimited("api.github.com", 1000, 1000).msg
    check "about 10 minutes" in newRateLimited("h", 1600, 1000).msg
    check newRateLimited("api.github.com", 1600, 1000).msg ==
      "GitHub's request limit was reached. Try again in about 10 minutes. " &
      "Apps you have installed keep working."

  test "server errors blame GitHub and suggest waiting":
    for code in [500, 502, 503]:
      let text = statusText(code)
      check "problem on its side" in text
      check "try again later" in text
    check statusText(418) == "GitHub answered HTTP 418."
    check statusText(500) == "GitHub is having a problem on its side (HTTP 500). " &
      "Nothing is wrong with your setup; try again later."

  test "unreachable keeps its old text and is a ValueError":
    check newUnreachable().msg == unreachableText
    check unreachableText == "Could not reach GitHub. Check your connection and try again."
    check newUnreachable() of ValueError
    check newRateLimited("h", 1, 0) of ValueError
    check newRepositoryMoved("a/b", "c/d").msg == "a/b moved to c/d on GitHub."

suite "request":
  test "requests carry the program's User-Agent and close the connection":
    withClient(c, dir):
      fake.route(latestKey, etagReply(v1))
      discard c.request(latestUrl)
      let seen = fake.requests[0]
      check seen.header("user-agent") == "AppGlider/" & appVersion
      check seen.header("connection") == "close"
      check seen.meth == "GET"
      check seen.host == "api.github.com"

  test "transient failures are retried and friendly errors are raised":
    withClient(c, dir):
      c.setTimeouts(250, 250)
      fake.route(latestKey, reply(503), reply(200, v1, delayMs = 1500), reply(200, "ok"))
      check c.request(latestUrl).body == "ok"
      check fake.hits(latestKey) == 3
      fake.route(latestKey, reply(503))
      let error = errorText(c.request(latestUrl))
      check "problem on its side" in error and "503" in error
      check fake.hits(latestKey) == 3  # tried three times, then gave up
      expect(ServerError):
        discard c.request(latestUrl)

  test "a status that is not retried is raised once":
    withClient(c, dir):
      fake.route(latestKey, reply(501))
      expect(ServerError):
        discard c.request(latestUrl)
      check fake.hits(latestKey) == 1

  test "an unreachable server is reported without retrying":
    withTempRoot dir:
      let c = refused(dir)
      defer: free(c)
      expect(Unreachable):
        discard c.request(latestUrl)
      check errorText(c.request(latestUrl)).startsWith("Could not reach GitHub")
      expect(Unreachable):
        discard c.readMetadata(latestUrl)

  test "a connection that ends before the announced length is unreachable":
    withClient(c, dir):
      fake.route(latestKey, reply(200, v1, {"ETag": "\"x\""}, cutAfter = 5))
      expect(Unreachable):
        discard c.readMetadata(latestUrl)
      check not fileExists(dir / "etags.json")
      fake.route("github.com/o/r/releases.atom", reply(200, "<feed>", cutAfter = 3))
      check c.feedRequest("o/r", "").isNone
      fake.route("raw.githubusercontent.com/o/r/HEAD/a.png", reply(200, "PNGDATA", cutAfter = 2))
      expect(Unreachable):
        discard c.rawBytes("o/r", "a.png", 100)

  test "cancelling stops retries without waiting out the delay":
    withClient(c, dir):
      c.setTimeouts(300, 300)
      c.setRetryDelays(@[30.0, 30.0])
      fake.route(latestKey, reply(200, v1, delayMs = 2000))
      let token = newCancelToken()
      defer: free(token)
      var thread: Thread[(CancelToken, int)]
      createThread(thread, cancelLater, (token, 100))
      let started = monoNow()
      expect(Cancelled):
        discard c.request(latestUrl, cancel = token)
      joinThread(thread)
      check monoNow() - started < 5
      check fake.hits(latestKey) == 1
      expect(Cancelled):
        discard c.readMetadata(latestUrl, token)
      check fake.hits(latestKey) == 1  # nothing was sent

  test "rate-limit headers start a pause without repeated requests":
    withClient(c, dir):
      fake.route(latestKey, reply(403, "", rateHeaders("0", "1600")), reply(200, v1))
      for _ in 1 .. 2:
        try:
          discard c.request(latestUrl)
          fail()
        except RateLimited as e:
          check e.retryAt == 1600
          check e.host == "api.github.com"
      check fake.hits(latestKey) == 1
      fakeNow = 1601
      check c.request(latestUrl).body == v1
      check fake.hits(latestKey) == 2

  test "Retry-After and body-only rate limits":
    for (code, body, headers, expected) in [
        (429, "", @[("Retry-After", "300")], 1300.0),
        (403, "API rate limit exceeded", newSeq[(string, string)](), 1060.0),
        (403, "", @[("Retry-After", "5")], 1060.0),
        (403, "", @[("X-RateLimit-Remaining", "0"), ("X-RateLimit-Reset", "999999999999")], 1000.0 + 86400)]:
      withClient(c, dir):
        fake.route(latestKey, reply(code, body, headers))
        try:
          discard c.request(latestUrl)
          fail()
        except RateLimited as e:
          check e.retryAt == expected
        check c.retryUntil("api.github.com") == expected

  test "an ordinary permission error is plain and starts no pause":
    withClient(c, dir):
      fake.route(latestKey, reply(403, "Denied"))
      check "refused this request (HTTP 403)" in errorText(c.request(latestUrl))
      expect(ValueError):
        discard c.request(latestUrl)
      check c.retryTable.len == 0
      check fake.hits(latestKey) == 2

  test "404 is a missing resource":
    withClient(c, dir):
      fake.route(latestKey, reply(404))
      check errorText(c.request(latestUrl)) ==
        "No published release was found in this repository."
      expect(MissingResource):
        discard c.request(latestUrl)

  test "a paused host is not asked again, and others are":
    withClient(c, dir):
      c.setRetryUntil("github.com", 5000)
      fake.route("github.com/o/r", reply(200, "page"))
      fake.route(latestKey, reply(200, v1))
      expect(RateLimited):
        discard c.request("https://github.com/o/r")
      check c.request(latestUrl).body == v1
      check fake.hits("github.com/o/r") == 0

  test "HEAD requests have no body":
    withClient(c, dir):
      fake.route("HEAD objects.githubusercontent.com/file", reply(200, "abcdef"))
      let got = c.request("https://objects.githubusercontent.com/file", HttpHead)
      check got.body == ""
      check got.headers["Content-Length"] == "6"
      check fake.requests[0].meth == "HEAD"

  test "a 304 without a Content-Length returns promptly":
    withClient(c, dir):
      fake.route(latestKey, reply(304, noLength = true))
      let started = monoNow()
      try:
        discard c.request(latestUrl, etag = "\"e\"")
        fail()
      except HttpStatusError as e:
        check e.code == 304
      check monoNow() - started < 3

  test "an answer larger than the limit is refused":
    withClient(c, dir):
      fake.route(latestKey, reply(200, repeat(' ', 2000)))
      expect(ResponseTooLarge):
        discard c.request(latestUrl, limit = 1000)
      check c.request(latestUrl, limit = 2000).body.len == 2000

suite "redirects":
  test "redirects are followed one by one to trusted hosts":
    withClient(c, dir):
      fake.route("github.com/o/r/releases/download/v1/a", reply(302, "",
        {"Location": "https://release-assets.githubusercontent.com/x?sig=1"}))
      fake.route("release-assets.githubusercontent.com/x", reply(200, "FILE"))
      let got = c.request("https://github.com/o/r/releases/download/v1/a")
      check got.body == "FILE"
      check got.url == "https://release-assets.githubusercontent.com/x?sig=1"
      check fake.requests[1].target == "/x?sig=1"

  test "relative redirects stay on the same host":
    withClient(c, dir):
      fake.route("github.com/o/r", reply(301, "", {"Location": "/n/r2"}))
      fake.route("github.com/n/r2", reply(200, "moved"))
      check c.request("https://github.com/o/r").body == "moved"

  test "a redirect to an untrusted place is refused and never requested":
    withClient(c, dir):
      for location in ["https://evil.test/x", "http://github.com/x",
                       "https://github.com.evil.test/x", "https://user@github.com/x",
                       "//evil.test/x"]:
        fake.route("github.com/o/r", reply(302, "", {"Location": location}))
        check errorText(c.request("https://github.com/o/r")) ==
          "GitHub redirected to an untrusted download location."
      check fake.requests.len == 5
      fake.route("raw.githubusercontent.com/o/r/HEAD/a.png",
        reply(302, "", {"Location": "https://evil.test/a.png"}))
      check "untrusted" in errorText(c.rawBytes("o/r", "a.png", 100))
      check c.retryUntil("raw.githubusercontent.com") == 0

  test "a limit after a redirect pauses the host that refused, not the first one":
    withClient(c, dir):
      const assets = "release-assets.githubusercontent.com"
      for name in ["a", "b"]:
        fake.route("github.com/o/r/" & name, reply(302, "",
          {"Location": "https://" & assets & "/" & name}))
        fake.route(assets & "/" & name, reply(429, "", {"Retry-After": "300"}))
      for name in ["a", "b"]:
        try:
          discard c.request("https://github.com/o/r/" & name)
          fail()
        except RateLimited as e:
          check e.host == assets
      check c.retryTable == {assets: 1300.0}.toTable
      check fake.hits(assets & "/a") == 1
      check fake.hits(assets & "/b") == 0  # the pause is honoured after a redirect
      fake.route("github.com/o/page", reply(200, "page"))
      check c.request("https://github.com/o/page").body == "page"

  test "a redirect loop ends":
    withClient(c, dir):
      fake.route("github.com/loop", reply(302, "", {"Location": "https://github.com/loop"}))
      expect(HttpStatusError):
        discard c.request("https://github.com/loop")
      check fake.hits("github.com/loop") == 11

  test "redirects to another host drop credentials and validators":
    withEnv("APPGLIDER_GITHUB_TOKEN", "secret"):
      fake.clearRoutes()
      withTempRoot dir:
        let c = fake.newTestClient(dir, useToken = true)
        defer: free(c)
        fake.route(latestKey, reply(302, "", {"Location": "https://github.com/owner/app"}))
        fake.route("github.com/owner/app", reply(200, "page"))
        discard c.request(latestUrl, etag = "\"e\"")
        let first = fake.requests[0]
        check first.header("authorization") == "Bearer secret"
        check first.header("if-none-match") == "\"e\""
        let moved = fake.requests[1]
        check moved.host == "github.com"
        check moved.header("authorization") == ""
        check moved.header("if-none-match") == ""
        check moved.header("user-agent") == "AppGlider/" & appVersion
        # the same host keeps both
        fake.clearRoutes()
        fake.route(latestKey, reply(301, "", {"Location": "https://api.github.com/repositories/1"}))
        fake.route("api.github.com/repositories/1", reply(200, v1))
        discard c.request(latestUrl, etag = "\"e\"")
        let same = fake.requests[1]
        check same.header("authorization") == "Bearer secret"
        check same.header("if-none-match") == "\"e\""

suite "token":
  test "a token goes only to the API":
    withEnv("APPGLIDER_GITHUB_TOKEN", "secret"):
      fake.clearRoutes()
      withTempRoot dir:
        let c = fake.newTestClient(dir, useToken = true)
        defer: free(c)
        check c.hasToken
        fake.route("api.github.com/x", reply(200, "{}"))
        fake.route("github.com/x", reply(200, "page"))
        fake.route("raw.githubusercontent.com/o/r/HEAD/x", reply(200, "raw"))
        discard c.request("https://api.github.com/x")
        discard c.request("https://github.com/x")
        discard c.rawBytes("o/r", "x", 100)
        let seen = fake.requests
        check seen[0].header("authorization") == "Bearer secret"
        for other in seen[1 .. ^1]:
          check other.header("authorization") == ""

  test "the token is off by default and needs a value":
    withEnv([("APPGLIDER_GITHUB_TOKEN", some("secret")), ("GITHUB_TOKEN", none(string))]):
      fake.clearRoutes()
      fake.route("api.github.com/x", reply(200, "{}"))
      let off = fake.newTestClient()
      defer: free(off)
      check not off.hasToken
      discard off.request("https://api.github.com/x")
      check fake.requests[0].header("authorization") == ""
      withEnv([("APPGLIDER_GITHUB_TOKEN", none(string))]):
        let bare = newGitHubClient("", useToken = true)
        defer: free(bare)
        check not bare.hasToken

  test "GITHUB_TOKEN is the fallback and APPGLIDER_GITHUB_TOKEN wins":
    withEnv([("GITHUB_TOKEN", some("fallback")), ("APPGLIDER_GITHUB_TOKEN", none(string))]):
      fake.clearRoutes()
      fake.route("api.github.com/x", reply(200, "{}"))
      let a = fake.newTestClient("", useToken = true)
      defer: free(a)
      discard a.request("https://api.github.com/x")
      check fake.requests[0].header("authorization") == "Bearer fallback"
      withEnv("APPGLIDER_GITHUB_TOKEN", "primary"):
        let b = fake.newTestClient("", useToken = true)
        defer: free(b)
        discard b.request("https://api.github.com/x")
        check fake.requests[1].header("authorization") == "Bearer primary"

  test "a token with control characters is ignored":
    withEnv([("APPGLIDER_GITHUB_TOKEN", some("bad token")), ("GITHUB_TOKEN", none(string))]):
      let c = newGitHubClient("", useToken = true)
      defer: free(c)
      check not c.hasToken

suite "metadata and the ETag cache":
  test "API ETags make repeat requests conditional":
    withClient(c, dir):
      fake.route(latestKey, etagReply(v1), reply(304, noLength = true), etagReply(v1))
      let first = c.readMetadata(latestUrl)
      let second = c.readMetadata(latestUrl)
      check first == v1 and second == v1
      check fake.requests[0].header("if-none-match") == ""
      check fake.requests[1].header("if-none-match") == "\"abc\""
      writeFile(dir / "etags.json", "{broken")
      check c.readMetadata(latestUrl) == v1
      check fake.requests[2].header("if-none-match") == ""

  test "the saved ETags are read again only when the file changes":
    withClient(c, dir):
      fake.route(latestKey, etagReply(v1), reply(304), reply(304), etagReply(v1))
      discard c.readMetadata(latestUrl)  # remembered
      let before = c.etagFileLoads
      check c.readMetadata(latestUrl) == v1
      check c.readMetadata(latestUrl) == v1
      check c.etagFileLoads == before
      writeFile(dir / "etags.json", "{broken")  # another process changed it
      check c.readMetadata(latestUrl) == v1  # fetched again, not stale
      check c.etagFileLoads == before + 1
      check parseJson(readFile(dir / "etags.json"))[latestUrl]["etag"].getStr == "\"abc\""

  test "304 cache hits do not re-validate cached bodies":
    withClient(c, dir):
      fake.route(latestKey, etagReply(v1), reply(304), reply(304))
      check c.readMetadata(latestUrl) == v1
      let afterSave = c.etagJsonValidations
      check afterSave == 1
      check c.readMetadata(latestUrl) == v1
      check c.readMetadata(latestUrl) == v1
      check c.etagJsonValidations == afterSave

      let other = fake.newTestClient(dir)
      defer: free(other)
      fake.route(latestKey, reply(304), reply(304))
      check other.readMetadata(latestUrl) == v1
      let afterLoad = other.etagJsonValidations
      check afterLoad == 1
      check other.readMetadata(latestUrl) == v1
      check other.etagJsonValidations == afterLoad

  test "the cache file keeps Python's shape":
    withClient(c, dir):
      fake.route(latestKey, etagReply(v1))
      discard c.readMetadata(latestUrl)
      let saved = parseJson(readFile(dir / "etags.json"))
      check saved.kind == JObject
      check saved[latestUrl]["etag"].getStr == "\"abc\""
      check saved[latestUrl]["body"].getStr == v1
      check readFile(dir / "etags.json") ==
        "{" & escapeJson(latestUrl) & ": {\"etag\": \"\\\"abc\\\"\", \"body\": " &
        escapeJson(v1) & "}}"

  test "an etags.json written elsewhere is used":
    withClient(c, dir):
      writeFile(dir / "etags.json", $(%*{latestUrl: {"etag": "\"py\"", "body": "{\"x\": 1}"}}))
      fake.route(latestKey, reply(304))
      check c.readMetadata(latestUrl) == "{\"x\": 1}"
      check fake.requests[0].header("if-none-match") == "\"py\""

  test "a 304 without a saved body is an error":
    withClient(c, dir):
      fake.route(latestKey, reply(304))
      check errorText(c.readMetadata(latestUrl)) == "GitHub answered HTTP 304."

  test "other HTTP errors become plain errors":
    withClient(c, dir):
      fake.route(latestKey, reply(409, "Conflict"))
      check "HTTP 409" in errorText(c.readMetadata(latestUrl))
      expect(StatusFailure):
        discard c.readMetadata(latestUrl)
      check not fileExists(dir / "etags.json")
      fake.route(latestKey, reply(503))
      expect(ServerError):
        discard c.readMetadata(latestUrl)

  test "the ETag cache is bounded and skips other hosts":
    withClient(c, dir):
      for number in 0 ..< etagEntries + 5:
        c.rememberEtag(apiRoot & "/" & $number, "\"e\"", "{}")
      c.rememberEtag(apiRoot & "/big", "\"e\"", repeat('x', 600_000))
      let entries = parseJson(readFile(dir / "etags.json"))
      check entries.len == etagEntries
      check "https://api.github.com/0" notin entries
      check "https://api.github.com/big" notin entries
      check "https://api.github.com/204" in entries
      fake.route("github.com/o/r", etagReply(v1))
      discard c.readMetadata("https://github.com/o/r")
      check "https://github.com/o/r" notin parseJson(readFile(dir / "etags.json"))

  test "a full ETag cache still fits the size limit when read back":
    withClient(c, dir):
      c.setMetadataLimit(2000)
      let body = $(%*{"notes": repeat('x', 80)})
      for number in 0 ..< 50:
        c.rememberEtag(apiRoot & "/" & $number, "\"e\"", body)
      check getFileSize(dir / "etags.json") <= 2000
      let other = fake.newTestClient(dir)
      defer: free(other)
      other.setMetadataLimit(2000)
      fake.route("api.github.com/49", reply(304))
      check other.readMetadata(apiRoot & "/49") == body

  test "truncated and non-JSON bodies are never cached":
    withClient(c, dir):
      let etags = dir / "etags.json"
      fake.route(latestKey, reply(200, "<html>bad</html>", {"ETag": "\"bad\""}))
      check c.readMetadata(latestUrl) == "<html>bad</html>"
      check not fileExists(etags)
      c.rememberEtag(latestUrl, "\"good\"", """{"tag_name": "v1"}""")
      c.rememberEtag(latestUrl, "\"bad\"", "{truncated")
      check parseJson(readFile(etags))[latestUrl]["etag"].getStr == "\"good\""
      writeFile(etags, $(%*{latestUrl: {"etag": "\"poison\"", "body": "{truncated"}}))
      fake.route(latestKey, reply(200, """{"tag_name": "v2"}""", {"ETag": "\"n\""}))
      check c.readMetadata(latestUrl) == """{"tag_name": "v2"}"""
      check fake.requests[^1].header("if-none-match") == ""

  test "an entry without an ETag is dropped on a later answer without one":
    withClient(c, dir):
      c.rememberEtag(latestUrl, "\"e\"", v1)
      fake.route(latestKey, reply(200, """{"tag_name": "v2"}"""))
      discard c.readMetadata(latestUrl)
      check latestUrl notin parseJson(readFile(dir / "etags.json"))

  test "etags.json entries missing required fields are ignored":
    withClient(c, dir):
      writeFile(dir / "etags.json", $(%*{latestUrl: {"etag": "\"only\""}}))
      fake.route(latestKey, etagReply(v1, "\"fresh\""))
      check c.readMetadata(latestUrl) == v1
      check fake.requests[^1].header("if-none-match") == ""

  test "etags.json over metadataLimit is ignored before reading":
    withClient(c, dir):
      c.setMetadataLimit(500)
      let padded = $(%*{latestUrl: {"etag": "\"old\"", "body": "{}"}}) & repeat(' ', 600)
      writeFile(dir / "etags.json", padded)
      check getFileSize(dir / "etags.json") > 500
      fake.route(latestKey, etagReply(v1, "\"fresh\""))
      check c.readMetadata(latestUrl) == v1
      check fake.requests[0].header("if-none-match") == ""
      check c.etagFileLoads == 0
      check parseJson(readFile(dir / "etags.json"))[latestUrl]["etag"].getStr == "\"fresh\""

  test "etags.json with invalid UTF-8 or a non-object root is ignored":
    for bad in ["\xFF\xFE",
                "{\"" & latestUrl & "\": {\"etag\": \"\\\"e\\\"\", \"body\": \"\xFF\"}}",
                "[]", "5", "\"text\"", "true", "null"]:
      withClient(c, dir):
        writeFile(dir / "etags.json", bad)
        fake.route(latestKey, reply(200, v1))
        check c.readMetadata(latestUrl) == v1
        check fake.requests[0].header("if-none-match") == ""

  test "disk etag entries with empty or oversize etag or oversize body are skipped":
    withClient(c, dir):
      let maxEtag = repeat('b', 256)
      let hugeBody = "\"" & repeat('x', etagBodyLimit - 1) & "\""
      check hugeBody.len == etagBodyLimit + 1
      writeFile(dir / "etags.json", $(%*{
        apiRoot & "/empty": {"etag": "", "body": "{}"},
        apiRoot & "/long": {"etag": repeat('a', 257), "body": "{}"},
        apiRoot & "/max": {"etag": maxEtag, "body": "{\"m\": 1}"},
        apiRoot & "/huge": {"etag": "\"h\"", "body": hugeBody},
        apiRoot & "/good": {"etag": "\"ok\"", "body": "{\"ok\": 1}"},
      }))
      for name in ["empty", "long", "huge"]:
        fake.route("api.github.com/" & name, reply(200, v1))
        check c.readMetadata(apiRoot & "/" & name) == v1
        check fake.requests[^1].header("if-none-match") == ""
      fake.route("api.github.com/max", reply(304))
      check c.readMetadata(apiRoot & "/max") == "{\"m\": 1}"
      check fake.requests[^1].header("if-none-match") == maxEtag
      fake.route("api.github.com/good", reply(304))
      check c.readMetadata(apiRoot & "/good") == "{\"ok\": 1}"
      check fake.requests[^1].header("if-none-match") == "\"ok\""

  test "updating a cached ETag moves it to most-recent for LRU eviction":
    withClient(c, dir):
      for number in 0 ..< etagEntries:
        c.rememberEtag(apiRoot & "/" & $number, "\"e\"", "{}")
      c.rememberEtag(apiRoot & "/0", "\"refreshed\"", "{\"v\": 2}")
      c.rememberEtag(apiRoot & "/" & $etagEntries, "\"e\"", "{}")
      let entries = parseJson(readFile(dir / "etags.json"))
      check entries.len == etagEntries
      check (apiRoot & "/0") in entries
      check entries[apiRoot & "/0"]["etag"].getStr == "\"refreshed\""
      check (apiRoot & "/1") notin entries
      check (apiRoot & "/" & $etagEntries) in entries

  test "an oversize ETag drops the previously cached entry":
    withClient(c, dir):
      c.rememberEtag(latestUrl, "\"old\"", v1)
      check latestUrl in parseJson(readFile(dir / "etags.json"))
      c.rememberEtag(latestUrl, repeat('x', 257), v1)
      check latestUrl notin parseJson(readFile(dir / "etags.json"))
      c.rememberEtag(latestUrl, "\"old2\"", v1)
      fake.route(latestKey,
                 reply(200, """{"tag_name": "v2"}""", {"ETag": repeat('y', 257)}),
                 reply(200, v1))
      check c.readMetadata(latestUrl) == """{"tag_name": "v2"}"""
      check latestUrl notin parseJson(readFile(dir / "etags.json"))
      check c.readMetadata(latestUrl) == v1
      check fake.requests[^1].header("if-none-match") == ""
    withClient(c2, dir2):
      c2.rememberEtag(latestUrl, repeat('x', 257), v1)
      check not fileExists(dir2 / "etags.json")

  test "external deletion of etags.json invalidates the in-memory cache":
    withClient(c, dir):
      fake.route(latestKey, etagReply(v1, "\"v1\""),
                 etagReply("""{"tag_name": "v2"}""", "\"v2\""))
      check c.readMetadata(latestUrl) == v1
      check fileExists(dir / "etags.json")
      removeFile(dir / "etags.json")
      check c.readMetadata(latestUrl) == """{"tag_name": "v2"}"""
      check fake.requests[1].header("if-none-match") == ""
      check parseJson(readFile(dir / "etags.json"))[latestUrl]["etag"].getStr == "\"v2\""

  test "an oversized answer is reported as too large":
    withClient(c, dir):
      fake.route(latestKey, reply(200, repeat(' ', maxMetadata + 1), {"ETag": "\"tag\""}))
      expect(MetadataTooLarge):
        discard c.readMetadata(latestUrl)
      check not fileExists(dir / "etags.json")
      check errorText(c.readMetadata(latestUrl)) == "The release metadata is too large."
      fake.route(latestKey, reply(200, repeat(' ', maxMetadata)))
      check c.readMetadata(latestUrl).len == maxMetadata

  test "no cache folder means no files":
    fake.clearRoutes()
    let c = fake.newTestClient("")
    defer: free(c)
    fake.route(latestKey, etagReply(v1))
    check c.readMetadata(latestUrl) == v1
    check fake.requests.len == 1
    c.saveRateLimits()
    c.restoreRateLimits()

  test "the lock keeps shared state intact across threads":
    type
      MetaWorkResult = object
        ok: int
        failed: int
        firstError: array[256, char]
        firstErrorLen: int

      MetaWorkArg = object
        client: GitHubClient
        index: int
        res: ptr MetaWorkResult

    proc work(arg: MetaWorkArg) {.thread.} =
      for _ in 1 .. 5:
        try:
          let body = arg.client.readMetadata(apiRoot & "/t" & $arg.index)
          arg.client.saveRateLimits()
          if body == v1:
            inc arg.res.ok
          else:
            inc arg.res.failed
        except CatchableError as e:
          inc arg.res.failed
          if arg.res.firstErrorLen == 0:
            let n = min(e.msg.len, arg.res.firstError.len)
            for k in 0 ..< n: arg.res.firstError[k] = e.msg[k]
            arg.res.firstErrorLen = n

    withClient(c, dir):
      for i in 0 ..< 8:
        fake.route("api.github.com/t" & $i, etagReply(v1, "\"e" & $i & "\""))
      var results: array[8, MetaWorkResult]
      var threads: array[8, Thread[MetaWorkArg]]
      for i in 0 ..< 8:
        createThread(threads[i], work, MetaWorkArg(client: c, index: i, res: addr results[i]))
      joinThreads(threads)
      for i in 0 ..< 8:
        if results[i].failed > 0:
          var msg = newString(results[i].firstErrorLen)
          for k in 0 ..< results[i].firstErrorLen: msg[k] = results[i].firstError[k]
          checkpoint("worker " & $i & " failed: " & msg)
        check results[i].failed == 0
        check results[i].ok == 5
      let saved = parseJson(readFile(dir / "etags.json"))
      check saved.len == 8

suite "rate limit files":
  test "pauses are saved publicly and restored":
    withClient(c, dir):
      c.setRetryUntil("api.github.com", fakeNow + 60)
      c.saveRateLimits()
      let saved = parseJson(readFile(dir / "limits.json"))
      check saved["api.github.com"].getFloat == fakeNow + 60
      let again = fake.newTestClient(dir)
      defer: free(again)
      again.status.setClock(clock)
      again.restoreRateLimits()
      check again.retryUntil("api.github.com") == fakeNow + 60
      check again.retryTable == c.retryTable

  test "only current pauses of known hosts are restored":
    withClient(c, dir):
      writeFile(dir / "limits.json", $(%*{
        "github.com": 1120, "api.github.com": 900, "objects.githubusercontent.com": 1000 + 90000,
        "evil.test": 1100, "raw.githubusercontent.com": true,
        "release-assets.githubusercontent.com": "soon", "github-releases.githubusercontent.com": 1500.5}))
      c.restoreRateLimits()
      check c.retryTable == {"github.com": 1120.0, "github-releases.githubusercontent.com": 1500.5}.toTable
      for text in ["not json", "[]", "5"]:
        writeFile(dir / "limits.json", text)
        c.restoreRateLimits()  # does not raise
      removeFile(dir / "limits.json")
      c.restoreRateLimits()

  test "a restored pause stops requests until it ends":
    withClient(c, dir):
      writeFile(dir / "limits.json", $(%*{"api.github.com": 1600}))
      c.restoreRateLimits()
      fake.route(latestKey, reply(200, v1))
      expect(RateLimited):
        discard c.request(latestUrl)
      check fake.requests.len == 0
      fakeNow = 1601
      check c.request(latestUrl).body == v1

  test "a rate-limited answer can be saved with its cooldown":
    withClient(c, dir):
      fake.route("github.com/o/r", reply(429, "", {"Retry-After": "600"}))
      expect(RateLimited):
        discard c.request("https://github.com/o/r")
      c.saveRateLimits()
      check parseJson(readFile(dir / "limits.json"))["github.com"].getFloat == 1600

suite "web resources":
  test "raw files come from the raw host with a quoted path":
    withClient(c, dir):
      fake.route("raw.githubusercontent.com/owner/repo/HEAD/assets/my%20icon%231.png",
                 reply(200, "PNGDATA"))
      check c.rawBytes("owner/repo", "assets/my icon#1.png", 100) == "PNGDATA"
      let seen = fake.requests[0]
      check seen.target == "/owner/repo/HEAD/assets/my%20icon%231.png"
      check seen.header("user-agent").startsWith("AppGlider/")
      fake.route("raw.githubusercontent.com/owner/repo/HEAD/a.png", reply(200, repeat('x', 101)))
      check "larger" in errorText(c.rawBytes("owner/repo", "a.png", 100))
      fake.route("raw.githubusercontent.com/owner/repo/HEAD/a.png", reply(200, repeat('x', 100)))
      check c.rawBytes("owner/repo", "a.png", 100).len == 100

  test "failures become plain errors and never rate-limit the API":
    withClient(c, dir):
      let key = "raw.githubusercontent.com/owner/repo/HEAD/a.png"
      for (code, message) in [(404, "HTTP 404"), (429, "HTTP 429"), (500, "HTTP 500")]:
        fake.route(key, reply(code))
        check message in errorText(c.rawBytes("owner/repo", "a.png", 100))
      check fake.hits(key) == 1  # no retries on the web path
      fake.route(key, reply(200, "x", delayMs = 1500))
      c.setTimeouts(200, 200)
      check errorText(c.rawBytes("owner/repo", "a.png", 100)) == unreachableText
      expect(ServerError):
        fake.route(key, reply(500))
        discard c.rawBytes("owner/repo", "a.png", 100)
      check c.retryUntil("raw.githubusercontent.com") == 0
      check c.retryUntil("api.github.com") == 0
      let down = refused()
      defer: free(down)
      check errorText(down.rawBytes("owner/repo", "a.png", 100)) == unreachableText

  test "a paused host is not asked for web resources":
    withClient(c, dir):
      c.setRetryUntil("raw.githubusercontent.com", 5000)
      c.setRetryUntil("github.com", 5000)
      expect(RateLimited):
        discard c.rawBytes("owner/repo", "a.png", 100)
      expect(RateLimited):
        discard c.webListing("owner/repo", "")
      check fake.requests.len == 0

  test "fetches honour cancellation":
    withClient(c, dir):
      let token = newCancelToken()
      defer: free(token)
      cancel(token)
      expect(Cancelled):
        discard c.rawBytes("owner/repo", "a.png", 100, token)
      expect(Cancelled):
        discard c.webListing("owner/repo", "", token)
      expect(Cancelled):
        discard c.catalogBytes("https://raw.githubusercontent.com/o/r/HEAD/a.toml", token)
      expect(Cancelled):
        discard c.latestTag("owner/repo", token)
      expect(Cancelled):
        discard c.feedTags("app", "owner/repo", token)
      check fake.requests.len == 0

  test "catalog files: body, missing file, status and size":
    withClient(c, dir):
      const raw = "https://raw.githubusercontent.com/o/r/HEAD/apps.toml"
      const key = "raw.githubusercontent.com/o/r/HEAD/apps.toml"
      fake.route(key, reply(200, "format = 1\n"))
      check c.catalogBytes(raw) == "format = 1\n"
      check fake.requests[0].target == "/o/r/HEAD/apps.toml"
      fake.route(key, reply(404))
      check errorText(c.catalogBytes(raw)) == "No catalog file was found there."
      fake.route(key, reply(500))
      check "HTTP 500" in errorText(c.catalogBytes(raw))
      fake.route(key, reply(200, repeat('x', 256 * 1024 + 1)))
      expect(ValueError):
        discard c.catalogBytes(raw)
      fake.route(key, reply(200, repeat('x', 256 * 1024)))
      check c.catalogBytes(raw).len == 256 * 1024
      let down = refused()
      defer: free(down)
      expect(Unreachable):
        discard down.catalogBytes(raw)

  test "a folder listing is read from the web page as JSON":
    withClient(c, dir):
      let good = """{"name": "icon.png", "path": "assets/icon.png", "contentType": "file"}"""
      let folder = """{"name": "icons", "path": "assets/icons", "contentType": "directory"}"""
      let junk = [
        """{"name": "x", "path": "../escape", "contentType": "file"}""",
        """{"name": "x", "path": "a//b", "contentType": "file"}""",
        """{"name": "x", "path": "a\nb", "contentType": "file"}""",
        """{"name": "x", "path": "a/b", "contentType": "symlink"}""",
        """{"name": 5, "path": "a/b", "contentType": "file"}""",
        """{"name": "x", "path": """" & repeat('y', 600) & """", "contentType": "file"}""",
        "\"text\""]
      fake.route("github.com/owner/repo/tree/HEAD/assets",
                 reply(200, listingPage("[" & good & "," & folder & "," & junk.join(",") & "]")))
      let (items, repo) = c.webListing("owner/repo", "assets")
      check repo == "owner/repo"
      check items.len == 2
      check items[0] == (name: "icon.png", path: "assets/icon.png", contentType: "file")
      check items[1] == (name: "icons", path: "assets/icons", contentType: "directory")
      check fake.requests[0].header("accept") == "application/json"
      fake.route("github.com/owner/repo/tree/HEAD", reply(200, listingPage("[" & good & "]")))
      discard c.webListing("owner/repo", "")
      check fake.requests[^1].target == "/owner/repo/tree/HEAD"

  test "listing items missing required fields are ignored":
    withClient(c, dir):
      let good = """{"name": "icon.png", "path": "assets/icon.png", "contentType": "file"}"""
      let missingType = """{"name": "x", "path": "a/b"}"""
      let missingPath = """{"name": "x", "contentType": "file"}"""
      let missingName = """{"path": "a/b", "contentType": "file"}"""
      fake.route("github.com/owner/repo/tree/HEAD/assets",
                 reply(200, listingPage("[" & good & "," & missingType & "," & missingPath & "," & missingName & "]")))
      let (items, _) = c.webListing("owner/repo", "assets")
      check items == @[(name: "icon.png", path: "assets/icon.png", contentType: "file")]

  test "a moved repository reports its current name":
    withClient(c, dir):
      for (final, expected) in [
          ("https://github.com/OrcaSlicer/OrcaSlicer/tree/HEAD", "OrcaSlicer/OrcaSlicer"),
          ("https://github.com/New-Owner/new.repo/tree/HEAD/assets/icons", "New-Owner/new.repo"),
          ("https://github.com/owner/repo/tree/HEAD/assets", "owner/repo"),
          ("https://github.com/blob/only", "owner/repo"),
          ("https://github.com/../../x/tree/HEAD", "owner/repo")]:
        fake.clearRoutes()
        fake.route("github.com/owner/repo/tree/HEAD", reply(301, "", {"Location": final}))
        fake.route(final["https://".len .. ^1], reply(200, listingPage("[]")))
        check c.webListing("owner/repo", "")[1] == expected

  test "a listing in an unexpected form is an error, not a guess":
    withClient(c, dir):
      let key = "github.com/owner/repo/tree/HEAD"
      for body in ["not json", "[]", """{"payload": {}}""", """{"payload": 5}""", "null"]:
        fake.route(key, reply(200, body))
        check "expected form" in errorText(c.webListing("owner/repo", ""))
      fake.route(key, reply(200, listingPage("\"not a list\"")))
      check c.webListing("owner/repo", "").items.len == 0
      fake.route(key, reply(200, repeat('x', maxListing + 1)))
      expect(ValueError):
        discard c.webListing("owner/repo", "")
      fake.route(key, reply(301))  # a redirect that could not be used
      check "HTTP 301" in errorText(c.webListing("owner/repo", ""))

suite "redirect location, moved repositories and latest tags":
  const
    headKey = "HEAD github.com/owner/repo/releases/latest"
    pageUrl = "https://github.com/owner/repo/releases/latest"

  test "a redirect is reported without following it":
    withClient(c, dir):
      fake.route(headKey, reply(302, "", {"Location": "/owner/repo/releases/tag/v1.0.0"}))
      fake.route("github.com/owner/repo/releases/tag/v1.0.0", reply(200, "tag page"))
      check c.redirectLocation(pageUrl) == "/owner/repo/releases/tag/v1.0.0"
      check fake.requests.len == 1
      check fake.requests[0].meth == "HEAD"
      check fake.requests[0].header("user-agent").startsWith("AppGlider/")
      for code in [301, 303]:
        fake.route(headKey, reply(code, "", {"Location": "/x"}))
        check c.redirectLocation(pageUrl) == "/x"

  test "other answers and failures give nothing":
    withClient(c, dir):
      for answer in [reply(404), reply(429), reply(302), reply(500, "", {"Location": "/x"}),
                     reply(307, "", {"Location": "/x"}), reply(200, "a normal page")]:
        fake.route(headKey, answer)
        check c.redirectLocation(pageUrl) == ""
      c.setTimeouts(200, 200)
      fake.route(headKey, reply(302, "", {"Location": "/x"}, delayMs = 1500))
      check c.redirectLocation(pageUrl) == ""
      let down = refused()
      defer: free(down)
      check down.redirectLocation(pageUrl) == ""

  test "only github.com pages are asked":
    withClient(c, dir):
      for other in ["https://api.github.com/repos/owner/repo/releases/latest",
                    "https://example.com/owner/repo/releases/latest",
                    "http://github.com/owner/repo/releases/latest"]:
        fake.route("HEAD " & other.split("://", 1)[1], reply(302, "", {"Location": "/x"}))
        check c.redirectLocation(other) == ""
      check fake.requests.len == 0

  test "the redirect names the new repository":
    withClient(c, dir):
      for (location, expected) in [
          ("https://github.com/emmertex/chromaforge", "emmertex/chromaforge"),
          ("/emmertex/chromaforge", "emmertex/chromaforge"),
          ("https://github.com/emmertex/chromaforge/", "emmertex/chromaforge"),
          ("https://github.com/Emmertex/LightCraft-Classic", ""),  # only the case changed
          ("https://github.com/login?return_to=x", ""),
          ("https://example.com/emmertex/chromaforge", ""),
          ("https://github.com/emmertex/chromaforge/releases", ""),
          ("https://github.com/emmertex/..", ""),
          ("http://github.com/emmertex/chromaforge", ""),
          ("", "")]:
        fake.route("HEAD github.com/emmertex/lightcraft-classic",
                   (if location.len > 0: reply(301, "", {"Location": location}) else: reply(404)))
        check c.movedTo("emmertex/lightcraft-classic") == expected

  test "tags are read from the redirect of this repository":
    withClient(c, dir):
      proc tag(location: string): string =
        fake.route(headKey, (if location.len > 0: reply(302, "", {"Location": location}) else: reply(404)))
        c.latestTag("owner/repo")
      let base = "https://github.com/Owner/Repo/releases/tag/"
      check tag(base & "v1.2.3") == "v1.2.3"
      check tag("/owner/repo/releases/tag/v0.6") == "v0.6"
      check tag(base & "app%2Fv1.2.3") == "app/v1.2.3"
      check tag(base & "studio-v0.6.0") == "studio-v0.6.0"

  test "anything else is unknown so callers fall back to the API":
    withClient(c, dir):
      for location in ["", "https://github.com/owner/repo/releases",
                       "https://github.com/owner/repo",
                       "https://github.com/other/renamed/releases/tag/v1.0.0",
                       "https://evil.example/owner/repo/releases/tag/v1.0.0",
                       "http://github.com/owner/repo/releases/tag/v1.0.0",
                       "https://github.com/owner/repo/releases/tag/nightly",
                       "https://github.com/owner/repo/releases/tag/"]:
        fake.route(headKey, (if location.len > 0: reply(302, "", {"Location": location}) else: reply(404)))
        check c.latestTag("owner/repo") == ""

suite "release feed":
  const
    atom = """<?xml version="1.0" encoding="UTF-8"?>
<feed xmlns="http://www.w3.org/2005/Atom">
  <link type="text/html" rel="alternate" href="https://github.com/owner/repo/releases"/>
  <entry>
    <id>tag:github.com,2008:Repository/1/v1.3.0-beta.1</id>
    <link rel="alternate" type="text/html" href="https://github.com/Owner/Repo/releases/tag/v1.3.0-beta.1"/>
    <content type="html">&lt;a href="https://github.com/owner/repo/releases/tag/v9.9.9"&gt;spoof&lt;/a&gt;</content>
  </entry>
  <entry>
    <link rel="alternate" type="text/html" href="https://github.com/owner/repo/releases/tag/app%2Fv1.2.3"/>
  </entry>
  <entry>
    <link rel="alternate" type="text/html" href="https://github.com/other/repo/releases/tag/v7.0.0"/>
  </entry>
  <entry>
    <link rel="alternate" type="text/html" href="https://github.com/owner/repo/releases/tag/nightly"/>
  </entry>
  <entry>
    <link rel="alternate" type="text/html" href="https://github.com/owner/repo/releases/tag/v1.3.0-beta.1"/>
  </entry>
</feed>"""
    key = "github.com/owner/repo/releases.atom"
    expectedTags = @["v1.3.0-beta.1", "app/v1.2.3"]

  test "tags come from this repository's release links only and are remembered":
    withClient(c, dir):
      fake.route(key, reply(200, atom, {"ETag": "W/\"a\""}))
      check c.feedTags("app", "owner/repo") == some(expectedTags)
      check fake.requests[0].header("if-none-match") == ""
      let saved = parseJson(readFile(dir / "app-feed.json"))
      check saved == %*{"etag": "W/\"a\"", "tags": expectedTags}
      check readFile(dir / "app-feed.json") == pretty(saved, 2)

  test "a saved ETag makes the request conditional and a 304 reuses the saved tags":
    withClient(c, dir):
      fake.route(key, reply(200, atom, {"ETag": "W/\"a\""}), reply(304, noLength = true))
      discard c.feedTags("app", "owner/repo")
      check c.feedTags("app", "owner/repo") == some(expectedTags)
      check fake.requests[1].header("if-none-match") == "W/\"a\""

  test "failures and unusable saved files mean unknown":
    withClient(c, dir):
      let file = dir / "app-feed.json"
      fake.route(key, reply(500))
      check c.feedTags("app", "owner/repo").isNone
      writeFile(file, "not json")
      check c.feedTags("app", "owner/repo").isNone
      check fake.requests[^1].header("if-none-match") == ""  # a bad file is never trusted
      writeFile(file, """{"etag": 5, "tags": "x"}""")
      fake.route(key, reply(200, "<feed/>", {"ETag": "e"}))
      check c.feedTags("app", "owner/repo") == some(newSeq[string]())
      check fake.requests[^1].header("if-none-match") == ""
      writeFile(file, "[]")
      check c.feedTags("app", "owner/repo") == some(newSeq[string]())
      writeFile(file, """{"etag": "e", "tags": [1]}""")
      check c.feedTags("app", "owner/repo") == some(newSeq[string]())
      check fake.requests[^1].header("if-none-match") == ""

  test "a feed cache missing etag or tags is ignored":
    withClient(c, dir):
      let file = dir / "app-feed.json"
      for bad in ["{}", """{"etag": "e"}""", """{"tags": []}"""]:
        writeFile(file, bad)
        fake.route(key, reply(200, "<feed/>", {"ETag": "e"}))
        check c.feedTags("app", "owner/repo") == some(newSeq[string]())
        check fake.requests[^1].header("if-none-match") == ""

  test "at most fifty distinct tags are kept":
    withClient(c, dir):
      var feed = "<feed>"
      for i in 1 .. 60:
        feed.add """<entry><link rel="alternate" href="https://github.com/owner/repo/releases/tag/v1.0.""" &
          $i & """"/></entry>"""
      fake.route(key, reply(200, feed, {"ETag": "e"}))
      let tags = c.feedTags("app", "owner/repo").get
      check tags.len == 50
      check tags[0] == "v1.0.1" and tags[49] == "v1.0.50"

  test "a malformed feed still yields the links before the damage":
    withClient(c, dir):
      fake.route(key, reply(200, """<feed><link rel="alternate" href="https://github.com/owner/repo/releases/tag/v2.0.0"/><entry><<<>>>""", {"ETag": "e"}))
      check c.feedTags("app", "owner/repo") == some(@["v2.0.0"])

  test "the feed request is conditional, bounded and never follows redirects":
    withClient(c, dir):
      fake.route(key, reply(200, "<feed/>", {"ETag": "W/\"x\""}))
      let got = c.feedRequest("owner/repo", "W/\"old\"")
      check got.isSome and got.get == (status: 200, body: "<feed/>", etag: "W/\"x\"")
      check fake.requests[0].target == "/owner/repo/releases.atom"
      check fake.requests[0].header("if-none-match") == "W/\"old\""
      fake.route(key, reply(301, "", {"Location": "https://github.com/new/repo/releases.atom"}))
      fake.route("github.com/new/repo/releases.atom", reply(200, "<feed/>"))
      check c.feedRequest("owner/repo", "").isNone
      check fake.hits("github.com/new/repo/releases.atom") == 0

  test "feed request outcomes":
    withClient(c, dir):
      fake.route(key, reply(304))
      let notModified = c.feedRequest("owner/repo", "W/\"e\"")
      check notModified.isSome and notModified.get == (status: 304, body: "", etag: "W/\"e\"")
      check c.feedRequest("owner/repo", "").isNone  # a 304 needs a saved ETag
      for code in [404, 429, 500]:
        fake.route(key, reply(code))
        check c.feedRequest("owner/repo", "").isNone
      c.setTimeouts(200, 200)
      fake.route(key, reply(200, "<feed/>", delayMs = 1500))
      check c.feedRequest("owner/repo", "").isNone
      let down = refused()
      defer: free(down)
      check down.feedRequest("owner/repo", "").isNone
      c.setTimeouts(20000, 10000)
      fake.route(key, reply(200, repeat('x', maxFeed + 1)))
      check c.feedRequest("owner/repo", "").isNone
      fake.route(key, reply(200, repeat('x', maxFeed)))
      check c.feedRequest("owner/repo", "").get.body.len == maxFeed

suite "download":
  const
    assetUrl = "https://github.com/o/r/releases/download/v1/App.AppImage"
    assetKey = "github.com/o/r/releases/download/v1/App.AppImage"
    cdnKey = "release-assets.githubusercontent.com/blob/1"

  proc viaCdn() =
    fake.route(assetKey, reply(302, "", {"Location": "https://release-assets.githubusercontent.com/blob/1?sig=x"}))

  test "the body is streamed through the CDN redirect with progress":
    withClient(c, dir):
      viaCdn()
      let data = repeat("0123456789", 30_000)
      fake.route(cdnKey, reply(200, data))
      var got = 0
      var pieces = 0
      var lastDone = 0'i64
      var lastTotal = 0'i64
      let sink = proc (d: openArray[char]) =
        got += d.len
        inc pieces
      let progress = proc (done, total: int64) =
        lastDone = done
        lastTotal = total
      let n = c.download(assetUrl, sink, expectedSize = data.len, onProgress = progress)
      check n == data.len and got == data.len
      check pieces > 5
      check lastDone == data.len and lastTotal == data.len
      check fake.requests[1].host == "release-assets.githubusercontent.com"

  test "a size that differs from the published one is refused before any byte":
    withClient(c, dir):
      fake.route(assetKey, reply(200, "12345"))
      var got = 0
      check errorText(c.download(assetUrl, proc (d: openArray[char]) = got += d.len,
                                 expectedSize = 4)) ==
        "The download size did not match the published size."
      check got == 0

  test "bytes past the published size never reach the sink":
    withClient(c, dir):
      fake.route(assetKey, reply(raw = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n" &
        repeat("a\r\n0123456789\r\n", 20) & "0\r\n\r\n"))
      var got = 0
      check errorText(c.download(assetUrl, proc (d: openArray[char]) = got += d.len,
                                 expectedSize = 95)) == "The download exceeded its published size."
      check got <= 95

  test "cancelling stops the stream between chunks":
    withClient(c, dir):
      fake.route(assetKey, reply(200, repeat('x', 2_000_000)))
      let token = newCancelToken()
      defer: free(token)
      var got = 0
      let sink = proc (d: openArray[char]) =
        got += d.len
        if got > 100_000: cancel(token)
      expect(Cancelled):
        discard c.download(assetUrl, sink, cancel = token)
      check got < 2_000_000

  test "a redirect to an untrusted place delivers nothing":
    withClient(c, dir):
      fake.route(assetKey, reply(302, "", {"Location": "https://evil.test/blob"}))
      var got = 0
      check "untrusted" in errorText(c.download(assetUrl, proc (d: openArray[char]) = got += d.len))
      check got == 0
      check fake.requests.len == 1

  test "credentials do not follow the redirect to the CDN":
    withEnv("APPGLIDER_GITHUB_TOKEN", "secret"):
      fake.clearRoutes()
      let c = fake.newTestClient("", useToken = true)
      defer: free(c)
      fake.route("api.github.com/repos/o/r/releases/assets/1", reply(302, "",
        {"Location": "https://objects.githubusercontent.com/blob/2"}))
      fake.route("objects.githubusercontent.com/blob/2", reply(200, "data"))
      var got = 0
      discard c.download("https://api.github.com/repos/o/r/releases/assets/1",
                         proc (d: openArray[char]) = got += d.len)
      check got == 4
      check fake.requests[0].header("authorization") == "Bearer secret"
      check fake.requests[1].header("authorization") == ""

  test "a cut connection after some bytes is an interrupted download":
    withClient(c, dir):
      fake.route(assetKey, reply(200, repeat('x', 1000), cutAfter = 400))
      var got = 0
      try:
        discard c.download(assetUrl, proc (d: openArray[char]) = got += d.len)
        fail()
      except DownloadInterrupted as e:
        check e.msg == unreachableText
        check e of Unreachable
      check got == 400
      check fake.hits(assetKey) == 1  # not retried once bytes were delivered

  test "failures before the first byte are retried and mapped like other requests":
    withClient(c, dir):
      fake.route(assetKey, reply(503), reply(200, "ok"))
      var got = 0
      check c.download(assetUrl, proc (d: openArray[char]) = got += d.len) == 2
      fake.route(assetKey, reply(404))
      expect(MissingResource):
        discard c.download(assetUrl, proc (d: openArray[char]) = discard)
      fake.route(assetKey, reply(503))
      expect(ServerError):
        discard c.download(assetUrl, proc (d: openArray[char]) = discard)
      c.setRetryUntil("github.com", 5000)
      expect(RateLimited):
        discard c.download(assetUrl, proc (d: openArray[char]) = discard)
      expect(ValueError):
        discard c.download("https://example.com/x", proc (d: openArray[char]) = discard)
      let down = refused()
      defer: free(down)
      expect(Unreachable):
        discard down.download(assetUrl, proc (d: openArray[char]) = discard)

fake.stopFake()
