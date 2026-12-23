## Copy an AppImage into a folder safely, under its own name, and inspect its
## embedded metadata without ever executing the picked file.

import std/[algorithm, options, os, posix, strtabs, strutils, tempfiles]
import ../core/cancel
import ../github/[icons, versions]
import ./[appimage, desktopentry, subprocess]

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

proc c_mkstemps(tmpl: cstring, suffixlen: cint): cint {.importc: "mkstemps", header: "<stdlib.h>".}
proc c_rename(oldpath, newpath: cstring): cint {.importc: "rename", header: "<stdio.h>".}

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

proc pathName*(path: string): string =
  ## Final path component, matching Python's `Path.name`.
  let cleaned = normalizedPath(path)
  if cleaned == "/" or cleaned == ".":
    return ""
  extractFilename(cleaned)

proc isPlainFile*(path: string): bool =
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
  let srcFd = posix.open(source.cstring, O_RDONLY or O_CLOEXEC)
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

func nameParts(stem: string): seq[string] =
  ## The parts of a file name, without the C library some projects join to the version
  ## (`App-1.2.0.glibc2.34-x86_64`).
  result = splitNameParts(stem)
  for part in result.mitems:
    let libc = part.toLowerAscii.find(".glibc")
    if libc > 0: part.setLen(libc)

const PreviewWords = ["alpha", "beta", "canary", "dev", "nightly", "pre", "preview", "rc",
                      "snapshot"]

func isPreviewPart(part: string): bool =
  ## Whether a part such as `dev.33.26`, `rc1` or `beta` marks a preview version.
  var i = 0
  while i < part.len and part[i] in {'a'..'z', 'A'..'Z'}: inc i
  part[0 ..< i].toLowerAscii in PreviewWords

proc versionFromName*(fileName: string): string =
  ## The first part of a file name that reads as a version, or "".
  ##
  ## Of what follows it, only a preview's suffix belongs to the version. Projects with several
  ## builds in one release name the build there (`App-1.2.0-ubuntu24`), and that would read as
  ## a preview older than 1.2.0.
  let parts = nameParts(stripAppImageSuffix(fileName))
  for i, part in parts:
    if '.' notin part: continue
    let version = releaseVersion(part)
    if version.isNone: continue
    if i < parts.high and isPreviewPart(parts[i + 1]):
      let full = version.get & "-" & parts[i + 1]
      if '+' notin version.get and isVersion(full): return full
    return version.get
  ""

proc fullVersion*(version, fileName: string): string =
  ## `version`, with the preview suffix it lacks when the file name has it. Records made by
  ## AppGlider 2.2.0 and older have such versions cut short.
  let named = versionFromName(fileName)
  if version.len > 0 and named.startsWith(version & "-"): named else: version

proc nameFromFile*(fileName: string): string =
  ## The words of a file name before its version or CPU, as a plain display name.
  let stem = stripAppImageSuffix(fileName)
  var words: seq[string]
  for part in nameParts(stem):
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
  let fd = posix.open(path.cstring, O_RDONLY or O_CLOEXEC)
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

proc runTool(tool: string, args: openArray[string], captureStdout: bool,
             cancel: CancelToken = nil): UnsquashResult =
  ## Runs `tool` with a clean environment, stdin from `/dev/null`, and a hard timeout.
  ## Setting `cancel` kills it and raises `Cancelled`.
  checkCancel(cancel)
  var envTable = cleanEnvironment()
  let appDir = getEnv("APPDIR")
  if appDir.len > 0 and tool.startsWith(appDir / ""):
    let bundledLib = appDir / "usr" / "lib"
    if dirExists(bundledLib):
      envTable["LD_LIBRARY_PATH"] = bundledLib
  var env = newSeqOfCap[(string, string)](envTable.len)
  for k, v in envTable.pairs:
    env.add((k, v))
  var fullArgs = newSeqOfCap[string](args.len + 1)
  fullArgs.add(tool)
  for a in args:
    fullArgs.add(a)

  var child = start(ProcSpec(
    argv: fullArgs,
    env: env,
    output: if captureStdout: omCapture else: omNull,
    mergeStderr: false,
    newSession: true,
  ))
  var output = ""
  let res =
    if captureStdout:
      child.wait(
        currentReadSeconds(),
        cancel,
        proc (data: openArray[char]) =
          if output.len < MaxListingBytes and data.len > 0:
            let keep = min(data.len, MaxListingBytes - output.len)
            let oldLen = output.len
            output.setLen(oldLen + keep)
            copyMem(addr output[oldLen], unsafeAddr data[0], keep),
      )
    else:
      child.wait(currentReadSeconds(), cancel)
  if res.cancelled:
    raise newException(Cancelled, cancelledMessage)
  if res.timedOut:
    raise newException(UnsquashTimeoutError, "unsquashfs did not finish in time.")
  (exitCode: res.exitCode, output: output)

proc unsquash(
    tool, source: string,
    offset: int64,
    destination: string,
    names: openArray[string],
    cancel: CancelToken = nil,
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
  runTool(tool, args, captureStdout = false, cancel)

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

proc fetch(tool, source: string, offset: int64, root, relative: string,
           cancel: CancelToken = nil): Option[string] =
  ## Extracts one file, following a link that stays inside the tree; never runs the file.
  var current = relative
  for _ in 0 ..< 3:
    if badRelative(current):
      return none(string)
    current = normRelPath(current)
    discard unsquash(tool, source, offset, root, [current], cancel)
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

proc readInside(source: string, cancel: CancelToken): Option[AppImageIdentity] =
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
      cancel,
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
        fetch(tool, source, off, root, relative, cancel),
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

proc describeAppImage*(source: string, cancel: CancelToken = nil): FileDetails =
  ## Reads an AppImage's name, version and icon from inside it; the file is not changed.
  ##
  ## It must be a plain type 2 AppImage for this CPU. The file is never run: its squashfs
  ## image is read with `unsquashfs` at the offset found in the ELF header. Without that
  ## tool, or when it cannot read the image, the details come from the file name and `note`
  ## says so. Setting `cancel` stops `unsquashfs` and raises `Cancelled`.
  let name = pathName(source)
  if not isPlainFile(source):
    raise newException(ValueError, name & " is not a plain file.")
  checkAppImage(source)
  let size = getFileSize(source)
  let inside = readInside(source, cancel)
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
