## Find and force close processes started from an app's AppImages.

import std/[monotimes, os, posix, sets, strutils, tables, times]

const
  ## Linux syscall numbers shared by x86_64, aarch64 and the generic table.
  SysPidfdSendSignal* = clong(424)
  SysPidfdOpen* = clong(434)
  ## Sentinel handle when the kernel cannot hold processes (before Linux 5.3).
  NoHandle* = cint(-1)
  ## Default wait between SIGTERM and SIGKILL in `forceClose`.
  ForceCloseGrace* = 2.0

  EnvironMaxBytes = 1024 * 1024
  KillWaitSeconds = 1.0
  PollStepMs = 50
  AppImageKey = "APPIMAGE="
  DeletedSuffix = " (deleted)"  # the kernel's mark on the exe link of an unlinked file

when defined(appgliderTesting):
  ## Simulates a kernel without pidfd support (`ENOSYS`) in tests.
  var forceNoPidfd* = false
  var procScans* {.threadvar.}: int  ## how many times this thread listed /proc

var c_O_CLOEXEC {.importc: "O_CLOEXEC", header: "<fcntl.h>".}: cint

proc c_syscall(number: clong): clong {.importc: "syscall", header: "<unistd.h>", varargs.}

proc resolvePath(path: string): string =
  ## Resolves symlinks on existing ancestors while keeping non-existent tails,
  ## matching Python's `Path.resolve()`.
  let absPath = normalizedPath(absolutePath(path))
  try:
    return expandFilename(absPath)
  except OSError:
    discard
  var cur = absPath
  var tail: seq[string]
  while cur.len > 0:
    let (parent, name) = splitPath(cur)
    if name.len > 0:
      tail.add(name)
    if parent.len == 0 or parent == cur:
      break
    cur = parent
    try:
      var resolved = expandFilename(cur)
      for i in countdown(tail.high, 0):
        resolved = resolved / tail[i]
      return resolved
    except OSError:
      discard
  absPath

proc ensureTrailingSlash(path: string): string =
  if path.len == 0: "/"
  elif path[^1] == '/': path
  else: path & "/"

proc folderPrefixes(root: string): seq[string] =
  let raw = ensureTrailingSlash(normalizedPath(root))
  let resolved = ensureTrailingSlash(resolvePath(root))
  result = @[raw]
  if resolved != raw:
    result.add(resolved)

proc parsePid(name: cstring): Pid =
  if name == nil or name[0] == '\0':
    return Pid(-1)
  var value = 0
  var i = 0
  while name[i] != '\0':
    let ch = name[i]
    if ch < '0' or ch > '9':
      return Pid(-1)
    let digit = ord(ch) - ord('0')
    if value > (high(int32) - digit) div 10:
      return Pid(-1)
    value = value * 10 + digit
    inc i
  if value <= 0: Pid(-1) else: Pid(value)

proc readLinkRaw(path: string, target: var string): bool =
  ## Reads a symlink verbatim without resolving it further.
  var size = 1024
  while size <= 65536:
    var buf = newString(size)
    let n = posix.readlink(path.cstring, buf.cstring, size)
    if n < 0:
      return false
    if n < size:
      buf.setLen(n)
      target = move(buf)
      return true
    size = size * 2
  false

proc readEnviron(path: string, data: var string): bool =
  ## Reads up to `EnvironMaxBytes` from `/proc/<pid>/environ`, suppressing OS errors.
  let fd = posix.open(path.cstring, O_RDONLY or c_O_CLOEXEC)
  if fd < 0:
    return false
  defer:
    discard posix.close(fd)
  var buf = newStringOfCap(4096)
  var chunk: array[4096, char]
  while buf.len < EnvironMaxBytes:
    let toRead = min(chunk.len, EnvironMaxBytes - buf.len)
    let n = posix.read(fd, addr chunk[0], toRead)
    if n < 0:
      if errno == EINTR:
        continue
      return false
    if n == 0:
      break
    let oldLen = buf.len
    buf.setLen(oldLen + n)
    copyMem(addr buf[oldLen], addr chunk[0], n)
  data = move(buf)
  true

proc startsWithAt(s: string, offset, segLen: int, prefix: string): bool =
  segLen >= prefix.len and
    (prefix.len == 0 or equalMem(unsafeAddr s[offset], unsafeAddr prefix[0], prefix.len))

iterator appImageValues(data: string): string =
  ## The value of every `APPIMAGE=` entry in an environ block.
  var start = 0
  while start <= data.len:
    var stop = data.find('\0', start)
    if stop < 0:
      stop = data.len
    if startsWithAt(data, start, stop - start, AppImageKey):
      yield data.substr(start + AppImageKey.len, stop - 1)
    start = stop + 1

iterator userProcesses(): tuple[pid: Pid, procDir: string] =
  ## This user's processes, from one pass over /proc.
  when defined(appgliderTesting):
    inc procScans
  let uid = posix.getuid()
  let dir = posix.opendir("/proc")
  if dir != nil:
    try:
      while true:
        let entry = posix.readdir(dir)
        if entry == nil:
          break
        let pid = parsePid(cast[cstring](addr entry.d_name[0]))
        if pid <= 0:
          continue
        let procDir = "/proc/" & $pid
        var st: Stat
        if posix.stat(procDir.cstring, st) != 0 or st.st_uid != uid:
          continue
        yield (pid, procDir)
    finally:
      discard posix.closedir(dir)

proc matchFolders(procDir: string, folders: openArray[seq[string]], found: var seq[bool],
                  left: var int) =
  ## Marks the folders (each given by its prefixes) whose AppImage the process is, or was
  ## started by; `left` counts the folders not yet marked.
  template mark(value: string) =
    for i in 0 ..< folders.len:
      if not found[i]:
        for prefix in folders[i]:
          if value.startsWith(prefix):
            found[i] = true
            dec left
            break

  var exe: string
  if readLinkRaw(procDir & "/exe", exe):
    mark(exe)
  if left == 0:
    return
  var envData: string
  if readEnviron(procDir & "/environ", envData):
    for value in appImageValues(envData):
      mark(value)

proc startedFrom(procDir: string, prefixes: seq[string]): bool =
  ## Whether a process is an AppImage in one of `prefixes`, or was started by one.
  var found = @[false]
  var left = 1
  matchFolders(procDir, [prefixes], found, left)
  left == 0

proc startedFrom(procDir: string, prefixes: seq[string], uid: Uid): bool =
  ## As above, only for a process of `uid`.
  var st: Stat
  posix.stat(procDir.cstring, st) == 0 and st.st_uid == uid and startedFrom(procDir, prefixes)

proc runningPaths*(paths: openArray[string]): HashSet[string] =
  ## Which of `paths` any process of this user is running from, directly or with
  ## `APPIMAGE=<resolved path>`, found in one pass over /proc.
  result = initHashSet[string]()
  # The exe link already holds the kernel's resolved path, so compare directly.
  var wanted = initTable[string, seq[string]]()  # resolved path -> the paths as given
  for path in paths:
    wanted.mgetOrPut(resolvePath(path), @[]).add(path)
  if wanted.len == 0:
    return

  proc wasUnlinked(procDir: string): bool =
    # The kernel marks an unlinked file's exe link with " (deleted)", but a live file can
    # carry that name too; only a file with no links left is really gone.
    var st: Stat
    posix.stat((procDir & "/exe").cstring, st) == 0 and st.st_nlink == 0

  template match(target: string) =
    var given: seq[string]
    if wanted.pop(target, given):
      for path in given:
        result.incl(path)

  for (_, procDir) in userProcesses():
    var exe: string
    if readLinkRaw(procDir & "/exe", exe):
      match(exe)
      if exe.endsWith(DeletedSuffix) and wasUnlinked(procDir):
        match(exe[0 ..< exe.len - DeletedSuffix.len])
    if wanted.len > 0:
      var envData: string
      if readEnviron(procDir & "/environ", envData):
        for value in appImageValues(envData):
          match(value)
    if wanted.len == 0:
      break

proc running*(path: string): bool =
  ## Whether any process of this user is running from `path` directly or with
  ## `APPIMAGE=<resolved path>`.
  path in runningPaths([path])

proc runningRoots*(roots: openArray[string]): HashSet[string] =
  ## Which of the app folders `roots` have a process started from an AppImage in them,
  ## never counting AppGlider itself, found in one pass over /proc. Empty names are skipped.
  result = initHashSet[string]()
  var names: seq[string]
  var folders: seq[seq[string]]
  for root in roots:
    if root.len > 0:
      names.add(root)
      folders.add(folderPrefixes(root))
  if names.len == 0:
    return
  var found = newSeq[bool](names.len)
  var left = names.len
  let own = posix.getpid()
  for (pid, procDir) in userProcesses():
    if pid == own:
      continue
    matchFolders(procDir, folders, found, left)
    if left == 0:
      break
  for i, name in names:
    if found[i]:
      result.incl(name)

proc appProcesses*(root: string): seq[Pid] =
  ## This user's processes started from an AppImage in `root`, never AppGlider itself.
  let prefixes = folderPrefixes(root)
  let own = posix.getpid()
  for (pid, procDir) in userProcesses():
    if pid != own and startedFrom(procDir, prefixes):
      result.add(pid)

proc pidfdOpen*(pid: Pid): cint =
  ## Opens a pidfd handle on `pid` using the raw Linux `pidfd_open` syscall.
  when defined(appgliderTesting):
    if forceNoPidfd:
      raiseOSError(OSErrorCode(ENOSYS))
  let res = c_syscall(SysPidfdOpen, cint(pid), cuint(0))
  if res < 0:
    raiseOSError(osLastError())
  cint(res)

proc pidfdSendSignal*(handle: cint, sig: cint) =
  ## Sends `sig` to the process referenced by `handle` using `pidfd_send_signal`.
  let res = c_syscall(SysPidfdSendSignal, handle, sig, nil.pointer, cuint(0))
  if res < 0:
    raiseOSError(osLastError())

proc processHandlesWork*(): bool =
  ## Whether this kernel supports pidfd process handles for Force close.
  var handle: cint
  try:
    handle = pidfdOpen(posix.getpid())
  except OSError:
    return false
  try:
    pidfdSendSignal(handle, 0)
    return true
  except OSError:
    return false
  finally:
    discard posix.close(handle)

proc stopProcesses(root: string, handles: var Table[Pid, cint], sig: cint) =
  ## Sends `sig` to every process of the app, holding each one to guard against PID reuse.
  let prefixes = folderPrefixes(root)
  let uid = posix.getuid()
  for pid in appProcesses(root):
    if pid in handles:
      continue
    var handle = NoHandle
    try:
      handle = pidfdOpen(pid)
    except OSError as err:
      if err.errorCode != int32(ENOSYS):
        continue # process already exited or inaccessible
      handle = NoHandle
    # Recheck identity once held: the PID may have been reused meanwhile.
    if startedFrom("/proc/" & $pid, prefixes, uid):
      handles[pid] = handle
    elif handle != NoHandle:
      discard posix.close(handle)
  for pid, handle in handles.pairs:
    if handle != NoHandle:
      try:
        pidfdSendSignal(handle, sig)
      except OSError:
        discard
    elif startedFrom("/proc/" & $pid, prefixes, uid):
      discard posix.kill(pid, sig) # without handles, recheck immediately before signaling

proc waitForExit(root: string, handles: Table[Pid, cint], seconds: float) =
  ## Waits until every tracked process has exited or `seconds` have elapsed.
  if seconds <= 0.0:
    return
  var fds: seq[TPollfd]
  var unheld: seq[Pid]
  for pid, handle in handles.pairs:
    if handle != NoHandle:
      fds.add(TPollfd(fd: handle, events: POLLIN, revents: 0))
    else:
      unheld.add(pid)
  if fds.len == 0 and unheld.len == 0:
    return
  let prefixes = folderPrefixes(root)
  let uid = posix.getuid()
  let deadline = getMonoTime() + initDuration(nanoseconds = int64(seconds * 1e9))
  while fds.len > 0 or unheld.len > 0:
    let leftNs = inNanoseconds(deadline - getMonoTime())
    if leftNs <= 0:
      return
    let timeoutMs = min(int(leftNs div 1_000_000) + 1, PollStepMs)
    let res =
      if fds.len > 0:
        posix.poll(addr fds[0], Tnfds(fds.len), cint(timeoutMs))
      else:
        posix.poll(nil, Tnfds(0), cint(timeoutMs))
    if res < 0:
      if errno == EINTR:
        continue
      return
    if res > 0:
      var i = 0
      while i < fds.len:
        if fds[i].revents != 0:
          fds.del(i)
        else:
          inc i
    var j = 0
    while j < unheld.len:
      if startedFrom("/proc/" & $unheld[j], prefixes, uid):
        inc j
      else:
        unheld.del(j)

proc forceClose*(root: string, grace = ForceCloseGrace): bool =
  ## Asks the app's processes to close (SIGTERM), then kills survivors (SIGKILL);
  ## returns true when no matching processes remain.
  var handles = initTable[Pid, cint]()
  try:
    stopProcesses(root, handles, SIGTERM)
    waitForExit(root, handles, grace)
    stopProcesses(root, handles, SIGKILL)
    waitForExit(root, handles, KillWaitSeconds)
  finally:
    for handle in handles.values:
      if handle != NoHandle:
        discard posix.close(handle)
  appProcesses(root).len == 0
