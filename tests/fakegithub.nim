## A fake GitHub for tests: a small HTTP server on 127.0.0.1 with programmable
## routes, running in a background thread. A client built by `newTestClient`
## sends its requests here as `http://127.0.0.1:<port>/<host><path>`, so a route
## is named by the real host and path: "api.github.com/repos/o/r/releases/latest".
##
## A route holds one or more replies. They are served in order and the last
## one repeats. A route written "HEAD github.com/x" answers only HEAD requests;
## a key with a query ("host/path?a=b") wins over the same key without one.
## Unknown routes answer 404.

import std/[atomics, locks, nativesockets, net, os, posix, strutils, tables]
import appglider/github/http

type
  Reply* = object
    status*: int
    headers*: seq[(string, string)]
    body*: string
    delayMs*: int          ## wait this long before answering
    cutAfter*: int         ## when >= 0, send only this many body bytes, then close
    noLength*: bool        ## leave out Content-Length
    raw*: string           ## when set, sent as the whole answer, byte for byte
    pauseAt*, pauseMs*: int  ## raw only: stall this long after this many bytes
    chunkSize*, chunkPauseMs*: int  ## raw only: when chunkSize > 0, send this many bytes at a time

  Seen* = object
    meth*, host*, target*: string
    headers*: Table[string, string]  ## names in lower case

  FakeState = object
    lock: Lock
    listener: Socket
    port: int
    stop: Atomic[bool]
    routes: Table[string, seq[Reply]]
    hits: Table[string, int]
    log: seq[Seen]
    worker: Thread[ptr FakeState]
    handlers: seq[ptr Thread[(int, ptr FakeState)]]

  FakeGitHub* = ptr FakeState

proc reply*(status = 200, body = "", headers: openArray[(string, string)] = [],
            delayMs = 0, cutAfter = -1, noLength = false, raw = "", pauseAt = -1,
            pauseMs = 0, chunkSize = 0, chunkPauseMs = 0): Reply =
  Reply(status: status, headers: @headers, body: body, delayMs: delayMs,
        cutAfter: cutAfter, noLength: noLength, raw: raw, pauseAt: pauseAt,
        pauseMs: pauseMs, chunkSize: chunkSize, chunkPauseMs: chunkPauseMs)

proc reasonOf(status: int): string =
  case status
  of 200: "OK"
  of 301: "Moved Permanently"
  of 302: "Found"
  of 304: "Not Modified"
  of 403: "Forbidden"
  of 404: "Not Found"
  of 429: "Too Many Requests"
  of 500: "Internal Server Error"
  of 503: "Service Unavailable"
  else: "Status"

proc pick(f: FakeGitHub, meth, host, path, query: string): (string, Reply) =
  ## The reply for a request and the route key that matched.
  var keys: seq[string]
  let plain = host & path
  for prefix in [meth & " ", ""]:
    if query.len > 0: keys.add prefix & plain & "?" & query
    keys.add prefix & plain
  withLock f.lock:
    for key in keys:
      if key in f.routes:
        let replies = f.routes[key]
        let n = f.hits.getOrDefault(key, 0)
        f.hits[key] = n + 1
        return (key, replies[min(n, replies.high)])
  ("", reply(404, "no route: " & plain))

proc serve(client: Socket, f: FakeGitHub) =
  var line = client.recvLine(timeout = 5000)
  let parts = line.split(' ')
  if parts.len < 2: return
  var seen = Seen(meth: parts[0])
  var target = parts[1]
  while true:
    line = client.recvLine(timeout = 5000)
    if line == "\r\L" or line == "": break
    let colon = line.find(':')
    if colon > 0:
      seen.headers[line[0 ..< colon].toLowerAscii] = line[colon + 1 .. ^1].strip
  # The target is "/<host>/<path>?<query>".
  let slash = target.find('/', 1)
  seen.host = if slash > 0: target[1 ..< slash] else: target[1 .. ^1]
  seen.target = if slash > 0: target[slash .. ^1] else: "/"
  let question = seen.target.find('?')
  let path = if question >= 0: seen.target[0 ..< question] else: seen.target
  let query = if question >= 0: seen.target[question + 1 .. ^1] else: ""
  let (_, answer) = f.pick(seen.meth, seen.host, path, query)
  withLock f.lock:
    f.log.add seen
  var waited = 0
  while waited < answer.delayMs and not f.stop.load():
    sleep(20)
    waited += 20
  if answer.raw.len > 0:
    try:
      if answer.chunkSize > 0:
        client.setSockOpt(OptNoDelay, true, level = IPPROTO_TCP.cint)
        var pos = 0
        while pos < answer.raw.len and not f.stop.load():
          let stop = min(pos + answer.chunkSize, answer.raw.len)
          client.send(answer.raw[pos ..< stop])
          pos = stop
          if pos < answer.raw.len and answer.chunkPauseMs > 0:
            var paused = 0
            while paused < answer.chunkPauseMs and not f.stop.load():
              let step = min(20, answer.chunkPauseMs - paused)
              sleep(step)
              paused += step
      elif answer.pauseAt >= 0 and answer.pauseAt < answer.raw.len:
        client.send(answer.raw[0 ..< answer.pauseAt])
        var paused = 0
        while paused < answer.pauseMs and not f.stop.load():
          sleep(20)
          paused += 20
        client.send(answer.raw[answer.pauseAt .. ^1])
      else:
        client.send(answer.raw)
    except CatchableError:
      discard
    return
  var head = "HTTP/1.1 " & $answer.status & " " & reasonOf(answer.status) & "\r\n"
  for (name, value) in answer.headers: head.add name & ": " & value & "\r\n"
  if not answer.noLength: head.add "Content-Length: " & $answer.body.len & "\r\n"
  head.add "Connection: close\r\n\r\n"
  try:
    client.send(head)
    if seen.meth != "HEAD":
      let body = if answer.cutAfter >= 0: answer.body[0 ..< min(answer.cutAfter, answer.body.len)]
                 else: answer.body
      if body.len > 0: client.send(body)
  except CatchableError:
    discard  # the client gave up (a timeout test)

proc handle(args: (int, FakeGitHub)) {.thread.} =
  let client = newSocket(SocketHandle(args[0]), AF_INET, SOCK_STREAM, IPPROTO_TCP)
  try:
    serve(client, args[1])
  except CatchableError:
    discard
  client.close()

proc loop(f: FakeGitHub) {.thread.} =
  ## Accepts connections; each one is answered on its own thread, so a stalled
  ## reply does not hold up the next request.
  while not f.stop.load():
    var client: Socket
    try:
      f.listener.accept(client)
    except CatchableError:
      continue
    if f.stop.load():
      client.close()
      break
    let worker = cast[ptr Thread[(int, ptr FakeState)]](
      createShared(Thread[(int, ptr FakeState)]))
    createThread(worker[], handle, (int(client.getFd()), f))
    withLock f.lock:
      f.handlers.add worker

proc startFake*(): FakeGitHub =
  ## Starts the server on a free port.
  signal(SIGPIPE, SIG_IGN)
  result = cast[FakeGitHub](allocShared0(sizeof(FakeState)))
  initLock(result.lock)
  result.routes = initTable[string, seq[Reply]]()
  result.hits = initTable[string, int]()
  result.listener = newSocket()
  result.listener.setSockOpt(OptReuseAddr, true)
  result.listener.bindAddr(Port(0), "127.0.0.1")
  result.listener.listen()
  result.port = int(result.listener.getLocalAddr()[1])
  createThread(result.worker, loop, result)

proc stopFake*(f: FakeGitHub) =
  f.stop.store(true)
  try:  # wake the accept call
    let wake = newSocket()
    wake.connect("127.0.0.1", Port(f.port), timeout = 1000)
    wake.close()
  except CatchableError:
    discard
  joinThread(f.worker)
  for h in f.handlers:
    joinThread(h[])
    freeShared(h)
  f.listener.close()
  deinitLock(f.lock)
  `=destroy`(f[])
  deallocShared(f)

proc port*(f: FakeGitHub): int = f.port

proc route*(f: FakeGitHub, key: string, replies: varargs[Reply]) =
  ## Sets the replies of a route and forgets how often it was asked.
  withLock f.lock:
    f.routes[key] = @replies
    f.hits.del(key)

proc clearRoutes*(f: FakeGitHub) =
  withLock f.lock:
    f.routes.clear()
    f.hits.clear()
    f.log.setLen(0)

proc requests*(f: FakeGitHub): seq[Seen] =
  ## Every request seen so far, oldest first.
  withLock f.lock:
    result = f.log

proc hits*(f: FakeGitHub, key: string): int =
  withLock f.lock:
    result = f.hits.getOrDefault(key, 0)

proc header*(s: Seen, name: string): string = s.headers.getOrDefault(name.toLowerAscii)

proc newTestClient*(f: FakeGitHub, cacheDir = "", useToken = false): GitHubClient =
  ## A client wired to the fake server, with short retry delays.
  result = newGitHubClient(cacheDir, useToken)
  result.setTestOrigin(f.port)
  result.setRetryDelays(@[0.01, 0.02])
