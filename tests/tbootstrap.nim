## Unit tests for `src/appglider/bootstrap.nim`.

import std/[options, os, unittest]
import appglider/bootstrap
import appglider/core/[preferences, qtini]
import appglider/github/http
import appglider/install/library
import ./[fakegithub, helpers]

suite "dataDir":
  test "uses absolute XDG_DATA_HOME directly":
    withTempRoot(root):
      let fakeHome = root / "home"
      let xdgData = root / "xdg-data"
      withEnv([("HOME", some(fakeHome)), ("XDG_DATA_HOME", some(xdgData))]):
        check dataDir() == xdgData / "appglider"

  test "falls back to ~/.local/share/appglider when XDG_DATA_HOME is relative, empty or unset":
    withTempRoot(root):
      let fakeHome = root / "home"
      let expected = fakeHome / ".local" / "share" / "appglider"
      for val in [some("relative/data"), some("./data"), some(""), none(string)]:
        withEnv([("HOME", some(fakeHome)), ("XDG_DATA_HOME", val)]):
          check dataDir() == expected

suite "openLibrary":
  test "wires default appsDir, empty commands, cacheDir, token absence and runningImage":
    withTempRoot(root):
      let fakeHome = root / "home"
      let dataRoot = root / "data"
      withEnv([
        ("HOME", some(fakeHome)),
        ("XDG_DATA_HOME", some(root / "xdg-data")),
        ("XDG_CONFIG_HOME", some(root / "xdg-config")),
        ("APPGLIDER_GITHUB_TOKEN", none(string)),
        ("GITHUB_TOKEN", none(string)),
        ("APPIMAGE", none(string)),
        ("APPDIR", none(string)),
      ]):
        let settings = parseQtIni("")
        let (lib, client) = openLibrary(dataRoot, settings)
        defer:
          free(lib)
          free(client)

        check lib.dataDir == dataRoot
        check lib.appsDir == dataRoot / "apps"
        check lib.cacheDir == dataRoot / "release-cache"
        check lib.installCommands == InstallCommands(before: "", after: "")
        check lib.client() == client
        check not client.hasToken
        check lib.runningImage != nil
        check lib.runningImage() == ""

  test "wires custom appsDir, install commands, cacheDir, token and runningImage from settings and env":
    withTempRoot(root):
      let fake = startFake()
      defer: fake.stopFake()

      let fakeHome = root / "home"
      let dataRoot = root / "data"
      let customApps = root / "custom-apps"
      let exeDir = parentDir(getAppFilename())
      let fakeAppImage = root / "AppGlider-1.0.0-x86_64.AppImage"

      var settings = parseQtIni("")
      settings.setInstallFolder(customApps)
      settings.setInstallCommands(InstallCommands(
        before: "echo before-hook",
        after: "echo after-hook",
      ))

      fake.route("api.github.com/repos/o/r", reply(
        200,
        headers = [("ETag", "\"v1\"")],
        body = "{\"ok\":true}",
      ))

      withEnv([
        ("HOME", some(fakeHome)),
        ("XDG_DATA_HOME", some(root / "xdg-data")),
        ("XDG_CONFIG_HOME", some(root / "xdg-config")),
        ("APPGLIDER_GITHUB_TOKEN", some("tok-test")),
        ("GITHUB_TOKEN", none(string)),
        ("APPIMAGE", some(fakeAppImage)),
        ("APPDIR", some(exeDir)),
      ]):
        let (lib, client) = openLibrary(dataRoot, settings)
        defer:
          free(lib)
          free(client)

        check lib.appsDir == customApps
        check lib.installCommands == InstallCommands(
          before: "echo before-hook",
          after: "echo after-hook",
        )
        check lib.cacheDir == dataRoot / "release-cache"
        check lib.client() == client
        check client.hasToken
        check lib.runningImage() == normalizedPath(absolutePath(fakeAppImage))

        client.setTestOrigin(fake.port)
        check client.readMetadata("https://api.github.com/repos/o/r") == "{\"ok\":true}"
        check fileExists(lib.cacheDir / "etags.json")
        check fake.requests.len == 1
        check fake.requests[0].header("authorization") == "Bearer tok-test"

        withEnv([("APPDIR", some(root / "unrelated-dir"))]):
          check lib.runningImage() == ""
