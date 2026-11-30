## Tests of github/status, ported from test_github_status.py. The requests the
## Python tests faked go to the fake GitHub server; the discovery cases that
## drive `discover_releases`/`latest_release` (they need release_info and
## download) are covered here only through `releaseResult` and `describe`, which
## is the part of them that belongs to this module.

import std/[os, strutils, times, unittest]
import appglider/github/http
import ./fakegithub
import ./helpers

var
  fake = startFake()
  fakeNow: float = 1000

proc clock(): float {.nimcall, gcsafe.} =
  {.cast(gcsafe).}:
    fakeNow

const
  toolUrl = "https://api.github.com/repos/owner/tool"
  toolKey = "api.github.com/repos/owner/tool"
  normal = [("X-RateLimit-Remaining", "48"), ("X-RateLimit-Limit", "60"),
            ("X-RateLimit-Reset", "1600")]

proc with(headers: openArray[(string, string)], name, value: string): seq[(string, string)] =
  for (n, v) in headers:
    result.add (n, if n == name: value else: v)

template withClient(c, dir, body: untyped) =
  fake.clearRoutes()
  fakeNow = 1000
  withTempRoot dir:
    let c = fake.newTestClient(dir)
    c.status.setClock(clock)
    try:
      body
    finally:
      free(c)

proc localTime(at: float, format: string): string =
  fromUnix(int64(at)).local.format(format)

suite "request status":
  test "normal API responses report counts and expire without guessing":
    withClient(c, dir):
      fake.route(toolKey, reply(200, "{}", normal))
      discard c.request(toolUrl)
      var (label, details, limited) = c.requestStatus()
      check label == "GitHub: 48/60"
      check "48 of 60 (last reported)" in details
      check "Request window resets at " & localTime(1600, "HH:mm:ss") & " (local time)." in details
      check not limited
      fakeNow = 1601
      (label, details, limited) = c.requestStatus()
      check label == "GitHub status"
      check "unknown" in details
      check not limited
      check fake.hits(toolKey) == 1

  test "a slow older answer does not raise the remaining count":
    withClient(c, dir):
      let s = c.status
      s.observeHeaders(normal.with("X-RateLimit-Remaining", "0"))
      s.observeHeaders(normal.with("X-RateLimit-Remaining", "1"))
      check s.allowance.known
      check (s.allowance.remaining, s.allowance.limit) == (0, 60)
      s.observeHeaders(normal.with("X-RateLimit-Reset", "1700"))
      check (s.allowance.remaining, s.allowance.limit) == (48, 60)  # a new window starts over

  test "quota is plentiful only while a large fresh count is known":
    withClient(c, dir):
      let s = c.status
      check not s.quotaPlentiful
      check not s.quotaLow
      s.observeHeaders(normal)
      check s.quotaPlentiful
      check not s.quotaLow
      s.observeHeaders(normal.with("X-RateLimit-Remaining", "29"))
      check not s.quotaPlentiful
      check s.quotaLow
      s.observeHeaders(normal.with("X-RateLimit-Remaining", "30"))
      s.observeHeaders(normal)  # the lowest count of a window is kept
      check not s.quotaPlentiful
      s.observeHeaders(normal.with("X-RateLimit-Reset", "1700"))
      check s.quotaPlentiful
      fakeNow = 1701
      check not s.quotaPlentiful
      check not s.quotaLow
      check not s.allowance.known

  test "rate-limit errors and restored cooldowns show retry time":
    withClient(c, dir):
      fake.route(toolKey, reply(403, "", normal.with("X-RateLimit-Remaining", "0")))
      expect(RateLimited):
        discard c.request(toolUrl)
      var (label, details, limited) = c.requestStatus()
      check label == "GitHub: limited"
      check "0 of 60" in details
      check "retry in 10 min" in details
      check "GitHub API paused: retry in 10 min, at " &
        localTime(1600, "HH:mm:ss") & " (local time)." in details
      check limited
      fakeNow = 1601
      check not c.requestStatus().limited
      check "unknown" in c.requestStatus().details
      writeFile(dir / "limits.json", """{"github.com": 1120}""")
      fakeNow = 1000
      c.restoreRateLimits()
      check "Public GitHub pages paused: retry in 2 min" in c.requestStatus().details

  test "a secondary limit does not claim the primary allowance is empty":
    withClient(c, dir):
      c.status.observeHeaders(normal)
      c.setRetryUntil("api.github.com", 1060)
      let (label, details, limited) = c.requestStatus()
      check limited
      check label == "GitHub: limited"
      check "48 of 60" in details
      check "retry in 1 min" in details

  test "missing, malformed and non-API headers do not invent counts":
    withClient(c, dir):
      let bad: seq[seq[(string, string)]] = @[
        newSeq[(string, string)](),
        @(normal.with("X-RateLimit-Remaining", "bad")),
        @(normal.with("X-RateLimit-Remaining", "61")),
        @(normal.with("X-RateLimit-Remaining", "-1")),
        @(normal.with("X-RateLimit-Reset", "NaN")),
        @(normal.with("X-RateLimit-Reset", "0")),
        @(normal.with("X-RateLimit-Reset", $(1000 + 86400 + 1))),
        @(normal.with("X-RateLimit-Limit", "1000000001")),
        @(normal.with("X-RateLimit-Limit", ""))]
      for headers in bad:
        c.status.observeHeaders(headers)
        check "unknown" in c.requestStatus().details
        check not c.status.allowance.known
      fake.route("github.com/owner/tool", reply(200, "page", normal))
      discard c.request("https://github.com/owner/tool")
      check "unknown" in c.requestStatus().details

  test "a limit of exactly a day ahead and spaces around numbers are accepted":
    withClient(c, dir):
      c.status.observeHeaders(normal.with("X-RateLimit-Reset", $(1000 + 86400)))
      check c.status.allowance.known
      c.status.observeHeaders([("x-ratelimit-remaining", " 5 "), ("X-RATELIMIT-LIMIT", "60"),
                               ("x-ratelimit-reset", $(1000 + 86400))])
      check c.status.allowance.remaining == 5

suite "release results":
  test "no release check yet":
    withClient(c, dir):
      check "No successful release check this session." in c.requestStatus().details

  test "API results, cached results and public fallbacks keep their check times":
    withClient(c, dir):
      let s = c.status
      s.releaseResult(rsApi, "owner/tool", 1000)
      var (label, details, limited) = c.requestStatus()
      check "Source: GitHub API." in details
      check "Most recent release result: owner/tool" in details
      let checked = "Last successful release check: " &
        localTime(1000, "dd MMM yyyy, HH:mm:ss") & " (local time)."
      check checked in details
      check label == "GitHub status"
      # a cached answer later does not move the check time
      s.releaseResult(rsCached, "owner/tool", 1000)
      (label, details, limited) = c.requestStatus()
      check label == "GitHub: cached"
      check checked in details
      check "Source: Cached information." in details
      s.releaseResult(rsPublicPages, "owner/tool", 1300)
      (label, details, limited) = c.requestStatus()
      check label == "GitHub: public pages"
      check "Source: Public GitHub pages." in details
      check not limited
      s.releaseResult(rsFeed, "owner/tool", 1300)
      check "Source: GitHub release feed." in c.requestStatus().details
      s.releaseResult(rsReleasePage, "owner/tool", 1300)
      check "Source: GitHub release page." in c.requestStatus().details

  test "a limit outranks the source in the label":
    withClient(c, dir):
      c.status.releaseResult(rsCached, "owner/tool", 1000)
      c.setRetryUntil("github.com", 1000 + 30)
      let (label, details, limited) = c.requestStatus()
      check label == "GitHub: limited"
      check limited
      check "Public GitHub pages paused: retry in 1 min" in details

  test "an observed quota and a source show together":
    withClient(c, dir):
      c.status.observeHeaders(normal)
      c.status.releaseResult(rsApi, "owner/tool", 1000)
      let (label, details, _) = c.requestStatus()
      check label == "GitHub: 48/60"
      check "Source: GitHub API." in details

suite "threads":
  test "observing from several threads keeps the lowest count":
    withClient(c, dir):
      var threads: array[4, Thread[(StatusTracker, int)]]
      proc work(args: (StatusTracker, int)) {.thread.} =
        for i in 1 .. 200:
          args[0].observeHeaders([("X-RateLimit-Remaining", $(50 + args[1] - i div 10)),
                                  ("X-RateLimit-Limit", "60"), ("X-RateLimit-Reset", "1600")])
          args[0].releaseResult(rsApi, "owner/tool", 1000)
      for i in 0 ..< 4:
        createThread(threads[i], work, (c.status, i))
      joinThreads(threads)
      check c.status.allowance.remaining == 30  # thread 0 ends at 50 - 200 div 10

fake.stopFake()
