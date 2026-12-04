import std/[json, os, options, strutils, tables, unittest]
import appglider/core/catalog
import ./helpers

template errorOf(body: untyped): string =
  ## The message of the ValueError `body` raises, or "" when it raises none.
  var message = ""
  try:
    when typeof(body) is void: body
    else: discard body
  except ValueError:
    message = getCurrentExceptionMsg()
  message

proc failsWith(call: proc (): App, message: string): bool =
  try:
    discard call()
    false
  except ValueError:
    message in getCurrentExceptionMsg()

proc loadFails(path, message: string): bool =
  try:
    discard loadApps(path)
    false
  except ValueError:
    message in getCurrentExceptionMsg()

suite "repository addresses":
  test "owner/repository forms":
    let app = customApp("Owner/Some-App")
    check app.repo == "owner/some-app"
    check app.id == "github-owner__some-app"
    check app.name == "Some App"
    check app.description == "AppImage from owner/some-app"
    check app.assetStem == "some-app"
    check app.sourceUrl == "https://github.com/owner/some-app"

  test "addresses as people copy them":
    for text in ["https://github.com/Owner/App", "github.com/owner/app",
                 "www.github.com/owner/app/", "http://www.github.com/owner/app",
                 "https://github.com/owner/app/releases", "https://github.com/owner/app.git",
                 "owner/app.git", "  owner/app\n", "HTTPS://GitHub.com/owner/app?tab=x#y"]:
      check customApp(text).repo == "owner/app"

  test "refused addresses":
    for text in ["https://evil.test/owner/app", "ftp://github.com/owner/app",
                 "https://github.com/owner/../app", "owner", "owner/app/extra",
                 "-owner/app", "owner/..", "owner/.", "", "owner/app\x01",
                 "https://user@github.com/owner/app", "owner/repo://x"]:
      check errorOf(customApp(text)).len > 0

  test "messages":
    check failsWith(proc (): App = customApp("https://evil.test/a/b"),
                    "Use a public GitHub repository address, such as github.com/owner/app.")
    check failsWith(proc (): App = customApp("owner"),
                    "Enter a GitHub repository URL or owner/repository, without extra paths.")
    check failsWith(proc (): App = customApp("o/a\x07"), "contains control characters")
    check failsWith(proc (): App = customApp("github.com/o/../a"), "address is invalid")

  test "names":
    check customApp("o/a", "  Mine  ").name == "Mine"
    check customApp("o/my_cool-app2go").name == "My Cool App2Go"
    check failsWith(proc (): App = customApp("o/a", ""), "1\u2013128 characters")
    check failsWith(proc (): App = customApp("o/a", "x".repeat(129)), "1\u2013128")
    check failsWith(proc (): App = customApp("o/a", "a\nb"), "1\u2013128")
    check customApp("o/a", "\xC3\xA9".repeat(128)).name.len == 256

  test "description and build preference":
    check customApp("o/a", "A", description = "About").description == "About"
    check failsWith(proc (): App = customApp("o/a", "A", description = "x".repeat(201)),
                    "up to 200 plain characters")
    check failsWith(proc (): App = customApp("o/a", "A", description = "a\tb"),
                    "up to 200 plain characters")
    check customApp("o/a", "A", true, "A-x86_64.AppImage").buildVariant == "A-x86_64.AppImage"
    for bad in ["A.zip", "../A.AppImage", "a\\b.AppImage", "x\x01.AppImage"]:
      check failsWith(proc (): App = customApp("o/a", "A", buildVariant = bad),
                      "Invalid AppImage build preference.")

  test "ids":
    check customApp("storytold/PhotoCraft").id == "photocraft"
    check customApp("tangency-labs/solidcraft").id == "solidcraft"
    check KnownIds.len == 14
    check customApp("o/a", "A", appId = some("github-o__a")).id == "github-o__a"
    check customApp("owner/moved", "M", appId = some("photocraft")).id == "photocraft"
    check failsWith(proc (): App = customApp("o/a", "A", appId = some("bogus")),
                    "Invalid application id.")

  test "validAppId":
    for good in ["photocraft", "github-owner__name", "github-a-b__x.y_z", "github-o___x"]:
      check validAppId(good)
    for bad in ["", "github-", "github-__x", "github--a__x", "github-O__x", "github-o__",
                "github-o__..", "github-o__.", "github-o_x", "file-0123456789ab",
                "github-" & "a".repeat(40) & "__x", "github-o__" & "x".repeat(101)]:
      check not validAppId(bad)

  test "validRepo and the own repository":
    check validRepo("a/b") and validRepo("A-1/b_c.d")
    check not validRepo("a/b c") and not validRepo("a/") and not validRepo("/b")
    check not validRepo("a".repeat(40) & "/b") and validRepo("a".repeat(39) & "/b")
    check isOwnRepo("vyrnexis/appglider")
    check not isOwnRepo("vyrnexis/other")

  test "defaultId follows the repository, not the saved id":
    let moved = customApp("new/home", "M", appId = some("github-old__home"))
    check moved.id == "github-old__home"
    check defaultId(moved) == "github-new__home"

  test "urlSplit":
    let parts = urlSplit("HTTPS://GitHub.com/a/b?q=1#f")
    check (parts.scheme, parts.netloc, parts.path) == ("https", "GitHub.com", "/a/b")
    check urlSplit("a/b").path == "a/b"
    check urlSplit("github.com:8080/x").scheme == "github.com"

  test "file names":
    check validFileName("My App.AppImage")
    for bad in [".AppImage", "AppImage", ".hidden.AppImage", "dir/App.AppImage", "App.zip", "Ap\x01p.AppImage"]:
      check not validFileName(bad)

suite "repositories.json":
  test "missing file is an empty list":
    withTempRoot root:
      check loadApps(root / "none.json").len == 0

  test "save and load round-trip, keeping moved ids and curated descriptions":
    withTempRoot root:
      let path = root / "data" / "repositories.json"
      let plain = customApp("owner/one", "One")
      let described = customApp("owner/two", "Two", description = "About two")
      let moved = customApp("new/home", "Home", appId = some("github-old__home"))
      saveApps(path, [plain, described, moved])
      let saved = parseJson(readFile(path))
      check saved == %*[{"repo": "owner/one", "name": "One"},
                        {"repo": "owner/two", "name": "Two", "description": "About two"},
                        {"repo": "new/home", "name": "Home", "id": "github-old__home"}]
      check loadApps(path) == @[plain, described, moved]

  test "manual apps keep id, name and file":
    withTempRoot root:
      let path = root / "repositories.json"
      writeFile(path, """[{"id": "file-0123456789ab", "name": "Mine", "file": "Mine.AppImage"}]""")
      let apps = loadApps(path)
      check apps.len == 1 and apps[0].manual
      check apps[0].sourceUrl == ""
      check repositoryEntry(apps[0]) ==
        %*{"id": "file-0123456789ab", "name": "Mine", "file": "Mine.AppImage"}
      for bad in [
          """[{"id": "file-xyz", "name": "M", "file": "Mine.AppImage"}]""",
          """[{"id": "file-0123456789ab", "name": "M", "file": "Mine.zip"}]""",
          """[{"name": "M", "file": "Mine.AppImage"}]"""]:
        writeFile(path, bad)
        check loadFails(path, "file was preserved")
      writeFile(path, """[{"id": "file-0123456789ab", "name": "A", "file": "A.AppImage"},
                          {"id": "file-0123456789ab", "name": "B", "file": "B.AppImage"}]""")
      check loadFails(path, "Duplicate file entry: B.AppImage.")

  test "description survives a restart and old files still load":
    withTempRoot root:
      let path = root / "repositories.json"
      saveApps(path, [customApp("owner/described", "D", description = "About D")])
      check loadApps(path)[0].description == "About D"
      writeFile(path, """[{"repo": "owner/old", "name": "Old"}]""")
      check loadApps(path)[^1].description == "AppImage from owner/old"

  test "a bad saved description keeps the file untouched":
    withTempRoot root:
      let path = root / "repositories.json"
      let text = """[{"repo": "owner/x", "name": "X", "description": 5}]"""
      writeFile(path, text)
      check loadFails(path, "file was preserved")
      check readFile(path) == text

  test "bad lists are refused":
    withTempRoot root:
      let path = root / "repositories.json"
      for bad in ["{}", "[1]", """[{"repo": "o/a"}]""", """[{"name": "A"}]""",
                  """[{"repo": "o/a", "name": "A", "id": 3}]""",
                  """[{"repo": "https://evil.test/o/a", "name": "A"}]""", "not json"]:
        writeFile(path, bad)
        check loadFails(path, "file was preserved")
      writeFile(path, """[{"repo": "o/a", "name": "A"}, {"repo": "O/A", "name": "B"}]""")
      check loadFails(path, "Duplicate repository: o/a.")

  test "at most 100 apps":
    withTempRoot root:
      let path = root / "repositories.json"
      var apps: seq[App]
      for i in 0 ..< 100: apps.add customApp("o/app" & $i, "App " & $i)
      saveApps(path, apps)
      check loadApps(path).len == 100
      apps.add customApp("o/extra", "Extra")
      let before = readFile(path)
      check "up to 100 repositories" in errorOf(saveApps(path, apps))
      check readFile(path) == before
      var list = parseJson(before)
      list.add %*{"repo": "o/extra", "name": "Extra"}
      writeFile(path, $list)
      check loadFails(path, "up to 100")

  test "oversized files are refused":
    withTempRoot root:
      let path = root / "repositories.json"
      writeFile(path, "[" & " ".repeat(1024 * 1024 + 1) & "]")
      check loadFails(path, "too large")

suite "preferences":
  test "release, build and hold preferences apply by id":
    withTempRoot root:
      let repos = root / "repositories.json"
      let releases = root / "release-preferences.json"
      let builds = root / "build-preferences.json"
      let holds = root / "update-holds.json"
      saveApps(repos, [customApp("o/a", "A"), customApp("o/b", "B")])
      writeFile(releases, """{"github-o__a": true}""")
      writeFile(builds, """{"github-o__b": "B.AppImage", "other": ""}""")
      writeFile(holds, """{"github-o__b": true}""")
      let apps = loadApps(repos, releases, builds, holds)
      check apps[0].includePrereleases and not apps[0].holdUpdates
      check apps[1].buildVariant == "B.AppImage" and apps[1].holdUpdates
      check not apps[1].includePrereleases
      check loadReleasePreferences(releases)["github-o__a"]
      check loadBuildPreferences(builds)["github-o__b"] == "B.AppImage"
      check loadUpdateHolds(holds)["github-o__b"]

  test "missing files are empty and bad files are refused":
    withTempRoot root:
      check loadReleasePreferences(root / "x").len == 0
      check loadBuildPreferences(root / "x").len == 0
      check loadUpdateHolds(root / "x").len == 0
      let path = root / "p.json"
      for bad in ["[]", """{"a": 1}""", """{"a": "yes"}""", "oops"]:
        writeFile(path, bad)
        check "file was preserved" in errorOf(loadReleasePreferences(path))
      for bad in ["[]", """{"a": true}""", """{"a": "x.zip"}""", """{"a": "../x.AppImage"}"""]:
        writeFile(path, bad)
        check "file was preserved" in errorOf(loadBuildPreferences(path))
