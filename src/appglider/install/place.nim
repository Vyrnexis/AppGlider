## Copy an AppImage into a folder safely, under its own name, and inspect its
## embedded metadata without ever executing the picked file.

import std/[algorithm, monotimes, options, os, posix, strtabs, strutils, tempfiles]
import ../core/cancel
import ../github/[icons, versions]
import ./[appimage, desktopentry]

const
  CopyChunk* = 1024 * 1024
  ReadSeconds* = 20.0
  MaxListingBytes = 16 * 1024 * 1024

  NoReaderNote* =
    "The name and version come from the file name. AppGlider reads the real details once " &
    "the file is added. Install squashfs-tools to read them from the AppImage now."

  UnreadableNote* =
    "AppGlider could not read the details inside this file, so the name and version come " &
    "from the file name. It reads the real details once the file is added."

  # File-name words that come after the application's name: the CPU and the system.
  NameEnds = ["x86_64", "x86", "amd64", "x64", "aarch64", "arm64", "linux", "appimage"]

type
  FileDetails* = object
    ## What AppGlider shows before adding an AppImage from this computer.
    name*: string
    version*: string  ## "" when neither the AppImage nor its file name gives one
    size*: int64
    icon*: Option[string]  ## a PNG, or none for the default icon
    note*: string  ## shown with the details when they could not be read from inside the file

  UnsquashTimeoutError* = object of CatchableError
    ## `unsquashfs` did not finish within the timeout.

  UnsquashResult = tuple[exitCode: int, output: string]

when defined(appgliderTesting):
  var
    testFreeSpaceMargin* = FreeSpaceMargin
    testReadSeconds* = ReadSeconds
    testOnCancelCheck*: proc (cancel: CancelToken) {.closure.} = nil

  proc resetPlaceTestHooks*() =
    testFreeSpaceMargin = FreeSpaceMargin
    testReadSeconds = ReadSeconds
    testOnCancelCheck = nil

var
  c_O_CLOEXEC {.importc: "O_CLOEXEC", header: "<fcntl.h>".}: cint
  c_F_DUPFD_CLOEXEC {.importc: "F_DUPFD_CLOEXEC", header: "<fcntl.h>".}: cint

proc c_mkstemps(tmpl: cstring, suffixlen: cint): cint {.importc: "mkstemps", header: "<stdlib.h>".}
proc c_rename(oldpath, newpath: cstring): cint {.importc: "rename", header: "<stdio.h>".}
proc c_exit(code: cint) {.importc: "_exit", header: "<unistd.h>", noreturn.}

proc currentFreeSpaceMargin(): int64 =
  when defined(appgliderTesting):
    testFreeSpaceMargin
  else:
    FreeSpaceMargin

proc currentReadSeconds(): float =
  when defined(appgliderTesting):
    testReadSeconds
  else:
    ReadSeconds

proc pollCancel(cancel: CancelToken) =
  when defined(appgliderTesting):
    if testOnCancelCheck != nil:
      testOnCancelCheck(cancel)
      return
  checkCancel(cancel)

proc monoNow(): float =
  getMonoTime().ticks.float / 1_000_000_000.0

proc pathName(path: string): string =
  ## Final path component, matching Python's `Path.name`.
  let cleaned = normalizedPath(path)
  if cleaned == "/" or cleaned == ".":
    return ""
  extractFilename(cleaned)

proc isPlainFile(path: string): bool =
  ## True when `path` exists as a regular file and is not a symbolic link.
  var st: Stat
  posix.lstat(path.cstring, st) == 0 and S_ISREG(st.st_mode)

proc readChunk(fd: cint, buf: var seq[byte]): int =
  while result < buf.len:
    let n = posix.read(fd, addr buf[result], buf.len - result)
    if n < 0:
      if errno == EINTR:
        continue
      raiseOSError(osLastError())
    if n == 0:
      break
    result += n

proc writeAll(fd: cint, buf: seq[byte], count: int) =
  var off = 0
  while off < count:
    let n = posix.write(fd, unsafeAddr buf[off], count - off)
    if n < 0:
      if errno == EINTR:
        continue
      raiseOSError(osLastError())
    off += n

proc copyChunks(source: string, dstFd: cint, cancel: CancelToken) =
  ## Copies `source` into `dstFd` in 1 MiB chunks, checking `cancel` between them; flushed to disk.
  let srcFd = posix.open(source.cstring, O_RDONLY or c_O_CLOEXEC)
  if srcFd < 0:
    raiseOSError(osLastError(), source)
  defer:
    discard posix.close(srcFd)
  var buf = newSeq[byte](CopyChunk)
  while true:
    let n = readChunk(srcFd, buf)
    if n == 0:
      break
    if cancel != nil:
      pollCancel(cancel)
    writeAll(dstFd, buf, n)
  if posix.fsync(dstFd) != 0:
    raiseOSError(osLastError())
  if cancel != nil:
    pollCancel(cancel)

proc replaceable*(target: string): bool =
  ## Whether `target` is a plain AppImage file that a newer copy may take the place of.
  if not isPlainFile(target):
    return false
  try:
    checkAppImage(target)
    true
  except OSError, ValueError:
    false

proc placeAppImage*(
    source: string,
    folder: string,
    cancel: CancelToken = nil,
    replace = false,
): string =
  ## Copies `source` into `folder` and returns the new file; the source is never changed.
  ##
  ## The copy is made under a hidden temporary name, checked and made executable, and only
  ## then renamed, so a failure leaves nothing behind. A file already there under that name
  ## is kept, unless `replace` is set and it is an AppImage itself; when it is the source,
  ## nothing is copied. When `cancel` is set during the copy, the temporary file is removed
  ## and `Cancelled` is raised.
  let name = pathName(source)
  if not isPlainFile(source):
    raise newException(ValueError, name & " is not a plain file.")
  let target = folder / name
  var targetSt: Stat
  if posix.lstat(target.cstring, targetSt) == 0:
    if S_ISREG(targetSt.st_mode):
      var srcSt: Stat
      if posix.lstat(source.cstring, srcSt) == 0 and
          targetSt.st_dev == srcSt.st_dev and targetSt.st_ino == srcSt.st_ino:
        return target
    if not (replace and replaceable(target)):
      raise newException(ValueError, name & " already exists in " & folder & ".")
  createDir(folder)
  var srcInfo: Stat
  if posix.stat(source.cstring, srcInfo) != 0:
    raiseOSError(osLastError(), source)
  if not hasFreeSpace(folder, int64(srcInfo.st_size), currentFreeSpaceMargin()):
    raise newException(ValueError, "There is not enough free disk space in " & folder & ".")
  var tmpl = folder / ".appglider-XXXXXX.part"
  var dstFd = c_mkstemps(tmpl.cstring, cint(".part".len))
  if dstFd < 0:
    raiseOSError(osLastError(), folder)
  discard posix.fcntl(dstFd, F_SETFD, FD_CLOEXEC)
  let stage = tmpl
  var renamed = false
  try:
    copyChunks(source, dstFd, cancel)
    discard posix.close(dstFd)
    dstFd = -1
    if posix.chmod(stage.cstring, Mode(0o755)) != 0:
      raiseOSError(osLastError(), stage)
    checkAppImage(stage)
    if c_rename(stage.cstring, target.cstring) != 0:
      raiseOSError(osLastError(), target)
    renamed = true
  finally:
    if dstFd >= 0:
      discard posix.close(dstFd)
    if not renamed:
      discard tryRemoveFile(stage)
  target

# --------------------------------------------------------- file-name parsing

func stripAppImageSuffix(fileName: string): string =
  if fileName.len >= 9 and fileName[^9 .. ^1].toLowerAscii == ".appimage":
    fileName[0 ..< fileName.len - 9]
  else:
    fileName

func splitNameParts(stem: string): seq[string] =
  ## Splits on runs of `-`, `_` or space, matching `re.split(r"[-_ ]+", stem)`.
  var start = 0
  var i = 0
  while i < stem.len:
    if stem[i] in {'-', '_', ' '}:
      result.add stem[start ..< i]
      while i < stem.len and stem[i] in {'-', '_', ' '}:
        inc i
      start = i
    else:
      inc i
  result.add stem[start .. ^1]

proc versionFromName*(fileName: string): string =
  ## The first part of a file name that reads as a version, or "".
  let stem = stripAppImageSuffix(fileName)
  for part in splitNameParts(stem):
    if '.' in part:
      let version = releaseVersion(part)
      if version.isSome:
        return version.get
  ""

proc nameFromFile*(fileName: string): string =
  ## The words of a file name before its version or CPU, as a plain display name.
  let stem = stripAppImageSuffix(fileName)
  var words: seq[string]
  for part in splitNameParts(stem):
    if part.len == 0 or part.toLowerAscii in NameEnds or
        ('.' in part and releaseVersion(part).isSome):
      break
    words.add part
  if words.len > 0: words.join(" ") else: stem

# --------------------------------------------------------- squashfs inspection

func readLeUint16(buf: openArray[uint8], offset: int): uint16 {.inline.} =
  uint16(buf[offset]) or (uint16(buf[offset + 1]) shl 8)

func readLeUint64(buf: openArray[uint8], offset: int): uint64 {.inline.} =
  for i in 0 ..< 8:
    result = result or (uint64(buf[offset + i]) shl (i * 8))

proc readExact(fd: cint, buf: var openArray[uint8]): int =
  while result < buf.len:
    let n = posix.read(fd, addr buf[result], buf.len - result)
    if n < 0:
      if errno == EINTR:
        continue
      return -1
    if n == 0:
      break
    result += n

proc squashfsOffset*(path: string): Option[int64] =
  ## Where an AppImage's squashfs image starts: the end of its ELF runtime, or none.
  ##
  ## The runtime is an ELF program and the image is appended right after its section headers.
  let fd = posix.open(path.cstring, O_RDONLY or c_O_CLOEXEC)
  if fd < 0:
    return none(int64)
  defer:
    discard posix.close(fd)
  var head: array[64, uint8]
  if readExact(fd, head) < 64:
    return none(int64)
  if head[0] != 0x7f'u8 or head[1] != uint8('E') or head[2] != uint8('L') or
      head[3] != uint8('F') or head[4] != 0x02'u8:
    return none(int64)
  let shoff = readLeUint64(head, 0x28)
  let entry = readLeUint16(head, 0x3A)
  let count = readLeUint16(head, 0x3C)
  let extra = uint64(entry) * uint64(count)
  if shoff > uint64(high(int64)) or extra > uint64(high(int64)) - shoff:
    return none(int64)
  let offset = int64(shoff + extra)
  if posix.lseek(fd, Off(offset), SEEK_SET) < 0:
    return none(int64)
  var magic: array[4, uint8]
  if readExact(fd, magic) == 4 and
      magic[0] == uint8('h') and magic[1] == uint8('s') and
      magic[2] == uint8('q') and magic[3] == uint8('s'):
    return some(offset)
  none(int64)

# --------------------------------------------------------- unsquashfs runner

proc makeCloexecPipe(fds: var array[0..1, cint]): bool =
  if posix.pipe(fds) != 0:
    return false
  if posix.fcntl(fds[0], F_SETFD, FD_CLOEXEC) != 0 or
      posix.fcntl(fds[1], F_SETFD, FD_CLOEXEC) != 0:
    discard posix.close(fds[0])
    discard posix.close(fds[1])
    return false
  true

proc moveAboveStdio(fd: var cint): bool =
  if fd > 2:
    return true
  let moved = posix.fcntl(fd, c_F_DUPFD_CLOEXEC, cint(3))
  if moved < 0:
    return false
  discard posix.close(fd)
  fd = moved
  true

proc writeExecError(fd: cint, err: cint) {.inline.} =
  var code = err
  discard posix.write(fd, addr code, sizeof(code))

proc readExecError(fd: cint): cint =
  var code: cint = 0
  var got = 0
  let p = cast[ptr UncheckedArray[byte]](addr code)
  while got < sizeof(code):
    let n = posix.read(fd, addr p[got], sizeof(code) - got)
    if n < 0:
      if errno == EINTR:
        continue
      break
    if n == 0:
      break
    got += n
  if got == sizeof(code): code else: cint(0)

proc reapBlocking(pid: Pid, status: var cint) =
  while true:
    let w = posix.waitpid(pid, status, 0)
    if w < 0 and errno == EINTR:
      continue
    break

proc killGroup(pid: Pid, reaped: var bool, status: var cint) =
  discard posix.killpg(pid, SIGKILL)
  discard posix.kill(pid, SIGKILL)
  if not reaped:
    reapBlocking(pid, status)
    reaped = true

proc drainStdout(fd: cint, output: var string): bool =
  ## Reads available bytes from non-blocking `fd`; returns true while open.
  var buf: array[4096, char]
  while true:
    let n = posix.read(fd, addr buf[0], buf.len)
    if n > 0:
      if output.len < MaxListingBytes:
        let keep = min(n, MaxListingBytes - output.len)
        let oldLen = output.len
        output.setLen(oldLen + keep)
        copyMem(addr output[oldLen], addr buf[0], keep)
    elif n == 0:
      return false
    else:
      if errno == EINTR:
        continue
      if errno == EAGAIN or errno == EWOULDBLOCK:
        return true
      return false

proc runTool(tool: string, args: openArray[string], captureStdout: bool): UnsquashResult =
  ## Runs `tool` with a clean environment, stdin from `/dev/null`, and a hard timeout.
  let env = cleanEnvironment()
  var envEntries = newSeqOfCap[string](env.len)
  for k, v in env.pairs:
    envEntries.add(k & "=" & v)
  var fullArgs = newSeqOfCap[string](args.len + 1)
  fullArgs.add(tool)
  for a in args:
    fullArgs.add(a)

  var errPipe: array[0..1, cint]
  if not makeCloexecPipe(errPipe):
    raiseOSError(osLastError(), tool)
  var outPipe: array[0..1, cint] = [cint(-1), cint(-1)]
  if captureStdout:
    if not makeCloexecPipe(outPipe):
      let err = osLastError()
      discard posix.close(errPipe[0])
      discard posix.close(errPipe[1])
      raiseOSError(err, tool)
  var devNullRead = posix.open("/dev/null", O_RDONLY or c_O_CLOEXEC)
  var devNullWrite = posix.open("/dev/null", O_WRONLY or c_O_CLOEXEC)
  if devNullRead < 0 or devNullWrite < 0 or
      not moveAboveStdio(devNullRead) or
      not moveAboveStdio(devNullWrite) or
      not moveAboveStdio(errPipe[1]) or
      (captureStdout and not moveAboveStdio(outPipe[1])):
    let err = osLastError()
    if devNullRead >= 0: discard posix.close(devNullRead)
    if devNullWrite >= 0: discard posix.close(devNullWrite)
    discard posix.close(errPipe[0])
    discard posix.close(errPipe[1])
    if captureStdout:
      discard posix.close(outPipe[0])
      discard posix.close(outPipe[1])
    raiseOSError(err, tool)

  let argv = allocCStringArray(fullArgs)
  let envp = allocCStringArray(envEntries)
  let toolCstr = tool.cstring
  defer:
    deallocCStringArray(argv)
    deallocCStringArray(envp)

  let pid = posix.fork()
  if pid < 0:
    let err = osLastError()
    discard posix.close(devNullRead)
    discard posix.close(devNullWrite)
    discard posix.close(errPipe[0])
    discard posix.close(errPipe[1])
    if captureStdout:
      discard posix.close(outPipe[0])
      discard posix.close(outPipe[1])
    raiseOSError(err, tool)

  if pid == 0:
    # Child: async-signal-safe POSIX calls only until execve/_exit.
    discard posix.close(errPipe[0])
    if captureStdout:
      discard posix.close(outPipe[0])
    if posix.setsid() < 0:
      writeExecError(errPipe[1], errno)
      c_exit(126)
    if posix.dup2(devNullRead, STDIN_FILENO) < 0:
      writeExecError(errPipe[1], errno)
      c_exit(126)
    let targetOut = if captureStdout: outPipe[1] else: devNullWrite
    if posix.dup2(targetOut, STDOUT_FILENO) < 0:
      writeExecError(errPipe[1], errno)
      c_exit(126)
    if posix.dup2(devNullWrite, STDERR_FILENO) < 0:
      writeExecError(errPipe[1], errno)
      c_exit(126)
    for fd in 3 .. 1023:
      if cint(fd) != errPipe[1]:
        discard posix.close(cint(fd))
    discard posix.execve(toolCstr, argv, envp)
    writeExecError(errPipe[1], errno)
    c_exit(127)

  discard posix.close(devNullRead)
  discard posix.close(devNullWrite)
  discard posix.close(errPipe[1])
  if captureStdout:
    discard posix.close(outPipe[1])

  var outReadFd = outPipe[0]
  defer:
    if outReadFd >= 0:
      discard posix.close(outReadFd)

  let execErr = readExecError(errPipe[0])
  discard posix.close(errPipe[0])
  var status: cint = 0
  var reaped = false
  if execErr != 0:
    reapBlocking(pid, status)
    reaped = true
    raiseOSError(OSErrorCode(execErr), tool)

  if captureStdout:
    let flags = posix.fcntl(outReadFd, F_GETFL, 0)
    if flags >= 0:
      discard posix.fcntl(outReadFd, F_SETFL, flags or O_NONBLOCK)

  var output = ""
  var pipeOpen = captureStdout
  let deadline = monoNow() + currentReadSeconds()
  try:
    while true:
      let now = monoNow()
      if now >= deadline:
        killGroup(pid, reaped, status)
        raise newException(UnsquashTimeoutError, "unsquashfs did not finish in time.")

      let remainingMs = max(1, int((deadline - now) * 1000.0))
      if pipeOpen:
        var pfd = TPollfd(fd: outReadFd, events: POLLIN)
        let ready = posix.poll(addr pfd, 1, cint(min(25, remainingMs)))
        if ready > 0 and (pfd.revents and (POLLIN or POLLHUP or POLLERR)) != 0:
          pipeOpen = drainStdout(outReadFd, output)
      elif not reaped:
        sleep(min(10, remainingMs))

      if not reaped:
        let w = posix.waitpid(pid, status, WNOHANG)
        if w == pid:
          reaped = true
        elif w < 0 and errno != EINTR:
          reaped = true

      if reaped and not pipeOpen:
        break
  finally:
    if not reaped:
      killGroup(pid, reaped, status)

  let code =
    if WIFEXITED(status): int(WEXITSTATUS(status))
    else: -int(WTERMSIG(status))
  (exitCode: code, output: output)

proc unsquash(
    tool, source: string,
    offset: int64,
    destination: string,
    names: openArray[string],
): UnsquashResult =
  var args = @[
    "-n",
    "-f",
    "-o",
    $offset,
    "-d",
    destination,
    expandFilename(source),
  ]
  for name in names:
    args.add(name)
  runTool(tool, args, captureStdout = false)

func normRelPath(path: string): string =
  ## Python's `os.path.normpath` for a relative path.
  var parts: seq[string]
  for p in path.split('/'):
    if p.len == 0 or p == ".":
      continue
    if p == ".." and parts.len > 0 and parts[^1] != "..":
      discard parts.pop()
    else:
      parts.add(p)
  if parts.len == 0: "." else: parts.join("/")

func badRelative(relative: string): bool =
  if relative.len == 0 or relative[0] == '/':
    return true
  let norm = normRelPath(relative)
  if norm == "." or norm == ".." or norm.startsWith("../"):
    return true
  let slash = norm.rfind('/')
  let base = if slash >= 0: norm[slash + 1 .. ^1] else: norm
  base.len == 0 or base[0] == '-'

proc isInsideTree(root, target: string): bool =
  try:
    let base = expandFilename(root)
    let real = expandFilename(target)
    real == base or real.startsWith(base & "/")
  except OSError:
    false

proc fetch(tool, source: string, offset: int64, root, relative: string): Option[string] =
  ## Extracts one file, following a link that stays inside the tree; never runs the file.
  var current = relative
  for _ in 0 ..< 3:
    if badRelative(current):
      return none(string)
    current = normRelPath(current)
    discard unsquash(tool, source, offset, root, [current])
    let found = root / current
    var st: Stat
    if posix.lstat(found.cstring, st) != 0:
      return none(string)
    if not isInsideTree(root, parentDir(found)):
      return none(string)
    if not S_ISLNK(st.st_mode):
      if S_ISREG(st.st_mode) and isInsideTree(root, found):
        return some(current)
      return none(string)
    let link = expandSymlink(found)
    if link.len == 0 or link[0] == '/':
      return none(string)
    let parent = parentDir(current)
    let joined = if parent.len == 0 or parent == ".": link else: parent & "/" & link
    current = normRelPath(joined)
  none(string)

when defined(appgliderTesting):
  proc testFetch*(tool, source: string, offset: int64, root, relative: string): Option[string] =
    fetch(tool, source, offset, root, relative)

proc readInside(source: string): Option[AppImageIdentity] =
  ## Name, version and icon from inside the file with `unsquashfs`, or none if it can't.
  let tool = whichProgram("unsquashfs")
  let offset = squashfsOffset(source)
  if tool.len == 0 or offset.isNone:
    return none(AppImageIdentity)
  var temporary = ""
  try:
    temporary = createTempDir("appglider-file-", "")
    let root = temporary / "squashfs-root"
    let listing = runTool(
      tool,
      ["-n", "-o", $offset.get, "-l", expandFilename(source)],
      captureStdout = true,
    )
    if listing.exitCode != 0:
      return none(AppImageIdentity)
    var names: seq[string]
    const prefix = "squashfs-root/"
    for line in decodeUtf8Replace(listing.output).splitLines:
      if line.startsWith(prefix):
        let rest = line[prefix.len .. ^1]
        if rest.len > ".desktop".len and rest.endsWith(".desktop") and '/' notin rest:
          names.add(rest)
    if names.len == 0:
      return none(AppImageIdentity)
    names.sort()
    let off = offset.get
    identityInTree(
      root,
      some(names[0]),
      proc (relative: string): Option[string] =
        fetch(tool, source, off, root, relative),
      needEntry = true,
    )
  except OSError, IOError, ValueError, UnsquashTimeoutError:
    none(AppImageIdentity)
  finally:
    if temporary.len > 0:
      try:
        removeDir(temporary)
      except OSError:
        discard

proc describeAppImage*(source: string): FileDetails =
  ## Reads an AppImage's name, version and icon from inside it; the file is not changed.
  ##
  ## It must be a plain type 2 AppImage for this CPU. The file is never run: its squashfs
  ## image is read with `unsquashfs` at the offset found in the ELF header. Without that
  ## tool, or when it cannot read the image, the details come from the file name and `note`
  ## says so.
  let name = pathName(source)
  if not isPlainFile(source):
    raise newException(ValueError, name & " is not a plain file.")
  checkAppImage(source)
  let size = getFileSize(source)
  let inside = readInside(source)
  if inside.isNone:
    let note = if whichProgram("unsquashfs").len == 0: NoReaderNote else: UnreadableNote
    return FileDetails(
      name: nameFromFile(name),
      version: versionFromName(name),
      size: size,
      icon: none(string),
      note: note,
    )
  let identity = inside.get
  var icon = none(string)
  if identity.icon.isSome:
    try:
      icon = some(normaliseIcon(identity.icon.get))
    except ValueError:
      icon = none(string)
  let parsedVersion = releaseVersion(identity.version)
  let version = if parsedVersion.isSome: parsedVersion.get else: versionFromName(name)
  let displayName = if identity.name.len > 0: identity.name else: nameFromFile(name)
  FileDetails(name: displayName, version: version, size: size, icon: icon, note: "")
