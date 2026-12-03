## Unit tests for `src/appglider/core/paths.nim` (`resolvePath`).
## Reference expectations match Python 3's `pathlib.Path.resolve()`.

import std/[os, osproc, strutils, unittest]
import appglider/core/paths
import ./helpers

suite "resolvePath":
  test "resolves existing symlinks, symlinked ancestor + missing tail, relative paths and root":
    withTempRoot(root):
      let real = root / "real"
      let sub = real / "sub"
      createDir(sub)
      let realBase = expandFilename(root)
      let realDir = realBase / "real"
      let realSub = realDir / "sub"

      let targetFile = sub / "file.txt"
      writeFile(targetFile, "hi")

      let linkDir = root / "link_dir"
      createSymlink(sub, linkDir)
      let linkFile = root / "link_file"
      createSymlink(targetFile, linkFile)
      let relLink = root / "rel_link"
      createSymlink("real" / "sub", relLink)

      check resolvePath(linkDir) == realSub
      check resolvePath(linkFile) == realSub / "file.txt"
      check resolvePath(relLink) == realSub
      check resolvePath(linkDir / "a" / "b" / "c") == realSub / "a" / "b" / "c"
      check resolvePath("/") == "/"

      let oldCwd = getCurrentDir()
      setCurrentDir(root)
      try:
        check resolvePath(".") == realBase
        check resolvePath("link_dir" / "file.txt") == realSub / "file.txt"
        check resolvePath("link_dir" / "missing" / "tail") == realSub / "missing" / "tail"
      finally:
        setCurrentDir(oldCwd)

  test "follows dangling symlinks like Python Path.resolve()":
    withTempRoot(root):
      let realBase = expandFilename(root)
      let real = root / "real"
      createDir(real)
      let realDir = realBase / "real"

      let dangling = root / "dangling"
      createSymlink(root / "nonexistent_target", dangling)
      let danglingNested = root / "dangling_nested"
      createSymlink(real / "missing_target" / "deep", danglingNested)
      let danglingRel = real / "dangling_rel"
      createSymlink("../missing_from_real/leaf", danglingRel)

      check resolvePath(dangling) == realBase / "nonexistent_target"
      check resolvePath(dangling / "child") == realBase / "nonexistent_target" / "child"
      check resolvePath(danglingNested) == realDir / "missing_target" / "deep"
      check resolvePath(danglingRel) == realBase / "missing_from_real" / "leaf"
      check resolvePath(danglingRel & "/../other") == realBase / "missing_from_real" / "other"

  test "resolves symlinks before applying '..' like Python Path.resolve()":
    withTempRoot(root):
      let realBase = expandFilename(root)
      let real = root / "real"
      let sub = real / "sub"
      createDir(sub)
      let realDir = realBase / "real"
      writeFile(real / "sibling.txt", "sib")

      let linkDir = root / "link_dir"
      createSymlink(sub, linkDir)
      let upLink = sub / "up_link"
      createSymlink("../sibling.txt", upLink)

      check resolvePath(linkDir & "/..") == realDir
      check resolvePath(linkDir & "/../sibling.txt") == realDir / "sibling.txt"
      check resolvePath(linkDir & "/../missing_sib") == realDir / "missing_sib"
      check resolvePath(linkDir & "/../..") == realBase
      check resolvePath(upLink) == realDir / "sibling.txt"

      let oldCwd = getCurrentDir()
      setCurrentDir(root)
      try:
        check resolvePath("link_dir/..") == realDir
        check resolvePath("link_dir/../sibling.txt") == realDir / "sibling.txt"
      finally:
        setCurrentDir(oldCwd)

  test "handles symlink loops and caps symlink hops":
    withTempRoot(root):
      let realBase = expandFilename(root)
      let selfLoop = root / "self"
      createSymlink(selfLoop, selfLoop)
      let cycleA = root / "cycle_a"
      let cycleB = root / "cycle_b"
      createSymlink(cycleB, cycleA)
      createSymlink(cycleA, cycleB)

      check resolvePath(selfLoop) == realBase / "self"
      check resolvePath(selfLoop & "/child") == realBase / "self" / "child"
      check resolvePath(selfLoop & "/..") == realBase
      check resolvePath(cycleA) == realBase / "cycle_a"
      check resolvePath(cycleB) == realBase / "cycle_b"

      createDir(root / "target")
      createSymlink("target", root / "hop0")
      for i in 1 .. 42:
        createSymlink("hop" & $(i - 1), root / ("hop" & $i))
      check resolvePath(root / "hop10") == realBase / "target"
      # 43 symlinks exceeds the 40-hop cap and stops cleanly instead of looping.
      check resolvePath(root / "hop42") == realBase / "hop2"

  test "matches Python pathlib.Path.resolve() across mixed tree":
    withTempRoot(root):
      let realBase = expandFilename(root)
      let real = root / "real"
      let sub = real / "sub"
      createDir(sub)
      writeFile(real / "sib.txt", "x")
      createSymlink(sub, root / "link_dir")
      createSymlink(root / "missing_dir", root / "dangling")
      createSymlink("../sib.txt", sub / "up")
      createSymlink(root / "loop", root / "loop")

      # Python 3.10's Path.resolve() raises RuntimeError on symlink loops, whereas
      # Python 3.11+ (matching non-strict os.path.realpath()) returns the loop path.
      # Check the loop cases directly so results do not depend on host Python.
      check resolvePath(root & "/loop") == realBase / "loop"
      check resolvePath(root & "/loop/child") == realBase / "loop" / "child"
      check resolvePath(root & "/loop/..") == realBase

      let py = findExe("python3")
      if py.len == 0:
        echo "  [SKIP] python3 not found; skipping Python Path.resolve() cross-check"
        skip()
      else:
        let probes = [
          root & "/link_dir/..",
          root & "/link_dir/../sib.txt",
          root & "/link_dir/../missing/tail",
          root & "/dangling/child/../other",
          root & "/link_dir/up",
        ]
        for p in probes:
          let (outp, code) = execCmdEx(
            py & " -c " & quoteShell("import pathlib,sys;print(pathlib.Path(sys.argv[1]).resolve())") &
            " " & quoteShell(p))
          check code == 0
          check resolvePath(p) == outp.strip()
