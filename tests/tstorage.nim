import std/[json, os, unittest]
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
