## Tests for install/place: safe copying, squashfs offset inspection, fake unsquashfs
## extraction, symlink escape protection, fallback notes, and file-name helpers.
##
## Python test coverage map:
##
## From tests/test_file_flow.py:
## - CancelCopyTests.test_a_cancelled_copy_leaves_no_stage_and_raises_cancelled: ported
## - CancelCopyTests.test_an_uncancelled_copy_is_complete_and_executable: ported
## - LegacyFolderTests.test_a_folder_with_two_plus_signs_is_still_owned_but_new_ones_are_not_made:
##   deferred to tlibrary
## - CancelCopyTests.test_add_and_replace_stop_when_cancelled_and_clean_up: deferred to tlibrary
## - IdentifyAfterAddTests (3 cases): deferred to tlibrary
## - NoteTests (4 cases): GUI (note wording itself is asserted below)
## - SelfUpdateFailureTests (1 case): GUI
##
## From tests/test_manual_apps.py:
## - AddFileTests.test_version_helpers: ported
## - AddFileTests.test_identity_is_read_from_inside_the_appimage: covered via fake unsquashfs
##   here (and via desktopentry.readIdentity in tdesktopentry.nim)
## - AddFileTests.test_identity_follows_a_linked_desktop_file: covered via fake unsquashfs
##   here (and via desktopentry.readIdentity in tdesktopentry.nim)
## - IdAndStorageTests (4 cases): deferred to tlibrary
## - AddFileTests (remaining 5 cases): deferred to tlibrary
## - ReplaceTests (5 cases): deferred to tlibrary
## - StatusTests (1 case): GUI
## - ManualGuiTests (13 cases): GUI
##
## Direct place.py cases also ported from tests/test_install_fixes.py and tests/test_move_self.py:
## - DescribeTests (3 cases) and StageNameTests.test_a_longest_valid_name_can_be_placed
## - PlaceTests (all 8 cases)

import std/[algorithm, monotimes, options, os, posix, strutils, times, unittest]
import appglider/core/[cancel, catalog]
import appglider/github/versions
import appglider/install/place
import ./helpers

const
  SampleName = "AppGlider-0.9.7-x86_64.AppImage"
  PngMagic = "\x89PNG\r\n\x1a\n"
  TinyPng =
    "\x89\x50\x4e\x47\x0d\x0a\x1a\x0a\x00\x00\x00\x0d\x49\x48\x44\x52" &
    "\x00\x00\x00\x01\x00\x00\x00\x01\x08\x06\x00\x00\x00\x1f\x15\xc4" &
    "\x89\x00\x00\x00\x0d\x49\x44\x41\x54\x78\x9c\x63\xb0\xdc\x7c\xfd" &
    "\x3f\x00\x05\xaf\x02\xc3\xa0\xfd\x96\xfa\x00\x00\x00\x00\x49\x45" &
    "\x4e\x44\xae\x42\x60\x82"
  TinySvg =
    """<svg xmlns="http://www.w3.org/2000/svg" width="64" height="64">""" &
    """<path d="M0 0H64V64H0Z" fill="#39b3d7"/></svg>"""

proc putLeUint16(buf: var string, offset: int, value: uint16) =
  buf[offset] = char(value and 0xff'u16)
  buf[offset + 1] = char((value shr 8) and 0xff'u16)

proc putLeUint64(buf: var string, offset: int, value: uint64) =
  for i in 0 ..< 8:
    buf[offset + i] = char((value shr (i * 8)) and 0xff'u64)

proc appimageBytes(extra = "one", machineOverride = none(uint16)): string =
  var header = newString(20)
  header[0] = '\x7f'
  header[1] = 'E'
  header[2] = 'L'
  header[3] = 'F'
  header[4] = '\x02'
  header[5] = '\x01'
  header[8] = 'A'
  header[9] = 'I'
  header[10] = '\x02'
  let machine =
    if machineOverride.isSome:
      machineOverride.get
    elif architecture() == "x86_64":
      62'u16
    else:
      183'u16
  putLeUint16(header, 18, machine)
  header & extra

proc elfWithSquashfs(
    shoff = 100'u64,
    entry = 64'u16,
    count = 2'u16,
    extra = "",
    magic = "hsqs",
): string =
  ## Builds a type 2 ELF64 AppImage with section headers ending at `shoff + entry * count`.
  var header = appimageBytes("")
  header.setLen(64)
  putLeUint64(header, 0x28, shoff)
  putLeUint16(header, 0x3A, entry)
  putLeUint16(header, 0x3C, count)
  let offset = int(shoff + uint64(entry) * uint64(count))
  if offset > header.len:
    header.setLen(offset)
  header & magic & extra

proc listDirNames(dir: string): seq[string] =
  for _, name in walkDir(dir, relative = true):
    result.add(name)
  result.sort()

proc fileMode(path: string): uint32 =
  var st: Stat
  doAssert posix.lstat(path.cstring, st) == 0
  uint32(st.st_mode) and 0o777'u32

proc writeFakeUnsquashfs(binDir, body: string): string =
  createDir(binDir)
  result = binDir / "unsquashfs"
  writeFile(result, "#!/bin/sh\n" & body)
  doAssert posix.chmod(result.cstring, Mode(0o755)) == 0

suite "placeAppImage":
  test "copies to the folder executable and keeps the source":
    withTempRoot root:
      let downloads = root / "Downloads"
      let folder = root / "Apps"
      createDir(downloads)
      let source = downloads / SampleName
      writeFile(source, appimageBytes("me"))

      let placed = placeAppImage(source, folder)
      check placed == folder / SampleName
      check readFile(placed) == readFile(source)
      check fileMode(placed) == 0o755'u32
      check fileExists(source)
      check listDirNames(folder) == @[SampleName]

  test "an uncancelled copy is complete and executable":
    withTempRoot root:
      let downloads = root / "Downloads"
      createDir(downloads)
      let source = downloads / "Ok-1.0.AppImage"
      writeFile(source, appimageBytes("payload"))
      let token = newCancelToken()
      defer: token.free()

      let placed = placeAppImage(source, root / "dest", token)
      check readFile(placed) == readFile(source)
      check posix.access(placed.cstring, X_OK) == 0

  test "an existing target is refused and left alone":
    withTempRoot root:
      let downloads = root / "Downloads"
      let folder = root / "Apps"
      createDir(downloads)
      createDir(folder)
      let source = downloads / SampleName
      writeFile(source, appimageBytes("me"))
      writeFile(folder / SampleName, "other")

      try:
        discard placeAppImage(source, folder)
        fail()
      except ValueError as err:
        check err.msg == SampleName & " already exists in " & folder & "."
      check readFile(folder / SampleName) == "other"
      check listDirNames(folder) == @[SampleName]

  test "replace takes the place of an older AppImage of the same name":
    withTempRoot root:
      let downloads = root / "Downloads"
      let folder = root / "Apps"
      createDir(downloads)
      createDir(folder)
      let source = downloads / SampleName
      writeFile(source, appimageBytes("newer"))
      writeFile(folder / SampleName, appimageBytes("older"))

      let placed = placeAppImage(source, folder, replace = true)
      check readFile(placed) == readFile(source)
      check listDirNames(folder) == @[SampleName]

  test "replace still keeps a file that is not an AppImage":
    withTempRoot root:
      let downloads = root / "Downloads"
      let folder = root / "Apps"
      createDir(downloads)
      createDir(folder)
      let source = downloads / SampleName
      writeFile(source, appimageBytes("me"))
      writeFile(folder / SampleName, "other")

      try:
        discard placeAppImage(source, folder, replace = true)
        fail()
      except ValueError as err:
        check err.msg == SampleName & " already exists in " & folder & "."
      check readFile(folder / SampleName) == "other"

      # A symlink (even broken) or directory at target is also kept under replace = true.
      removeFile(folder / SampleName)
      createSymlink(root / "nowhere.AppImage", folder / SampleName)
      expect ValueError:
        discard placeAppImage(source, folder, replace = true)
      check symlinkExists(folder / SampleName)

      removeFile(folder / SampleName)
      createDir(folder / SampleName)
      expect ValueError:
        discard placeAppImage(source, folder, replace = true)
      check dirExists(folder / SampleName)

  test "a cancelled replace keeps the older AppImage and leaves no stage":
    withTempRoot root:
      let downloads = root / "Downloads"
      let folder = root / "Apps"
      createDir(downloads)
      createDir(folder)
      let older = appimageBytes("older")
      writeFile(folder / SampleName, older)
      let source = downloads / SampleName
      writeFile(source, appimageBytes("newer"))

      let token = newCancelToken()
      defer: token.free()
      token.cancel()

      expect Cancelled:
        discard placeAppImage(source, folder, token, replace = true)
      check readFile(folder / SampleName) == older
      check listDirNames(folder) == @[SampleName]

  test "the same file is not copied onto itself":
    withTempRoot root:
      let downloads = root / "Downloads"
      createDir(downloads)
      let source = downloads / SampleName
      writeFile(source, appimageBytes("me"))

      check placeAppImage(source, downloads) == source
      check listDirNames(downloads) == @[SampleName]

  test "symlinks and non-files are refused":
    withTempRoot root:
      let downloads = root / "Downloads"
      let folder = root / "Apps"
      createDir(downloads)
      let source = downloads / SampleName
      writeFile(source, appimageBytes("me"))
      let link = root / "link.AppImage"
      createSymlink(source, link)

      for bad in [link, root, root / "missing.AppImage"]:
        try:
          discard placeAppImage(bad, folder)
          fail()
        except ValueError as err:
          check "not a plain file" in err.msg

  test "a failed check leaves nothing behind":
    withTempRoot root:
      let downloads = root / "Downloads"
      let folder = root / "Apps"
      createDir(downloads)
      let source = downloads / SampleName
      writeFile(source, "not an appimage")

      expect ValueError:
        discard placeAppImage(source, folder)
      check listDirNames(folder).len == 0

  test "too little space is refused":
    withTempRoot root:
      let downloads = root / "Downloads"
      let folder = root / "Apps"
      createDir(downloads)
      let source = downloads / SampleName
      writeFile(source, appimageBytes("me"))

      testFreeSpaceMargin = 1'i64 shl 60
      defer: resetPlaceTestHooks()
      try:
        discard placeAppImage(source, folder)
        fail()
      except ValueError as err:
        check err.msg == "There is not enough free disk space in " & folder & "."
      check listDirNames(folder).len == 0

  test "a cancelled copy leaves no stage and raises Cancelled":
    withTempRoot root:
      let downloads = root / "Downloads"
      let folder = root / "dest"
      createDir(downloads)
      let source = downloads / "Big-1.0.AppImage"
      writeFile(source, appimageBytes("one") & repeat('\0', 3 * CopyChunk))

      let token = newCancelToken()
      defer:
        token.free()
        resetPlaceTestHooks()
      var calls = 0
      testOnCancelCheck = proc (t: CancelToken) =
        inc calls
        if calls == 2:
          t.cancel()
        checkCancel(t)

      expect Cancelled:
        discard placeAppImage(source, folder, token)
      check calls == 2
      check listDirNames(folder).len == 0

  test "a longest valid name can be placed":
    withTempRoot root:
      let downloads = root / "Downloads"
      let folder = root / "dest"
      createDir(downloads)
      let longName = repeat('a', 255 - ".AppImage".len) & ".AppImage"
      check validFileName(longName)
      let source = downloads / longName
      writeFile(source, appimageBytes("one"))

      let placed = placeAppImage(source, folder)
      check fileExists(placed)
      check listDirNames(folder) == @[longName]

  test "replaceable accepts only plain valid AppImages":
    withTempRoot root:
      let good = root / "good.AppImage"
      writeFile(good, appimageBytes("ok"))
      let bad = root / "bad.AppImage"
      writeFile(bad, "plain text")
      let link = root / "link.AppImage"
      createSymlink(good, link)

      check replaceable(good)
      check not replaceable(bad)
      check not replaceable(link)
      check not replaceable(root)
      check not replaceable(root / "missing.AppImage")

suite "name and version helpers":
  test "versionFromName and nameFromFile match Python":
    const cases = [
      ("App_v2.3.4_amd64.AppImage", "App", "2.3.4"),
      ("App.AppImage", "App", ""),
      ("Cool-App-1.2.0-x86_64.AppImage", "Cool App", "1.2.0"),
      ("plain.AppImage", "plain", ""),
      ("Tool_Linux_arm64.APPIMAGE", "Tool", ""),
      ("x86_64-Tool.AppImage", "x86_64-Tool", ""),
      ("-Leading.AppImage", "-Leading", ""),
      ("Sketchpad-V1.2.3-x86_64.appimage", "Sketchpad", "1.2.3"),
      ("My_App--2.0.0-beta.1_linux-x64.AppImage", "My App", "2.0.0-beta.1"),
      ("v1.2.3.AppImage", "v1.2.3", "1.2.3"),
      ("kiln-launcher_0.2.0-dev.33.26_amd64.AppImage", "kiln launcher", "0.2.0-dev.33.26"),
      ("DBX_1.2.3-beta.20261102.1_amd64.AppImage", "DBX", "1.2.3-beta.20261102.1"),
      ("App-1.2.0-RC1-x86_64.AppImage", "App", "1.2.0-RC1"),
      ("App-1.2.0-nightly.AppImage", "App", "1.2.0-nightly"),
      ("Vendor-1.3.0-beta.1+build.4-x64.AppImage", "Vendor", "1.3.0-beta.1+build.4"),
      ("App-1.2.0.glibc2.34-x86_64.AppImage", "App", "1.2.0"),
      # The build's name, not part of the version.
      ("One-1.2.0-ubuntu24.AppImage", "One", "1.2.0"),
      ("One-1.2.0-ubuntu24.04.AppImage", "One", "1.2.0"),
      ("App-1.2.0-devtools.AppImage", "App", "1.2.0"),
      ("App-1.2.0-linux-x86_64.AppImage", "App", "1.2.0"),
      ("App-1.2.0-1-x86_64.AppImage", "App", "1.2.0"),
      ("BambuStudio_ubuntu24.04-v02.08.02.61-20260820225108.AppImage",
       "BambuStudio ubuntu24.04", "02.08.02.61"),
      ("foo.bar-1.0.AppImage", "foo.bar", "1.0"),
      ("A_B C-x86-1.2.AppImage", "A B C", "1.2"),
      ("App-1.2.3.4-aarch64.AppImage", "App", "1.2.3.4"),
      ("AppImage.AppImage", "AppImage", ""),
      ("no-extension-1.2.3", "no extension", "1.2.3"),
      ("---.AppImage", "---", ""),
      ("App-v1-2.3.AppImage", "App v1", "2.3"),
      ("App-1.2+build.3-x86_64.AppImage", "App", "1.2+build.3"),
      ("App-1.2.AppImage.bak", "App 1.2.AppImage.bak", ""),
      ("Foo_bar_AppImage_1.0.AppImage", "Foo bar", "1.0"),
    ]
    for (fileName, wantName, wantVersion) in cases:
      check nameFromFile(fileName) == wantName
      check versionFromName(fileName) == wantVersion

  test "a version cut short by an older AppGlider is completed from the file name":
    check fullVersion("0.2.0", "kiln_0.2.0-dev.33.26_amd64.AppImage") == "0.2.0-dev.33.26"
    check fullVersion("0.2.0", "kiln_0.3.0-dev.1_amd64.AppImage") == "0.2.0"
    check fullVersion("0.2.0", "One-0.2.0-ubuntu24.AppImage") == "0.2.0"
    check fullVersion("0.2.0-dev.1", "kiln_0.2.0-dev.12.AppImage") == "0.2.0-dev.1"
    check fullVersion("", "kiln_0.2.0-dev.33.26_amd64.AppImage") == ""

  test "fallback notes mention reading details once added":
    check "once the file is added" in NoReaderNote
    check "squashfs-tools" in NoReaderNote
    check "once the file is added" in UnreadableNote

suite "squashfsOffset":
  test "computes section header end and checks hsqs magic":
    withTempRoot root:
      let image = root / "a.AppImage"
      writeFile(image, elfWithSquashfs(shoff = 100'u64, entry = 64'u16, count = 2'u16))
      check squashfsOffset(image) == some(228'i64)

      let larger = root / "b.AppImage"
      writeFile(larger, elfWithSquashfs(shoff = 1024'u64, entry = 64'u16, count = 5'u16))
      check squashfsOffset(larger) == some(1344'i64)

  test "rejects invalid ELF headers, missing magic, overflow and non-files":
    withTempRoot root:
      let path = root / "bad.AppImage"

      writeFile(path, "too short")
      check squashfsOffset(path).isNone

      writeFile(path, elfWithSquashfs(magic = "NOPE"))
      check squashfsOffset(path).isNone

      var elf32 = elfWithSquashfs()
      elf32[4] = '\x01'
      writeFile(path, elf32)
      check squashfsOffset(path).isNone

      var pastEof = appimageBytes("")
      pastEof.setLen(64)
      putLeUint64(pastEof, 0x28, 99999'u64)
      putLeUint16(pastEof, 0x3A, 64'u16)
      putLeUint16(pastEof, 0x3C, 2'u16)
      writeFile(path, pastEof)
      check squashfsOffset(path).isNone

      var overflow = appimageBytes("")
      overflow.setLen(64)
      putLeUint64(overflow, 0x28, high(uint64))
      putLeUint16(overflow, 0x3A, 64'u16)
      putLeUint16(overflow, 0x3C, 2'u16)
      writeFile(path, overflow)
      check squashfsOffset(path).isNone

      check squashfsOffset(root / "missing.AppImage").isNone
      check squashfsOffset(root).isNone

suite "describeAppImage and unsquashfs":
  test "a cancelled token stops a slow unsquashfs":
    withTempRoot root:
      let fakeBin = root / "bin"
      let image = root / "Slow-1.0.0.AppImage"
      writeFile(image, elfWithSquashfs())
      let tool = writeFakeUnsquashfs(fakeBin, ": > \"$0.started\"\nsleep 30\n")
      let currentPath = getEnv("PATH")
      withEnv([("PATH", some(fakeBin & ":" & currentPath))]):
        let token = newCancelToken()
        defer: token.free()
        let started = getMonoTime()
        var canceller: Thread[(CancelToken, string)]
        createThread(canceller, cancelOnceStarted, (token, tool & ".started"))
        expect Cancelled:
          discard describeAppImage(image, token)
        joinThread(canceller)
        check fileExists(tool & ".started")
        check getMonoTime() - started < initDuration(seconds = 5)

        # Already cancelled: the tool is not started at all.
        removeFile(tool & ".started")
        expect Cancelled:
          discard describeAppImage(image, token)
        check not fileExists(tool & ".started")

  test "a picked file is read without running or changing it":
    withTempRoot root:
      let downloads = root / "Downloads"
      let fakeBin = root / "bin"
      let pngFile = root / "icon.png"
      createDir(downloads)
      writeFile(pngFile, TinyPng)

      let image = downloads / "Fancy-3.4.5-x86_64.AppImage"
      writeFile(image, elfWithSquashfs())
      doAssert posix.chmod(image.cstring, Mode(0o644)) == 0
      check squashfsOffset(image) == some(228'i64)

      let tool = writeFakeUnsquashfs(
        fakeBin,
        "echo \"$@\" >> \"$0.log\"\n" &
        "case \" $* \" in\n" &
        "*\" -l \"*) printf 'squashfs-root\\nsquashfs-root/fancy.desktop\\nsquashfs-root/fancy.png\\n';;\n" &
        "*)\n" &
        "  prev=; for last; do [ \"$prev\" = -d ] && dest=$last; prev=$last; done\n" &
        "  mkdir -p \"$dest\"\n" &
        "  case \"$last\" in\n" &
        "  fancy.desktop) printf '[Desktop Entry]\\nName=Fancy\\nIcon=fancy\\nX-AppImage-Version=3.4.5\\n' > \"$dest/fancy.desktop\";;\n" &
        "  fancy.png) cp '" & pngFile & "' \"$dest/fancy.png\";;\n" &
        "  esac;;\n" &
        "esac\n",
      )

      let before = listDirNames(downloads)
      let currentPath = getEnv("PATH")
      withEnv([("PATH", some(fakeBin & ":" & currentPath))]):
        let info = describeAppImage(image)
        check info.name == "Fancy"
        check info.version == "3.4.5"
        check info.size == getFileSize(image)
        check info.icon.isSome
        check info.icon.get.startsWith(PngMagic)
        check info.note == ""

      check fileMode(image) == 0o644'u32
      check listDirNames(downloads) == before
      let log = readFile(tool & ".log")
      check "-o 228" in log
      check "--appimage-extract" notin log

  test "svg icon is normalised and invalid icon bytes are dropped":
    withTempRoot root:
      let downloads = root / "Downloads"
      let fakeBin = root / "bin"
      let svgFile = root / "icon.svg"
      createDir(downloads)
      writeFile(svgFile, TinySvg)

      let image = downloads / "Vector-2.0.0-x86_64.AppImage"
      writeFile(image, elfWithSquashfs())

      discard writeFakeUnsquashfs(
        fakeBin,
        "case \" $* \" in\n" &
        "*\" -l \"*) printf 'squashfs-root/vec.desktop\\n';;\n" &
        "*)\n" &
        "  prev=; for last; do [ \"$prev\" = -d ] && dest=$last; prev=$last; done\n" &
        "  mkdir -p \"$dest\"\n" &
        "  case \"$last\" in\n" &
        "  vec.desktop) printf '[Desktop Entry]\\nName=Vector\\nIcon=vec\\n' > \"$dest/vec.desktop\";;\n" &
        "  vec.svg) cp '" & svgFile & "' \"$dest/vec.svg\";;\n" &
        "  esac;;\n" &
        "esac\n",
      )

      let currentPath = getEnv("PATH")
      withEnv([("PATH", some(fakeBin & ":" & currentPath))]):
        let info = describeAppImage(image)
        check info.name == "Vector"
        check info.version == "2.0.0" # from file name when desktop has no X-AppImage-Version
        check info.icon.isSome
        check info.icon.get.startsWith(PngMagic)
        check info.note == ""

      # Corrupt icon bytes fail normaliseIcon cleanly without failing describeAppImage.
      discard writeFakeUnsquashfs(
        fakeBin,
        "case \" $* \" in\n" &
        "*\" -l \"*) printf 'squashfs-root/vec.desktop\\n';;\n" &
        "*)\n" &
        "  prev=; for last; do [ \"$prev\" = -d ] && dest=$last; prev=$last; done\n" &
        "  mkdir -p \"$dest\"\n" &
        "  case \"$last\" in\n" &
        "  vec.desktop) printf '[Desktop Entry]\\nName=Vector\\nIcon=vec\\nX-AppImage-Version=not-a-ver\\n' > \"$dest/vec.desktop\";;\n" &
        "  vec.png) printf 'NOT A PNG' > \"$dest/vec.png\";;\n" &
        "  esac;;\n" &
        "esac\n",
      )

      withEnv([("PATH", some(fakeBin & ":" & currentPath))]):
        let info = describeAppImage(image)
        check info.name == "Vector"
        check info.version == "2.0.0"
        check info.icon.isNone
        check info.note == ""

  test "follows linked desktop and icon inside the tree up to the hop limit":
    withTempRoot root:
      let downloads = root / "Downloads"
      let fakeBin = root / "bin"
      let pngFile = root / "icon.png"
      createDir(downloads)
      writeFile(pngFile, TinyPng)
      let image = downloads / "Linked-1.0.0.AppImage"
      writeFile(image, elfWithSquashfs())

      # Desktop follows 1 symlink; icon follows 2 symlinks (3 extractions total -> succeeds).
      discard writeFakeUnsquashfs(
        fakeBin,
        "case \" $* \" in\n" &
        "*\" -l \"*) printf 'squashfs-root/linked.desktop\\n';;\n" &
        "*)\n" &
        "  prev=; for last; do [ \"$prev\" = -d ] && dest=$last; prev=$last; done\n" &
        "  mkdir -p \"$dest/usr/share/applications\" \"$dest/usr/share/icons\"\n" &
        "  case \"$last\" in\n" &
        "  linked.desktop) ln -sf usr/share/applications/linked.desktop \"$dest/linked.desktop\";;\n" &
        "  usr/share/applications/linked.desktop) printf '[Desktop Entry]\\nName=Linked\\nIcon=app\\n' > \"$dest/usr/share/applications/linked.desktop\";;\n" &
        "  app.png) ln -sf link1.png \"$dest/app.png\";;\n" &
        "  link1.png) ln -sf usr/share/icons/real.png \"$dest/link1.png\";;\n" &
        "  usr/share/icons/real.png) cp '" & pngFile & "' \"$dest/usr/share/icons/real.png\";;\n" &
        "  esac;;\n" &
        "esac\n",
      )

      let currentPath = getEnv("PATH")
      withEnv([("PATH", some(fakeBin & ":" & currentPath))]):
        let info = describeAppImage(image)
        check info.name == "Linked"
        check info.icon.isSome
        check info.icon.get.startsWith(PngMagic)
        check info.note == ""

      # 3 symlinks (4 extractions needed) exceeds the 3-iteration bound and returns no icon.
      discard writeFakeUnsquashfs(
        fakeBin,
        "case \" $* \" in\n" &
        "*\" -l \"*) printf 'squashfs-root/linked.desktop\\n';;\n" &
        "*)\n" &
        "  prev=; for last; do [ \"$prev\" = -d ] && dest=$last; prev=$last; done\n" &
        "  mkdir -p \"$dest\"\n" &
        "  case \"$last\" in\n" &
        "  linked.desktop) printf '[Desktop Entry]\\nName=TooDeep\\nIcon=app\\n' > \"$dest/linked.desktop\";;\n" &
        "  app.png) ln -sf a.png \"$dest/app.png\";;\n" &
        "  a.png) ln -sf b.png \"$dest/a.png\";;\n" &
        "  b.png) ln -sf c.png \"$dest/b.png\";;\n" &
        "  c.png) cp '" & pngFile & "' \"$dest/c.png\";;\n" &
        "  esac;;\n" &
        "esac\n",
      )

      withEnv([("PATH", some(fakeBin & ":" & currentPath))]):
        let info = describeAppImage(image)
        check info.name == "TooDeep"
        check info.icon.isNone

  test "an icon through a directory link is not read":
    withTempRoot root:
      let outside = root / "outside"
      let downloads = root / "Downloads"
      let fakeBin = root / "bin"
      createDir(outside)
      createDir(downloads)
      writeFile(outside / "private.png", TinyPng)

      let image = downloads / "Fancy-3.4.5-x86_64.AppImage"
      writeFile(image, elfWithSquashfs())

      let tool = writeFakeUnsquashfs(
        fakeBin,
        "echo \"$@\" >> \"$0.log\"\n" &
        "case \" $* \" in\n" &
        "*\" -l \"*) printf 'squashfs-root\\nsquashfs-root/fancy.desktop\\nsquashfs-root/fancy.png\\n';;\n" &
        "*)\n" &
        "  prev=; for last; do [ \"$prev\" = -d ] && dest=$last; prev=$last; done\n" &
        "  mkdir -p \"$dest\"\n" &
        "  case \"$last\" in\n" &
        "  fancy.desktop) printf '[Desktop Entry]\\nName=Fancy\\nIcon=fancy\\nX-AppImage-Version=3.4.5\\n' > \"$dest/fancy.desktop\";;\n" &
        "  fancy.png) ln -sf dir/private.png \"$dest/fancy.png\";;\n" &
        "  dir/private.png) ln -s '" & outside & "' \"$dest/dir\";;\n" &
        "  esac;;\n" &
        "esac\n",
      )

      let currentPath = getEnv("PATH")
      withEnv([("PATH", some(fakeBin & ":" & currentPath))]):
        let info = describeAppImage(image)
        check info.name == "Fancy"
        check info.icon.isNone
      check "dir/private.png" in readFile(tool & ".log")

  test "fetch rejects absolute links, parent escapes and dash-prefixed names":
    withTempRoot root:
      let downloads = root / "Downloads"
      let fakeBin = root / "bin"
      let secret = root / "secret.png"
      let extractRoot = root / "squashfs-root"
      createDir(downloads)
      writeFile(secret, TinyPng)
      let image = downloads / "App.AppImage"
      writeFile(image, elfWithSquashfs())

      let tool = writeFakeUnsquashfs(
        fakeBin,
        "echo \"$@\" >> \"$0.log\"\n" &
        "prev=; for last; do [ \"$prev\" = -d ] && dest=$last; prev=$last; done\n" &
        "mkdir -p \"$dest\"\n" &
        "case \"$last\" in\n" &
        "abs.png) ln -sf '" & secret & "' \"$dest/abs.png\";;\n" &
        "esc.png) ln -sf ../secret.png \"$dest/esc.png\";;\n" &
        "dash.png) ln -sf -flag.png \"$dest/dash.png\";;\n" &
        "esac\n",
      )

      check testFetch(tool, image, 228'i64, extractRoot, "").isNone
      check testFetch(tool, image, 228'i64, extractRoot, ".").isNone
      check testFetch(tool, image, 228'i64, extractRoot, "..").isNone
      check testFetch(tool, image, 228'i64, extractRoot, "../secret.png").isNone
      check testFetch(tool, image, 228'i64, extractRoot, "/etc/passwd").isNone
      check testFetch(tool, image, 228'i64, extractRoot, "-evil.desktop").isNone
      check testFetch(tool, image, 228'i64, extractRoot, "dir/-evil.png").isNone
      check testFetch(tool, image, 228'i64, extractRoot, "abs.png").isNone
      check testFetch(tool, image, 228'i64, extractRoot, "esc.png").isNone
      check testFetch(tool, image, 228'i64, extractRoot, "dash.png").isNone
      let log = readFile(tool & ".log")
      check "-evil" notin log
      check "-flag" notin log
      check "secret.png" notin log

  test "without a reader the preview comes from the file name and says so":
    withTempRoot root:
      let downloads = root / "Downloads"
      let emptyBin = root / "empty-bin"
      createDir(downloads)
      createDir(emptyBin)
      let image = downloads / "Cool-App-1.2.0-x86_64.AppImage"
      writeFile(image, appimageBytes("one"))

      withEnv([("PATH", some(emptyBin))]):
        let info = describeAppImage(image)
        check (info.name, info.version, info.icon) == ("Cool App", "1.2.0", none(string))
        check info.note == NoReaderNote
      check posix.access(image.cstring, X_OK) != 0

  test "unreadable image or failing unsquashfs falls back with UnreadableNote":
    withTempRoot root:
      let downloads = root / "Downloads"
      let fakeBin = root / "bin"
      createDir(downloads)
      let currentPath = getEnv("PATH")

      # Valid AppImage header but no squashfs magic -> UnreadableNote when unsquashfs exists.
      let noSquash = downloads / "NoSquash-1.5.0-x86_64.AppImage"
      writeFile(noSquash, appimageBytes("plain"))
      discard writeFakeUnsquashfs(fakeBin, "exit 1\n")

      withEnv([("PATH", some(fakeBin & ":" & currentPath))]):
        let info = describeAppImage(noSquash)
        check (info.name, info.version, info.icon, info.note) ==
          ("NoSquash", "1.5.0", none(string), UnreadableNote)

      # Valid squashfs offset, but unsquashfs fails with exit code 2.
      let withSquash = downloads / "Broken-2.1.0-x86_64.AppImage"
      writeFile(withSquash, elfWithSquashfs())
      withEnv([("PATH", some(fakeBin & ":" & currentPath))]):
        let info = describeAppImage(withSquash)
        check (info.name, info.version, info.icon, info.note) ==
          ("Broken", "2.1.0", none(string), UnreadableNote)

  test "unsquashfs runs with a clean environment and /dev/null stdin":
    withTempRoot root:
      let downloads = root / "Downloads"
      let fakeBin = root / "bin"
      let envDump = root / "env.txt"
      createDir(downloads)
      let image = downloads / "Clean-1.0.0.AppImage"
      writeFile(image, elfWithSquashfs())

      discard writeFakeUnsquashfs(
        fakeBin,
        "printf 'APPIMAGE=%s|APPDIR=%s|LD=%s|NOINT=%s|STDIN=%s\\n' " &
        "\"$APPIMAGE\" \"$APPDIR\" \"$LD_LIBRARY_PATH\" \"$APPIMAGELAUNCHER_DISABLE\" " &
        "\"$(readlink /proc/$$/fd/0 2>/dev/null || echo unknown)\" > '" & envDump & "'\n" &
        "exit 1\n",
      )

      let currentPath = getEnv("PATH")
      withEnv([
        ("PATH", some(fakeBin & ":" & currentPath)),
        ("APPIMAGE", some("/fake/AppGlider.AppImage")),
        ("APPDIR", some("/tmp/.mount_fake")),
        ("LD_LIBRARY_PATH", some("/tmp/.mount_fake/usr/lib")),
      ]):
        let info = describeAppImage(image)
        check info.note == UnreadableNote

      let dump = readFile(envDump).strip()
      check dump == "APPIMAGE=|APPDIR=|LD=|NOINT=1|STDIN=/dev/null"

  test "picks first sorted top-level desktop file and falls back when Name is empty":
    withTempRoot root:
      let downloads = root / "Downloads"
      let fakeBin = root / "bin"
      createDir(downloads)
      let image = downloads / "Fallback-Name-1.4.0-x86_64.AppImage"
      writeFile(image, elfWithSquashfs())

      discard writeFakeUnsquashfs(
        fakeBin,
        "case \" $* \" in\n" &
        "*\" -l \"*) printf 'squashfs-root/usr/share/applications/000.desktop\\nsquashfs-root/z.desktop\\nsquashfs-root/a.desktop\\n';;\n" &
        "*)\n" &
        "  prev=; for last; do [ \"$prev\" = -d ] && dest=$last; prev=$last; done\n" &
        "  mkdir -p \"$dest\"\n" &
        "  case \"$last\" in\n" &
        "  a.desktop) printf '[Desktop Entry]\\nName=\\nX-AppImage-Version=9.8.7\\n' > \"$dest/a.desktop\";;\n" &
        "  z.desktop) printf '[Desktop Entry]\\nName=Wrong\\n' > \"$dest/z.desktop\";;\n" &
        "  esac;;\n" &
        "esac\n",
      )

      let currentPath = getEnv("PATH")
      withEnv([("PATH", some(fakeBin & ":" & currentPath))]):
        let info = describeAppImage(image)
        check info.name == "Fallback Name"
        check info.version == "9.8.7"
        check info.icon.isNone
        check info.note == ""

  test "a hanging unsquashfs is killed on timeout with no zombies":
    withTempRoot root:
      let downloads = root / "Downloads"
      let fakeBin = root / "bin"
      let pidFile = root / "child.pid"
      let subPidFile = root / "sub.pid"
      createDir(downloads)
      let image = downloads / "Slow-1.0.0.AppImage"
      writeFile(image, elfWithSquashfs())

      discard writeFakeUnsquashfs(
        fakeBin,
        "echo $$ > '" & pidFile & "'\n" &
        "sleep 30 &\n" &
        "echo $! > '" & subPidFile & "'\n" &
        "wait\n",
      )

      defer: resetPlaceTestHooks()
      var pid, subPid = 0
      defer:
        # Still set: not seen to die.
        if subPid > 0: discard posix.kill(Pid(subPid), SIGKILL)
        if pid > 0:
          discard posix.killpg(Pid(pid), SIGKILL)  # also a grandchild not yet recorded
          discard posix.kill(Pid(pid), SIGKILL)
      let currentPath = getEnv("PATH")
      # A busy host may not get as far as both pid files in time; then allow it longer.
      for seconds in [0.25, 2.0, 10.0]:
        removeFile(pidFile)
        removeFile(subPidFile)
        testReadSeconds = seconds
        let started = getMonoTime()
        withEnv([("PATH", some(fakeBin & ":" & currentPath))]):
          let info = describeAppImage(image)
          check info.name == "Slow"
          check info.version == "1.0.0"
          check info.note == UnreadableNote
        check inMilliseconds(getMonoTime() - started) < int(seconds * 1000) + 4750
        pid = readPidFile(pidFile)
        subPid = readPidFile(subPidFile)
        if pid > 0 and subPid > 0: break
      check pid > 0
      check subPid > 0
      if pid > 0:
        let rc = posix.kill(Pid(pid), 0)
        let err = errno
        check rc != 0
        check err == ESRCH
        if rc != 0: pid = 0
      if subPid > 0:
        # The grandchild is reaped by whoever adopted it, which can take a moment.
        let deadline = getMonoTime() + initDuration(seconds = 5)
        var rc, err: cint
        while true:
          rc = posix.kill(Pid(subPid), 0)
          err = errno
          if rc != 0 or getMonoTime() >= deadline: break
          sleep(20)
        check rc != 0
        check err == ESRCH
        if rc != 0: subPid = 0

  test "describeAppImage refuses symlinks, directories, missing and non-AppImage files":
    withTempRoot root:
      let good = root / "good.AppImage"
      writeFile(good, appimageBytes("ok"))
      let link = root / "link.AppImage"
      createSymlink(good, link)

      for bad in [link, root, root / "missing.AppImage"]:
        try:
          discard describeAppImage(bad)
          fail()
        except ValueError as err:
          check "not a plain file" in err.msg

      let text = root / "text.AppImage"
      writeFile(text, "not an appimage")
      try:
        discard describeAppImage(text)
        fail()
      except ValueError as err:
        check err.msg == "The selected file is not a type 2 AppImage."

      let otherArch = if architecture() == "x86_64": 183'u16 else: 62'u16
      let wrongCpu = root / "wrong.AppImage"
      writeFile(wrongCpu, appimageBytes("ok", machineOverride = some(otherArch)))
      try:
        discard describeAppImage(wrongCpu)
        fail()
      except ValueError as err:
        check err.msg == "This AppImage was built for a different CPU architecture."

  test "real unsquashfs extraction when squashfs-tools is installed":
    let realTool = findExe("unsquashfs")
    let mksquash = findExe("mksquashfs")
    if realTool.len == 0 or mksquash.len == 0:
      echo "  [SKIP] real unsquashfs extraction: unsquashfs/mksquashfs not installed"
      skip()
    else:
      withTempRoot root:
        let tree = root / "tree"
        createDir(tree)
        writeFile(
          tree / "demo.desktop",
          "[Desktop Entry]\nName=RealDemo\nIcon=demo\nX-AppImage-Version=4.2.0\n",
        )
        writeFile(tree / "demo.png", TinyPng)
        let sqfs = root / "demo.squashfs"
        doAssert execShellCmd(quoteShell(mksquash) & " " & quoteShell(tree) & " " &
          quoteShell(sqfs) & " -noappend -quiet >/dev/null 2>&1") == 0
        let image = root / "Demo-0.0.1-x86_64.AppImage"
        writeFile(image, elfWithSquashfs(magic = "") & readFile(sqfs))
        let info = describeAppImage(image)
        check info.name == "RealDemo"
        check info.version == "4.2.0"
        check info.icon.isSome
        check info.icon.get.startsWith(PngMagic)
        check info.note == ""
