import std/[json, os, posix, unittest]
import appglider/core/storage
import ./helpers

suite "storage":
  test "atomic write creates the folder, replaces the file and leaves no temporary files":
    withTempRoot root:
      let target = root / "sub" / "library.json"
      atomicJson(target, %*{"a": 1})
      atomicJson(target, %*{"a": 2})
      check parseJson(readFile(target))["a"].getInt == 2
      var names: seq[string]
      for kind, p in walkDir(root / "sub"): names.add extractFilename(p)
      check names == @["library.json"]

  test "new files are private (0600)":
    withTempRoot root:
      let target = root / "x.json"
      atomicBytes(target, "{}")
      check getFilePermissions(target) == {fpUserRead, fpUserWrite}

  test "failed rename raises, leaves no temp file, and keeps fd reusable":
    withTempRoot root:
      let target = root / "existing"
      createDir(target)
      writeFile(target / "keep", "x")
      let probe = posix.open("/dev/null", O_RDONLY)
      doAssert probe >= 0
      discard posix.close(probe)
      expect(OSError):
        atomicBytes(target, "hello")
      var names: seq[string]
      for kind, p in walkDir(root): names.add extractFilename(p)
      check names == @["existing"]
      let reopened = posix.open("/dev/null", O_RDONLY)
      check reopened == probe
      check fcntl(reopened, F_GETFD) >= 0
      discard posix.close(reopened)
