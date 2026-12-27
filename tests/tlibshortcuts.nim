## Library menu entry, desktop metadata, launch options and icon tests split from
## tlibrary.nim.

import std/[json, options, os, sequtils, strutils, tables, unittest]
import appglider/core/[cancel, catalog, shlex]
import appglider/install/[desktopentry, launchoptions, library, records, shortcuts]
from appglider/install/libraryshortcuts import isPastDefaultIcon
import ./[fakegithub, helpers, libfixture]

var fake = startFake()

proc root(installed: Installed): string = parentDir(parentDir(installed.path))

proc officeGroups(): Groups =
  keepKnown(parseGroups("[Desktop Entry]\nCategories=Office;\nMimeType=application/pdf;\n" &
                        "Exec=app %F\nActions=new;\n[Desktop Action new]\nName=New\n" &
                        "Exec=app --new\n")).get

proc reads(lib: Library, groups: Option[Groups]): ref seq[string] =
  ## Makes the AppImage runtime report `groups`; the files it was asked to read are listed.
  result = new(seq[string])
  let seen = result
  lib.extract = proc (path: string, a: App, environment: seq[(string, string)]
                     ): Option[Groups] =
    seen[].add path
    groups


suite "menu entries":
  setup:
    let e = newLibEnv(fake)
    let lib = e.lib
    let shortcut = lib.desktopDir / ("appglider-" & app.id & ".desktop")
    proc menuName(): string =
      for line in readFile(shortcut).splitLines:
        if line.startsWith("Name="): return line
  teardown:
    e.close()

  test "the menu name is plain without a clash":
    discard e.install("1.0.0")
    check menuName() == "Name=PhotoCraft"

  test "the menu name gets a suffix for user and system clashes":
    let system = e.root / "share" / "applications"
    lib.systemDataDirs = @[system]
    write(lib.desktopDir / "other.desktop", "[Desktop Entry]\nName=photocraft\n")
    discard e.install("1.0.0")
    check menuName() == "Name=PhotoCraft (AppGlider)"
    removeFile(lib.desktopDir / "other.desktop")
    check lib.shortcuts.refreshShortcutNames() == 1
    check menuName() == "Name=PhotoCraft"
    write(system / "sys.desktop", "[Desktop Entry]\nName=PHOTOCRAFT\n")
    check lib.shortcuts.refreshShortcutNames() == 1
    check menuName() == "Name=PhotoCraft (AppGlider)"
    check lib.shortcuts.refreshShortcutNames() == 0

  test "the menu name ignores hidden and AppGlider entries":
    let system = e.root / "share" / "applications"
    lib.systemDataDirs = @[system]
    for (name, extra) in [("a", "NoDisplay=true\n"), ("b", "Hidden=true\n")]:
      write(system / (name & ".desktop"), "[Desktop Entry]\nName=PhotoCraft\n" & extra)
    write(lib.desktopDir / "appglider.desktop",
          "[Desktop Entry]\nName=PhotoCraft\nX-AppGlider=true\n")
    discard e.install("1.0.0")
    check menuName() == "Name=PhotoCraft"

  test "the menu name ignores a system entry hidden by a user copy":
    let system = e.root / "share" / "applications"
    lib.systemDataDirs = @[system]
    write(system / "photo.desktop", "[Desktop Entry]\nName=PhotoCraft\n")
    write(lib.desktopDir / "photo.desktop", "[Desktop Entry]\nName=PhotoCraft\nNoDisplay=true\n")
    discard e.install("1.0.0")
    check menuName() == "Name=PhotoCraft"

  test "a name refresh keeps foreign files and actions":
    discard e.install("1.0.0")
    writeFile(shortcut, readFile(shortcut) & "\n[Desktop Action new]\nName=PhotoCraft\nExec=x\n")
    let other = lib.desktopDir / "other.desktop"
    write(other, "[Desktop Entry]\nName=PhotoCraft\n")
    let before = readFile(other)
    check lib.shortcuts.refreshShortcutNames() == 1
    check menuName() == "Name=PhotoCraft (AppGlider)"
    check "[Desktop Action new]\nName=PhotoCraft\nExec=x" in readFile(shortcut)
    check readFile(other) == before

  test "the menu shortcut tracks the active version without duplicates":
    let first = e.install("1.0.0")
    check "Name=PhotoCraft\n" in readFile(shortcut)
    check first.path in readFile(shortcut)
    let second = e.install("1.1.0")
    check listed(lib.desktopDir, "").filterIt(it.endsWith(".desktop")) ==
      @[extractFilename(shortcut)]
    check second.path in readFile(shortcut)
    check first.path notin readFile(shortcut)
    lib.rollback(app)
    check first.path in readFile(shortcut)
    removeFile(shortcut)
    discard lib.shortcuts.createShortcut(app)
    check first.path in readFile(shortcut)
    check listed(lib.desktopDir, "").filterIt(it.endsWith(".desktop")) ==
      @[extractFilename(shortcut)]

  test "reopening preserves the library and shortcut ownership":
    let installed = e.install("1.0.0")
    check readFile(root(installed) / ".appglider") == "AppGlider\n" & app.id & "\n" &
      app.repo & "\n"
    let state = readFile(lib.dataDir / "library.json")
    writeFile(shortcut, readFile(shortcut).replace("Name=PhotoCraft",
                                                   "Name=Outdated application label"))
    let again = e.reopened()
    check same(again.scan()[app.id], installed)
    discard again.shortcuts.createShortcut(app)
    check "Name=PhotoCraft\n" in readFile(shortcut)
    check readFile(lib.dataDir / "library.json") == state
    check listed(lib.desktopDir, "").filterIt(it.endsWith(".desktop")) ==
      @[extractFilename(shortcut)]

  test "shortcut repair and uninstall preserve other shortcuts":
    discard e.install("1.0.0")
    writeFile(shortcut, "[Desktop Entry]\nName=Someone else's shortcut\n")
    let contents = readFile(shortcut)
    raisesWith(OSError, "not owned"):
      discard lib.shortcuts.createShortcut(app)
    let original = lib.desktopDir / "ai.storyteller.photocraft.desktop"
    writeFile(original, "[Desktop Entry]\nName=PhotoCraft from another installer\n")
    discard lib.remove(app)
    check readFile(shortcut) == contents
    check "another installer" in readFile(original)

  test "uninstall removes only own menu entries that launch the removed AppImage":
    let first = e.install("1.0.0")
    let second = e.install("1.1.0")
    let directory = lib.desktopDir
    proc entry(name, execLine: string, own = true): string =
      result = directory / name
      let marker = if own: "X-AppGlider=true\n" else: ""
      writeFile(result, "[Desktop Entry]\nName=" & name & "\n" & execLine & "\n" & marker)
    let oldVersion = entry("old-version.desktop", "Exec=" & first.path & " %U")
    let withEnv = entry("with-env.desktop", "Exec=env A=1 \"" & second.path & "\" %F")
    let foreign = entry("ai.storyteller.photocraft.desktop", "Exec=\"" & second.path & "\" %F",
                        false)
    let otherApp = entry("other.desktop", "Exec=\"/usr/bin/other\" %F")
    let otherEnv = entry("other-env.desktop", "Exec=env A=1 /usr/bin/other %F")
    let noCommand = entry("none.desktop", "Terminal=false")
    let broken = entry("broken.desktop", "Exec=\"unterminated")
    discard lib.remove(app)
    check not fileExists(oldVersion)
    check not fileExists(withEnv)
    for kept in [foreign, otherApp, otherEnv, noCommand, broken]: check fileExists(kept)

  test "shortcut repair preserves existing and dangling symlink targets":
    discard e.install("1.0.0")
    let target = e.external / "foreign.desktop"
    let contents = "[Desktop Entry]\nName=Foreign\nX-AppGlider=true\n"
    for existing in [true, false]:
      if existing: writeFile(target, contents)
      else: removeFile(target)
      removeFile(shortcut)
      createSymlink(target, shortcut)
      raisesWith(OSError, "not owned"):
        discard lib.shortcuts.createShortcut(app)
      check symlinkExists(shortcut)
      check fileExists(target) == existing
      if existing: check readFile(target) == contents


suite "menu details and launch options (deferred from tshortcuts)":
  setup:
    let e = newLibEnv(fake)
    let lib = e.lib
    let shortcut = lib.desktopDir / ("appglider-" & app.id & ".desktop")
  teardown:
    e.close()

  test "an install writes the app's own details":
    let seen = lib.reads(some(officeGroups()))
    var lockFree = false
    let inner = lib.extract
    lib.extract = proc (path: string, a: App, environment: seq[(string, string)]
                       ): Option[Groups] =
      libLockedFor(lib, 0.2):  # the library lock is free while reading
        lockFree = true
      inner(path, a, environment)
    let installed = e.install("1.0.0")
    check seen[].len == 1
    check lockFree
    check seen[0] != installed.path  # read from the verified download
    let text = readFile(shortcut)
    for line in ["Categories=Office;\n", "MimeType=application/pdf;\n", "Actions=new;\n",
                 "X-AppGlider-Metadata=2\n"]:
      check line in text
    check "Graphics" notin text

  test "without details the entry is a working utility entry":
    let installed = e.install("1.0.0")
    let text = readFile(shortcut)
    check "Categories=Utility;\n" in text
    check "Exec=\"env\" \"APPIMAGELAUNCHER_DISABLE=1\" \"" & installed.path & "\" %F\n" in text

  test "a failed activation keeps the cache of the active version":
    let installed = e.install("1.0.0")
    lib.shortcuts.collectDesktopMetadata(app, installed.path, installed.path)  # no details yet
    discard lib.reads(some(officeGroups()))
    lib.shortcuts.collectDesktopMetadata(app, installed.path, installed.path)
    let cache = lib.dataDir / "desktop" / (app.id & ".json")
    let before = readFile(cache)
    let other = keepKnown(parseGroups("[Desktop Entry]\nCategories=Game;\n")).get
    discard lib.reads(some(other))
    lib.failWith("save", "disk full")
    let data = appimageBytes("1.1.0")
    let release = releaseFor(app, "1.1.0", data)
    fake.serve(release, data)
    raisesWith(OSError, "disk full"):
      discard lib.install(app, release, nil, noProgress)
    lib.testHook = nil
    check readFile(cache) == before
    discard lib.shortcuts.createShortcut(app)
    check "Categories=Office;" in readFile(shortcut)

  test "a rollback reads the previous version":
    discard e.install("1.0.0")
    discard e.install("1.1.0")
    let seen = lib.reads(some(officeGroups()))
    lib.rollback(app)
    check seen[].len == 1
    check "Categories=Office;" in readFile(shortcut)

  test "an uninstall removes the cache":
    let installed = e.install("1.0.0")
    discard lib.reads(some(officeGroups()))
    lib.shortcuts.collectDesktopMetadata(app, installed.path, installed.path)
    let cache = lib.dataDir / "desktop" / (app.id & ".json")
    check fileExists(cache)
    discard lib.remove(app)
    check not fileExists(cache)

  test "the desktop database is refreshed after changes when available":
    let tools = e.root / "tools"
    createDir(tools)
    let log = e.root / "database.log"
    discard script(tools, "update-desktop-database", "echo \"$@\" >> " & quoteShell(log) & "\n")
    withEnv("PATH", tools):
      discard e.install("1.0.0")
    check readFile(log).strip == lib.desktopDir
    withEnv("PATH", e.root / "none"):
      lib.updateDesktopDatabase()  # nothing to run, nothing raised

  test "a cancelled roll back refresh leaves the roll back done":
    let first = e.install("1.0.0")
    discard e.install("1.1.0")
    let tools = e.root / "tools"
    createDir(tools)
    let log = e.root / "database.log"
    discard script(tools, "update-desktop-database", "echo run >> " & quoteShell(log) & "\n")
    let token = newCancelToken()
    defer: free(token)
    token.cancel()
    withEnv("PATH", tools):
      lib.rollback(app, token)
    check lib.records[app.id].path == first.path
    check not fileExists(log)

  test "options persist per app and clear cleanly":
    let path = lib.dataDir / "launch-options.json"
    check lib.launchOptions(app.id) == LaunchOptions()
    lib.setLaunchOptions(app.id, LaunchOptions())
    check not fileExists(path)
    let options = LaunchOptions(arguments: @["--a", "b c"], environment: @[("X", "1")])
    lib.setLaunchOptions(app.id, options)
    check parseJson(readFile(path)) == %*{app.id: {"args": ["--a", "b c"], "env": {"X": "1"}}}
    check loadLaunchOptions(path)[app.id] == options
    lib.setLaunchOptions(app.id, LaunchOptions())
    check parseJson(readFile(path)) == newJObject()
    raisesWith(ValueError, "not in the catalog"):
      lib.setLaunchOptions("nothing", options)

  test "a corrupt launch options file is preserved and reported":
    let path = lib.dataDir / "launch-options.json"
    createDir(lib.dataDir)
    for text in ["{", """{"a": 1}""", """{"a": {"env": {"1x": "y"}}}""",
                 """{"a": {"args": [1]}}"""]:
      writeFile(path, text)
      raisesWith(ValueError, "file was preserved"):
        lib.setLaunchOptions(app.id, LaunchOptions(arguments: @["x"]))
      check readFile(path) == text

  test "saving rewrites an existing shortcut and never creates one":
    let installed = e.install("1.0.0")
    lib.setLaunchOptions(app.id, LaunchOptions(arguments: @["--x"],
                                               environment: @[("A", "b")]))
    var line = ""
    for item in readFile(shortcut).splitLines:
      if item.startsWith("Exec="): line = item
    check shlexSplit(line[5 .. ^1]) ==
      @["env", "APPIMAGELAUNCHER_DISABLE=1", "A=b", installed.path, "--x", "%F"]
    removeFile(shortcut)
    lib.setLaunchOptions(app.id, LaunchOptions(arguments: @["--y"]))
    check not fileExists(shortcut)

  test "saving leaves a foreign entry alone and reports nothing lost":
    discard e.install("1.0.0")
    writeFile(shortcut, "[Desktop Entry]\nName=Mine\n")
    lib.setLaunchOptions(app.id, LaunchOptions(arguments: @["--y"]))
    check readFile(shortcut) == "[Desktop Entry]\nName=Mine\n"
    check lib.launchOptions(app.id).arguments == @["--y"]

  test "removing a repository forgets its options":
    lib.setLaunchOptions(app.id, LaunchOptions(arguments: @["--x"]))
    lib.removeRepository(app.id)
    check parseJson(readFile(lib.dataDir / "launch-options.json")) == newJObject()

  test "the desktop database refresh can be left to the caller":
    let tools = e.root / "tools"
    createDir(tools)
    let log = e.root / "database.log"
    discard script(tools, "update-desktop-database", "echo run >> " & quoteShell(log) & "\n")
    withEnv("PATH", tools):
      lib.setLaunchOptions(app.id, LaunchOptions(arguments: @["--a"]), false)
      check not fileExists(log)
      lib.setLaunchOptions(app.id, LaunchOptions(arguments: @["--b"]))
      check readFile(log).splitLines.filterIt(it.len > 0).len == 1

  test "options are not part of a catalog export":
    let before = lib.exportEntries()
    lib.setLaunchOptions(app.id, LaunchOptions(arguments: @["--secret"],
                                               environment: @[("TOKEN", "hunter2")]))
    check lib.exportEntries() == before
    check "hunter2" notin $before


suite "icons (test_icons)":
  setup:
    let e = newLibEnv(fake, stocked = false)
    let lib = e.lib
    let svg = "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"64\" height=\"64\">" &
              "<path d=\"M0 0H64V64H0Z\" fill=\"#39b3d7\"/></svg>"
    let item = customApp("owner/example-app")
  teardown:
    e.close()

  test "a saved icon survives a restart and a failed replacement":
    lib.addRepository(item)
    lib.setIcon(item, some(svg))
    let path = lib.iconPath(item)
    let original = readFile(path)
    check path != lib.defaultIcon
    let again = e.reopened()
    check again.iconPath(item) == path
    check again.apps[^1] == item
    again.failWith("icon", "Disk full")
    raisesWith(OSError, "Disk full"):
      again.setIcon(item, some(svg.replace("39b3d7", "112233")))
    again.testHook = nil
    raisesWith(ValueError, "image"):
      again.setIcon(item, some("not an image"))
    check readFile(path) == original
    lib.setIcon(item, none(string))
    check not fileExists(path)
    check lib.iconPath(item) == lib.defaultIcon
    lib.removeRepository(item.id)
    check not fileExists(path)

  test "unknown and symlinked icon locations are preserved":
    raisesWith(ValueError, "not in the library"):
      lib.setIcon(item, some(svg))
    lib.addRepository(item)
    createDir(e.root / "outside")
    createDir(lib.dataDir)
    createSymlink(e.root / "outside", lib.dataDir / "icons")
    raisesWith(ValueError, "symbolic link"):
      lib.setIcon(item, some(svg))
    check lib.iconPath(item) == lib.defaultIcon
    check listed(e.root / "outside", "").len == 0

  test "changing or resetting an icon refreshes an installed app's menu shortcut":
    let e2 = newLibEnv(fake)
    defer: e2.close()
    let lib2 = e2.lib
    discard e2.install("1.0.0")
    let shortcut = lib2.desktopDir / ("appglider-" & app.id & ".desktop")
    check fileExists(shortcut)
    lib2.setIcon(app, some(svg), refreshDatabase = false)
    let customPath = lib2.iconPath(app)
    let customBytes = readFile(customPath)
    check ("Icon=" & customPath) in readFile(shortcut)
    check not lib2.usesDefaultIcon(app)
    lib2.setIcon(app, none(string), refreshDatabase = false)
    check ("Icon=" & customPath) in readFile(shortcut)
    check readFile(customPath) != customBytes
    check readFile(customPath) == readFile(lib2.defaultIcon)
    check lib2.usesDefaultIcon(app)


suite "AppGlider's own icon in earlier releases":
  test "copies of an earlier default icon are replaced, other icons are not":
    let e = newLibEnv(fake)
    defer: e.close()
    let lib = e.lib
    let icons = lib.dataDir / "icons"
    let past = readFile(currentSourcePath.parentDir / "fixtures/icons/past-default.png")
    check isPastDefaultIcon(past)
    check not isPastDefaultIcon(past[0 .. ^2] & "x")
    let old = customApp("owner/old-copy")
    let own = customApp("owner/own-icon")
    let linked = customApp("owner/linked-icon")
    for app in [old, own, linked]: lib.addRepository(app)
    createDir(icons)
    let sameSize = past[0 .. ^2] & "x"
    writeFile(icons / (old.id & ".png"), past)
    writeFile(icons / (own.id & ".png"), sameSize)
    writeFile(e.root / "outside.png", past)
    createSymlink(e.root / "outside.png", icons / (linked.id & ".png"))
    check not lib.usesDefaultIcon(old)

    check lib.refreshDefaultIcons() == 1
    check lib.usesDefaultIcon(old)
    check readFile(icons / (own.id & ".png")) == sameSize
    check readFile(e.root / "outside.png") == past
    check lib.refreshDefaultIcons() == 0

suite "shortcut and icon regressions":
  test "setIcon accepts a copy of the app taken before it changed":
    let e = newLibEnv(fake)
    defer: e.close()
    let lib = e.lib
    discard e.install("1.0.0")
    let old = lib.apps.filterIt(it.id == app.id)[0]
    lib.setReleasePreference(app.id, not old.includePrereleases)
    let svg = "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"64\" height=\"64\">" &
              "<path d=\"M0 0H64V64H0Z\" fill=\"#39b3d7\"/></svg>"
    lib.setIcon(old, some(svg), refreshDatabase = false)
    check not lib.usesDefaultIcon(old)
    lib.setIcon(old, none(string), refreshDatabase = false)
    check lib.usesDefaultIcon(old)
    discard lib.moveRepository(app.id, "someone/moved-" & app.id)
    lib.setIcon(old, some(svg), refreshDatabase = false)
    let shortcut = lib.desktopDir / ("appglider-" & app.id & ".desktop")
    check ("Icon=" & lib.iconPath(old)) in readFile(shortcut)
    check not lib.usesDefaultIcon(old)


fake.stopFake()
