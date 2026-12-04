## Atomic writes for installation records and disposable release metadata.
##
## A write goes to a hidden temporary file in the same folder (mode 0600, like
## Python's mkstemp), is flushed and fsynced, then renamed over the target, so a
## reader sees either the old file or the new one, never a partial one.

import std/[json, os, posix]

let
  O_DIRECTORY {.importc: "O_DIRECTORY", header: "<fcntl.h>".}: cint
  LOCK_EX* {.importc: "LOCK_EX", header: "<sys/file.h>".}: cint
  LOCK_NB* {.importc: "LOCK_NB", header: "<sys/file.h>".}: cint
  LOCK_UN* {.importc: "LOCK_UN", header: "<sys/file.h>".}: cint

type
  FileStamp* = object
    ok*: bool
    mtimeSec*, mtimeNsec*, size*: int64
    inode*: uint64

proc flock*(fd: cint, operation: cint): cint {.importc: "flock", header: "<sys/file.h>".}

when defined(appgliderTesting):
  var testCloseHook*: proc (fd: cint) {.gcsafe.}

proc closeFd(fd: cint): cint {.inline.} =
  when defined(appgliderTesting):
    {.cast(gcsafe).}:
      if testCloseHook != nil:
        testCloseHook(fd)
  posix.close(fd)

proc fileStamp*(path: string): FileStamp =
  ## Stat snapshot (`mtime` s+ns, size, inode) for cache invalidation.
  var info: Stat
  if stat(path.cstring, info) != 0: return
  FileStamp(ok: true, mtimeSec: int64(info.st_mtim.tv_sec),
            mtimeNsec: int64(info.st_mtim.tv_nsec), size: int64(info.st_size),
            inode: uint64(info.st_ino))

proc atomicBytes*(path: string, data: string) =
  ## Writes `data` to `path` atomically, creating the parent folder.
  let dir = parentDir(path)
  createDir(dir)
  var tmpl = dir / ("." & extractFilename(path) & "-XXXXXX")
  var fd = mkstemp(tmpl.cstring)
  if fd < 0:
    raiseOSError(osLastError(), path)
  let stage = tmpl
  var renamed = false
  try:
    var off = 0
    while off < data.len:
      let n = posix.write(fd, unsafeAddr data[off], data.len - off)
      if n < 0:
        if errno == EINTR: continue
        raiseOSError(osLastError(), path)
      off += n
    if fsync(fd) != 0:
      raiseOSError(osLastError(), path)
    discard closeFd(fd)
    fd = -1
    moveFile(stage, path)
    renamed = true
    let syncDir = if dir.len > 0: dir else: "."
    let dirFd = posix.open(syncDir.cstring, O_RDONLY or O_DIRECTORY or O_CLOEXEC)
    if dirFd >= 0:
      discard fsync(dirFd)
      discard closeFd(dirFd)
  finally:
    if fd >= 0:
      discard closeFd(fd)
    if not renamed:
      discard tryRemoveFile(stage)

proc atomicJson*(path: string, data: JsonNode) =
  ## Writes `data` as indented JSON (2 spaces), like Python's json.dumps(indent=2).
  atomicBytes(path, pretty(data, 2))
