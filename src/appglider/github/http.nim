## Restricted GitHub HTTP access: requests, rate limits, ETag cache and web resources.
##
## Everything goes through a `GitHubClient`. It owns the per-host retry state
## (saved to `limits.json`), the API ETag cache (`etags.json`) and the request
## status shown in the UI, and it is safe to share between threads: all shared
## state sits behind one lock. Calls block, so run them on worker threads.
##
## Only the six GitHub hosts are ever contacted, over https. Redirects are
## followed by hand, so every `Location` is checked before it is requested.

import std/[httpcore, json, locks, math, monotimes, options, os, parsexml,
            posix, streams, strutils, tables, times, unicode, uri]
when defined(appgliderTesting):
  import std/atomics
import ../core/[cancel, catalog, storage]
import ../core/catalogfile as catalogfile
import ./versions
import ../version
import ./status
import ./transport

export httpcore.HttpMethod, httpcore.HttpHeaders
export status
export transport.ResponseTooLarge

const
  retryStatuses* = [500, 502, 503, 504]
  etagEntries* = 200
  etagBodyLimit* = 512 * 1024
  maxMetadata* = 4 * 1024 * 1024
  maxListing* = 3 * 1024 * 1024
  maxFeed* = 8 * 1024 * 1024
  maxCatalog = catalogfile.MaxBytes
    ## Size limit of a catalog file (the catalog parser's own limit).
  maxFeedTags = 50
  maxRedirects = 10
  requestTimeoutMs = 20_000
  headTimeoutMs = 10_000
  dayInSeconds = 24.0 * 60 * 60
  allowedHosts = ["api.github.com", "github.com", "raw.githubusercontent.com",
                  "release-assets.githubusercontent.com", "objects.githubusercontent.com",
                  "github-releases.githubusercontent.com"]
  unreachableText* = "Could not reach GitHub. Check your connection and try again."

type
  MissingResource* = object of ValueError
    ## A GitHub resource returned HTTP 404.

  MetadataTooLarge* = object of ValueError
    ## An answer larger than AppGlider reads; asking for less may fit.

  RateLimited* = object of ValueError
    host*: string
    retryAt*: float

  Unreachable* = object of ValueError
    ## GitHub could not be reached at all; the text is `unreachableText`.

  ServerError* = object of ValueError
    ## GitHub failed on its side (HTTP 5xx).
    code*: int

  StatusFailure* = object of ValueError
    ## A plain-language failure for an HTTP status other than 5xx.
    code*: int

  RepositoryMoved* = object of ValueError
    ## GitHub redirects the repository to a new owner/name.
    oldRepo*, newRepo*: string

  HttpStatusError* = object of CatchableError
    ## A final answer that is not a success and has no friendlier mapping (such
    ## as 304 or 409). Counterpart of Python's `HTTPError`.
    code*: int
    headers*: HttpHeaders

  DownloadInterrupted* = object of Unreachable
    ## A download that failed after some of its bytes had been delivered.

  GitHubResponse* = object
    ## A successful (2xx) answer. The body is read completely, up to the limit;
    ## after `download` it is empty and `received` counts the streamed bytes.
    code*: int
    received*: int64
    headers*: HttpHeaders
    body*: string
    url*: string  ## Where the answer finally came from (after redirects).

  UrlParts = object
    scheme, netloc, path, query, fragment: string

  FileStamp = object
    ok: bool
    mtimeSec, mtimeNsec, size: int64
    inode: uint64

  EtagEntry = object
    url, etag, body, json: string
    size: int

  ClientState = object
    lock: Lock
    status: StatusTracker
    cacheDir: string
    token: string
    retryDelays: seq[float]
    timeoutMs, headTimeoutMs, metadataLimit: int
    retryAfter: Table[string, float]
    etags: seq[EtagEntry]
    etagsRead: bool
    etagStamp: FileStamp
    etagLoads: int
    when defined(appgliderTesting):
      testPort: int
      etagValidations: Atomic[int]

  GitHubClient* = ptr ClientState
    ## Allocate with `newGitHubClient`, release with `free`.

  Feed* = tuple[status: int, body: string, etag: string]

# ---------------------------------------------------------------- messages

proc statusText*(code: int): string =
  ## A plain sentence for an HTTP error status from GitHub.
  if code >= 500:
    "GitHub is having a problem on its side (HTTP " & $code & "). " &
      "Nothing is wrong with your setup; try again later."
  else:
    "GitHub answered HTTP " & $code & "."

proc newRateLimited*(host: string, retryAt, now: float): ref RateLimited =
  ## The error for a paused host; `now` rounds the wait up to whole minutes.
  let minutes = max(1, int(ceil((retryAt - now) / 60)))
  let unit = if minutes == 1: "minute" else: "minutes"
  result = newException(RateLimited,
    "GitHub's request limit was reached. Try again in about " & $minutes & " " & unit &
    ". Apps you have installed keep working.")
  result.host = host
  result.retryAt = retryAt

proc newUnreachable*(): ref Unreachable =
  newException(Unreachable, unreachableText)

proc newServerError(code: int): ref ServerError =
  result = newException(ServerError, statusText(code))
  result.code = code

proc newStatusFailure(code: int): ref StatusFailure =
  result = newException(StatusFailure, statusText(code))
  result.code = code

proc newHttpStatusError(code: int, headers: HttpHeaders): ref HttpStatusError =
  result = newException(HttpStatusError, "HTTP " & $code)
  result.code = code
  result.headers = headers

proc newRepositoryMoved*(oldRepo, newRepo: string): ref RepositoryMoved =
  result = newException(RepositoryMoved, oldRepo & " moved to " & newRepo & " on GitHub.")
  result.oldRepo = oldRepo
  result.newRepo = newRepo

# -------------------------------------------------------------------- URLs

proc splitUrl(url: string): UrlParts =
  ## Splits like Python's `urlsplit`: the netloc is kept exactly as written.
  var rest = url
  let colon = rest.find(':')
  if colon > 0 and rest[0] in {'A'..'Z', 'a'..'z'}:
    var ok = true
    for c in rest[0 ..< colon]:
      if c notin {'A'..'Z', 'a'..'z', '0'..'9', '+', '-', '.'}:
        ok = false
        break
    if ok:
      result.scheme = rest[0 ..< colon].toLowerAscii
      rest = rest[colon + 1 .. ^1]
  if rest.startsWith("//"):
    var stop = rest.len
    for i in 2 ..< rest.len:
      if rest[i] in {'/', '?', '#'}:
        stop = i
        break
    result.netloc = rest[2 ..< stop]
    rest = rest[stop .. ^1]
  let hash = rest.find('#')
  if hash >= 0:
    result.fragment = rest[hash + 1 .. ^1]
    rest = rest[0 ..< hash]
  let question = rest.find('?')
  if question >= 0:
    result.query = rest[question + 1 .. ^1]
    rest = rest[0 ..< question]
  result.path = rest

proc validUrl*(url: string): bool =
  ## True only for https URLs on the six GitHub hosts, without user info.
  ## Spaces and control characters are refused as well.
  for c in url:
    if c <= ' ' or c == '\x7f': return false
  let p = splitUrl(url)
  p.scheme == "https" and p.netloc in allowedHosts

proc removeDotSegments(path: string): string =
  var parts: seq[string]
  let segments = path.split('/')
  for i, s in segments:
    case s
    of ".": (if i == segments.high: parts.add "")
    of "..":
      if parts.len > 1: parts.setLen(parts.len - 1)
      if i == segments.high: parts.add ""
    else: parts.add s
  parts.join("/")

proc joinUrl(base, location: string): string =
  ## Resolves a `Location` value against the URL it came from.
  let l = splitUrl(location)
  if l.scheme.len > 0: return location
  let b = splitUrl(base)
  if l.netloc.len > 0: return b.scheme & ":" & location
  var path, query: string
  if l.path.len == 0:
    path = b.path
    query = if l.query.len > 0: l.query else: b.query
  else:
    query = l.query
    if l.path[0] == '/':
      path = removeDotSegments(l.path)
    else:
      let slash = b.path.rfind('/')
      path = removeDotSegments((if slash >= 0: b.path[0 .. slash] else: "/") & l.path)
  result = b.scheme & "://" & b.netloc & path
  if query.len > 0: result.add "?" & query

proc quotePath(path: string): string =
  ## Like Python's `quote(path)`: only letters, digits and `_.-~/` stay as written.
  for c in path:
    if c in {'A'..'Z', 'a'..'z', '0'..'9', '_', '.', '-', '~', '/'}: result.add c
    else: result.add '%' & toHex(ord(c), 2)

proc unquote(text: string): string =
  ## Percent-decoding (a `+` stays a plus).
  decodeUrl(text, decodePlus = false)

proc repositoryPath(path: string): Option[string] =
  ## `owner/name` from "/owner/name" or "/owner/name/", else none.
  var p = path
  if p.len < 4 or p[0] != '/': return none(string)
  if p[^1] == '/': p.setLen(p.len - 1)
  let owner = p[1 .. ^1]
  if owner.count('/') != 1: return none(string)
  let name = owner.split('/')[1]
  if validRepo(owner) and name notin [".", ".."]: some(owner) else: none(string)

# ------------------------------------------------------------------ client

proc tokenFromEnv(): string =
  for name in ["APPGLIDER_GITHUB_TOKEN", "GITHUB_TOKEN"]:
    let value = getEnv(name).strip
    if value.len > 0:
      for c in value:
        if c <= ' ' or c == '\x7f': return ""
      return value

proc newGitHubClient*(cacheDir: string, useToken = false): GitHubClient =
  ## A client whose caches live in `cacheDir` (empty: no files are kept).
  ## With `useToken`, a token from APPGLIDER_GITHUB_TOKEN or GITHUB_TOKEN is sent
  ## to api.github.com and to no other host.
  result = cast[GitHubClient](allocShared0(sizeof(ClientState)))
  initLock(result.lock)
  result.status = newStatusTracker()
  result.cacheDir = cacheDir
  if useToken: result.token = tokenFromEnv()
  result.retryDelays = @[0.5, 1.5]
  result.timeoutMs = requestTimeoutMs
  result.headTimeoutMs = headTimeoutMs
  result.metadataLimit = maxMetadata
  result.retryAfter = initTable[string, float]()

proc free*(c: GitHubClient) =
  if c != nil:
    free(c.status)
    deinitLock(c.lock)
    `=destroy`(c[])
    deallocShared(c)

proc status*(c: GitHubClient): StatusTracker = c.status
  ## The tracker that records what this client observes.

proc hasToken*(c: GitHubClient): bool = c.token.len > 0

proc now(c: GitHubClient): float = c.status.now

when defined(appgliderTesting):
  proc setTestOrigin*(c: GitHubClient, port: int) =
    ## Tests only: sends every request to http://127.0.0.1:<port>/<host><path>
    ## instead of https://<host><path>. The allowlist still checks the real host.
    c.testPort = port

  proc setRetryDelays*(c: GitHubClient, delays: seq[float]) =
    c.retryDelays = delays

  proc setTimeouts*(c: GitHubClient, requestMs, headMs: int) =
    c.timeoutMs = requestMs
    c.headTimeoutMs = headMs

  proc setMetadataLimit*(c: GitHubClient, limit: int) =
    c.metadataLimit = limit

  proc setRetryUntil*(c: GitHubClient, host: string, until: float) =
    withLock c.lock:
      c.retryAfter[host] = until

  proc clearRetries*(c: GitHubClient) =
    withLock c.lock:
      c.retryAfter.clear()

  proc etagFileLoads*(c: GitHubClient): int =
    ## How many times etags.json was parsed (it is read again only when it changes).
    withLock c.lock:
      result = c.etagLoads

  proc etagJsonValidations*(c: GitHubClient): int =
    ## How many times an ETag entry body was validated as JSON.
    c.etagValidations.load()

proc retryUntil*(c: GitHubClient, host: string): float =
  ## When requests to `host` may resume, or 0.
  withLock c.lock:
    result = c.retryAfter.getOrDefault(host, 0.0)

proc retryTable*(c: GitHubClient): Table[string, float] =
  ## A copy of the paused hosts.
  withLock c.lock:
    result = c.retryAfter

# ------------------------------------------------------------ transport

proc headerText(headers: HttpHeaders, name: string): string =
  if headers != nil and headers.hasKey(name): $headers[name] else: ""

type Reply = object
  code: int
  headers: HttpHeaders
  body: string
  url: string

proc targetRequest(c: GitHubClient, p: UrlParts, meth: HttpMethod, headers: HttpHeaders,
                   timeoutMs, limit: int): Request =
  let path = if p.path.len == 0: "/" else: p.path
  result = Request(secure: true, host: p.netloc, port: 0,
                   target: path & (if p.query.len > 0: "?" & p.query else: ""),
                   meth: if meth == HttpHead: "HEAD" else: "GET",
                   connectTimeoutMs: timeoutMs, ioTimeoutMs: timeoutMs, maxBody: limit)
  when defined(appgliderTesting):
    if c.testPort != 0:
      result.secure = false
      result.host = "127.0.0.1"
      result.port = c.testPort
      result.target = "/" & p.netloc & result.target
  for key, value in headers: result.headers.add (key, value)

proc hop(c: GitHubClient, p: UrlParts, meth: HttpMethod, headers: HttpHeaders,
         timeoutMs, limit: int, follow: bool, sink: ChunkCallback,
         expected: int64): Reply =
  ## One request without redirects. Network trouble raises `TransportError`.
  ## A 2xx body goes to `sink` when there is one, otherwise (and for other
  ## answers) into `body`. A redirect that will be followed has its body skipped.
  let req = c.targetRequest(p, meth, headers, timeoutMs, limit)
  var body = ""
  var toSink = false
  let onHead = proc (code: int, h: HttpHeaders): bool {.closure, gcsafe.} =
    if follow and code in [301, 302, 303, 307, 308] and h.hasKey("Location"): return false
    if sink != nil and code in 200 .. 299:
      toSink = true
      let text = headerText(h, "Content-Length").strip
      if expected >= 0 and text.len in 1 .. 18 and text.allCharsInSet({'0'..'9'}) and
          parseBiggestInt(text) != expected:
        raise newException(ValueError, "The download size did not match the published size.")
    true
  let onChunk = proc (data: openArray[char]) {.closure, gcsafe.} =
    if toSink:
      sink(data)
    elif data.len > 0:
      let old = body.len
      body.setLen(old + data.len)
      copyMem(addr body[old], unsafeAddr data[0], data.len)
  let answer = stream(req, onHead, onChunk)
  Reply(code: answer.code, headers: answer.headers, body: body)

proc fetch(c: GitHubClient, url: string, meth: HttpMethod, extra: HttpHeaders,
           timeoutMs, limit: int, follow: bool, sink: ChunkCallback = nil,
           expected: int64 = -1): Reply =
  ## Requests `url`. With `follow`, redirects are followed one by one, each
  ## target checked first; credentials and validators do not leave their host.
  let headers = newHttpHeaders()
  headers["User-Agent"] = "AppGlider/" & appVersion
  if extra != nil:
    for key, value in extra: headers[key] = value
  var current = url
  if c.token.len > 0 and splitUrl(url).netloc == "api.github.com":
    headers["Authorization"] = "Bearer " & c.token
  var hops = 0
  while true:
    let parts = splitUrl(current)
    result = hop(c, parts, meth, headers, timeoutMs, limit, follow, sink, expected)
    result.url = current
    if follow and result.code in [301, 302, 303, 307, 308]:
      let location = headerText(result.headers, "Location")
      if location.len > 0 and hops < maxRedirects:
        let next = joinUrl(current, location)
        if not validUrl(next):
          raise newException(ValueError, "GitHub redirected to an untrusted download location.")
        if splitUrl(next).netloc != parts.netloc:
          # Credentials and cache validators belong to the host they were meant for.
          headers.del("Authorization")
          headers.del("If-None-Match")
        current = next
        inc hops
        continue
    return

proc pause(c: GitHubClient, seconds: float, cancel: CancelToken) =
  ## Waits before a retry; a cancel request ends the wait at once.
  let start = getMonoTime()
  while (getMonoTime() - start).inMilliseconds.float / 1000 < seconds:
    if cancel.isCancelled: break
    sleep(25)
  checkCancel(cancel)

# --------------------------------------------------------------- request

proc openOnce(c: GitHubClient, url, host: string, meth: HttpMethod, headers: HttpHeaders,
              limit: int, sink: ChunkCallback, expected: int64): GitHubResponse =
  ## One attempt: observes the rate-limit headers and maps GitHub's answers.
  let reply = fetch(c, url, meth, headers, c.timeoutMs, limit, follow = true, sink, expected)
  if host == "api.github.com":
    c.status.observeHeaders(reply.headers)
  if reply.code in 200 .. 299:
    return GitHubResponse(code: reply.code, headers: reply.headers, body: reply.body,
                          url: reply.url)
  if reply.code in [403, 429]:
    var limited = reply.code == 429 or
      headerText(reply.headers, "X-RateLimit-Remaining") == "0" or
      reply.headers.hasKey("Retry-After")
    if not limited:
      limited = "rate limit" in reply.body[0 ..< min(4096, reply.body.len)].toLowerAscii
    if limited:
      let now = c.now
      var retryAt = now + 60
      try:
        let reset = parseFloat(headerText(reply.headers, "X-RateLimit-Reset").strip)
        if reset == reset: retryAt = max(retryAt, reset)
      except ValueError: discard
      try:
        let wait = parseFloat(headerText(reply.headers, "Retry-After").strip)
        if wait == wait: retryAt = max(retryAt, now + wait)
      except ValueError: discard
      retryAt = min(retryAt, now + dayInSeconds)
      withLock c.lock:
        c.retryAfter[host] = retryAt
      raise newRateLimited(host, retryAt, now)
    raise newException(ValueError,
      "GitHub refused this request (HTTP 403). The repository may be private or " &
      "removed, or your network may be blocked. Check the address, then try again later.")
  if reply.code == 404:
    raise newException(MissingResource, "No published release was found in this repository.")
  raise newHttpStatusError(reply.code, reply.headers)

type ProgressCallback* = proc (received, total: int64) {.closure, gcsafe.}
  ## Called after each chunk of a download; `total` is -1 when unknown.

proc perform(c: GitHubClient, url: string, meth: HttpMethod, etag: string,
             cancel: CancelToken, limit: int, sink: ChunkCallback, expected: int64,
             onProgress: ProgressCallback): GitHubResponse =
  if not validUrl(url):
    raise newException(ValueError, "Refusing an untrusted download location.")
  let host = splitUrl(url).netloc
  let retryAt = c.retryUntil(host)
  if retryAt > c.now:
    raise newRateLimited(host, retryAt, c.now)
  let headers = newHttpHeaders()
  if etag.len > 0: headers["If-None-Match"] = etag
  var received = 0'i64
  var counting: ChunkCallback
  if sink != nil:
    counting = proc (data: openArray[char]) {.closure, gcsafe.} =
      checkCancel(cancel)
      if expected >= 0 and received + data.len > expected:
        raise newException(ValueError, "The download exceeded its published size.")
      sink(data)
      received += data.len
      if onProgress != nil: onProgress(received, expected)
  let attempts = c.retryDelays.len + 1
  for attempt in 0 ..< attempts:
    checkCancel(cancel)
    try:
      result = openOnce(c, url, host, meth, headers, limit, counting, expected)
      result.received = received
      return
    except HttpStatusError as e:
      if e.code in retryStatuses and attempt < c.retryDelays.len and received == 0:
        pause(c, c.retryDelays[attempt], cancel)
        continue
      if e.code >= 500: raise newServerError(e.code)
      raise
    except TransportError as e:
      if received > 0:
        raise newException(DownloadInterrupted, unreachableText)
      if e.timedOut and attempt < c.retryDelays.len:
        pause(c, c.retryDelays[attempt], cancel)
        continue
      raise newUnreachable()
  raise newUnreachable()  # not reached

proc request*(c: GitHubClient, url: string, meth = HttpGet, etag = "",
              cancel: CancelToken = nil, limit = maxMetadata): GitHubResponse =
  ## A GET or HEAD request with retries (500, 502, 503, 504 and timeouts) and
  ## rate-limit handling. Returns only 2xx answers. 403/429 limits raise
  ## `RateLimited` (and pause the host), 404 `MissingResource`, 5xx `ServerError`,
  ## a network failure `Unreachable`, any other status `HttpStatusError`, and a
  ## body above `limit` `ResponseTooLarge`.
  c.perform(url, meth, etag, cancel, limit, nil, -1, nil)

proc download*(c: GitHubClient, url: string, sink: ChunkCallback, expectedSize: int64 = -1,
               cancel: CancelToken = nil, onProgress: ProgressCallback = nil): int64 =
  ## Streams a 2xx body to `sink` and returns the number of bytes delivered.
  ## Redirects (GitHub assets go to its release-asset hosts) are checked hop by
  ## hop like every other request. With `expectedSize`, a Content-Length that
  ## differs is refused before any byte arrives, and bytes past the size are
  ## refused before `sink` sees them ("The download size did not match the
  ## published size." / "The download exceeded its published size."). The
  ## cancel token is checked before each chunk. A failure before the first byte
  ## is retried like `request`; after it, `DownloadInterrupted` (an `Unreachable`)
  ## is raised. A body that ends early under read-to-close framing cannot be
  ## detected here, so compare the result with the size you expect.
  c.perform(url, HttpGet, "", cancel, -1, sink, expectedSize, onProgress).received

# ------------------------------------------------------------ ETag cache

proc statOf(path: string): FileStamp =
  var info: Stat
  if stat(path.cstring, info) != 0: return
  FileStamp(ok: true, mtimeSec: int64(info.st_mtim.tv_sec),
            mtimeNsec: int64(info.st_mtim.tv_nsec), size: int64(info.st_size),
            inode: uint64(info.st_ino))

proc `==`(a, b: FileStamp): bool =
  a.ok == b.ok and a.mtimeSec == b.mtimeSec and a.mtimeNsec == b.mtimeNsec and
    a.size == b.size and a.inode == b.inode

proc validJson(c: GitHubClient, body: string): bool =
  ## True for a body that is UTF-8 and complete JSON.
  when defined(appgliderTesting):
    discard c.etagValidations.fetchAdd(1)
  if validateUtf8(body) != -1: return false
  try:
    discard parseJson(body)
    true
  except CatchableError:
    false

proc entryJson(url, etag, body: string): string =
  ## The entry as it is written in etags.json.
  escapeJson(url) & ": {\"etag\": " & escapeJson(etag) & ", \"body\": " &
    escapeJson(body) & "}"

proc makeEntry(url, etag, body: string): EtagEntry =
  let json = entryJson(url, etag, body)
  EtagEntry(url: url, etag: etag, body: body, json: json, size: json.len + 2)

proc etagPath(c: GitHubClient): string = c.cacheDir / "etags.json"

func isKind(n: JsonNode, k: JsonNodeKind): bool = n != nil and n.kind == k

proc loadEtags(c: GitHubClient) =
  ## Makes `c.etags` match etags.json; call with the lock held. The file is
  ## parsed again only when its size, time or inode changed.
  if c.cacheDir.len == 0:
    c.etags = @[]
    return
  let path = c.etagPath
  let stamp = statOf(path)
  if c.etagsRead and c.etagStamp == stamp: return
  c.etagsRead = false
  c.etags = @[]
  try:
    if stamp.size > c.metadataLimit or not stamp.ok: return
    let text = readFile(path)
    inc c.etagLoads
    # A file that cannot be used counts as empty until it changes.
    c.etagsRead = true
    c.etagStamp = stamp
    if validateUtf8(text) != -1: return
    let data = parseJson(text)
    if data.kind != JObject: return
    for url, value in data:
      if value.isKind(JObject) and value.getOrDefault("etag").isKind(JString) and
          value.getOrDefault("body").isKind(JString):
        let etag = value["etag"].getStr
        let body = value["body"].getStr
        if etag.len > 0 and etag.len <= 256 and body.len <= etagBodyLimit and
            validJson(c, body):
          c.etags.add makeEntry(url, etag, body)
  except CatchableError:
    c.etags = @[]

proc findEtag(c: GitHubClient, url: string): int =
  for i, e in c.etags:
    if e.url == url: return i
  -1

proc rememberEtag*(c: GitHubClient, url, etag, body: string) =
  ## Keeps an API body by its ETag so a later 304 (free of rate limit) can reuse
  ## it. At most 200 entries, 512 KiB each, and the file stays within the
  ## metadata limit.
  if c.cacheDir.len == 0: return
  let canStore = etag.len > 0 and etag.len <= 256 and body.len <= etagBodyLimit
  if canStore and not validJson(c, body): return  # an unstorable answer only drops the old entry
  let entry = if canStore: makeEntry(url, etag, body) else: EtagEntry()
  withLock c.lock:
    loadEtags(c)
    let at = c.findEtag(url)
    if not canStore and at < 0: return
    if at >= 0: c.etags.delete(at)
    if canStore: c.etags.add entry
    var total = 0
    for e in c.etags: total += e.size
    while c.etags.len > 0 and (c.etags.len > etagEntries or total > c.metadataLimit):
      total -= c.etags[0].size
      c.etags.delete(0)
    var text = "{"
    for i, e in c.etags:
      if i > 0: text.add ", "
      text.add e.json
    text.add "}"
    try:
      atomicBytes(c.etagPath, text)
      c.etagStamp = statOf(c.etagPath)
      c.etagsRead = true
    except CatchableError:
      c.etagsRead = false

proc readMetadata*(c: GitHubClient, url: string, cancel: CancelToken = nil): string =
  ## The body of a GitHub API or web answer, at most 4 MiB. API answers are
  ## fetched conditionally and reused on 304.
  let isApi = splitUrl(url).netloc == "api.github.com"
  var storedEtag, storedBody = ""
  var stored = false
  if isApi:
    withLock c.lock:
      loadEtags(c)
      let at = c.findEtag(url)
      if at >= 0:
        storedEtag = c.etags[at].etag
        storedBody = c.etags[at].body
        stored = true
  var response: GitHubResponse
  try:
    response = c.request(url, etag = storedEtag, cancel = cancel, limit = c.metadataLimit)
  except HttpStatusError as e:
    if e.code == 304 and stored: return storedBody
    raise newStatusFailure(e.code)
  except ResponseTooLarge:
    raise newException(MetadataTooLarge, "The release metadata is too large.")
  if response.body.len > c.metadataLimit:
    raise newException(MetadataTooLarge, "The release metadata is too large.")
  if isApi:
    c.rememberEtag(url, headerText(response.headers, "ETag"), response.body)
  response.body

# ------------------------------------------------------------ web pages

proc redirectLocation*(c: GitHubClient, url: string): string =
  ## Where a github.com page redirects to, or "". A HEAD request without
  ## redirects that never counts against the API allowance.
  if not validUrl(url) or splitUrl(url).netloc != "github.com": return ""
  try:
    let reply = fetch(c, url, HttpHead, nil, c.headTimeoutMs, 1024, follow = false)
    if reply.code in [301, 302, 303]:
      return headerText(reply.headers, "Location")
  except CatchableError:
    discard

proc movedTo*(c: GitHubClient, repo: string): string =
  ## The owner/name GitHub now sends `repo` to, or "" when it has not moved.
  ## Only someone who controls a repository can rename or transfer it, and GitHub
  ## keeps the old address redirecting. Reading the redirect uses none of the
  ## API allowance.
  let location = c.redirectLocation("https://github.com/" & repo)
  if location.len == 0: return ""
  let p = splitUrl(location)
  if p.scheme notin ["", "https"] or p.netloc notin ["", "github.com"] or
      p.query.len > 0 or p.fragment.len > 0:
    return ""
  let found = repositoryPath(p.path)
  if found.isNone: return ""
  if cmpIgnoreCase(found.get, repo) != 0: found.get else: ""

proc latestTag*(c: GitHubClient, repo: string, cancel: CancelToken = nil): string =
  ## The tag GitHub's "Latest" release page points to, read without the API, or
  ## "" whenever the answer is not clearly a release tag of this repository.
  checkCancel(cancel)
  let location = c.redirectLocation("https://github.com/" & repo & "/releases/latest")
  if location.len == 0: return ""
  let p = splitUrl(location)
  if p.scheme notin ["", "https"] or p.netloc notin ["", "github.com"]: return ""
  let prefix = ("/" & repo & "/releases/tag/").toLowerAscii
  if not p.path.toLowerAscii.startsWith(prefix): return ""
  let tag = unquote(p.path[prefix.len .. ^1])
  if releaseVersion(tag).isSome: tag else: ""

proc fetchBody(c: GitHubClient, url: string, headers: HttpHeaders, limit: int):
    tuple[body, finalUrl: string] =
  ## Reads a small GitHub web resource without the API. Redirects (a renamed or
  ## moved repository) are followed only to GitHub's own hosts.
  if not validUrl(url):
    raise newException(ValueError, "Refusing an untrusted download location.")
  var reply: Reply
  try:
    reply = fetch(c, url, HttpGet, headers, c.timeoutMs, limit, follow = true)
  except ResponseTooLarge:
    raise newException(ValueError, "The file is larger than the allowed size.")
  except TransportError:
    raise newUnreachable()
  if reply.code notin 200 .. 299:
    if reply.code >= 500: raise newServerError(reply.code)
    raise newStatusFailure(reply.code)
  if reply.body.len > limit:
    raise newException(ValueError, "The file is larger than the allowed size.")
  (reply.body, reply.url)

proc rawBytes*(c: GitHubClient, repo, path: string, limit: int,
               cancel: CancelToken = nil): string =
  ## A file of the default branch from raw.githubusercontent.com (no API request).
  checkCancel(cancel)
  c.fetchBody("https://raw.githubusercontent.com/" & repo & "/HEAD/" & quotePath(path), nil,
              limit).body

proc catalogBytes*(c: GitHubClient, url: string, cancel: CancelToken = nil): string =
  ## A catalog file from raw.githubusercontent.com (no API request).
  checkCancel(cancel)
  try:
    c.fetchBody(url, nil, maxCatalog).body
  except StatusFailure as e:
    if e.code == 404: raise newException(ValueError, "No catalog file was found there.")
    raise

proc webListing*(c: GitHubClient, repo, path: string, cancel: CancelToken = nil):
    tuple[items: seq[tuple[name, path, contentType: string]], repo: string] =
  ## One folder of the default branch as GitHub's file browser reports it (no API
  ## request). Each item has a name, a path and a content type ("file" or
  ## "directory"). Also returns the repository's current owner/name, which
  ## differs from `repo` when it was renamed or moved. The page is an undocumented
  ## interface of github.com, so any surprise is a `ValueError`.
  checkCancel(cancel)
  var url = "https://github.com/" & repo & "/tree/HEAD/" & quotePath(path)
  url.removeSuffix('/')
  let accept = newHttpHeaders({"Accept": "application/json"})
  let (body, finalUrl) = c.fetchBody(url, accept, maxListing)
  let parts = splitUrl(finalUrl).path.split('/')
  var current = repo
  if parts.len > 3 and parts[3] == "tree":
    current = parts[1] & "/" & parts[2]
    if not validRepo(current): current = repo
  result.repo = current
  var items: JsonNode
  try:
    var node = parseJson(body)
    for key in ["payload", "codeViewTreeRoute", "tree", "items"]:
      if node.kind != JObject or key notin node: raise newException(ValueError, "shape")
      node = node[key]
    items = node
  except CatchableError:
    raise newException(ValueError, "GitHub's file listing was not in the expected form.")
  if items.kind != JArray: return
  for item in items:
    if not item.isKind(JObject): continue
    let name = item.getOrDefault("name")
    let itemPath = item.getOrDefault("path")
    let kind = item.getOrDefault("contentType")
    if not name.isKind(JString) or not itemPath.isKind(JString) or
        not kind.isKind(JString):
      continue
    if kind.getStr notin ["file", "directory"]: continue
    let p = itemPath.getStr
    if p.runeLen > 512: continue
    var clean = true
    for ch in p:
      if ch < ' ' or ch == '\x7f': clean = false
    for segment in p.split('/'):
      if segment in ["", ".", ".."]: clean = false
    if clean:
      result.items.add (name: name.getStr, path: p, contentType: kind.getStr)

# ------------------------------------------------------------- Atom feed

proc feedRequest*(c: GitHubClient, repo, etag: string): Option[Feed] =
  ## Fetches a repository's public release feed, conditionally; none on any
  ## failure. Redirects are never followed.
  let url = "https://github.com/" & repo & "/releases.atom"
  if not validUrl(url): return none(Feed)
  let extra = newHttpHeaders()
  if etag.len > 0: extra["If-None-Match"] = etag
  try:
    let reply = fetch(c, url, HttpGet, extra, c.timeoutMs, maxFeed, follow = false)
    if reply.code in 200 .. 299:
      if reply.body.len > maxFeed: return none(Feed)
      return some((status: 200, body: reply.body, etag: headerText(reply.headers, "ETag")))
    if reply.code == 304 and etag.len > 0:
      return some((status: 304, body: "", etag: etag))
  except CatchableError:
    discard
  none(Feed)

proc feedLinks(body: string): seq[string] =
  ## The href of every `<link rel="alternate">`, in document order.
  var parser: XmlParser
  parser.open(newStringStream(body), "releases.atom")
  var inLink = false
  var rel, href = ""
  var errors = 0
  while true:
    parser.next()
    case parser.kind
    of xmlElementOpen:
      inLink = parser.elementName == "link"
      rel = ""
      href = ""
    of xmlAttribute:
      if inLink:
        if parser.attrKey == "rel": rel = parser.attrValue
        elif parser.attrKey == "href": href = parser.attrValue
    of xmlElementStart, xmlElementEnd:
      if inLink and rel == "alternate" and href.len > 0: result.add href
      inLink = false
    of xmlError:
      inc errors
      if errors > 1000: break
    of xmlEof: break
    else: discard
  parser.close()

proc feedTags*(c: GitHubClient, appId, repo: string, cancel: CancelToken = nil):
    Option[seq[string]] =
  ## Tags of the repository's recent releases, read from its public feed without
  ## the API. The feed's ETag and tags are remembered per app in
  ## `<id>-feed.json`, so an unchanged feed is a cheap 304. None means "unknown":
  ## callers use the API.
  checkCancel(cancel)
  let path = c.cacheDir / (appId & "-feed.json")
  var savedEtag = ""
  var savedTags: Option[seq[string]]
  try:
    if c.cacheDir.len > 0 and getFileSize(path) <= c.metadataLimit:
      let data = parseJson(readFile(path))
      if data.isKind(JObject) and data.getOrDefault("etag").isKind(JString) and
          data.getOrDefault("tags").isKind(JArray):
        var tags: seq[string]
        var ok = true
        for tag in data["tags"]:
          if tag.kind != JString: ok = false
          else: tags.add tag.getStr
        if ok:
          savedEtag = data["etag"].getStr
          savedTags = some(tags)
  except CatchableError:
    discard
  let fetched = c.feedRequest(repo, if savedTags.isSome: savedEtag else: "")
  if fetched.isNone: return none(seq[string])
  let (code, body, etag) = fetched.get
  if code == 304: return savedTags
  let prefix = ("https://github.com/" & repo & "/releases/tag/").toLowerAscii
  var tags: seq[string]
  for link in feedLinks(body):
    if link.toLowerAscii.startsWith(prefix):
      let tag = unquote(link[prefix.len .. ^1])
      if releaseVersion(tag).isSome and tag notin tags: tags.add tag
    if tags.len >= maxFeedTags: break
  if c.cacheDir.len > 0:
    try:
      atomicJson(path, %*{"etag": etag, "tags": tags})
    except CatchableError:
      discard
  some(tags)

# ----------------------------------------------------- limits and status

proc restoreRateLimits*(c: GitHubClient) =
  ## Loads the pauses saved in limits.json that are still running.
  if c.cacheDir.len == 0: return
  let path = c.cacheDir / "limits.json"
  try:
    if getFileSize(path) > c.metadataLimit: return
    let data = parseJson(readFile(path))
    if data.kind != JObject: return
    let now = c.now
    for host, until in data:
      if until.kind notin {JInt, JFloat}: continue
      let at = until.getFloat
      if validUrl("https://" & host & "/") and at - now > 0 and at - now <= dayInSeconds:
        withLock c.lock:
          c.retryAfter[host] = max(c.retryAfter.getOrDefault(host, 0.0), at)
  except CatchableError:
    discard

proc saveRateLimits*(c: GitHubClient) =
  ## Writes the current pauses to limits.json.
  if c.cacheDir.len == 0: return
  var limits = newJObject()
  withLock c.lock:
    for host, until in c.retryAfter: limits[host] = %until
  try:
    atomicJson(c.cacheDir / "limits.json", limits)
  except CatchableError:
    discard

proc requestStatus*(c: GitHubClient): tuple[label, details: string, limited: bool] =
  ## The status line and its details, from what this client observed.
  c.status.describe(apiRetry = c.retryUntil("api.github.com"),
                    publicRetry = c.retryUntil("github.com"))
