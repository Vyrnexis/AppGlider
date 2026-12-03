## Keep one AppGlider running per data directory and let a second launch wake it.

import std/[monotimes, options, os, posix, times]
import nimcrypto/[hash, sha2, utils]

{.passC: "-D_GNU_SOURCE".}

const
  ConnectTimeoutMs* = 1000
  AckByte = '1'

let
  LOCK_EX {.importc: "LOCK_EX", header: "<sys/file.h>".}: cint
  LOCK_NB {.importc: "LOCK_NB", header: "<sys/file.h>".}: cint
  SO_PEERCRED {.importc: "SO_PEERCRED", header: "<sys/socket.h>".}: cint
  SOCK_CLOEXEC {.importc: "SOCK_CLOEXEC", header: "<sys/socket.h>".}: cint
  MSG_NOSIGNAL {.importc: "MSG_NOSIGNAL", header: "<sys/socket.h>".}: cint

type
  Ucred* {.importc: "struct ucred", header: "<sys/socket.h>", pure, final.} = object
    pid*: Pid
    uid*: Uid
    gid*: Gid

  Instance* = object
    ## Held single-instance lock and optional wake-up listening socket.
    lockFd: cint
    sockFd: cint
    sockPath: string
    active: bool

proc `=copy`*(dest: var Instance, src: Instance) {.error.}

proc `=destroy`*(i: Instance) =
  if i.active:
    if i.sockFd >= 0:
      discard posix.close(i.sockFd)
      if i.sockPath.len > 0:
        discard posix.unlink(i.sockPath.cstring)
    if i.lockFd >= 0:
      discard posix.close(i.lockFd)
  `=destroy`(i.sockPath)

proc flock(fd: cint, operation: cint): cint {.importc: "flock", header: "<sys/file.h>".}
proc accept4(fd: SocketHandle, address: ptr SockAddr,
             addressLen: ptr SockLen, flags: cint): SocketHandle
  {.importc: "accept4", header: "<sys/socket.h>".}

proc cleanPathForHash(dataDir: string): string =
  result = dataDir
  while result.len > 1 and result[^1] == '/':
    result.setLen(result.len - 1)

proc dataDirDigest*(dataDir: string): string =
  ## First 16 lowercase hex chars of the SHA-256 of `dataDir` (UTF-8), matching Python.
  var ctx: sha256
  ctx.init()
  let path = cleanPathForHash(dataDir)
  if path.len > 0:
    ctx.update(cast[ptr byte](unsafeAddr path[0]), uint(path.len))
  let digest = ctx.finish()
  toHex(digest.data, true)[0 ..< 16]

proc runtimeFolder(): tuple[folder: string, isPrivateFallback: bool] =
  let runtime = getEnv("XDG_RUNTIME_DIR")
  if runtime.len > 0:
    return (runtime, false)
  # Without a runtime directory, use a private folder under temp dir: a predictable
  # name directly inside /tmp must never be trusted if another user could create it first.
  (getTempDir() / ("appglider-" & $getuid()), true)

proc socketPath*(dataDir: string): string =
  ## Unix domain socket path for `dataDir` under `$XDG_RUNTIME_DIR` or `/tmp/appglider-<uid>`.
  let (folder, _) = runtimeFolder()
  folder / ("appglider-" & dataDirDigest(dataDir) & ".sock")

proc privateFolderIsSafe*(folder: string): bool =
  ## True when `folder` exists (or is created with mode 0700), is a real directory
  ## (not a symlink), is owned by the current uid, and has no group/other permissions.
  if posix.mkdir(folder.cstring, 0o700) != 0 and errno != EEXIST:
    return false
  var info: Stat
  if lstat(folder.cstring, info) != 0:
    return false
  S_ISDIR(info.st_mode) and info.st_uid == getuid() and
    (cint(info.st_mode) and (S_IRWXG or S_IRWXO)) == 0

proc folderIsPrivate(): bool =
  let (folder, isPrivateFallback) = runtimeFolder()
  if not isPrivateFallback:
    return true # XDG_RUNTIME_DIR belongs to the current user by definition
  privateFolderIsSafe(folder)

proc fillUnixAddr(sockPath: string, sa: var Sockaddr_un, addrLen: var SockLen): bool =
  if sockPath.len == 0 or sockPath.len >= sa.sun_path.len:
    return false
  sa.sun_family = TSa_Family(AF_UNIX)
  copyMem(addr sa.sun_path[0], unsafeAddr sockPath[0], sockPath.len)
  addrLen = SockLen(offsetof(Sockaddr_un, sun_path) + sockPath.len + 1)
  true

proc startListening(sockPath: string): cint =
  if not folderIsPrivate():
    return -1 # running without wake-up support is better than not running
  var sa: Sockaddr_un
  var addrLen: SockLen
  if not fillUnixAddr(sockPath, sa, addrLen):
    return -1
  let server = posix.socket(AF_UNIX, SOCK_STREAM or SOCK_CLOEXEC, 0)
  if server == INVALID_SOCKET:
    return -1
  if posix.unlink(sockPath.cstring) != 0 and errno != ENOENT:
    discard posix.close(server)
    return -1
  if posix.bindSocket(server, cast[ptr SockAddr](addr sa), addrLen) != 0:
    discard posix.close(server)
    return -1
  if posix.chmod(sockPath.cstring, 0o600) != 0:
    discard posix.unlink(sockPath.cstring)
    discard posix.close(server)
    return -1
  if posix.listen(server, 4) != 0:
    discard posix.unlink(sockPath.cstring)
    discard posix.close(server)
    return -1
  let fd = cint(server)
  let flags = fcntl(fd, F_GETFL, 0)
  if flags < 0 or fcntl(fd, F_SETFL, flags or O_NONBLOCK) != 0:
    discard posix.unlink(sockPath.cstring)
    discard posix.close(server)
    return -1
  fd

proc listenFd*(i: Instance): cint =
  ## Listening socket descriptor for polling in an event loop, or -1 if unavailable.
  i.sockFd

proc socketPath*(i: Instance): string =
  ## Active socket file path, or empty when listening is inactive.
  i.sockPath

proc acquire*(dataDir: string): Option[Instance] =
  ## Acquires the exclusive non-blocking lock for `dataDir` and starts listening.
  ## Returns none when another instance already holds the lock.
  createDir(dataDir)
  let lockPath = dataDir / "appglider.lock"
  let lockFd = posix.open(lockPath.cstring, O_WRONLY or O_CREAT or O_APPEND or O_CLOEXEC, 0o666)
  if lockFd < 0:
    raiseOSError(osLastError(), lockPath)
  while true:
    if flock(lockFd, LOCK_EX or LOCK_NB) == 0:
      break
    let err = errno
    if err == EINTR:
      continue
    discard posix.close(lockFd)
    if err == EWOULDBLOCK or err == EAGAIN:
      return none(Instance)
    raiseOSError(OSErrorCode(err), lockPath)
  let path = socketPath(dataDir)
  let sockFd = startListening(path)
  some(Instance(
    lockFd: lockFd,
    sockFd: sockFd,
    sockPath: if sockFd >= 0: path else: "",
    active: true,
  ))

const
  AfterUpdateWaitMs* = 15_000
  AfterUpdateIntervalMs* = 150

proc acquireAfterUpdate*(dataDir: string, waitMs = AfterUpdateWaitMs): Option[Instance] =
  ## Like `acquire`, but first waits for the previous AppGlider to finish quitting:
  ## a restart after an update starts while the old instance is still closing.
  ## When the lock never frees, the caller treats it as an ordinary second launch.
  let deadline = getMonoTime() + initDuration(milliseconds = max(0, waitMs))
  while getMonoTime() < deadline:
    result = acquire(dataDir)
    if result.isSome: return
    sleep(AfterUpdateIntervalMs)
  result = acquire(dataDir)

proc release*(i: var Instance) =
  ## Closes the listening socket and lock descriptor and removes the socket file.
  if not i.active:
    return
  i.active = false
  if i.sockFd >= 0:
    discard posix.close(i.sockFd)
    i.sockFd = -1
    if i.sockPath.len > 0:
      discard posix.unlink(i.sockPath.cstring)
      i.sockPath = ""
  if i.lockFd >= 0:
    discard posix.close(i.lockFd)
    i.lockFd = -1

proc take*(opt: var Option[Instance]): Instance =
  ## Moves the `Instance` out of `opt`, leaving `opt` empty (`none`).
  if opt.isNone:
    raise newException(UnpackDefect, "Can't obtain a value from a `none`")
  result = move(opt.get)
  opt = none(Instance)

proc sameUser*(connFd: cint, expectedUid: Uid = getuid()): bool =
  ## True when the peer connected to `connFd` runs as `expectedUid`.
  var cred: Ucred
  var credLen = SockLen(sizeof(Ucred))
  if getsockopt(SocketHandle(connFd), posix.SOL_SOCKET, SO_PEERCRED, addr cred, addr credLen) != 0:
    return false
  credLen == SockLen(sizeof(Ucred)) and cred.uid == expectedUid

proc setSocketSendTimeout(fd: SocketHandle, timeoutMs: int) =
  var tv: Timeval
  let clamped = max(0, timeoutMs)
  tv.tv_sec = posix.Time(clamped div 1000)
  tv.tv_usec = Suseconds((clamped mod 1000) * 1000)
  discard setsockopt(fd, posix.SOL_SOCKET, SO_SNDTIMEO, addr tv, SockLen(sizeof(Timeval)))

proc acceptWakeForUid*(i: Instance, expectedUid: Uid): bool =
  ## Non-blockingly accepts one pending connection, checks peer uid against
  ## `expectedUid`, replies with `b"1"`, and returns true when a valid wake arrived.
  if i.sockFd < 0:
    return false
  var conn: SocketHandle
  while true:
    conn = accept4(SocketHandle(i.sockFd), nil, nil, SOCK_CLOEXEC)
    if conn != INVALID_SOCKET:
      break
    if errno == EINTR:
      continue
    return false
  defer: discard posix.close(conn)
  if not sameUser(cint(conn), expectedUid):
    return false
  setSocketSendTimeout(conn, ConnectTimeoutMs)
  var ack = AckByte
  while true:
    let n = posix.send(conn, addr ack, 1, MSG_NOSIGNAL)
    if n == 1:
      break
    if n < 0 and errno == EINTR:
      continue
    break
  true

proc acceptWake*(i: Instance): bool =
  ## Non-blockingly accepts one pending connection, verifies same-user peer
  ## credentials, replies with `b"1"`, and returns true when a valid wake arrived.
  acceptWakeForUid(i, getuid())

proc remainingMs(deadline: MonoTime): cint =
  let rem = inMilliseconds(deadline - getMonoTime())
  if rem <= 0:
    0.cint
  elif rem > high(cint).int64:
    high(cint)
  else:
    cint(rem)

proc waitPoll(fd: cint, events: cshort, deadline: MonoTime): bool =
  while true:
    let rem = remainingMs(deadline)
    var pfd = TPollfd(fd: fd, events: events, revents: 0)
    let rc = posix.poll(addr pfd, 1, rem)
    if rc < 0:
      if errno == EINTR:
        continue
      return false
    return rc > 0

proc wakeOther*(dataDir: string, timeoutMs = ConnectTimeoutMs): bool =
  ## Connects to a running instance for `dataDir` and reads the `b"1"` wake reply.
  if not folderIsPrivate():
    return false
  let path = socketPath(dataDir)
  var sa: Sockaddr_un
  var addrLen: SockLen
  if not fillUnixAddr(path, sa, addrLen):
    return false
  let client = posix.socket(AF_UNIX, SOCK_STREAM or SOCK_CLOEXEC, 0)
  if client == INVALID_SOCKET:
    return false
  defer: discard posix.close(client)
  let clientFd = cint(client)
  let flags = fcntl(clientFd, F_GETFL, 0)
  if flags < 0 or fcntl(clientFd, F_SETFL, flags or O_NONBLOCK) != 0:
    return false

  let deadline = getMonoTime() + initDuration(milliseconds = max(0, timeoutMs))
  while true:
    let rc = posix.connect(client, cast[ptr SockAddr](addr sa), addrLen)
    if rc == 0:
      break
    let err = errno
    if err == EINTR:
      continue
    if err == EINPROGRESS or err == EAGAIN:
      if not waitPoll(clientFd, POLLOUT, deadline):
        return false
      var soErr: cint = 0
      var soLen = SockLen(sizeof(cint))
      if getsockopt(client, posix.SOL_SOCKET, SO_ERROR, addr soErr, addr soLen) != 0 or soErr != 0:
        return false
      break
    return false

  var buf = '\0'
  while true:
    let n = posix.recv(client, addr buf, 1, 0)
    if n == 1:
      return buf == AckByte
    if n == 0:
      return false
    let err = errno
    if err == EINTR:
      continue
    if err == EAGAIN or err == EWOULDBLOCK:
      if not waitPoll(clientFd, POLLIN, deadline):
        return false
      continue
    return false
