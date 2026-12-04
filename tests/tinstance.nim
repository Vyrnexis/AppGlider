import std/[monotimes, options, os, posix, unittest]
import appglider/instance
import ./helpers

proc fileMode(path: string): cint =
  var info: Stat
  doAssert stat(path.cstring, info) == 0
  cint(info.st_mode) and 0o777

proc acquireHeld(dataDir: string): Instance =
  var opt = acquire(dataDir)
  doAssert opt.isSome
  opt.take()

suite "instance":
  test "socket path matches Python sha256 prefix for data dir":
    withTempRoot runtimeDir:
      withEnv("XDG_RUNTIME_DIR", runtimeDir):
        # python3 -I -c "import hashlib; print(hashlib.sha256('/home/someone/.local/share/appglider'.encode()).hexdigest()[:16])"
        # -> 998907d0d19abf5c
        let expected = runtimeDir / "appglider-998907d0d19abf5c.sock"
        check socketPath("/home/someone/.local/share/appglider") == expected
        check socketPath("/home/someone/.local/share/appglider/") == expected

  test "second acquire fails while held, succeeds after release, and wake succeeds":
    withTempRoot root:
      let dataDir = root / "data"
      let runtimeDir = root / "run"
      createDir(runtimeDir)
      withEnv("XDG_RUNTIME_DIR", runtimeDir):
        var first = acquireHeld(dataDir)
        defer: first.release()

        check first.listenFd >= 0
        check fileMode(first.socketPath) == 0o600
        check acquire(dataDir).isNone

        var wakeOk = false
        var thr: Thread[tuple[dir: string, ok: ptr bool]]
        proc clientProc(arg: tuple[dir: string, ok: ptr bool]) {.thread.} =
          arg.ok[] = wakeOther(arg.dir)
        createThread(thr, clientProc, (dataDir, addr wakeOk))

        var pfd = TPollfd(fd: first.listenFd, events: POLLIN, revents: 0)
        check posix.poll(addr pfd, 1, 2000) == 1
        check first.acceptWake()
        joinThread(thr)
        check wakeOk

        first.release()
        check not fileExists(socketPath(dataDir))
        var second = acquire(dataDir)
        check second.isSome
        second.get.release()

  test "a running instance that does not answer is reported":
    withTempRoot root:
      let dataDir = root / "data"
      let runtimeDir = root / "run"
      createDir(runtimeDir)
      withEnv("XDG_RUNTIME_DIR", runtimeDir):
        var first = acquireHeld(dataDir)
        defer: first.release()
        check acquire(dataDir).isNone
        check not wakeOther(dataDir, timeoutMs = 200)

  test "quiet second launch does not wake the first":
    withTempRoot root:
      let dataDir = root / "data"
      let runtimeDir = root / "run"
      createDir(runtimeDir)
      withEnv("XDG_RUNTIME_DIR", runtimeDir):
        var first = acquireHeld(dataDir)
        defer: first.release()
        check acquire(dataDir).isNone
        var pfd = TPollfd(fd: first.listenFd, events: POLLIN, revents: 0)
        check posix.poll(addr pfd, 1, 0) == 0
        check not first.acceptWake()

  test "client is rejected without reply when peer uid does not match":
    withTempRoot root:
      let dataDir = root / "data"
      let runtimeDir = root / "run"
      createDir(runtimeDir)
      withEnv("XDG_RUNTIME_DIR", runtimeDir):
        var first = acquireHeld(dataDir)
        defer: first.release()

        var wakeOk = true
        var thr: Thread[tuple[dir: string, ok: ptr bool]]
        proc clientProc(arg: tuple[dir: string, ok: ptr bool]) {.thread.} =
          arg.ok[] = wakeOther(arg.dir, timeoutMs = 1000)
        createThread(thr, clientProc, (dataDir, addr wakeOk))

        var pfd = TPollfd(fd: first.listenFd, events: POLLIN, revents: 0)
        check posix.poll(addr pfd, 1, 2000) == 1
        check not first.acceptWakeForUid(getuid() + 1)
        joinThread(thr)
        check not wakeOk

  test "without a runtime folder the socket is in a private folder":
    withTempRoot root:
      let dataDir = root / "data"
      let shared = root / "shared"
      createDir(shared)
      withEnv("XDG_RUNTIME_DIR", ""):
        withEnv("TMPDIR", shared):
          let folder = shared / ("appglider-" & $getuid())
          check parentDir(socketPath(dataDir)) == folder
          var first = acquireHeld(dataDir)
          check fileMode(folder) == 0o700
          check fileMode(first.socketPath) == 0o600
          first.release()

          # A folder others can use (or a symlink someone planted) is never trusted.
          doAssert posix.chmod(folder.cstring, 0o777) == 0
          var again = acquireHeld(dataDir)
          check again.listenFd < 0
          check not fileExists(socketPath(dataDir))
          check not wakeOther(dataDir, timeoutMs = 200)
          again.release()

          doAssert posix.chmod(folder.cstring, 0o700) == 0
          removeDir(folder)
          createSymlink(dataDir, folder)
          check not privateFolderIsSafe(folder)
          var afterLink = acquireHeld(dataDir)
          check afterLink.listenFd < 0
          afterLink.release()

  test "lock is released and directories are independent":
    withTempRoot root:
      let one = root / "one"
      let two = root / "two"
      let runtimeDir = root / "run"
      createDir(runtimeDir)
      withEnv("XDG_RUNTIME_DIR", runtimeDir):
        var first = acquireHeld(one)
        var other = acquireHeld(two)
        check acquire(one).isNone
        check acquire(two).isNone
        other.release()
        first.release()
        var again = acquire(one)
        check again.isSome
        again.get.release()

  test "stale socket file from a crashed process is replaced on acquire":
    withTempRoot root:
      let dataDir = root / "data"
      let runtimeDir = root / "run"
      createDir(runtimeDir)
      withEnv("XDG_RUNTIME_DIR", runtimeDir):
        let stale = socketPath(dataDir)
        writeFile(stale, "stale")
        var inst = acquireHeld(dataDir)
        defer: inst.release()
        check inst.listenFd >= 0
        check fileMode(stale) == 0o600

  test "Instance is non-copyable and releases descriptors on destruction":
    check not compiles((var x, y: Instance; `=copy`(x, y)))
    withTempRoot root:
      let dataDir = root / "data"
      let runtimeDir = root / "run"
      createDir(runtimeDir)
      withEnv("XDG_RUNTIME_DIR", runtimeDir):
        var sock = ""
        block:
          var inst = acquireHeld(dataDir)
          sock = inst.socketPath
          check inst.listenFd >= 0
          var st: Stat
          check posix.stat(sock.cstring, st) == 0
          check acquire(dataDir).isNone
        var stAfter: Stat
        check posix.stat(sock.cstring, stAfter) != 0
        var reacquired = acquire(dataDir)
        check reacquired.isSome
        reacquired.get.release()

suite "instance after update":
  test "waits for the previous instance to quit, then takes the lock":
    withTempRoot root:
      let dataDir = root / "data"
      let runtime = root / "run"
      createDir(runtime)
      withEnv("XDG_RUNTIME_DIR", runtime):
        var first = acquireHeld(dataDir)
        check acquireAfterUpdate(dataDir, waitMs = 200).isNone

        type ReleaseJob = object
          inst: ptr Instance
          releasedAt: MonoTime

        var job = ReleaseJob(inst: addr first)
        var thr: Thread[ptr ReleaseJob]
        proc releaseSoon(arg: ptr ReleaseJob) {.thread.} =
          sleep(120)
          arg.releasedAt = getMonoTime()
          arg.inst[].release()

        createThread(thr, releaseSoon, addr job)
        var second: Option[Instance]
        var acquiredAt: MonoTime
        try:
          second = acquireAfterUpdate(dataDir, waitMs = 2000)
          acquiredAt = getMonoTime()
        finally:
          joinThread(thr)

        check second.isSome
        check acquiredAt >= job.releasedAt
        if second.isSome:
          check second.get.listenFd >= 0
          check acquire(dataDir).isNone
          second.get.release()
