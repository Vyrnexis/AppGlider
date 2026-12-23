## Unit tests for the AppGlider CLI (`src/appglider_cli.nim`).

import std/[json, options, os, sequtils, strutils, tables, unittest]
import appglider/version
import appglider/core/catalog
import appglider/install/[hooks, library]
import appglider_cli
import ./[fakegithub, libfixture]

var fake = startFake()

type
  CliResult = object
    code: int
    stdout: seq[string]
    stderr: seq[string]

proc run(lib: Library, args: varargs[string]): CliResult =
  var outLines: seq[string]
  var errLines: seq[string]
  let onOut = proc (s: string) = outLines.add s
  let onErr = proc (s: string) = errLines.add s
  let code = runCli(args, lib, outLine = onOut, errLine = onErr)
  CliResult(code: code, stdout: outLines, stderr: errLines)

proc offer(target: App, version: string, extra = ""): string =
  let data = appimageBytes(if extra.len > 0: extra else: target.id & "-" & version)
  let rel = releaseFor(target, version, data)
  fake.serve(rel, data)
  fake.routeLatest(target, rel)
  data

suite "usage, help, version and argument errors":
  setup:
    let e = newLibEnv(fake, stocked = false)
    let lib = e.lib
  teardown:
    e.close()

  test "--help and -h print usage and exit 0":
    for flag in ["--help", "-h"]:
      let r = lib.run(flag)
      check r.code == 0
      check r.stderr.len == 0
      let text = r.stdout.join("\n")
      check "Usage:" in text
      check "list" in text
      check "add" in text
      check "install" in text
      check "update" in text
      check "check" in text

  test "--version and -v print AppGlider version and exit 0":
    for flag in ["--version", "-v"]:
      let r = lib.run(flag)
      check r.code == 0
      check r.stderr.len == 0
      check r.stdout == @["AppGlider " & appVersion]

  test "missing command exits 2":
    let r = lib.run()
    check r.code == 2
    check r.stdout.len == 0
    check "Usage:" in r.stderr.join("\n")

  test "unknown command exits 2":
    let r = lib.run("frobnicate")
    check r.code == 2
    check r.stdout.len == 0
    check "Unknown command" in r.stderr.join("\n")

  test "missing and extra arguments exit 2":
    check lib.run("list", "extra").code == 2
    check lib.run("add").code == 2
    check lib.run("add", "owner/one", "owner/two").code == 2
    check lib.run("install").code == 2
    check lib.run("install", "a", "b").code == 2
    check lib.run("update").code == 2
    check lib.run("update", "--all", "photocraft").code == 2
    check lib.run("update", "a", "b").code == 2
    check lib.run("check", "a", "b").code == 2
    check lib.run("--help", "extra").code == 2
    check lib.run("--version", "extra").code == 2

  test "invalid flags and missing flag values exit 2":
    check lib.run("add", "owner/repo", "--bogus").code == 2
    check lib.run("add", "owner/repo", "--name").code == 2
    check lib.run("add", "owner/repo", "--build").code == 2
    check lib.run("add", "owner/repo", "--description").code == 2
    check lib.run("install", "--bogus").code == 2
    check lib.run("update", "--bogus").code == 2
    check lib.run("check", "--bogus").code == 2

suite "list command":
  setup:
    let e = newLibEnv(fake, stocked = false)
    let lib = e.lib
  teardown:
    e.close()

  test "empty library prints plain message":
    let r = lib.run("list")
    check r.code == 0
    check r.stderr.len == 0
    check r.stdout == @["No applications in library."]

  test "populated library shows installed, not installed, missing, held and preview markers":
    let first = customApp("example/alpha", "Alpha", includePrereleases = true)
    let second = customApp("example/beta", "Beta")
    let third = customApp("example/gamma", "Gamma")
    lib.addRepository(first)
    lib.addRepository(second)
    lib.addRepository(third)

    # Install first and hold it.
    discard e.install("1.2.3", target = first)
    lib.setUpdateHold(first.id, true)

    # Install second then delete its AppImage so it shows as missing.
    let missingInst = e.install("0.9.0", target = second)
    removeFile(missingInst.path)

    let r = lib.run("list")
    check r.code == 0
    check r.stderr.len == 0
    check r.stdout.len == 3

    check first.id in r.stdout[0]
    check "Alpha" in r.stdout[0]
    check "1.2.3" in r.stdout[0]
    check "example/alpha" in r.stdout[0]
    check "[preview]" in r.stdout[0]
    check "[held]" in r.stdout[0]

    check second.id in r.stdout[1]
    check "Beta" in r.stdout[1]
    check "missing" in r.stdout[1]
    check "example/beta" in r.stdout[1]

    check third.id in r.stdout[2]
    check "Gamma" in r.stdout[2]
    check "not installed" in r.stdout[2]
    check "example/gamma" in r.stdout[2]

  test "a version that could not be read is listed as unknown":
    let target = customApp("example/alpha", "Alpha")
    lib.addRepository(target)
    discard e.install("1.0.0", target = target)
    var saved = lib.records
    saved[target.id].version = some("0.0")
    lib.saveRecords(saved)
    check "\tunknown\t" in lib.run("list").stdout[0]

  test "list displays manual app filename":
    let localApp = manualApp("Local Tool", "LocalTool-1.0.AppImage")
    lib.saveRepositories(@[localApp])
    let r = lib.run("list")
    check r.code == 0
    check r.stdout.len == 1
    check localApp.id in r.stdout[0]
    check "Local Tool" in r.stdout[0]
    check "LocalTool-1.0.AppImage" in r.stdout[0]

suite "add command":
  setup:
    let e = newLibEnv(fake, stocked = false)
    let lib = e.lib
  teardown:
    e.close()

  test "adds valid owner/repo":
    let r = lib.run("add", "example/cool-tool")
    check r.code == 0
    check r.stderr.len == 0
    check r.stdout == @["Added Cool Tool (github-example__cool-tool)"]
    check lib.apps.len == 1
    check lib.apps[0].repo == "example/cool-tool"

  test "normalizes GitHub URL and applies options":
    let r = lib.run(
      "add", "https://github.com/Example/MyApp/releases",
      "--name", "My Custom App",
      "--preview",
      "--build", "MyApp-{version}-x86_64.AppImage",
      "--description", "Handy utility"
    )
    check r.code == 0
    check r.stderr.len == 0
    check r.stdout == @["Added My Custom App (github-example__myapp)"]
    check lib.apps.len == 1
    let added = lib.apps[0]
    check added.repo == "example/myapp"
    check added.name == "My Custom App"
    check added.includePrereleases
    check added.buildVariant == "MyApp-{version}-x86_64.AppImage"
    check added.description == "Handy utility"

  test "supports --flag=value syntax":
    let r = lib.run(
      "add", "example/inline",
      "--name=Inline App",
      "--build=Inline-{version}.AppImage",
      "--description=Inline description"
    )
    check r.code == 0
    check lib.apps.len == 1
    check lib.apps[0].name == "Inline App"
    check lib.apps[0].buildVariant == "Inline-{version}.AppImage"
    check lib.apps[0].description == "Inline description"

  test "refuses duplicate repository with exit 1":
    check lib.run("add", "example/dup").code == 0
    let r = lib.run("add", "EXAMPLE/DUP")
    check r.code == 1
    check r.stdout.len == 0
    check "already in the catalog" in r.stderr.join("\n")

  test "refuses AppGlider own repository with exit 1":
    let r = lib.run("add", OwnRepo)
    check r.code == 1
    check r.stdout.len == 0
    check r.stderr.join("\n") == OwnRepoNote

suite "check command":
  setup:
    let e = newLibEnv(fake, stocked = false)
    let lib = e.lib
    let first = customApp("example/one", "One")
    let second = customApp("example/two", "Two")
    lib.addRepository(first)
    lib.addRepository(second)
  teardown:
    e.close()

  test "single app check: not installed, update available, up to date":
    discard offer(first, "1.0.0")
    let r1 = lib.run("check", first.id)
    check r1.code == 0
    check r1.stdout == @[first.id & ": not installed -> 1.0.0"]

    discard e.install("1.0.0", target = first)
    let r2 = lib.run("check", first.repo.toUpperAscii)
    check r2.code == 0
    check r2.stdout == @[first.id & ": up to date (1.0.0)"]

    # Clear release cache so the newer release is fetched.
    removeDir(lib.cacheDir)
    discard offer(first, "2.0.0")
    let r3 = lib.run("check", first.id)
    check r3.code == 0
    check r3.stdout == @[first.id & ": 1.0.0 -> 2.0.0"]

  test "check all prints all apps and continues past per-app errors":
    discard e.install("1.0.0", target = second)
    # first has no route -> 404 (per-app error), second succeeds.
    discard offer(second, "1.5.0")
    let r = lib.run("check")
    check r.code == 1
    check r.stderr.len == 1
    check first.id in r.stderr[0]
    check r.stdout == @[second.id & ": 1.0.0 -> 1.5.0"]

  test "check all stops early on rate limit":
    fake.route("api.github.com/repos/" & first.repo & "/releases/latest",
               reply(429, "", [("Retry-After", "600")]))
    fake.route("github.com/" & first.repo & "/releases",
               reply(429, "", [("Retry-After", "600")]))
    discard offer(second, "1.0.0")
    let r = lib.run("check")
    check r.code == 1
    check r.stdout.len == 0
    check r.stderr.len == 1
    check "request limit" in r.stderr[0]
    check fake.hits("api.github.com/repos/" & second.repo & "/releases/latest") == 0

suite "install command":
  setup:
    let e = newLibEnv(fake, stocked = false)
    let lib = e.lib
    let target = customApp("example/paint", "Paint")
    lib.addRepository(target)
  teardown:
    e.close()

  test "downloads, verifies and installs by id or repo":
    let payload = offer(target, "1.0.0")
    let r = lib.run("install", target.id)
    check r.code == 0
    check r.stderr.len == 0
    let scanned = lib.scan()
    check target.id in scanned
    check scanned[target.id].version == some("1.0.0")
    check readFile(scanned[target.id].path) == payload
    check r.stdout == @["Installed Paint 1.0.0 -> " & scanned[target.id].path]

  test "refuses tampered checksum with exit 1 and installs nothing":
    let good = appimageBytes("good payload")
    let tampered = appimageBytes("evil payload")
    doAssert good.len == tampered.len
    let rel = releaseFor(target, "1.0.0", good)
    fake.routeLatest(target, rel)
    fake.serve(rel, tampered)

    let r = lib.run("install", target.repo)
    check r.code == 1
    check r.stdout.len == 0
    check "checksum" in r.stderr.join("\n").toLowerAscii
    check lib.scan().len == 0

  test "unknown app exits 1 with plain error":
    let r = lib.run("install", "does-not-exist")
    check r.code == 1
    check r.stdout.len == 0
    check "Application not found" in r.stderr.join("\n")

  test "install prints after-install warnings to stderr":
    discard offer(target, "1.0.0")
    lib.setInstallCommands(hooks.InstallCommands(after: "false"))
    let r = lib.run("install", target.id)
    check r.code == 0
    check r.stdout.len == 1
    check r.stdout[0].startsWith("Installed Paint 1.0.0 -> ")
    check r.stderr.anyIt("Warning:" in it)

suite "update command":
  setup:
    let e = newLibEnv(fake, stocked = false)
    let lib = e.lib
    let first = customApp("example/one", "One")
    let second = customApp("example/two", "Two")
    let third = customApp("example/three", "Three")
    lib.addRepository(first)
    lib.addRepository(second)
    lib.addRepository(third)
  teardown:
    e.close()

  test "update <id> updates to newer release and is no-op when up to date":
    discard e.install("1.0.0", target = first)
    discard offer(first, "1.1.0")
    let r1 = lib.run("update", first.id)
    check r1.code == 0
    check r1.stderr.len == 0
    check r1.stdout == @["Updated One 1.0.0 -> 1.1.0"]
    check lib.scan()[first.id].version == some("1.1.0")

    let r2 = lib.run("update", first.id)
    check r2.code == 0
    check r2.stderr.len == 0
    check r2.stdout == @["One is up to date (1.1.0)"]

  test "update <id> fails when app is not installed":
    let r = lib.run("update", first.id)
    check r.code == 1
    check r.stdout.len == 0
    check "not installed" in r.stderr.join("\n")

  test "update --all updates multiple apps and skips held apps":
    discard e.install("1.0.0", target = first)
    discard e.install("1.0.0", target = second)
    discard e.install("1.0.0", target = third)
    lib.setUpdateHold(third.id, true)

    discard offer(first, "1.2.0")
    discard offer(second, "2.0.0")
    discard offer(third, "3.0.0")

    let r = lib.run("update", "--all")
    check r.code == 0
    check r.stderr.len == 0
    check r.stdout == @[
      "Updated One 1.0.0 -> 1.2.0",
      "Updated Two 1.0.0 -> 2.0.0",
    ]
    check lib.scan()[first.id].version == some("1.2.0")
    check lib.scan()[second.id].version == some("2.0.0")
    check lib.scan()[third.id].version == some("1.0.0")

  test "update --all skips running portable apps and continues":
    let inst = e.install("1.0.0", target = first)
    discard e.install("1.0.0", target = second)
    createDir(inst.path & ".config")
    lib.runningCheck = proc (path: string): bool = path == inst.path

    discard offer(first, "1.1.0")
    discard offer(second, "1.1.0")

    let r = lib.run("update", "--all")
    check r.code == 0
    check r.stderr.len == 0
    check "Skipped One (running)" in r.stdout
    check "Updated Two 1.0.0 -> 1.1.0" in r.stdout
    check lib.scan()[first.id].version == some("1.0.0")
    check lib.scan()[second.id].version == some("1.1.0")

  test "update --all reports errors and after-install warnings cleanly":
    discard e.install("1.0.0", target = first)
    discard e.install("1.0.0", target = second)
    # first fails (404), second succeeds with a failing after-install command (warning).
    discard offer(second, "1.1.0")
    lib.setInstallCommands(hooks.InstallCommands(after: "false"))

    let r = lib.run("update", "--all")
    check r.code == 1
    check "Updated Two 1.0.0 -> 1.1.0" in r.stdout
    check r.stderr.anyIt("Warning (Two):" in it)
    check r.stderr.anyIt("Error (One):" in it)

  test "update --all stops on rate limit and exits 1":
    discard e.install("1.0.0", target = first)
    discard e.install("1.0.0", target = second)
    fake.route("api.github.com/repos/" & first.repo & "/releases/latest",
               reply(429, "", [("Retry-After", "600")]))
    fake.route("github.com/" & first.repo & "/releases",
               reply(429, "", [("Retry-After", "600")]))
    discard offer(second, "1.1.0")

    let r = lib.run("update", "--all")
    check r.code == 1
    check r.stdout.len == 0
    check r.stderr.anyIt("Stopped:" in it and "request limit" in it)
    check lib.scan()[second.id].version == some("1.0.0")

  test "update --all prints message when all apps are up to date":
    discard e.install("1.0.0", target = first)
    discard offer(first, "1.0.0")
    let r = lib.run("update", "--all")
    check r.code == 0
    check r.stderr.len == 0
    check r.stdout == @["All applications are up to date."]

  test "update --all reports build choice required cleanly":
    discard e.install("1.0.0", target = first)
    let dataA = appimageBytes("build-a")
    let dataB = appimageBytes("build-b")
    let relA = releaseNamed(first, "1.2.0", "One-1.2.0-ubuntu22.AppImage", dataA)
    let relB = releaseNamed(first, "1.2.0", "One-1.2.0-ubuntu24.AppImage", dataB)
    let payload = %*{
      "tag_name": "v1.2.0",
      "prerelease": false,
      "assets": [
        {"name": relA.name, "browser_download_url": relA.url,
         "size": relA.size, "digest": "sha256:" & relA.sha256},
        {"name": relB.name, "browser_download_url": relB.url,
         "size": relB.size, "digest": "sha256:" & relB.sha256},
      ],
    }
    fake.route("api.github.com/repos/" & first.repo & "/releases/latest",
               reply(200, $payload))
    let r = lib.run("update", "--all")
    check r.code == 0
    check r.stderr.anyIt("Build choice required for One:" in it)
    check lib.scan()[first.id].version == some("1.0.0")

stopFake(fake)
