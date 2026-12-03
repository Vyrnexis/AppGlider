## Tests of github/transport: framing (Content-Length, chunked, read-to-close),
## size caps, timeouts, head limits and TLS failures, against the fake server
## (plain http, test builds only) and raw local sockets.

import std/[atomics, httpcore, nativesockets, net, os, posix, strutils, unittest]
from std/openssl import ERR_clear_error, SSL_accept, SSL_CTX_load_verify_locations,
  SSL_free, SSL_new, SSL_set_fd
import appglider/github/transport
import ./[fakegithub, helpers]

var fake = startFake()

type Got = object
  code: int
  headers: HttpHeaders
  body: string
  chunks: int

proc request(path: string, meth = "GET", maxBody = -1'i64, ioMs = 3000,
             port = 0, host = "127.0.0.1", secure = false): Request =
  Request(secure: secure, host: host, port: (if port != 0: port else: fake.port),
          target: "/" & path, meth: meth, headers: @[("User-Agent", "test")],
          connectTimeoutMs: 1000, ioTimeoutMs: ioMs, maxBody: maxBody)

proc fetch(req: Request): Got =
  var body = ""
  var chunks = 0
  let answer = stream(req, nil, proc (data: openArray[char]) =
    inc chunks
    for ch in data: body.add ch)
  Got(code: answer.code, headers: answer.headers, body: body, chunks: chunks)

proc fetch(path: string, meth = "GET", maxBody = -1'i64, ioMs = 3000): Got =
  fetch(request(path, meth, maxBody, ioMs))

proc failure(req: Request): ref CatchableError =
  ## The error a request raises (checks that there is one).
  try:
    discard fetch(req)
  except CatchableError as e:
    return e
  nil

template route(key: string, replies: varargs[Reply]) =
  fake.route(key, replies)

suite "framing":
  setup:
    fake.clearRoutes()

  test "a Content-Length body arrives with case-insensitive headers":
    route "h/x", reply(200, repeat('a', 40_000), {"X-Thing": "yes"})
    let got = fetch("h/x")
    check got.code == 200
    check got.body.len == 40_000
    check got.chunks >= 3  # delivered piece by piece
    check got.headers["x-thing"] == "yes"
    check got.headers["CONTENT-LENGTH"] == "40000"

  test "the request line, Host and Connection headers":
    route "h/x", reply(200, "ok")
    discard fetch("h/x?q=1")
    let seen = fake.requests[0]
    check seen.target == "/x?q=1"
    check seen.header("host") == "127.0.0.1:" & $fake.port
    check seen.header("connection") == "close"
    check seen.header("accept-encoding") == "identity"
    check seen.header("user-agent") == "test"

  test "chunked encoding, extensions and trailers":
    route "h/c", reply(raw = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n" &
      "5\r\nhello\r\n6;ext=1\r\n world\r\nA\r\n0123456789\r\n0\r\nX-Trailer: a\r\n\r\n")
    check fetch("h/c").body == "hello world0123456789"

  test "chunked encoding split at every byte":
    let raw = "HTTP/1.1 200 OK\r\nTransfer-Encoding: Chunked\r\n\r\n" &
              "3\r\nabc\r\n4;e=1\r\ndefg\r\n0\r\nX-T: 1\r\n\r\n"
    route "h/c", reply(raw = raw, chunkSize = 1, chunkPauseMs = 1)
    let got = fetch("h/c")
    check got.body == "abcdefg"
    check got.chunks > 2  # split inside chunk payloads, not just between chunks

  test "damaged chunked bodies are errors":
    let head = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n"
    for body in ["zz\r\nabc\r\n0\r\n\r\n",       # bad size
                 "3\r\nabcXX0\r\n\r\n",          # no CRLF after the data
                 "5\r\nabc",                     # ends inside a chunk
                 "3\r\nabc\r\n",                 # ends before the last chunk
                 "\r\n", "fffffffffffffffff\r\n"]:
      route "h/c", reply(raw = head & body)
      let error = failure(request("h/c"))
      check error != nil
      check error of TransportError

  test "chunk sizes reject prefixes and underscores":
    let head = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n"
    for body in ["0x5\r\nhello\r\n0\r\n\r\n",
                 "0X5\r\nhello\r\n0\r\n\r\n",
                 "1_0\r\n" & repeat('a', 16) & "\r\n0\r\n\r\n"]:
      route "h/c", reply(raw = head & body)
      let error = failure(request("h/c"))
      check error != nil and error of TransportError and "chunk size is malformed" in error.msg

  test "chunked trailers are capped":
    let head = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n2\r\nok\r\n0\r\n"
    route "h/c", reply(raw = head & repeat("X-T: 1\r\n", 200) & "\r\n")
    check fetch("h/c").body == "ok"
    route "h/c", reply(raw = head & repeat("X-T: 1\r\n", 201) & "\r\n")
    let error = failure(request("h/c"))
    check error != nil and error of TransportError and "chunk is malformed" in error.msg

  test "a short Content-Length body is an error":
    route "h/s", reply(200, "0123456789", cutAfter = 4)
    let error = failure(request("h/s"))
    check error of TransportError
    check not TransportError(error[]).timedOut
    check "closed before the whole answer" in error.msg

  test "a body without a length ends with the connection":
    route "h/n", reply(200, "until close", noLength = true)
    check fetch("h/n").body == "until close"

  test "an empty body and HEAD, 204 and 304 read nothing":
    route "h/e", reply(200, "")
    check fetch("h/e").body == ""
    route "HEAD h/x", reply(200, "abcdef")
    var got = fetch("h/x", "HEAD")
    check got.body == "" and got.chunks == 0
    check got.headers["Content-Length"] == "6"
    route "h/204", reply(204, "")
    route "h/304", reply(304, noLength = true)
    check fetch("h/204").code == 204
    check fetch("h/304").code == 304

  test "100 Continue answers are skipped":
    route "h/x", reply(raw = "HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nhi")
    let got = fetch("h/x")
    check got.code == 200 and got.body == "hi"

  test "102 and 103 informational answers are skipped while 101 is returned":
    route "h/info", reply(raw =
      "HTTP/1.1 102 Processing\r\nX-Temp: 1\r\n\r\n" &
      "HTTP/1.1 103 Early Hints\r\nLink: </a.css>; rel=preload\r\n\r\n" &
      "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nhi")
    let final = fetch("h/info")
    check final.code == 200 and final.body == "hi"
    check not final.headers.hasKey("link")
    check not final.headers.hasKey("x-temp")
    route "h/101", reply(raw =
      "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\nframe")
    let switched = fetch("h/101")
    check switched.code == 101
    check switched.headers["upgrade"] == "websocket"
    check switched.body == "" and switched.chunks == 0

  test "Transfer-Encoding uses chunked framing only when chunked is last":
    route "h/gc", reply(raw =
      "HTTP/1.1 200 OK\r\nTransfer-Encoding: gzip, chunked\r\n\r\n5\r\nhello\r\n0\r\n\r\n")
    check fetch("h/gc").body == "hello"
    route "h/cg", reply(raw =
      "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked, gzip\r\n\r\n5\r\nhello\r\n0\r\n\r\n")
    # RFC 9112 section 6.3: chunked is not the final coding, so the chunk framing does
    # not apply. The RFC would read to close, but that would hand the caller a body it
    # cannot decode (only identity is asked for), so the answer is refused.
    let error = failure(request("h/cg"))
    check error != nil and error of TransportError and "unsupported transfer encoding" in error.msg

  test "Transfer-Encoding split across two header lines recognises trailing chunked":
    route "h/te2", reply(raw =
      "HTTP/1.1 200 OK\r\nTransfer-Encoding: gzip\r\nTransfer-Encoding: chunked\r\n\r\n" &
      "5\r\nhello\r\n0\r\n\r\n")
    check fetch("h/te2").body == "hello"

  test "empty Transfer-Encoding list elements are ignored":
    # RFC 9110 section 5.6.1: a trailing comma or a blank header line adds nothing.
    route "h/te3", reply(raw =
      "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked, \r\n\r\n5\r\nhello\r\n0\r\n\r\n")
    check fetch("h/te3").body == "hello"
    route "h/te4", reply(raw =
      "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nTransfer-Encoding: ,\r\n\r\n" &
      "5\r\nhello\r\n0\r\n\r\n")
    check fetch("h/te4").body == "hello"
    route "h/te5", reply(raw =
      "HTTP/1.1 200 OK\r\nTransfer-Encoding: ,\r\n\r\n5\r\nhello\r\n0\r\n\r\n")
    let error = failure(request("h/te5"))
    check error != nil and error of TransportError and "unsupported transfer encoding" in error.msg

  test "non-chunked Transfer-Encoding does not honour Content-Length":
    # RFC 9112 section 6.3: Transfer-Encoding overrides Content-Length.
    route "h/tecl", reply(raw =
      "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked, gzip\r\nContent-Length: 5\r\n\r\n" &
      "5\r\nhello\r\n0\r\n\r\n")
    let error = failure(request("h/tecl"))
    check error != nil and error of TransportError and "unsupported transfer encoding" in error.msg

  test "folded header lines are joined":
    route "h/x", reply(raw = "HTTP/1.1 200 OK\r\nX-Long: one\r\n  two\r\nContent-Length: 0\r\n\r\n")
    check fetch("h/x").headers["x-long"] == "one two"

  test "contradicting or malformed Content-Length headers are errors":
    for headers in ["Content-Length: 3\r\nContent-Length: 4\r\n", "Content-Length: -1\r\n",
                    "Content-Length: abc\r\n", "Content-Length: 99999999999999999999\r\n",
                    "Content-Length: 4, 5\r\n", "Content-Length: 4, \r\n"]:
      route "h/x", reply(raw = "HTTP/1.1 200 OK\r\n" & headers & "\r\nabcde")
      check failure(request("h/x")) of TransportError
    route "h/x", reply(raw = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nContent-Length: 2\r\n\r\nhi")
    check fetch("h/x").body == "hi"
    route "h/x", reply(raw = "HTTP/1.1 200 OK\r\nContent-Length: 4, 4\r\n\r\nabcd")
    check fetch("h/x").body == "abcd"

  test "an answer that is not HTTP is an error":
    for raw in ["garbage\r\n\r\n", "HTTP/2 200\r\n\r\n", "HTTP/1.1 20x OK\r\n\r\n", "\r\n\r\n",
                "HTTP/1.1 200 OK\r\nbad header line\r\n\r\n"]:
      route "h/x", reply(raw = raw)
      check failure(request("h/x")) of TransportError

  test "callbacks decide about the body and their errors pass through":
    route "h/x", reply(200, "abcdef")
    var chunks = 0
    discard stream(request("h/x"), proc (code: int, h: HttpHeaders): bool = false,
                   proc (data: openArray[char]) = inc chunks)
    check chunks == 0
    expect(ValueError):
      discard stream(request("h/x"), proc (code: int, h: HttpHeaders): bool =
        raise newException(ValueError, "head"), nil)
    expect(KeyError):
      discard stream(request("h/x"), nil, proc (data: openArray[char]) =
        raise newException(KeyError, "chunk"))

  test "malformed requests are refused before connecting":
    for target in ["x\r\nHost: evil", "x y"]:
      var req = request("h/x")
      req.target = "/" & target
      expect(ValueError): discard fetch(req)
    for badTarget in ["h/x", ""]:
      var req = request("h/x")
      req.target = badTarget
      expect(ValueError): discard fetch(req)
    for badHost in ["127.0.0.1\r\nX-Inject: 1", "127.0.0.1 evil", "127.0.0.1\x7f"]:
      var req = request("h/x")
      req.host = badHost
      expect(ValueError): discard fetch(req)
    for badHeader in [("X-A", "b\r\nX-B: c"), ("", "val"), ("X:Bad", "val"), ("X\r\nBad", "val")]:
      var req = request("h/x")
      req.headers = @[badHeader]
      expect(ValueError): discard fetch(req)
    var req = request("h/x")
    req.meth = "POST"
    expect(ValueError): discard fetch(req)
    check fake.requests.len == 0

suite "size caps":
  setup:
    fake.clearRoutes()

  test "a declared length above the cap is refused before any byte is read":
    route "h/big", reply(200, repeat('x', 5000))
    var delivered = 0
    expect(ResponseTooLarge):
      discard stream(request("h/big", maxBody = 1000), nil,
                     proc (data: openArray[char]) = delivered += data.len)
    check delivered == 0

  test "a chunked body is cut at the cap without overshoot":
    var raw = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n"
    for _ in 1 .. 50: raw.add "64\r\n" & repeat('y', 100) & "\r\n"
    raw.add "0\r\n\r\n"
    route "h/big", reply(raw = raw)
    var delivered = 0
    expect(ResponseTooLarge):
      discard stream(request("h/big", maxBody = 1234), nil,
                     proc (data: openArray[char]) = delivered += data.len)
    check delivered <= 1234
    check delivered > 0

  test "a body without a length is cut at the cap without overshoot":
    route "h/big", reply(200, repeat('z', 100_000), noLength = true)
    var delivered = 0
    expect(ResponseTooLarge):
      discard stream(request("h/big", maxBody = 40_000), nil,
                     proc (data: openArray[char]) = delivered += data.len)
    check delivered <= 40_000

  test "a body exactly at the cap is accepted":
    route "h/ok", reply(200, repeat('x', 1000))
    check fetch("h/ok", maxBody = 1000).body.len == 1000
    route "h/c", reply(raw = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n3e8\r\n" &
      repeat('x', 1000) & "\r\n0\r\n\r\n")
    check fetch("h/c", maxBody = 1000).body.len == 1000

  test "other answers are cut quietly at 64 KiB":
    route "h/e", reply(404, repeat('e', 200_000))
    let got = fetch("h/e", maxBody = 10)
    check got.code == 404
    check got.body.len == errorBodyCap
    route "h/m", reply(503, repeat('e', 200_000), noLength = true)
    check fetch("h/m").body.len == errorBodyCap

proc tcpAbortOnOverflow(): bool =
  const path = "/proc/sys/net/ipv4/tcp_abort_on_overflow"
  try:
    fileExists(path) and readFile(path).strip != "0"
  except OSError, IOError:
    false

proc plainHttpOnce(listenerFd: SocketHandle) {.thread.} =
  ## Accepts one connection and replies with plain HTTP to the first bytes,
  ## without waiting for a request line (a TLS ClientHello is binary and has no
  ## CRLF), then waits for the client to hang up so it reads the answer rather
  ## than a reset.
  var p = TPollfd(fd: cint(listenerFd), events: POLLIN)
  if poll(addr p, 1, 2000) <= 0: return
  var addrBuf: Sockaddr_in
  var addrLen = SockLen(sizeof(addrBuf))
  let client = posix.accept(listenerFd, cast[ptr SockAddr](addr addrBuf), addr addrLen)
  if client != osInvalidSocket:
    client.setBlocking(true)
    var tv = Timeval(tv_sec: posix.Time(10), tv_usec: Suseconds(0))
    discard setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, addr tv, SockLen(sizeof(tv)))
    var buf: array[4096, char]
    if posix.recv(client, addr buf[0], buf.len, 0) > 0:
      let response = "HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nplain"
      discard posix.send(client, response.cstring, response.len, MSG_NOSIGNAL)
      discard posix.shutdown(client, SHUT_WR)
      while posix.recv(client, addr buf[0], buf.len, 0) > 0: discard
    client.close()

suite "timeouts":
  setup:
    fake.clearRoutes()

  test "a stalled body times out":
    route "h/s", reply(raw = "HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\nabc",
                       pauseAt = 41, pauseMs = 2000)
    let started = monoNow()
    let error = failure(request("h/s", ioMs = 300))
    check error of TransportError
    check TransportError(error[]).timedOut
    check monoNow() - started < 1.5

  test "a server that never answers times out":
    route "h/s", reply(200, "late", delayMs = 2000)
    let started = monoNow()
    let error = failure(request("h/s", ioMs = 300))
    check error of TransportError
    check TransportError(error[]).timedOut
    check monoNow() - started < 1.5

  test "a connection that is refused fails at once and is not a timeout":
    let dead = deadPort()
    let started = monoNow()
    let error = failure(request("h/x", port = dead))
    check error of TransportError
    check not TransportError(error[]).timedOut
    check monoNow() - started < 1

  test "a connect that cannot complete times out":
    if tcpAbortOnOverflow():
      echo "  [SKIP] connect timeout test: net.ipv4.tcp_abort_on_overflow is enabled on this host"
      skip()
    else:
      # A listener whose queue is full ignores further connection attempts.
      let server = newSocket()
      defer: server.close()
      server.setSockOpt(OptReuseAddr, true)
      server.bindAddr(Port(0), "127.0.0.1")
      server.listen(1)
      let port = int(server.getLocalAddr()[1])
      var fillers: seq[SocketHandle]
      defer:
        for fd in fillers: fd.close()
      for _ in 1 .. 6:
        let fd = createNativeSocket()
        if fd != osInvalidSocket:
          fd.setBlocking(false)
          var address: Sockaddr_in
          address.sin_family = TSa_Family(AF_INET)
          address.sin_port = posix.htons(uint16(port))
          address.sin_addr.s_addr = posix.htonl(INADDR_LOOPBACK)
          discard connect(fd, cast[ptr SockAddr](addr address), SockLen(sizeof(address)))
          fillers.add fd
      sleep(100)
      var req = request("h/x", port = port)
      req.connectTimeoutMs = 400
      let started = monoNow()
      let error = failure(req)
      let took = monoNow() - started
      check error of TransportError
      check TransportError(error[]).timedOut
      check took >= 0.3 and took < 2

  test "the TLS handshake with a silent server times out":
    let server = newSocket()
    defer: server.close()
    server.bindAddr(Port(0), "127.0.0.1")
    server.listen()
    let port = int(server.getLocalAddr()[1])
    var req = request("x", port = port, ioMs = 400, secure = true)
    let started = monoNow()
    let error = failure(req)
    check error of TransportError
    check TransportError(error[]).timedOut
    check error.msg == "TLS to 127.0.0.1 failed: The secure connection could not be set up."
    check monoNow() - started < 3

  test "TLS to a plain http server fails":
    let server = newSocket()
    defer: server.close()
    server.setSockOpt(OptReuseAddr, true)
    server.bindAddr(Port(0), "127.0.0.1")
    server.listen()
    let port = int(server.getLocalAddr()[1])
    var worker: Thread[SocketHandle]
    createThread(worker, plainHttpOnce, server.getFd())
    defer: joinThread(worker)
    let started = monoNow()
    let error = failure(request("h/x", port = port, secure = true, ioMs = 1000))
    let took = monoNow() - started
    require error != nil
    require error of TransportError
    check error.msg.startsWith("TLS to 127.0.0.1 failed: error:")
    check not TransportError(error[]).timedOut
    check took < 0.5

suite "head limits":
  setup:
    fake.clearRoutes()

  test "the whole head is capped":
    var raw = "HTTP/1.1 200 OK\r\n"
    for i in 1 .. 100: raw.add "X-Pad-" & $i & ": " & repeat('p', 1000) & "\r\n"
    raw.add "Content-Length: 0\r\n\r\n"
    route "h/x", reply(raw = raw)
    let error = failure(request("h/x"))
    check error of TransportError
    check "too large" in error.msg

  test "one line is capped":
    route "h/x", reply(raw = "HTTP/1.1 200 OK\r\nX-Long: " & repeat('l', 20_000) &
      "\r\nContent-Length: 0\r\n\r\n")
    check "too long" in failure(request("h/x")).msg

  test "the number of headers is capped":
    var raw = "HTTP/1.1 200 OK\r\n"
    for i in 1 .. 250: raw.add "X-" & $i & ": 1\r\n"
    route "h/x", reply(raw = raw & "Content-Length: 0\r\n\r\n")
    check "too many headers" in failure(request("h/x")).msg

  test "a head that never ends is cut off":
    route "h/x", reply(raw = "HTTP/1.1 200 OK\r\n" & repeat("X-A: b\r\n", 8000))
    check failure(request("h/x")) of TransportError

type TlsWorkerArg = object
  iters: int
  total: int
  ready: ptr Atomic[int]
  firstCtx: ptr pointer
  secondCtx: ptr pointer

proc tlsWrapWorker(arg: TlsWorkerArg) {.thread.} =
  var ctx: SslContext
  try:
    ctx = testSslContext()
    arg.firstCtx[] = cast[pointer](ctx)
  finally:
    discard arg.ready[].fetchAdd(1)
  if ctx == nil: return
  # Keep every worker context live together so a freed address cannot be
  # handed to another worker before all pointers are captured.
  while arg.ready[].load() < arg.total:
    sleep(1)
  for _ in 0 ..< arg.iters:
    let s = newSocket(buffered = false)
    ctx.wrapSocket(s)
    s.close()
  arg.secondCtx[] = cast[pointer](testSslContext())

const
  TestSelfSignedCert = """-----BEGIN CERTIFICATE-----
MIIBbzCCARWgAwIBAgIUJGk/brDug6+FuNCporr8NqzIjuYwCgYIKoZIzj0EAwIw
FDESMBAGA1UEAwwJMTI3LjAuMC4xMCAXDTI2MTIwMzEzMzc1M1oYDzIxMDkwMTIy
MTMzNzUzWjAUMRIwEAYDVQQDDAkxMjcuMC4wLjEwWTATBgcqhkjOPQIBBggqhkjO
PQMBBwNCAAQYTvc7RonBsaPuhzUNWW/ay+XsUweAAe2+7MLo1vnJw4j4qn8hvyX5
PBMSCcZT4qVZ44e51l0xiiklctA8GmFKo0MwQTAdBgNVHQ4EFgQU5lyCuodk2AIR
bbhlrY+aGChFQi4wDwYDVR0TAQH/BAUwAwEB/zAPBgNVHREECDAGhwR/AAABMAoG
CCqGSM49BAMCA0gAMEUCIEtmaMgtBa7hQP9NbK57nyOr78MNjGjKoju9IVmFwzOT
AiEA9dSx2cRh8TPzNR+0j8gm3WDHtHc6jKIrWaaYA7q+vp4=
-----END CERTIFICATE-----
"""
  TestSelfSignedKey = """-----BEGIN PRIVATE KEY-----
MIGHAgEAMBMGByqGSM49AgEGCCqGSM49AwEHBG0wawIBAQQggXy1Zw+4yzYKoz/6
xrAFTI0AvP+FZR6HcSN2RvoQWy+hRANCAAQYTvc7RonBsaPuhzUNWW/ay+XsUweA
Ae2+7MLo1vnJw4j4qn8hvyX5PBMSCcZT4qVZ44e51l0xiiklctA8GmFK
-----END PRIVATE KEY-----
"""

type
  TlsStubArg = object
    listenerFd: SocketHandle
    certPath: cstring
    keyPath: cstring
    stop: ptr Atomic[bool]

  TlsClientArg = object
    port: int
    iters: int
    ok: ptr Atomic[int]
    bad: ptr Atomic[int]
    messages: ptr seq[string]  ## one slot per client thread

  TrustingClientArg = object
    port: int
    certPath: cstring
    hostname: ptr string       ## in: the name to ask for; out: the error message

proc tlsStubServer(arg: TlsStubArg) {.thread.} =
  let ctx = newContext(verifyMode = CVerifyNone,
                       certFile = $arg.certPath, keyFile = $arg.keyPath)
  defer: destroyContext(ctx)
  while not arg.stop[].load():
    var p = TPollfd(fd: cint(arg.listenerFd), events: POLLIN)
    if poll(addr p, 1, 20) <= 0: continue
    var addrBuf: Sockaddr_in
    var addrLen = SockLen(sizeof(addrBuf))
    let fd = posix.accept(arg.listenerFd, cast[ptr SockAddr](addr addrBuf), addr addrLen)
    if fd == osInvalidSocket: continue
    fd.setBlocking(true)
    var tv = Timeval(tv_sec: posix.Time(10), tv_usec: Suseconds(0))
    discard setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, addr tv, SockLen(sizeof(tv)))
    discard setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, addr tv, SockLen(sizeof(tv)))
    # Drive SSL_accept directly instead of std/net.wrapConnectedSocket: when the
    # client rejects our cert and sends an unknown-ca alert, std/net's raiseSSLError
    # formats it with ERR_error_string(err, nil), whose process-global static buffer
    # races with the client thread formatting "certificate verify failed".
    let ssl = SSL_new(ctx.context)
    if ssl != nil:
      discard SSL_set_fd(ssl, fd)
      discard SSL_accept(ssl)
      ERR_clear_error()
      SSL_free(ssl)
    fd.close()

proc plainStubServer(arg: TlsStubArg) {.thread.} =
  ## Answers every ClientHello in plain HTTP, then waits for the client to hang
  ## up, so that the client always reads the answer rather than a reset.
  while not arg.stop[].load():
    var p = TPollfd(fd: cint(arg.listenerFd), events: POLLIN)
    if poll(addr p, 1, 20) <= 0: continue
    var addrBuf: Sockaddr_in
    var addrLen = SockLen(sizeof(addrBuf))
    let fd = posix.accept(arg.listenerFd, cast[ptr SockAddr](addr addrBuf), addr addrLen)
    if fd == osInvalidSocket: continue
    fd.setBlocking(true)
    var tv = Timeval(tv_sec: posix.Time(10), tv_usec: Suseconds(0))
    discard setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, addr tv, SockLen(sizeof(tv)))
    var buf: array[4096, char]
    if posix.recv(fd, addr buf[0], buf.len, 0) > 0:
      let response = "HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nplain"
      discard posix.send(fd, response.cstring, response.len, MSG_NOSIGNAL)
      discard posix.shutdown(fd, SHUT_WR)
      while posix.recv(fd, addr buf[0], buf.len, 0) > 0: discard
    fd.close()

proc tlsRequest(port: int, host = "127.0.0.1"): Request =
  Request(secure: true, host: host, port: port, target: "/x", meth: "GET",
          connectTimeoutMs: 10_000, ioTimeoutMs: 10_000, maxBody: -1)  # generous: the suite runs in parallel

proc tlsHandshakeClient(arg: TlsClientArg) {.thread.} =
  for _ in 0 ..< arg.iters:
    try:
      discard stream(tlsRequest(arg.port), nil, nil)
      discard arg.bad[].fetchAdd(1)
    except TransportError as e:
      if arg.messages != nil: arg.messages[].add e.msg
      if not e.timedOut and "TLS" in e.msg:
        discard arg.ok[].fetchAdd(1)
      else:
        discard arg.bad[].fetchAdd(1)
    except CatchableError:
      discard arg.bad[].fetchAdd(1)

proc trustingClient(arg: TrustingClientArg) {.thread.} =
  ## Trusts the test certificate in this thread's own TLS context, so that only
  ## the host name check is left to fail.
  let host = arg.hostname[]
  try:
    if SSL_CTX_load_verify_locations(testSslContext().context, arg.certPath, nil) != 1:
      arg.hostname[] = "the test certificate could not be loaded"
      return
    discard stream(tlsRequest(arg.port, host), nil, nil)
    arg.hostname[] = "no error"
  except CatchableError as e:
    arg.hostname[] = e.msg

template withTlsStubs(certVar, portVar: untyped, server: proc, body: untyped) =
  ## Runs `body` with two stub server threads listening on port `portVar`.
  withTempRoot dir:
    let certVar {.inject.} = dir / "cert.pem"
    let keyPath = dir / "key.pem"
    writeFile(certVar, TestSelfSignedCert)
    writeFile(keyPath, TestSelfSignedKey)
    let listener = newSocket()
    defer: listener.close()
    listener.setSockOpt(OptReuseAddr, true)
    listener.bindAddr(Port(0), "127.0.0.1")
    listener.listen()
    listener.getFd().setBlocking(false)
    let portVar {.inject.} = int(listener.getLocalAddr()[1])
    var stop: Atomic[bool]
    var stubs: array[2, Thread[TlsStubArg]]
    for i in 0 ..< stubs.len:
      createThread(stubs[i], server, TlsStubArg(
        listenerFd: listener.getFd(), certPath: certVar.cstring,
        keyPath: keyPath.cstring, stop: addr stop))
    defer:
      stop.store(true)
      for i in 0 ..< stubs.len:
        joinThread(stubs[i])
    body

const SelfSignedMessages = [
  "TLS to 127.0.0.1 failed: certificate verify failed: self-signed certificate",
  "TLS to 127.0.0.1 failed: certificate verify failed: self signed certificate"]  # OpenSSL 1.1

suite "sockets and tls":
  test "IPv6 connections preserve the AF_INET6 socket domain":
    var server: Socket
    try:
      server = newSocket(Domain.AF_INET6, SockType.SOCK_STREAM, Protocol.IPPROTO_TCP)
      server.bindAddr(Port(0), "::1")
    except OSError as e:
      if server != nil: server.close()
      echo "  [SKIP] IPv6 loopback unavailable: " & e.msg
      skip()
    if server != nil:
      defer: server.close()
      server.listen()
      let port = int(server.getLocalAddr()[1])
      check testOpenPeerAddr(request("x", port = port, host = "::1")) == "::1"

  test "TLS contexts are isolated per thread across wrap/close cycles":
    let mainCtx = cast[pointer](testSslContext())
    check mainCtx != nil
    check cast[pointer](testSslContext()) == mainCtx
    var ready: Atomic[int]
    var firstCtxs: array[4, pointer]
    var secondCtxs: array[4, pointer]
    var threads: array[4, Thread[TlsWorkerArg]]
    for i in 0 ..< 4:
      createThread(threads[i], tlsWrapWorker,
                   TlsWorkerArg(iters: 20_000, total: 4, ready: addr ready,
                                firstCtx: addr firstCtxs[i], secondCtx: addr secondCtxs[i]))
    for i in 0 ..< 4:
      joinThread(threads[i])
    var seen = @[mainCtx]
    for i in 0 ..< 4:
      check firstCtxs[i] != nil
      check secondCtxs[i] == firstCtxs[i]  # reused within the same thread
      for prev in seen:
        check firstCtxs[i] != prev  # distinct from main and every other worker
      seen.add firstCtxs[i]

  test "concurrent TLS handshakes across threads verify peers cleanly":
    withTlsStubs(certPath, port, tlsStubServer):
      var ok, bad: Atomic[int]
      var messages: array[4, seq[string]]
      var workers: array[4, Thread[TlsClientArg]]
      for i in 0 ..< workers.len:
        createThread(workers[i], tlsHandshakeClient, TlsClientArg(
          port: port, iters: 25, ok: addr ok, bad: addr bad, messages: addr messages[i]))
      for i in 0 ..< workers.len:
        joinThread(workers[i])
      check ok.load() == 100
      check bad.load() == 0
      for seen in messages:
        check seen.len == 25
        for message in seen:
          check message in SelfSignedMessages

  test "different TLS failures at the same time keep their own clean texts":
    # Two kinds of failure with texts of different lengths: if they shared a
    # buffer, one would show up cut or mixed into the other.
    withTlsStubs(certPath, tlsPort, tlsStubServer):
      withTlsStubs(plainCertPath, plainPort, plainStubServer):
        let alone = failure(tlsRequest(plainPort))
        require alone != nil
        let plainMessage = alone.msg
        check plainMessage.startsWith("TLS to 127.0.0.1 failed: error:")
        check plainMessage.endsWith("wrong version number")
        var ok, bad: Atomic[int]
        var messages: array[4, seq[string]]
        var workers: array[4, Thread[TlsClientArg]]
        for i in 0 ..< workers.len:
          createThread(workers[i], tlsHandshakeClient, TlsClientArg(
            port: (if i mod 2 == 0: tlsPort else: plainPort), iters: 100,
            ok: addr ok, bad: addr bad, messages: addr messages[i]))
        for i in 0 ..< workers.len:
          joinThread(workers[i])
        check ok.load() == 400
        check bad.load() == 0
        for i, seen in messages:
          check seen.len == 100
          for message in seen:
            if i mod 2 == 0: check message in SelfSignedMessages
            else: check message == plainMessage

  test "a trusted certificate for another host name is refused":
    withTlsStubs(certPath, port, tlsStubServer):
      var host = "localhost"  # the certificate lists only 127.0.0.1
      var client: Thread[TrustingClientArg]
      createThread(client, trustingClient, TrustingClientArg(
        port: port, certPath: certPath.cstring, hostname: addr host))
      joinThread(client)
      check host == "TLS to localhost failed: the server's certificate does not match the host name."

fake.stopFake()
