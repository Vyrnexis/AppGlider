## Ported from tests/test_log_tail.py and the non-GUI, non-Library appimage.py
## cases in tests/test_library.py, plus direct unit tests for free space and env cleaning.

import std/[options, os, posix, strtabs, strutils, unittest]
import appglider/github/versions
import appglider/install/appimage
import ./helpers

proc appimageBytes(extra = "test payload", machineOverride = none(uint16)): string =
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
  header[18] = char(machine and 0xff'u16)
  header[19] = char((machine shr 8) and 0xff'u16)
  header & extra

template withEnvOverrides(pairs: openArray[(string, Option[string])], body: untyped) =
  var saved: seq[(string, bool, string)]
  for (key, val) in pairs:
    saved.add((key, existsEnv(key), getEnv(key)))
    if val.isSome:
      putEnv(key, val.get)
    else:
      delEnv(key)
  try:
    body
  finally:
    for (key, existed, oldVal) in saved:
      if existed:
        putEnv(key, oldVal)
      else:
        delEnv(key)

suite "logTail":
  test "a missing file or a directory gives nothing":
    withTempRoot root:
      check logTail(root / "app.log") == ""
      check logTail(root) == ""

  test "keeps last non-empty lines":
    withTempRoot root:
      let path = root / "app.log"
      var parts: seq[string]
      for n in 0 ..< 30:
        parts.add("line " & $n & "\n")
      writeFile(path, parts.join("\n"))
      let lines = logTail(path).splitLines
      check lines.len == LogTailLines
      check lines[^1] == "line 29"

  test "reads only the end of a large file":
    withTempRoot root:
      let path = root / "app.log"
      writeFile(path, "first\n" & "x\n".repeat(LogTailBytes) & "last\n")
      let text = logTail(path)
      check "first" notin text
      check text.endsWith("last")

  test "undecodable bytes are replaced":
    withTempRoot root:
      let path = root / "app.log"
      writeFile(path, "bad \xff\xfe bytes\n")
      let tail = logTail(path)
      check "bad" in tail
      check "\xef\xbf\xbd" in tail

suite "fuseExplanation":
  test "recognizes fuse failures":
    for text in [
      "dlopen(): error loading libfuse.so.2",
      "error while loading shared libraries: libfuse.so.2",
      "fuse: device not found, try 'modprobe fuse' first",
      "Cannot mount AppImage, please check your FUSE setup.",
      "sh: fusermount: command not found",
    ]:
      check fuseExplanation(text) == some(FuseHelp)

  test "ignores other failures":
    check fuseExplanation("Segmentation fault").isNone
    check fuseExplanation("").isNone

suite "checkAppImage":
  test "accepts a valid type 2 AppImage for this architecture":
    withTempRoot root:
      let location = root / "good.AppImage"
      writeFile(location, appimageBytes())
      checkAppImage(location)

  test "rejects invalid or wrong architecture appimages":
    withTempRoot root:
      let location = root / "bad.AppImage"
      let good = appimageBytes()

      # Non-AppImage, 32-bit ELF, big-endian/invalid endianness, missing AI\x02, truncated
      for content in [
        "not an appimage",
        good[0 ..< 4] & "\x01\x01" & good[6 .. ^1],
        good[0 ..< 5] & "\x00" & good[6 .. ^1],
        good[0 ..< 8] & "AI\x01" & good[11 .. ^1],
        good[0 ..< 19],
      ]:
        writeFile(location, content)
        try:
          checkAppImage(location)
          fail()
        except ValueError as err:
          check err.msg == "The selected file is not a type 2 AppImage."

      # Wrong CPU architecture (both unknown 0xffff and opposite supported arch)
      let otherArch = if architecture() == "x86_64": 183'u16 else: 62'u16
      for wrong in [0xffff'u16, otherArch]:
        writeFile(location, appimageBytes(machineOverride = some(wrong)))
        try:
          checkAppImage(location)
          fail()
        except ValueError as err:
          check err.msg == "This AppImage was built for a different CPU architecture."

      # Missing file raises OSError
      expect OSError:
        checkAppImage(root / "missing.AppImage")

suite "cleanEnvironment":
  test "strips bundled AppImage variables, internal SSL certs, and sets NoIntegration":
    let source = newStringTable(modeCaseSensitive)
    source["PATH"] = "/usr/bin"
    source["KEEP_ME"] = "hello"
    source["APPIMAGE"] = "/launcher.AppImage"
    source["APPDIR"] = "/launcher"
    source["ARGV0"] = "./AppGlider.AppImage"
    source["OWD"] = "/home/user"
    source["LD_LIBRARY_PATH"] = "/launcher/usr/lib"
    source["LD_PRELOAD"] = "/launcher/preload.so"
    source["PYTHONHOME"] = "/launcher/usr"
    source["PYTHONPATH"] = "/launcher/usr/lib/python"
    source["QT_PLUGIN_PATH"] = "/launcher/qt"
    source["QT_QPA_PLATFORM_PLUGIN_PATH"] = "/launcher/qt/platforms"
    source["QML2_IMPORT_PATH"] = "/launcher/qml2"
    source["QML_IMPORT_PATH"] = "/launcher/qml"
    source["SSL_CERT_FILE"] = "/launcher/certifi/cacert.pem"
    source["SSL_CERT_DIR"] = "/etc/ssl/certs"

    let cleaned = cleanEnvironment(source)
    check cleaned["PATH"] == "/usr/bin"
    check cleaned["KEEP_ME"] == "hello"
    check cleaned["APPIMAGELAUNCHER_DISABLE"] == "1"
    check "APPIMAGE" notin cleaned
    check "APPDIR" notin cleaned
    check "ARGV0" notin cleaned
    check "OWD" notin cleaned
    check "LD_LIBRARY_PATH" notin cleaned
    check "LD_PRELOAD" notin cleaned
    check "PYTHONHOME" notin cleaned
    check "PYTHONPATH" notin cleaned
    check "QT_PLUGIN_PATH" notin cleaned
    check "QT_QPA_PLATFORM_PLUGIN_PATH" notin cleaned
    check "QML2_IMPORT_PATH" notin cleaned
    check "QML_IMPORT_PATH" notin cleaned
    check "SSL_CERT_FILE" notin cleaned
    check cleaned["SSL_CERT_DIR"] == "/etc/ssl/certs"

  test "keeps SSL cert paths outside APPDIR including sibling prefix names":
    let source = newStringTable(modeCaseSensitive)
    source["APPDIR"] = "/launcher"
    source["SSL_CERT_FILE"] = "/launcher2/cacert.pem"
    source["SSL_CERT_DIR"] = "/launcher/certs"

    let cleaned = cleanEnvironment(source)
    check cleaned["SSL_CERT_FILE"] == "/launcher2/cacert.pem"
    check "SSL_CERT_DIR" notin cleaned

  test "keeps SSL cert paths when APPDIR is unset":
    let source = newStringTable(modeCaseSensitive)
    source["SSL_CERT_FILE"] = "/custom/cacert.pem"
    let cleaned = cleanEnvironment(source)
    check cleaned["SSL_CERT_FILE"] == "/custom/cacert.pem"
    check cleaned["APPIMAGELAUNCHER_DISABLE"] == "1"

suite "binfmt, AppImageLauncher and NixOS":
  test "appimagelauncherFolder comes from its settings once it is found":
    withTempRoot root:
      let binfmt = root / "binfmt_misc"
      let config = root / "config"
      let fakeBin = root / "bin"
      createDir(binfmt)
      createDir(config)
      createDir(fakeBin)
      writeFile(binfmt / "status", "enabled\n")

      withEnvOverrides([
        ("HOME", some(root)),
        ("XDG_CONFIG_HOME", some(config)),
        ("PATH", some(fakeBin)),
      ]):
        check appimagelauncherFolder(binfmt).isNone

        writeFile(
          binfmt / "appimage",
          "enabled\ninterpreter /usr/lib/appimagelauncher/binfmt-bypass\n",
        )
        check appimagelauncherFolder(binfmt) == some(root / "Applications")

        removeFile(binfmt / "appimage")
        let launcherExe = fakeBin / "AppImageLauncher"
        writeFile(launcherExe, "#!/bin/sh\n")
        discard posix.chmod(launcherExe.cstring, 0o755)
        writeFile(
          config / "appimagelauncher.cfg",
          "[AppImageLauncher]\ndestination = ~/AppImages\n",
        )
        check appimagelauncherFolder(binfmt) == some(root / "AppImages")

  test "nixosCannotStart and appimagesRegistered reflect marker, NIX_LD and binfmt":
    withTempRoot root:
      let nixRoot = root / "nixos"
      let marker = nixRoot / "NIXOS"
      let binfmt = nixRoot / "binfmt_misc"
      createDir(binfmt)
      writeFile(marker, "")
      writeFile(binfmt / "status", "enabled\n")
      writeFile(binfmt / "register", "")
      writeFile(binfmt / "DOSWin", "enabled\ninterpreter /usr/bin/wine\nmagic 4d5a\n")

      check "programs.appimage.binfmt = true" in NixosAppImageHelp
      check "nixos-rebuild switch" in NixosAppImageHelp

      withEnvOverrides([("NIX_LD", none(string))]):
        check appimagesRegistered(binfmt) == some(false)
        check nixosCannotStart(marker, binfmt)

      withEnvOverrides([("NIX_LD", some("/run/current-system/sw/share/nix-ld/lib/ld.so"))]):
        check not nixosCannotStart(marker, binfmt)

      withEnvOverrides([("NIX_LD", none(string))]):
        writeFile(
          binfmt / "appimage-type2",
          "enabled\ninterpreter /nix/store/x-appimage-run\nflags: \noffset 0\n" &
            "magic 7f454c46000000000000414902\n",
        )
        check appimagesRegistered(binfmt) == some(true)
        check not nixosCannotStart(marker, binfmt)

        writeFile(binfmt / "appimage-type2", "disabled\nmagic 7f454c46000000000000414902\n")
        check appimagesRegistered(binfmt) == some(false)
        check nixosCannotStart(marker, binfmt)

        writeFile(binfmt / "status", "disabled\n")
        check appimagesRegistered(binfmt) == some(false)

        removeFile(binfmt / "status")
        check appimagesRegistered(binfmt).isNone
        check not nixosCannotStart(marker, binfmt)

        removeFile(marker)
        writeFile(binfmt / "status", "enabled\n")
        check not nixosCannotStart(marker, binfmt)

suite "freeSpace":
  test "freeSpace, hasFreeSpace, checkFreeSpace and driveFreeSpace":
    withTempRoot root:
      check FreeSpaceMargin == 64'i64 * 1024 * 1024
      let avail = freeSpace(root)
      check avail > 0
      check hasFreeSpace(root, 0, margin = 0)
      check not hasFreeSpace(root, 1024, margin = 1'i64 shl 60)
      check not hasFreeSpace(root, 1'i64 shl 60, margin = 0)

      checkFreeSpace(root, 0, margin = 0)
      try:
        checkFreeSpace(root, 1'i64 shl 60)
        fail()
      except ValueError as err:
        check "not enough free disk space" in err.msg

      let nestedMissing = root / "does" / "not" / "exist"
      let reported = driveFreeSpace(nestedMissing)
      check reported.isSome
      check reported.get > 0

suite "update information":
  test "githubRepoFromUpdateInfo parses gh-releases-zsync and rejects unsafe values":
    check githubRepoFromUpdateInfo(
      "gh-releases-zsync|Vyrnexis|AppGlider|latest|AppGlider-*x86_64.AppImage.zsync"
    ) == some("Vyrnexis/AppGlider")
    check githubRepoFromUpdateInfo("zsync|https://example.com/app.zsync").isNone
    check githubRepoFromUpdateInfo("gh-releases-zsync|../bad|repo|latest|*").isNone
    check githubRepoFromUpdateInfo("gh-releases-zsync|owner|").isNone
    check githubRepoFromUpdateInfo("").isNone
    # Invalid GitHub owner/repo shapes rejected by validRepo
    check githubRepoFromUpdateInfo("gh-releases-zsync|-owner|repo|latest|*").isNone
    check githubRepoFromUpdateInfo("gh-releases-zsync|bad_owner|repo|latest|*").isNone
    check githubRepoFromUpdateInfo("gh-releases-zsync|bad.owner|repo|latest|*").isNone
    check githubRepoFromUpdateInfo("gh-releases-zsync|" & "a".repeat(40) & "|repo|latest|*").isNone
    check githubRepoFromUpdateInfo("gh-releases-zsync|a/b|repo|latest|*").isNone
    check githubRepoFromUpdateInfo("gh-releases-zsync|owner|..|latest|*").isNone
    check githubRepoFromUpdateInfo("gh-releases-zsync|owner|" & "a".repeat(101) & "|latest|*").isNone
    check githubRepoFromUpdateInfo("gh-releases-zsync|owner|a/b|latest|*").isNone
    # Valid GitHub owner/repo shapes still accepted
    check githubRepoFromUpdateInfo("gh-releases-zsync|tangency-labs|solid.craft_2|latest|*").get ==
      "tangency-labs/solid.craft_2"
    let maxOwner = "a".repeat(39)
    let maxRepo = "b".repeat(100)
    check githubRepoFromUpdateInfo("gh-releases-zsync|" & maxOwner & "|" & maxRepo & "|latest|*").get ==
      maxOwner & "/" & maxRepo

  test "readUpdateInfo extracts .upd_info from ELF64 and ignores non-ELF files":
    withTempRoot root:
      let plain = root / "plain.bin"
      writeFile(plain, "not an elf file")
      check readUpdateInfo(plain) == ""
      check readUpdateInfo(root / "missing.AppImage") == ""

      # Minimal ELF64 with 3 sections: null, .shstrtab, .upd_info
      let shstrtab = "\0.shstrtab\0.upd_info\0"
      let payload = "gh-releases-zsync|Storytold|PhotoCraft|latest|PhotoCraft-*.zsync\0\0"
      let shstrOff = 64
      let updOff = shstrOff + shstrtab.len
      let shTableOff = updOff + payload.len
      var buf = newString(shTableOff + 3 * 64)
      proc putU16(pos: int, v: uint16) =
        buf[pos] = char(v and 0xff'u16)
        buf[pos + 1] = char((v shr 8) and 0xff'u16)
      proc putU32(pos: int, v: uint32) =
        for k in 0 .. 3: buf[pos + k] = char((v shr (k * 8)) and 0xff'u32)
      proc putU64(pos: int, v: uint64) =
        for k in 0 .. 7: buf[pos + k] = char((v shr (k * 8)) and 0xff'u64)

      buf[0] = '\x7f'; buf[1] = 'E'; buf[2] = 'L'; buf[3] = 'F'
      buf[4] = '\x02'; buf[5] = '\x01'
      putU64(40, uint64(shTableOff))
      putU16(58, 64'u16)
      putU16(60, 3'u16)
      putU16(62, 1'u16)

      for i, c in shstrtab: buf[shstrOff + i] = c
      for i, c in payload: buf[updOff + i] = c

      # Section 1: .shstrtab (name offset 1)
      let s1 = shTableOff + 64
      putU32(s1, 1'u32)
      putU64(s1 + 24, uint64(shstrOff))
      putU64(s1 + 32, uint64(shstrtab.len))

      # Section 2: .upd_info (name offset 11)
      let s2 = shTableOff + 128
      putU32(s2, 11'u32)
      putU64(s2 + 24, uint64(updOff))
      putU64(s2 + 32, uint64(payload.len))

      let elfPath = root / "sample.AppImage"
      writeFile(elfPath, buf)
      let info = readUpdateInfo(elfPath)
      check info == "gh-releases-zsync|Storytold|PhotoCraft|latest|PhotoCraft-*.zsync"
      check githubRepoFromUpdateInfo(info) == some("Storytold/PhotoCraft")
