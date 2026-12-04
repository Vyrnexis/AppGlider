## The community catalog check (`appglider_cli check-catalog`), with GitHub replaced.
##
## Ported from test_check_catalog.py. Python patched `discover_releases`; these
## tests pass their own `Discover`. The token and redirect cases run the real
## client against the fake GitHub, as do the end-to-end cases added here.

import std/[json, options, os, sequtils, sets, strutils, unicode, unittest]
import appglider/core/[catalog, catalogfile]
import appglider/github/[assets, catalogcheck, http, releaseinfo]
import appglider_cli
import ./[fakegithub, helpers]

const
  Root = currentSourcePath().parentDir.parentDir
  Community = Root / "docs" / "catalogs" / "community.toml"
  Published = Root / "docs" / "catalogs" / "artcraft.toml"

var fake = startFake()

proc release(): Release =
  initRelease("1.0", "App.AppImage", "https://example.invalid/a", 100, repeat('0', 64))

proc info(option: Option[ReleaseOption]): ReleaseInfo = ReleaseInfo(stable: option)

proc offered(version = "1.0", found = none(Release), error = "",
             buildRequired = false): ReleaseInfo =
  info(some(ReleaseOption(version: version, release: found, error: error,
                          buildRequired: buildRequired)))

proc good(app: App, cacheDir: string): ReleaseInfo = offered(found = some(release()))

proc noNetwork(app: App, cacheDir: string): ReleaseInfo =
  raiseAssert "no network needed"

proc catalogText(repos: varargs[string]): string =
  result = "format = 1\nname = \"t\"\n"
  for repo in repos: result.add "[[app]]\nrepo = \"" & repo & "\"\n"

proc runCheck(text: string, discover: Discover): tuple[code: int, lines: seq[string]] =
  var lines: seq[string]
  var code = 0
  withTempRoot folder:
    let path = folder / "c.toml"
    writeFile(path, text)
    code = checkCatalogs([path], discover, proc (line: string) = lines.add line)
  (code, lines)

proc said(lines: seq[string], text: string): bool = lines.anyIt(text in it)

suite "catalog check":
  test "a good catalog passes":
    let (code, lines) = runCheck(catalogText("a/one", "b/two"), good)
    check code == ExitOk
    check lines[1 .. ^1] == @["  OK       a/one", "  OK       b/two",
                              "2 passed, 0 with problems."]
    check lines[0].endsWith("c.toml")

  test "skipped and duplicate entries fail":
    let (code, lines) = runCheck(catalogText("a/one", "A/One", "not a repo"), good)
    check code == ExitProblems
    check lines.said("listed more than once")
    check lines.countIt("PROBLEM" in it) == 2
    check lines[^1] == "1 passed, 2 with problems."

  test "an unparsable file cannot be used":
    let (code, lines) = runCheck("format = 7", noNetwork)
    check code == ExitProblems
    check lines.said("cannot be used")

  test "a missing file cannot be used":
    var lines: seq[string]
    withTempRoot folder:
      check checkCatalogs([folder / "absent.toml"], noNetwork,
                          proc (line: string) = lines.add line) == ExitProblems
    check lines.said("cannot be used")

  test "an app of the built-in example catalog is refused without asking GitHub":
    let example = parse(ExampleCatalogText).entries[0].repo
    let (code, lines) = runCheck(catalogText(example.toUpperAscii), noNetwork)
    check code == ExitProblems
    check lines.said("already in the built-in example catalog")

  test "a moved repository fails and names the new address":
    let moved: Discover = proc (app: App, cacheDir: string): ReleaseInfo =
      raise newRepositoryMoved("a/one", "new/home")
    let (code, lines) = runCheck(catalogText("a/one"), moved)
    check code == ExitProblems
    check lines.said("a/one: the repository moved to new/home; update repo to the new address")

  test "no AppImage fails with the release's own reason":
    let none1: Discover = proc (app: App, cacheDir: string): ReleaseInfo =
      offered(error = "No x86_64 AppImage was found.")
    let (code, lines) = runCheck(catalogText("a/one"), none1)
    check code == ExitProblems
    check lines.said("No x86_64 AppImage was found.")

  test "an option without a release or a reason still says why":
    let empty: Discover = proc (app: App, cacheDir: string): ReleaseInfo = offered()
    let (code, lines) = runCheck(catalogText("a/one"), empty)
    check code == ExitProblems
    check lines.said("no x86_64 AppImage that AppGlider can install was found")

  test "no release on the channel fails":
    let nothing: Discover = proc (app: App, cacheDir: string): ReleaseInfo =
      info(none(ReleaseOption))
    let (code, lines) = runCheck(catalogText("a/one"), nothing)
    check code == ExitProblems
    check lines.said("PROBLEM  a/one: Only previews are available.")

  test "a build choice raised by discovery fails":
    let ambiguous: Discover = proc (app: App, cacheDir: string): ReleaseInfo =
      raise newException(BuildChoiceRequired, "choose")
    let (code, lines) = runCheck(catalogText("a/one"), ambiguous)
    check code == ExitProblems
    check lines.said(ChooseBuild)

  test "a build choice listed in the release information fails":
    let listed: Discover = proc (app: App, cacheDir: string): ReleaseInfo =
      offered(error = "many", buildRequired = true)
    let (code, lines) = runCheck(catalogText("a/one"), listed)
    check code == ExitProblems
    check lines.said("build =")

  test "a long failure is cut at 300 characters":
    let long: Discover = proc (app: App, cacheDir: string): ReleaseInfo =
      raise newException(ValueError, "é".repeat(400))
    let (_, lines) = runCheck(catalogText("a/one"), long)
    check lines[1].runeLen == "  PROBLEM  a/one: ".len + 300

  test "the entry's channel and build are what discovery is asked for":
    var seen: seq[App]
    let record: Discover = proc (app: App, cacheDir: string): ReleaseInfo =
      seen.add app
      check dirExists(cacheDir)
      offered(found = some(release()))
    discard runCheck(catalogText("a/one") &
                     "stable_only = false\nbuild = \"One-{version}.AppImage\"\n", record)
    require seen.len == 1
    check seen[0].includePrereleases
    check seen[0].buildVariant == "One-{version}.AppImage"

  test "the temporary folder is removed":
    var used = ""
    let record: Discover = proc (app: App, cacheDir: string): ReleaseInfo =
      used = cacheDir
      offered(found = some(release()))
    discard runCheck(catalogText("a/one"), record)
    check used.len > 0
    check not dirExists(used)

  test "the rate limit is a distinct failure":
    let limited: Discover = proc (app: App, cacheDir: string): ReleaseInfo =
      raise newRateLimited("api.github.com", 0, 0)
    let (code, lines) = runCheck(catalogText("a/one"), limited)
    check code == ExitLimited
    check code != ExitProblems
    check lines.said("WARNING  GitHub's request limit was reached")
    check lines[^1] == "The check is incomplete. Run it again later; this is not a pass."
    check not lines.said("passed,")

  test "no arguments fails":
    var lines: seq[string]
    check checkCatalogs(newSeq[string](), noNetwork,
                        proc (line: string) = lines.add line) == ExitProblems
    check lines == @[CheckUsage]

suite "check-catalog command":
  test "it needs no library":
    var outLines, errLines: seq[string]
    let onOut = proc (s: string) = outLines.add s
    let onErr = proc (s: string) = errLines.add s
    let code = runCli(["check-catalog"], nil, outLine = onOut, errLine = onErr)
    check code == 1
    check outLines == @[CheckUsage]
    check errLines.len == 0

  test "it is listed in the help":
    var outLines: seq[string]
    let onOut = proc (s: string) = outLines.add s
    check runCli(["--help"], nil, outLine = onOut) == 0
    check "check-catalog" in outLines.join("\n")

  test "the program entry never opens the user's library":
    withTempRoot folder:
      withEnv("XDG_DATA_HOME", folder / "data"):
        check runCliMain(["check-catalog"]) == 1
      check not dirExists(folder / "data")

suite "catalog check against the fake GitHub":
  setup:
    fake.clearRoutes()
    clearListingSizes()
    let client = fake.newTestClient()
  teardown:
    free(client)

  test "a release with a verified AppImage passes":
    let entry = %*{
      "tag_name": "v1.0", "prerelease": false, "draft": false,
      "assets": [{"name": "One-1.0-x86_64.AppImage",
                  "browser_download_url":
                    "https://github.com/a/one/releases/download/v1.0/One-1.0-x86_64.AppImage",
                  "size": 100, "digest": "sha256:" & repeat('0', 64)}]}
    fake.route("api.github.com/repos/a/one/releases/latest", reply(200, $entry))
    fake.route("api.github.com/repos/a/one/releases?per_page=20&page=1",
               reply(200, $(%*[entry])))
    let (code, lines) = runCheck(catalogText("a/one"), discoverWith(client))
    checkpoint lines.join("\n")
    check code == ExitOk
    check lines[^1] == "1 passed, 0 with problems."

  test "a repository without a release fails":
    let (code, lines) = runCheck(catalogText("a/gone"), discoverWith(client))
    check code == ExitProblems
    check lines.said("PROBLEM  a/gone: ")

suite "community catalog":
  test "parses without skipped or ignored entries":
    let parsed = catalogfile.read(Community)
    check parsed.skipped.len == 0
    check parsed.ignored.len == 0
    check parsed.entries.len > 0

  test "is in alphabetical order by name":
    let names = catalogfile.read(Community).entries.mapIt(it.name.toLower)
    for i in 1 ..< names.len:
      checkpoint names[i - 1] & " / " & names[i]
      check cmp(names[i - 1], names[i]) <= 0

  test "does not repeat the example catalog":
    let builtin = exampleRepos()
    check builtin.len > 0
    for entry in catalogfile.read(Community).entries:
      checkpoint entry.repo
      check entry.repo.toLowerAscii notin builtin

  test "the published example catalog is the bundled one":
    check readFile(Published) == ExampleCatalogText

suite "token for the larger request limit":
  proc seenToken(useToken: bool): seq[tuple[host, auth: string]] =
    fake.clearRoutes()
    fake.route("api.github.com/x", reply(200, "{}"))
    fake.route("github.com/x", reply(200, "{}"))
    withEnv([("GITHUB_TOKEN", some("secret")), ("APPGLIDER_GITHUB_TOKEN", none(string))]):
      let client = fake.newTestClient(useToken = useToken)
      try:
        discard client.request("https://api.github.com/x")
        discard client.request("https://github.com/x")
      finally:
        free(client)
    for s in fake.requests: result.add (s.host, s.header("authorization"))

  test "a token goes only to the API":
    check seenToken(true) == @[("api.github.com", "Bearer secret"), ("github.com", "")]

  test "without asking for it, no token is sent":
    check seenToken(false) == @[("api.github.com", ""), ("github.com", "")]

  test "redirects to another host drop credentials and validators":
    for (location, kept) in [("https://github.com/o/r", false),
                             ("https://api.github.com/repositories/1", true)]:
      fake.clearRoutes()
      fake.route("api.github.com/repos/o/r",
                 reply(302, headers = {"Location": location}))
      fake.route(location["https://".len .. ^1], reply(200, "{}"))
      withEnv([("GITHUB_TOKEN", some("secret")), ("APPGLIDER_GITHUB_TOKEN", none(string))]):
        let client = fake.newTestClient(useToken = true)
        try:
          discard client.request("https://api.github.com/repos/o/r", etag = "\"e\"")
        finally:
          free(client)
      let seen = fake.requests
      require seen.len == 2
      checkpoint location
      check seen[1].header("authorization") == (if kept: "Bearer secret" else: "")
      check seen[1].header("if-none-match") == (if kept: "\"e\"" else: "")
      check seen[1].header("user-agent").startsWith("AppGlider/")

stopFake(fake)
