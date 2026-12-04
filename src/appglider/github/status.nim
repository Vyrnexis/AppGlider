## What AppGlider has observed about GitHub's request allowance and the last
## release check. It only records what existing requests reported and makes no
## requests of its own. One `StatusTracker` is shared by every thread.

import std/[httpcore, locks, math, strformat, strutils, times]

const
  plentifulQuota* = 30
    ## Enough observed requests left that a few overlapping checks cannot exhaust them.

type
  ReleaseSource* = enum
    ## Where the most recent release result came from.
    rsApi = "GitHub API"
    rsReleasePage = "GitHub release page"
    rsFeed = "GitHub release feed"
    rsPublicPages = "Public GitHub pages"
    rsCached = "Cached information"

  Clock* = proc (): float {.nimcall, gcsafe.}
    ## Seconds since the Unix epoch.

  Allowance* = object
    ## The last reported (remaining, limit) pair while its window is current.
    known*: bool
    remaining*, limit*: int

  StatusState = object
    lock: Lock
    clock: Clock
    haveQuota: bool
    remaining, limit: int
    resetAt: float
    source, repo: string
    checkedAt: float

  StatusTracker* = ptr StatusState
    ## Allocate with `newStatusTracker`, release with `free`.

proc systemClock(): float {.nimcall, gcsafe.} = epochTime()

proc newStatusTracker*(): StatusTracker =
  result = cast[StatusTracker](allocShared0(sizeof(StatusState)))
  initLock(result.lock)
  result.clock = systemClock

proc free*(t: StatusTracker) =
  if t != nil:
    deinitLock(t.lock)
    `=destroy`(t[])
    deallocShared(t)

when defined(appgliderTesting):
  proc setClock*(t: StatusTracker, clock: Clock) =
    ## Tests only: replaces the time source.
    t.clock = clock

proc now*(t: StatusTracker): float = t.clock()
  ## The current time as this tracker sees it.

proc quotaPlentiful*(t: StatusTracker): bool =
  ## True while a large, current count is known.
  let n = t.now
  withLock t.lock:
    result = t.haveQuota and t.resetAt > n and t.remaining >= plentifulQuota

proc quotaLow*(t: StatusTracker): bool =
  ## True only when GitHub last reported fewer requests than a scheduled check should use.
  let n = t.now
  withLock t.lock:
    result = t.haveQuota and t.resetAt > n and t.remaining < plentifulQuota

proc allowance*(t: StatusTracker): Allowance =
  ## The last reported (remaining, limit) while its window is current.
  let n = t.now
  withLock t.lock:
    if t.haveQuota and t.resetAt > n:
      result = Allowance(known: true, remaining: t.remaining, limit: t.limit)

proc parseCount(value: string): int64 =
  ## Raises ValueError unless the text is a whole number.
  let s = value.strip
  if s.len == 0: raise newException(ValueError, "empty")
  parseBiggestInt(s)

proc observeHeaders*(t: StatusTracker, headers: HttpHeaders) =
  ## Records the X-RateLimit-* headers of an API response; anything odd is ignored.
  if headers.isNil: return
  var remaining, limit, resetAt: int64
  try:
    remaining = parseCount(headers.getOrDefault("X-RateLimit-Remaining"))
    limit = parseCount(headers.getOrDefault("X-RateLimit-Limit"))
    resetAt = parseCount(headers.getOrDefault("X-RateLimit-Reset"))
  except ValueError:
    return
  let n = t.now
  if not (remaining >= 0 and remaining <= limit and limit <= 1_000_000_000 and
          resetAt > 0 and float(resetAt) <= n + 86400):
    return
  withLock t.lock:
    var rem = int(remaining)
    if t.haveQuota and float(resetAt) == t.resetAt:
      # Answers can finish out of order; the lowest count is the newest.
      rem = min(rem, t.remaining)
    t.haveQuota = true
    t.remaining = rem
    t.limit = int(limit)
    t.resetAt = float(resetAt)

proc observeHeaders*(t: StatusTracker, headers: openArray[(string, string)]) =
  ## Same, from plain name/value pairs.
  observeHeaders(t, newHttpHeaders(headers))

proc releaseResult*(t: StatusTracker, source: ReleaseSource, repo: string, checkedAt: float) =
  ## Records where the latest release answer came from.
  withLock t.lock:
    t.source = $source
    t.repo = repo
    t.checkedAt = checkedAt

proc clockText(at: float, format: string): string =
  fromUnix(int64(floor(at))).local.format(format)

proc describe*(t: StatusTracker, apiRetry = 0.0, publicRetry = 0.0):
    tuple[label, details: string, limited: bool] =
  ## The status label, its detail text and whether requests are paused.
  let n = t.now
  var
    haveQuota: bool
    remaining, limit: int
    resetAt, checkedAt: float
    source, repo: string
  withLock t.lock:
    haveQuota = t.haveQuota
    remaining = t.remaining
    limit = t.limit
    resetAt = t.resetAt
    source = t.source
    repo = t.repo
    checkedAt = t.checkedAt
  var api = apiRetry
  let freshQuota = haveQuota and resetAt > n
  if freshQuota and remaining == 0:
    api = max(api, resetAt)
  let limited = api > n or publicRetry > n
  let label =
    if limited: "GitHub: limited"
    elif source == $rsCached: "GitHub: cached"
    elif source == $rsPublicPages: "GitHub: public pages"
    elif freshQuota: &"GitHub: {remaining}/{limit}"
    else: "GitHub status"
  var details: seq[string]
  if freshQuota:
    details.add &"API requests remaining: {remaining} of {limit} (last reported)."
    details.add &"Request window resets at {clockText(resetAt, \"HH:mm:ss\")} (local time)."
  else:
    details.add "API requests remaining: unknown until the next GitHub response."
  for (host, retry) in [("GitHub API", api), ("Public GitHub pages", publicRetry)]:
    if retry > n:
      let minutes = max(1, int(ceil((retry - n) / 60)))
      details.add &"{host} paused: retry in {minutes} min, at " &
        &"{clockText(retry, \"HH:mm:ss\")} (local time)."
  if source.len > 0:
    details.add "Most recent release result: " & repo
    details.add "Source: " & source & "."
    details.add "Last successful release check: " &
      clockText(checkedAt, "dd MMM yyyy, HH:mm:ss") & " (local time)."
  else:
    details.add "No successful release check this session."
  (label, details.join("\n"), limited)
