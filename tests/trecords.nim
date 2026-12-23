## Tests for `install/records`: the record type, file stamps, hashing and JSON round trips.
## test_library.py has no direct cases for these helpers; they are covered through Library
## there, so these cases follow records.py itself.

import std/[json, options, os, sequtils, strutils, unittest]
import appglider/install/records
import ./helpers

proc expectInvalid(item: JsonNode) =
  var raised = false
  try:
    discard fromJson(item)
  except ValueError as e:
    raised = true
    check e.msg == "Invalid installation record."
  check raised

suite "records json":
  test "a full record round trips and keeps unknown fields":
    let item = %*{"path": "/a/b.AppImage", "version": "1.2.3", "managed": true,
                  "previous": "/a/old.AppImage", "prerelease": true,
                  "previous_prerelease": false, "previous_version": "0.9",
                  "retired": ["/x/1", "/x/2"], "future": {"k": [1, 2]}}
    let record = fromJson(item)
    check record.path == "/a/b.AppImage"
    check record.version == some("1.2.3")
    check record.managed and record.prerelease and not record.previousPrerelease
    check record.previous == "/a/old.AppImage"
    check record.previousVersion == some("0.9")
    check record.retired == @["/x/1", "/x/2"]
    check toJson(record) == item
    var changed = record
    changed.version = some("2.0.0")
    let rewritten = toJson(changed)
    check rewritten["version"].getStr == "2.0.0"
    check rewritten["future"] == item["future"]

  test "defaults and optional fields are omitted when empty":
    let record = fromJson(%*{"path": "/a", "version": nil, "managed": false})
    check record.version.isNone and record.previous == "" and record.retired.len == 0
    let node = toJson(record)
    check node["version"].kind == JNull
    check node["previous"].kind == JNull
    check "previous_version" notin node and "retired" notin node
    check toJson(Installed(path: "/a", version: some("1.0"))).len == 6
    var withRetired = record
    withRetired.retired = @["/r"]
    withRetired.raw = toJson(withRetired)
    withRetired.retired = @[]
    check "retired" notin toJson(withRetired)

  test "field order matches the Python writer":
    let keys = toSeq(toJson(Installed(path: "/a", previousVersion: some("1"),
                                      retired: @["/r"])).keys)
    check keys == @["path", "version", "managed", "previous", "prerelease",
                    "previous_prerelease", "previous_version", "retired"]

  test "paths are written the way Python writes them":
    check fromJson(%*{"path": "/a//b/./c/", "managed": true}).path == "/a/b/c"

  test "invalid records are refused":
    expectInvalid(%*[])
    expectInvalid(%*{"managed": true})
    expectInvalid(%*{"path": "rel", "managed": true})
    expectInvalid(%*{"path": "/a"})
    expectInvalid(%*{"path": "/a", "managed": 1})
    expectInvalid(%*{"path": "/a", "managed": true, "prerelease": "yes"})
    expectInvalid(%*{"path": "/a", "managed": true, "previous_prerelease": nil})
    expectInvalid(%*{"path": "/a", "managed": true, "version": "latest"})
    expectInvalid(%*{"path": "/a", "managed": true, "version": 3})
    expectInvalid(%*{"path": "/a", "managed": true, "version": "1.2.3.4.5"})
    expectInvalid(%*{"path": "/a", "managed": true, "version": "1.2." & "9".repeat(130)})
    expectInvalid(%*{"path": "/a", "managed": true, "previous": "rel"})
    expectInvalid(%*{"path": "/a", "managed": true, "previous": 1})
    expectInvalid(%*{"path": "/a", "managed": true, "previous_version": 1})
    expectInvalid(%*{"path": "/a", "managed": true, "previous_version": "v".repeat(129)})
    expectInvalid(%*{"path": "/a", "managed": true, "retired": "/x"})
    expectInvalid(%*{"path": "/a", "managed": true, "retired": nil})
    expectInvalid(%*{"path": "/a", "managed": true, "retired": ["rel"]})
    var many = newJArray()
    for n in 0 .. 32: many.add %("/r" & $n)
    expectInvalid(%*{"path": "/a", "managed": true, "retired": many})

  test "version patterns":
    for good in ["1.2", "1.2.3", "1.2.3.4", "1.2.3-beta.1", "1.2+build-5", "1.2-rc1+x.y"]:
      check fromJson(%*{"path": "/a", "managed": true, "version": good}).version == some(good)
    for bad in ["1", "1.", "1.2-", "1.2+", "1.2.3.4.5", "v1.2", "1.2 ", "1.2_3"]:
      expectInvalid(%*{"path": "/a", "managed": true, "version": bad})

suite "records files":
  test "hashing gives the stamp and the lowercase sha256":
    withTempRoot(root):
      let file = root / "a.bin"
      writeFile(file, "abc")
      let (stamp, digest) = hashFile(file)
      check digest == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
      check stamp.size == 3
      check currentStamp(file) == some(stamp)

  test "an empty file and a multi-chunk file hash":
    withTempRoot(root):
      writeFile(root / "e", "")
      check hashFile(root / "e").digest ==
        "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
      writeFile(root / "m", "a".repeat(1024 * 1024 + 7))
      check hashFile(root / "m").digest.len == 64

  test "a changed file gives a different stamp":
    withTempRoot(root):
      let file = root / "a.bin"
      writeFile(file, "abc")
      let before = currentStamp(file).get
      writeFile(file, "abcd")
      check currentStamp(file).get != before

  test "a missing file has no stamp and cannot be hashed":
    withTempRoot(root):
      check currentStamp(root / "none").isNone
      expect OSError:
        discard hashFile(root / "none")

  test "kept previous copy":
    withTempRoot(root):
      let old = root / "1.0" / "old.AppImage"  # the folder names the version
      createDir(parentDir(old))
      writeFile(old, "x")
      let dest = root / "2.0" / "new.AppImage"
      check keptPrevious(none(Installed), dest) == ("", false, none(string))
      let rec = Installed(path: old, version: some("1.0"), prerelease: true)
      check keptPrevious(some(rec), dest) == (old, true, none(string))
      check keptPrevious(some(rec), dest, manual = true) == (old, true, some("1.0"))
      check keptPrevious(some(rec), old) == ("", false, none(string))
      let legacy = Installed(path: root / "1.0+a+b" / "old.AppImage", version: some("1.0"))
      check keptVersion(legacy, false) == some("1.0")  # that folder's name is no version
      let gone = Installed(path: root / "gone", previous: "/p", previousPrerelease: true,
                           previousVersion: some("0.5"))
      check keptPrevious(some(gone), dest) == ("/p", true, some("0.5"))
      check keptPrevious(some(gone), "/p") == ("", false, none(string))
