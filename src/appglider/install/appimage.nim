## Checks and environment shared by installing, launching and reading AppImages.

import std/[options, os, posix, strtabs, strutils, unicode]
import ../github/versions

const
  ## AppImageLauncher otherwise offers to "integrate" an AppImage it sees start, which
  ## moves the file into ~/Applications and out of the folder AppGlider manages.
  NoIntegration* = [("APPIMAGELAUNCHER_DISABLE", "1")]

  ## Free space left over after copying or downloading an AppImage.
  FreeSpaceMargin* = 64'i64 * 1024 * 1024

  LogTailBytes* = 8192
  LogTailLines* = 12

  FuseMarkers* = [
    "libfuse.so.2",
    "dlopen(): error loading libfuse",
    "fusermount",
    "cannot mount appimage",
    "fuse: device not found",
  ]

  FuseHelp* =
    "AppImages need FUSE to start. Install your distribution's FUSE 2 package " &
    "(often called fuse2 or libfuse2), then try again."

  NixosMarker* = "/etc/NIXOS"
  BinfmtDir* = "/proc/sys/fs/binfmt_misc"

  NixosAppImageHelp* =
    "NixOS cannot start AppImages until AppImage support is turned on. Add " &
    "programs.appimage.enable = true; and programs.appimage.binfmt = true; to your NixOS " &
    "configuration, run sudo nixos-rebuild switch, then try again."

  BundledEnvVars = [
    "APPIMAGE",
    "APPDIR",
    "ARGV0",
    "OWD",
    "LD_LIBRARY_PATH",
    "LD_PRELOAD",
    "PYTHONHOME",
    "PYTHONPATH",
    "QT_PLUGIN_PATH",
    "QT_QPA_PLATFORM_PLUGIN_PATH",
    "QML2_IMPORT_PATH",
    "QML_IMPORT_PATH",
  ]

  SslCertEnvVars = [
    "SSL_CERT_FILE",
    "SSL_CERT_DIR",
  ]

  ReplacementChar = "\xef\xbf\xbd"

var c_O_CLOEXEC {.importc: "O_CLOEXEC", header: "<fcntl.h>".}: cint

proc decodeUtf8Replace*(data: string): string =
  ## Decodes UTF-8 bytes, replacing invalid sequences with U+FFFD like Python's
  ## `bytes.decode("utf-8", "replace")`.
  result = newStringOfCap(data.len)
  var i = 0
  let n = data.len
  while i < n:
    let b0 = uint8(data[i])
    if b0 < 0x80'u8:
      result.add char(b0)
      inc i
    elif b0 in 0xc2'u8 .. 0xdf'u8:
      if i + 1 < n and (uint8(data[i + 1]) and 0xc0'u8) == 0x80'u8:
        result.add data[i]
        result.add data[i + 1]
        i += 2
      else:
        result.add ReplacementChar
        inc i
    elif b0 in 0xe0'u8 .. 0xef'u8:
      let lo = if b0 == 0xe0'u8: 0xa0'u8 else: 0x80'u8
      let hi = if b0 == 0xed'u8: 0x9f'u8 else: 0xbf'u8
      if i + 1 < n and uint8(data[i + 1]) in lo .. hi:
        if i + 2 < n and (uint8(data[i + 2]) and 0xc0'u8) == 0x80'u8:
          result.add data[i]
          result.add data[i + 1]
          result.add data[i + 2]
          i += 3
        else:
          result.add ReplacementChar
          i += 2
      else:
        result.add ReplacementChar
        inc i
    elif b0 in 0xf0'u8 .. 0xf4'u8:
      let lo = if b0 == 0xf0'u8: 0x90'u8 else: 0x80'u8
      let hi = if b0 == 0xf4'u8: 0x8f'u8 else: 0xbf'u8
      if i + 1 < n and uint8(data[i + 1]) in lo .. hi:
        if i + 2 < n and (uint8(data[i + 2]) and 0xc0'u8) == 0x80'u8:
          if i + 3 < n and (uint8(data[i + 3]) and 0xc0'u8) == 0x80'u8:
            result.add data[i]
            result.add data[i + 1]
            result.add data[i + 2]
            result.add data[i + 3]
            i += 4
          else:
            result.add ReplacementChar
            i += 3
        else:
          result.add ReplacementChar
          i += 2
      else:
        result.add ReplacementChar
        inc i
    else:
      result.add ReplacementChar
      inc i

proc homeDirectory*(): string =
  ## Current user's home directory without a trailing slash (except "/").
  let fromEnv = getEnv("HOME")
  if fromEnv.len > 0:
    result = normalizedPath(fromEnv)
  else:
    result = normalizedPath(getHomeDir())

proc expandHome*(path: string): string =
  ## Expands a leading `~` or `~/` using `HOME`, matching `Path.expanduser()`.
  if path == "~":
    return homeDirectory()
  if path.startsWith("~/"):
    return homeDirectory() / path[2 .. ^1]
  path

proc whichProgram*(name: string, pathEnv: Option[string] = none(string)): string =
  ## Finds an executable named `name` on PATH (like `shutil.which`), or returns "".
  if name.len == 0:
    return ""
  let searchPath =
    if pathEnv.isSome:
      pathEnv.get
    elif existsEnv("PATH"):
      getEnv("PATH")
    else:
      "/bin:/usr/bin"
  if searchPath.len == 0:
    return ""
  for rawDir in searchPath.split(':'):
    let dir = if rawDir.len == 0: "." else: rawDir
    let candidate = dir / name
    if fileExists(candidate) and posix.access(candidate.cstring, X_OK) == 0:
      return candidate
  ""

proc logTail*(path: string): string =
  ## The last few non-empty lines of a log; reads only its end and never fails.
  let fd = posix.open(path.cstring, O_RDONLY or c_O_CLOEXEC)
  if fd < 0:
    return ""
  defer:
    discard posix.close(fd)
  var st: Stat
  if posix.fstat(fd, st) != 0 or S_ISDIR(st.st_mode):
    return ""
  let endPos = posix.lseek(fd, Off(0), SEEK_END)
  if endPos < 0:
    return ""
  let startPos = max(Off(0), endPos - Off(LogTailBytes))
  if posix.lseek(fd, startPos, SEEK_SET) < 0:
    return ""
  var raw = newString(LogTailBytes)
  var total = 0
  while total < LogTailBytes:
    let n = posix.read(fd, addr raw[total], LogTailBytes - total)
    if n < 0:
      if errno == EINTR:
        continue
      return ""
    if n == 0:
      break
    total += n
  raw.setLen(total)
  let decoded = decodeUtf8Replace(raw)
  var kept: seq[string]
  for rawLine in decoded.splitLines:
    let trimmedRight = unicode.strip(rawLine, leading = false, trailing = true)
    if unicode.strip(trimmedRight).len > 0:
      kept.add(trimmedRight)
  if kept.len == 0:
    return ""
  let first = max(0, kept.len - LogTailLines)
  kept[first .. ^1].join("\n")

proc fuseExplanation*(text: string): Option[string] =
  ## Plain advice when the text shows the AppImage could not start for lack of FUSE.
  let lowered = text.toLowerAscii
  for marker in FuseMarkers:
    if marker in lowered:
      return some(FuseHelp)
  none(string)

proc checkAppImage*(path: string) =
  ## Verifies that `path` is a type 2 ELF64 little-endian AppImage for this CPU.
  ## Raises `ValueError` with a user-facing message on mismatch, or `OSError` on I/O error.
  let fd = posix.open(path.cstring, O_RDONLY or c_O_CLOEXEC)
  if fd < 0:
    raiseOSError(osLastError(), path)
  defer:
    discard posix.close(fd)
  var head: array[20, uint8]
  var total = 0
  while total < head.len:
    let n = posix.read(fd, addr head[total], head.len - total)
    if n < 0:
      if errno == EINTR:
        continue
      raiseOSError(osLastError(), path)
    if n == 0:
      break
    total += n
  if total < 20 or
      head[0] != 0x7f'u8 or head[1] != uint8('E') or head[2] != uint8('L') or head[3] != uint8('F') or
      head[4] != 0x02'u8 or head[5] != 0x01'u8 or
      head[8] != uint8('A') or head[9] != uint8('I') or head[10] != 0x02'u8:
    raise newException(ValueError, "The selected file is not a type 2 AppImage.")
  let machine = uint16(head[18]) or (uint16(head[19]) shl 8)
  let expected =
    case architecture()
    of "x86_64": 62'u16
    of "aarch64": 183'u16
    else: 0'u16
  if machine != expected:
    raise newException(ValueError, "This AppImage was built for a different CPU architecture.")

proc readU16Le(buf: openArray[uint8], offset: int): uint16 =
  uint16(buf[offset]) or (uint16(buf[offset + 1]) shl 8)

proc readU32Le(buf: openArray[uint8], offset: int): uint32 =
  uint32(buf[offset]) or (uint32(buf[offset + 1]) shl 8) or
    (uint32(buf[offset + 2]) shl 16) or (uint32(buf[offset + 3]) shl 24)

proc readU64Le(buf: openArray[uint8], offset: int): uint64 =
  uint64(readU32Le(buf, offset)) or (uint64(readU32Le(buf, offset + 4)) shl 32)

proc readExactAt(fd: cint, offset: uint64, count: int): seq[uint8] =
  if count <= 0 or offset > uint64(high(int64)):
    return @[]
  if posix.lseek(fd, Off(offset), SEEK_SET) < 0:
    return @[]
  result = newSeq[uint8](count)
  var got = 0
  while got < count:
    let n = posix.read(fd, addr result[got], count - got)
    if n < 0:
      if errno == EINTR: continue
      return @[]
    if n == 0:
      return @[]
    got += n

proc readUpdateInfo*(path: string): string =
  ## Reads the ELF64 `.upd_info` section from a type 2 AppImage without executing it.
  ## Returns "" when absent, unreadable, or not a valid ELF64 little-endian file.
  const
    ElfHeaderSize = 64
    MaxSectionHeaders = 256
    MaxStrTabBytes = 256 * 1024
    MaxUpdInfoBytes = 4096
  let fd = posix.open(path.cstring, O_RDONLY or c_O_CLOEXEC)
  if fd < 0: return ""
  defer: discard posix.close(fd)

  let ehdr = readExactAt(fd, 0'u64, ElfHeaderSize)
  if ehdr.len < ElfHeaderSize or
      ehdr[0] != 0x7f'u8 or ehdr[1] != uint8('E') or ehdr[2] != uint8('L') or ehdr[3] != uint8('F') or
      ehdr[4] != 0x02'u8 or ehdr[5] != 0x01'u8:
    return ""

  let shoff = readU64Le(ehdr, 40)
  let shentsize = int(readU16Le(ehdr, 58))
  let shnum = int(readU16Le(ehdr, 60))
  let shstrndx = int(readU16Le(ehdr, 62))
  if shoff == 0 or shentsize < 64 or shnum <= 0 or shnum > MaxSectionHeaders or
      shstrndx >= shnum:
    return ""

  let shTableBytes = readExactAt(fd, shoff, shnum * shentsize)
  if shTableBytes.len < shnum * shentsize:
    return ""

  let strSecOff = shstrndx * shentsize
  let strFileOff = readU64Le(shTableBytes, strSecOff + 24)
  let strSize = readU64Le(shTableBytes, strSecOff + 32)
  if strSize == 0 or strSize > uint64(MaxStrTabBytes):
    return ""

  let strTab = readExactAt(fd, strFileOff, int(strSize))
  if strTab.len < int(strSize):
    return ""

  for i in 0 ..< shnum:
    let off = i * shentsize
    let nameOff = int(readU32Le(shTableBytes, off))
    if nameOff >= strTab.len:
      continue
    var secName = ""
    var j = nameOff
    while j < strTab.len and strTab[j] != 0'u8 and secName.len < 32:
      secName.add char(strTab[j])
      inc j
    if secName == ".upd_info":
      let updOff = readU64Le(shTableBytes, off + 24)
      let updSize = min(readU64Le(shTableBytes, off + 32), uint64(MaxUpdInfoBytes))
      if updSize == 0: return ""
      let raw = readExactAt(fd, updOff, int(updSize))
      if raw.len == 0: return ""
      var text = newStringOfCap(raw.len)
      for b in raw:
        if b == 0'u8: break
        text.add char(b)
      return text.strip()
  ""

proc githubRepoFromUpdateInfo*(info: string): Option[string] =
  ## Extracts `owner/repo` from an AppImage `gh-releases-zsync|owner|repo|...` string.
  let parts = info.strip().split('|')
  if parts.len < 3:
    return none(string)
  if parts[0].toLowerAscii() != "gh-releases-zsync":
    return none(string)
  let owner = parts[1].strip()
  let repo = parts[2].strip()
  if owner.len == 0 or repo.len == 0 or owner in [".", ".."] or repo in [".", ".."]:
    return none(string)
  const Allowed = Letters + Digits + {'-', '_', '.'}
  for ch in owner:
    if ch notin Allowed: return none(string)
  for ch in repo:
    if ch notin Allowed: return none(string)
  some(owner & "/" & repo)

proc posixPathParts(path: string): tuple[isAbs: bool, parts: seq[string]] =
  result.isAbs = path.startsWith("/")
  for part in path.split('/'):
    if part.len == 0 or part == ".":
      continue
    result.parts.add(part)

proc isRelativeTo(path, base: string): bool =
  ## Lexical check matching Python's `PurePosixPath(path).is_relative_to(PurePosixPath(base))`.
  let (pathAbs, pathParts) = posixPathParts(path)
  let (baseAbs, baseParts) = posixPathParts(base)
  if pathAbs != baseAbs or pathParts.len < baseParts.len:
    return false
  for i in 0 ..< baseParts.len:
    if pathParts[i] != baseParts[i]:
      return false
  true

proc cleanEnvironment*(source: StringTableRef): StringTableRef =
  ## Copies `source` without what a running AppImage sets for itself, adding `NoIntegration`.
  result = newStringTable(modeCaseSensitive)
  for k, v in source.pairs:
    result[k] = v
  let appdir = result.getOrDefault("APPDIR")
  if appdir.len > 0:
    for name in SslCertEnvVars:
      let value = result.getOrDefault(name)
      if value.len > 0 and isRelativeTo(value, appdir):
        result.del(name)
  for name in BundledEnvVars:
    result.del(name)
  for (k, v) in NoIntegration:
    result[k] = v

proc cleanEnvironment*(): StringTableRef =
  ## This process's environment without what a running AppImage sets for itself.
  ## Another AppImage started with it must not inherit our mount's libraries or certificates.
  let env = newStringTable(modeCaseSensitive)
  for k, v in envPairs():
    env[k] = v
  cleanEnvironment(env)

proc freeSpace*(path: string): int64 =
  ## Available bytes for a non-privileged user on the filesystem containing `path`.
  var st: Statvfs
  if posix.statvfs(path.cstring, st) != 0:
    raiseOSError(osLastError(), path)
  let blockSize = if st.f_frsize != 0: uint64(st.f_frsize) else: uint64(st.f_bsize)
  let avail = uint64(st.f_bavail)
  if blockSize > 0 and avail > uint64(high(int64)) div blockSize:
    return high(int64)
  int64(avail * blockSize)

proc hasFreeSpace*(path: string, neededBytes: int64, margin = FreeSpaceMargin): bool =
  ## Whether `path`'s drive has at least `neededBytes + margin` free bytes.
  let free = freeSpace(path)
  let need = max(0'i64, neededBytes)
  let pad = max(0'i64, margin)
  free >= pad and (free - pad) >= need

proc checkFreeSpace*(
    path: string,
    neededBytes: int64,
    margin = FreeSpaceMargin,
    message = "There is not enough free disk space for this download.",
) =
  ## Raises `ValueError` when `path` lacks `neededBytes + margin` free bytes.
  if not hasFreeSpace(path, neededBytes, margin):
    raise newException(ValueError, message)

proc driveFreeSpace*(folder: string): Option[int64] =
  ## Free bytes on `folder`'s drive, walking up to the nearest existing parent.
  var current = normalizedPath(absolutePath(folder))
  try:
    current = expandFilename(current)
  except OSError:
    discard
  while true:
    if dirExists(current) or fileExists(current):
      try:
        return some(freeSpace(current))
      except OSError:
        discard
    let parent = parentDir(current)
    if parent.len == 0 or parent == current:
      return none(int64)
    current = parent

proc appimagesRegistered*(binfmtDir = BinfmtDir): Option[bool] =
  ## Whether the kernel hands AppImages to a runner; none when that cannot be read.
  var statusText: string
  try:
    statusText = readFile(binfmtDir / "status")
  except IOError, OSError:
    return none(bool)
  if statusText.strip() != "enabled":
    return some(false)
  var entries: seq[string]
  try:
    for _, entryPath in walkDir(binfmtDir):
      entries.add(entryPath)
  except OSError:
    return none(bool)
  for entryPath in entries:
    let name = extractFilename(entryPath)
    if name == "register" or name == "status":
      continue
    var content: string
    try:
      content = readFile(entryPath)
    except IOError, OSError:
      continue
    let lines = content.splitLines
    # Type 2 AppImages are recognised by the bytes "AI\x02" (hex 414902).
    if lines.len > 0 and lines[0] == "enabled":
      for line in lines:
        if line.startsWith("magic ") and "414902" in line:
          return some(true)
  some(false)

proc appimagelauncherFolder*(binfmtDir = BinfmtDir): Option[string] =
  ## AppImageLauncher's applications folder when it is installed, else none.
  ##
  ## It is installed if its programs are on PATH or its binfmt handler is registered.
  ## The folder is `destination` in its settings file, `~/Applications` by default.
  var found =
    whichProgram("AppImageLauncher").len > 0 or
    whichProgram("appimagelauncherd").len > 0
  if not found:
    try:
      for _, entryPath in walkDir(binfmtDir):
        try:
          let text = readFile(entryPath)
          if validateUtf8(text) == -1 and "appimagelauncher" in text.toLowerAscii:
            found = true
            break
        except IOError, OSError:
          discard
    except OSError:
      discard
  if not found:
    return none(string)
  let home = homeDirectory()
  let xdgConfig = getEnv("XDG_CONFIG_HOME")
  let configBase = if xdgConfig.len > 0: xdgConfig else: home / ".config"
  let configPath = configBase / "appimagelauncher.cfg"
  try:
    let text = readFile(configPath)
    if validateUtf8(text) == -1:
      for line in text.splitLines:
        let eq = line.find('=')
        if eq >= 0:
          let key = line[0 ..< eq].strip()
          let value = line[eq + 1 .. ^1].strip()
          if key == "destination" and value.len > 0:
            return some(expandHome(value))
  except IOError, OSError:
    discard
  some(home / "Applications")

proc nixosCannotStart*(nixosMarker = NixosMarker, binfmtDir = BinfmtDir): bool =
  ## NixOS stops generic Linux programs, which AppImages carry, unless they run
  ## through its AppImage support (binfmt) or nix-ld.
  if not (fileExists(nixosMarker) or dirExists(nixosMarker)):
    return false
  if getEnv("NIX_LD").len > 0:
    return false
  let registered = appimagesRegistered(binfmtDir)
  registered.isSome and not registered.get
