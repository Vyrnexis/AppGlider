## A small blocking HTTP/1.1 client on `std/net`.
##
## One request per connection (`Connection: close`). It resolves the host,
## connects with a timeout, wraps the socket in TLS with peer and hostname
## verification, parses the status line and headers (size-capped), and hands
## the body to a callback chunk by chunk, so the caller can hash it, write it to
## a file, count it or cancel. The body is framed by chunked encoding,
## Content-Length, or the end of the connection. A Transfer-Encoding whose final
## coding is not chunked is refused (earlier codings are not decoded; AppGlider asks
## for identity). Redirects are not followed here.
##
## Every wait is bounded: the connect (all addresses together), the TLS
## handshake, and each read. Plain http exists only in test builds.

import std/[httpcore, monotimes, nativesockets, net, os, posix, strutils, tables, times]
from std/openssl import DLLUtilName, ERR_peek_last_error, ErrClearError,
  SSL_get_verify_result, SSL_in_init, SSL_pending, X509_V_OK

when defined(nimDisableCertificateValidation):
  {.error: "AppGlider must not be built without certificate validation.".}

const
  maxHeadBytes* = 64 * 1024
    ## All lines of a response head together.
  maxHeaderLine = 16 * 1024
  maxHeaderCount = 200
  maxChunkLine = 1024
  readSize = 16 * 1024
  errorBodyCap* = 64 * 1024
    ## Bodies of answers that are not 2xx are cut here; they are only read for messages.

type
  TransportError* = object of CatchableError
    ## The connection failed, timed out, was cut short or spoke nonsense.
    timedOut*: bool

  ResponseTooLarge* = object of CatchableError
    ## The body is larger than the caller allowed.

  HeadCallback* = proc (code: int, headers: HttpHeaders): bool {.closure, gcsafe.}
    ## Called once with the status and headers. Return false to skip the body;
    ## raise to abort.

  ChunkCallback* = proc (data: openArray[char]) {.closure, gcsafe.}
    ## Called for each piece of the body. Raise to abort.

  Request* = object
    secure*: bool        ## true: https. Plain http is refused outside test builds.
    host*: string
    port*: int           ## 0: 443 for https, 80 for http
    target*: string      ## path and query, starting with "/"
    meth*: string        ## "GET" or "HEAD"
    headers*: seq[(string, string)]
    connectTimeoutMs*: int
    ioTimeoutMs*: int    ## for the handshake, each read and each write
    maxBody*: int64      ## largest 2xx body allowed, -1 for any

  Response* = object
    code*: int
    headers*: HttpHeaders

  Conn = object
    socket: Socket
    buf: string
    pos, filled: int
    ioTimeoutMs: int
    head: int           ## bytes of the response head read so far

var
  sslContext {.threadvar.}: SslContext
  sslCleanupRegistered {.threadvar.}: bool

proc fail(message: string, timedOut = false): ref TransportError =
  result = newException(TransportError, message)
  result.timedOut = timedOut

proc releaseThreadContext() {.gcsafe, raises: [].} =
  if sslContext != nil:
    try:
      destroyContext(sslContext)
    except CatchableError:
      discard
    sslContext = nil

proc threadSslContext(): SslContext =
  ## Lazily creates a thread-local TLS context verifying peers against the
  ## system store and releases it when the thread ends.
  if sslContext == nil:
    sslContext = newContext(verifyMode = CVerifyPeer)
    if not sslCleanupRegistered:
      sslCleanupRegistered = true
      onThreadDestruction(releaseThreadContext)
  sslContext

proc elapsedMs(since: MonoTime): int = int((getMonoTime() - since).inMilliseconds)

# --------------------------------------------------------------- tls errors

# std/net words an SslError with ERR_error_string(code, nil), which writes into
# one buffer shared by the whole process, so the text can come out torn when
# several threads fail at once. The texts here come from OpenSSL's constant
# strings or are written into a buffer of the caller's own.
proc X509_verify_cert_error_string(code: clong): cstring
  {.cdecl, dynlib: DLLUtilName, importc.}
proc ERR_error_string_n(code: culong, buf: cstring, len: csize_t)
  {.cdecl, dynlib: DLLUtilName, importc.}

proc queuedTlsError(fallback = "The secure connection could not be set up."): string =
  ## The newest entry of this thread's OpenSSL error queue (std/net only looks at
  ## it, so it is still there), or `fallback` when there is none.
  let code = ERR_peek_last_error()
  if code == 0: return fallback
  var buf: array[256, char]
  let text = cast[cstring](addr buf[0])
  ERR_error_string_n(code, text, csize_t(buf.len))
  $text

proc handshakeError(socket: Socket): string =
  ## Why setting up TLS on `socket` failed. Must be called before it is closed.
  if socket.isSsl and socket.sslHandle != nil:
    let verdict = SSL_get_verify_result(socket.sslHandle)
    if verdict != X509_V_OK:
      return "certificate verify failed: " &
             $X509_verify_cert_error_string(clong(verdict))
    if SSL_in_init(socket.sslHandle) == 0:
      # The handshake finished, so std/net's check of the host name failed.
      return "the server's certificate does not match the host name."
  queuedTlsError()

# --------------------------------------------------------------- connecting

proc setTimeouts(fd: SocketHandle, ms: int) =
  var tv = Timeval(tv_sec: posix.Time(ms div 1000), tv_usec: Suseconds((ms mod 1000) * 1000))
  discard setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, addr tv, SockLen(sizeof(tv)))
  discard setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, addr tv, SockLen(sizeof(tv)))

proc waitFd(fd: SocketHandle, events: cshort, timeoutMs: int): bool =
  ## True when the descriptor became ready within the time.
  var p = TPollfd(fd: cint(fd), events: events)
  let start = getMonoTime()
  while true:
    let left = max(0, timeoutMs - elapsedMs(start))
    let r = poll(addr p, 1, cint(left))
    if r > 0: return true
    if r == 0: return false
    if errno != EINTR: return false

proc connectTcp(host: string, port: int, timeoutMs: int): (SocketHandle, Domain) =
  ## Connects to the first address that answers; the timeout covers them all.
  let start = getMonoTime()
  var list: ptr AddrInfo
  try:
    list = getAddrInfo(host, Port(port), AF_UNSPEC)
  except CatchableError as e:
    raise fail("Could not resolve " & host & ": " & e.msg)
  defer: freeAddrInfo(list)
  var timedOut = false
  var last = "no address"
  var it = list
  while it != nil:
    let left = timeoutMs - elapsedMs(start)
    if left <= 0:
      timedOut = true
      break
    let fd = createNativeSocket(it.ai_family, it.ai_socktype, it.ai_protocol)
    if fd != osInvalidSocket:
      fd.setBlocking(false)
      var connected = connect(fd, it.ai_addr, it.ai_addrlen.SockLen) == 0
      if not connected and errno == EINPROGRESS:
        if waitFd(fd, POLLOUT, left):
          let err = getSockOptInt(fd, SOL_SOCKET, SO_ERROR)
          if err == 0: connected = true
          else: last = osErrorMsg(OSErrorCode(err))
        else:
          timedOut = true
      elif not connected:
        last = osErrorMsg(osLastError())
      if connected:
        fd.setBlocking(true)
        let domain = if it.ai_family == posix.AF_INET6: Domain.AF_INET6
                     elif it.ai_family == posix.AF_INET: Domain.AF_INET
                     else: Domain.AF_UNSPEC
        return (fd, domain)
      fd.close()
    it = it.ai_next
  if timedOut: raise fail("Connecting to " & host & " timed out.", true)
  raise fail("Could not connect to " & host & ": " & last)

proc open(req: Request): Conn =
  let secure = req.secure
  when not defined(appgliderTesting):
    if not secure: raise newException(ValueError, "Plain http is not allowed.")
  let port = if req.port != 0: req.port elif secure: 443 else: 80
  let (fd, domain) = connectTcp(req.host, port, req.connectTimeoutMs)
  let start = getMonoTime()
  result.buf = newString(readSize)
  result.ioTimeoutMs = req.ioTimeoutMs
  result.socket = newSocket(fd, domain, SOCK_STREAM, IPPROTO_TCP, buffered = false)
  try:
    setTimeouts(fd, req.ioTimeoutMs)  # also bounds the TLS handshake
    if secure:
      # SNI is sent and the certificate chain and host name are checked here;
      # any failure raises before a byte of the request is sent.
      ErrClearError()  # nothing left over may explain this connection's failure
      threadSslContext().wrapConnectedSocket(result.socket, handshakeAsClient, req.host)
  except CatchableError:
    let reason = handshakeError(result.socket)
    result.socket.close()
    raise fail("TLS to " & req.host & " failed: " & reason,
               elapsedMs(start) >= req.ioTimeoutMs)

proc close(c: var Conn) =
  if c.socket != nil: c.socket.close()

# ------------------------------------------------------------------ reading

proc hasPendingData(s: Socket): bool =
  s.hasDataBuffered or
    (s.isSsl and s.sslHandle != nil and SSL_pending(s.sslHandle) > 0)

proc fill(c: var Conn): bool =
  ## Reads more bytes; false at the end of the connection.
  c.pos = 0
  c.filled = 0
  let start = getMonoTime()
  if not c.socket.hasPendingData:
    if not waitFd(c.socket.getFd(), POLLIN, c.ioTimeoutMs):
      raise fail("The server stopped sending data.", true)
  var n: int
  try:
    n = c.socket.recv(addr c.buf[0], c.buf.len)
  except CatchableError as e:
    raise fail("Reading failed: " & e.msg, elapsedMs(start) >= c.ioTimeoutMs)
  if n < 0:
    raise fail("Reading failed.", elapsedMs(start) >= c.ioTimeoutMs)
  c.filled = n
  n > 0

proc readLine(c: var Conn, limit: int, inHead: bool): string =
  ## One line without its line end. A cap on the line (and, in the head, on the
  ## whole head) stops a server that never ends it.
  while true:
    if c.pos >= c.filled and not c.fill():
      raise fail("The connection closed in the middle of the answer.")
    let ch = c.buf[c.pos]
    inc c.pos
    if inHead:
      inc c.head
      if c.head > maxHeadBytes: raise fail("The response headers are too large.")
    if ch == '\n':
      if result.len > 0 and result[^1] == '\r': result.setLen(result.len - 1)
      return
    result.add ch
    if result.len > limit: raise fail("A response line is too long.")

proc readHead(c: var Conn): Response =
  ## Status line and headers; 1xx answers (except 101) are skipped.
  while true:
    let status = c.readLine(maxHeaderLine, true)
    let parts = status.split(' ', maxsplit = 2)
    if parts.len < 2 or not parts[0].startsWith("HTTP/1.") or parts[1].len != 3 or
        not parts[1].allCharsInSet({'0'..'9'}):
      raise fail("The server did not answer with HTTP.")
    let code = parseInt(parts[1])
    let headers = newHttpHeaders()
    var last = ""
    var count = 0
    while true:
      let line = c.readLine(maxHeaderLine, true)
      if line.len == 0: break
      if line[0] in {' ', '\t'}:
        if last.len == 0: continue
        let values = headers.table[last]
        headers.table[last][values.high] = values[^1] & " " & line.strip
        continue
      let colon = line.find(':')
      if colon <= 0: raise fail("A response header is malformed.")
      inc count
      if count > maxHeaderCount: raise fail("The response has too many headers.")
      let name = line[0 ..< colon].strip
      headers.add(name, line[colon + 1 .. ^1].strip)
      last = name.toLowerAscii
    if code in 100 .. 199 and code != 101: continue
    return Response(code: code, headers: headers)

# --------------------------------------------------------------------- body

type Sink = object
  ## Delivers body bytes to the caller within the size cap.
  cap: int64             ## -1: no cap
  strict: bool           ## true: exceeding the cap is an error; false: cut quietly
  total: int64
  full: bool
  onChunk: ChunkCallback

proc offer(s: var Sink, data: openArray[char], a, b: int) =
  ## Passes `data[a..<b]` on, never more than the cap in total.
  var n = int64(b - a)
  if s.cap >= 0 and s.total + n > s.cap:
    if s.strict:
      raise newException(ResponseTooLarge, "The file is larger than the allowed size.")
    n = s.cap - s.total
    s.full = true
  if n > 0:
    if s.onChunk != nil: s.onChunk(data.toOpenArray(a, a + int(n) - 1))
    s.total += n

proc readExact(c: var Conn, count: int64, s: var Sink) =
  ## `count` body bytes; a connection that closes earlier is an error.
  var left = count
  while left > 0 and not s.full:
    if c.pos >= c.filled and not c.fill():
      raise fail("The connection closed before the whole answer arrived.")
    let take = int(min(left, int64(c.filled - c.pos)))
    s.offer(c.buf, c.pos, c.pos + take)
    c.pos += take
    left -= take

proc readChunked(c: var Conn, s: var Sink) =
  while not s.full:
    var line = c.readLine(maxChunkLine, false)
    let semi = line.find(';')
    if semi >= 0: line.setLen(semi)
    line = line.strip
    var size: int64
    try:
      if line.len == 0 or line.len > 15 or not line.allCharsInSet(HexDigits):
        raise newException(ValueError, "size")
      size = int64(parseHexInt(line))
    except ValueError:
      raise fail("A chunk size is malformed.")
    if size == 0:
      var trailers = 0
      while c.readLine(maxChunkLine, false).len > 0:
        inc trailers
        if trailers > maxHeaderCount: raise fail("A chunk is malformed.")
      return
    c.readExact(size, s)
    if s.full: return
    if c.readLine(maxChunkLine, false).len != 0: raise fail("A chunk is malformed.")

proc readToClose(c: var Conn, s: var Sink) =
  while not s.full:
    if c.pos >= c.filled and not c.fill(): return
    s.offer(c.buf, c.pos, c.filled)
    c.pos = c.filled

proc contentLength(headers: HttpHeaders): int64 =
  ## -1 when absent; raises on a malformed or contradicting value.
  result = -1
  if not headers.hasKey("Content-Length"): return
  for value in seq[string](headers["Content-Length"]):
    for part in value.split(','):
      let text = part.strip
      if text.len == 0 or text.len > 18 or not text.allCharsInSet({'0'..'9'}):
        raise fail("The Content-Length header is malformed.")
      let n = parseBiggestInt(text)
      if result >= 0 and n != result: raise fail("The Content-Length headers disagree.")
      result = n

proc isChunked(headers: HttpHeaders): bool =
  ## Whether chunked is the final transfer coding. Several header lines form one
  ## list, so that is the last coding of the last line; empty list elements are
  ## ignored (RFC 9110 section 5.6.1).
  if not headers.hasKey("Transfer-Encoding"): return false
  let values = seq[string](headers["Transfer-Encoding"])
  for i in countdown(values.high, 0):
    let codings = values[i].split(',')
    for j in countdown(codings.high, 0):
      let coding = codings[j].strip
      if coding.len > 0: return coding.toLowerAscii == "chunked"
  false

# ------------------------------------------------------------------ request

proc clean(text: string): bool =
  for ch in text:
    if ch < ' ' or ch == '\x7f': return false
  true

proc stream*(req: Request, onHead: HeadCallback, onChunk: ChunkCallback): Response =
  ## Makes the request and delivers the body to `onChunk`. Network trouble raises
  ## `TransportError`; a 2xx body above `req.maxBody` raises `ResponseTooLarge`
  ## (before the first byte past the cap is delivered, and straight away when
  ## the Content-Length already announces more). Bodies of other answers are
  ## cut at `errorBodyCap`. Exceptions of the callbacks pass through unchanged.
  if req.meth notin ["GET", "HEAD"]: raise newException(ValueError, "Unsupported method.")
  if not clean(req.host) or ' ' in req.host or not clean(req.target) or
      ' ' in req.target or not req.target.startsWith("/"):
    raise newException(ValueError, "Refusing a malformed request.")
  var text = req.meth & " " & req.target & " HTTP/1.1\r\n"
  let port = if req.port != 0: req.port elif req.secure: 443 else: 80
  let defaultPort = if req.secure: 443 else: 80
  text.add "Host: " & req.host & (if port != defaultPort: ":" & $port else: "") & "\r\n"
  text.add "Connection: close\r\nAccept-Encoding: identity\r\n"
  for (name, value) in req.headers:
    if not clean(name) or not clean(value) or name.len == 0 or ':' in name:
      raise newException(ValueError, "Refusing a malformed header.")
    text.add name & ": " & value & "\r\n"
  text.add "\r\n"
  var conn = open(req)
  defer: conn.close()
  try:
    conn.socket.send(text)
  except SslError:
    raise fail("Sending the request failed: " &
               queuedTlsError("The secure connection was closed."))
  except CatchableError as e:
    raise fail("Sending the request failed: " & e.msg)
  result = conn.readHead()
  if onHead != nil and not onHead(result.code, result.headers): return
  if req.meth == "HEAD" or result.code in [204, 304] or result.code in 100 .. 199: return
  let ok = result.code in 200 .. 299
  var sink = Sink(cap: if ok: req.maxBody else: int64(errorBodyCap), strict: ok,
                  onChunk: onChunk)
  if result.headers.hasKey("Transfer-Encoding"):
    # Transfer-Encoding overrides Content-Length (RFC 9112 section 6.3). Without
    # chunked as the final coding the body could not be decoded, so it is refused.
    if not result.headers.isChunked:
      raise fail("The server answered with an unsupported transfer encoding.")
    conn.readChunked(sink)
  else:
    let length = contentLength(result.headers)
    if length >= 0:
      if sink.strict and sink.cap >= 0 and length > sink.cap:
        raise newException(ResponseTooLarge, "The file is larger than the allowed size.")
      conn.readExact(length, sink)
    else:
      conn.readToClose(sink)

when defined(appgliderTesting):
  proc testSslContext*(): SslContext = threadSslContext()

  proc testOpenPeerAddr*(req: Request): string =
    var conn = open(req)
    defer: conn.close()
    conn.socket.getPeerAddr()[0]
