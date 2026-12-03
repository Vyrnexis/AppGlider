## Ported from the Python tests that drive `install/shortcuts` without the GUI:
## test_desktopentry.py EntryTextTests, test_launch_options.py MenuMetadataTests and
## StartupRefreshTests, and the shortcut, launcher, autostart and menu-name cases of
## test_library.py. The Library is replaced by a `ShortcutContext` over temporary folders
## with a pre-placed fake AppImage and record; the AppImage runtime is replaced by an
## `extract` callback, and update-desktop-database, kioclient and gio by scripts on a
## temporary PATH.
##
## Deferred to tlibrary (they need Library.install, rollback, remove, set_launch_options or
## the library lock): MenuMetadata `install_writes_the_apps_own_details` (the read-from-the-
## download part is covered here), `failed_activation_keeps_the_cache_of_the_active_version`,
## `rollback_reads_the_previous_version`, `uninstall_removes_the_cache`, the database
## refresh after install; LaunchOptions `saving_rewrites_an_existing_shortcut_and_never_
## creates_one`, `saving_leaves_a_foreign_entry_alone`, `the_desktop_database_refresh_can_
## be_left_to_the_caller`; library `menu_shortcut_tracks_active_version` (rollback part),
## `reopen_preserves_library_and_shortcut_ownership` (scan part),
## `shortcut_repair_and_uninstall_preserve_other_shortcuts` (remove part),
## `uninstall_removes_only_own_menu_entries` (remove part; the matching is covered here),
## `terminal_apps_launch_through_the_desktop` (the launch part), menu names after install.
## Not ported: `the_menu_is_scanned_once_for_the_whole_refresh` (needs a spy on the scan),
## `failed_shortcut_write_preserves_the_previous_entry` (Python patches os.replace; here a
## read-only folder stands in).

import std/[json, options, os, posix, sets, sequtils, strutils, tables, times, unittest]
import appglider/core/[cancel, catalog]
import appglider/install/[appimage, desktopentry, launchoptions, records, shortcuts]
import ./helpers

const
  Sample = """[Desktop Entry]
Type=Application
Name=PhotoCraft
Exec=photocraft --no-sandbox %U
TryExec=photocraft
Icon=photocraft
DBusActivatable=true
Path=/tmp
NoDisplay=true
X-Custom=yes
Comment=Edit photos
Categories=Graphics;2DGraphics;Bad Item;$(evil);;Graphics;
MimeType=image/png;image/jpeg;x-scheme-handler/photo;bad value;
Keywords=photo;edit;
StartupWMClass=PhotoCraft
StartupNotify=true
Actions=new;bad/id;broken;
[Desktop Action new]
Name=New image
Exec=photocraft --new %f
[Desktop Action bad/id]
Name=Skipped
Exec=photocraft --skipped
[Desktop Action broken]
Name=No command
"""
  OldEntry = "[Desktop Entry]\nType=Application\nName=Old\nExec=x %F\n" &
             "Categories=Graphics;\nX-AppGlider=true\n"
  Icon = "PNG bytes of the AppGlider icon"

let app = App(id: "photocraft", name: "PhotoCraft", repo: "storytold/photocraft",
              assetStem: "photocraft")

proc officeGroups(): Groups =
  keepKnown(parseGroups("[Desktop Entry]\nCategories=Office;\nMimeType=application/pdf;\n" &
                        "Exec=app %F\nActions=new;\n[Desktop Action new]\nName=New\n" &
                        "Exec=app --new\n")).get

proc terminalGroups(): Groups =
  keepKnown(parseGroups("[Desktop Entry]\nExec=ms %F\nTerminal=true\n")).get

proc imageBytes(tag = "image"): string =
  ## Enough of a type 2 AppImage for `checkAppImage`.
  var head = newString(64)
  for i, c in "\x7fELF\x02\x01": head[i] = c
  head[8] = 'A'; head[9] = 'I'; head[10] = '\x02'
  head[18] = if hostCPU == "arm64": '\xb7' else: '>'
  head & tag

type Env = ref object
  root: string
  ctx: ShortcutContext
  records: Table[string, Installed]
  groups: Option[Groups]  ## what the fake runtime reports
  reads: seq[string]  ## the files the fake runtime was asked to read
  held: int

proc newEnv(): Env =
  let e = Env(root: tempRoot("appglider-shortcuts-"), records: initTable[string, Installed]())
  e.ctx = newShortcutContext(e.root / "data", e.root / "desktop", e.root / "autostart",
                             taskbarIcon = Icon)
  e.ctx.apps = proc (): seq[App] = @[app]
  e.ctx.records = proc (): Table[string, Installed] = e.records
  e.ctx.extract = proc (path: string, a: App, env: seq[(string, string)]): Option[Groups] =
    e.reads.add path
    e.groups
  e.ctx.lock = proc (action: proc () {.closure.}) =
    inc e.held
    try: action() finally: dec e.held
  e

proc cleanup(e: Env) = removeDir(e.root)

proc shortcutFile(e: Env): string = e.ctx.desktopDir / "appglider-photocraft.desktop"

proc place(e: Env, version: string, managed = true): string =
  ## A fake AppImage in the library's layout, recorded as installed.
  let path = e.root / "data" / "apps" / app.id / version / "photocraft.AppImage"
  createDir(parentDir(path))
  writeFile(path, imageBytes(version))
  e.records[app.id] = Installed(path: path, version: some(version), managed: managed)
  path

proc write(path, text: string) =
  createDir(parentDir(path))
  writeFile(path, text)

proc mainName(e: Env): string =
  for line in readFile(e.shortcutFile).splitLines:
    if line.startsWith("Name="): return line

proc script(dir, name, body: string): string =
  result = dir / name
  writeFile(result, "#!/bin/sh\n" & body)
  setFilePermissions(result, {fpUserRead, fpUserWrite, fpUserExec})

template withPath(value: string, body: untyped) =
  let saved = getEnv("PATH")
  putEnv("PATH", value)
  try: body
  finally: putEnv("PATH", saved)

template withEnv(name, value: string, body: untyped) =
  let had = existsEnv(name)
  let saved = getEnv(name)
  putEnv(name, value)
  try: body
  finally:
    if had: putEnv(name, saved) else: delEnv(name)

template raisesWith(exc: typedesc, part: string, body: untyped) =
  var raised = false
  try:
    body
  except exc as err:
    raised = true
    check part in err.msg
  check raised

proc entries(folder: string): seq[string] =
  for _, p in walkDir(folder):
    if p.endsWith(".desktop"): result.add p

suite "entry text":
  test "without metadata the entry is plain but marked":
    let text = shortcutText(app, "/apps/a b.AppImage", "/i.png", none(DesktopMetadata),
                            LaunchOptions())
    check "Name=PhotoCraft\n" in text
    check "Exec=\"env\" \"APPIMAGELAUNCHER_DISABLE=1\" \"/apps/a b.AppImage\" %F\n" in text
    check "Categories=Utility;\n" in text
    check "X-AppGlider=true\nX-AppGlider-Metadata=2\n" in text
    check "MimeType" notin text
    check "Graphics" notin text

  test "metadata fills the descriptive keys only":
    let meta = metadataFromGroups(keepKnown(parseGroups(Sample)).get)
    let text = shortcutText(app, "/apps/p.AppImage", "/i.png", some(meta), LaunchOptions())
    for line in [
        "Name=PhotoCraft", "Comment=Edit photos",
        "Exec=\"env\" \"APPIMAGELAUNCHER_DISABLE=1\" \"/apps/p.AppImage\" %U",
        "Icon=/i.png", "Terminal=false", "Categories=Graphics;2DGraphics;",
        "MimeType=image/png;image/jpeg;x-scheme-handler/photo;", "Keywords=photo;edit;",
        "StartupWMClass=PhotoCraft", "StartupNotify=true", "Actions=new;",
        "[Desktop Action new]", "Name=New image",
        "Exec=\"env\" \"APPIMAGELAUNCHER_DISABLE=1\" \"/apps/p.AppImage\" \"--new\""]:
      check (line & "\n") in text
    for unwanted in ["TryExec", "DBusActivatable", "NoDisplay", "X-Custom", "Path="]:
      check unwanted notin text

  test "launch options shape the exec lines":
    let meta = metadataFromGroups(keepKnown(parseGroups(Sample)).get)
    let options = LaunchOptions(arguments: @["--profile", "a b", "50%"],
                                environment: @[("GTK_THEME", "Adwaita:dark")])
    let text = shortcutText(app, "/apps/p.AppImage", "/i.png", some(meta), options)
    check "Exec=\"env\" \"APPIMAGELAUNCHER_DISABLE=1\" \"GTK_THEME=Adwaita:dark\" " &
          "\"/apps/p.AppImage\" \"--profile\" \"a b\" \"50%%\" %U\n" in text
    check "Exec=\"env\" \"APPIMAGELAUNCHER_DISABLE=1\" \"GTK_THEME=Adwaita:dark\" " &
          "\"/apps/p.AppImage\" \"--new\"\n" in text

  test "a launch variable replaces the built-in one in place":
    let options = LaunchOptions(environment: @[("APPIMAGELAUNCHER_DISABLE", "0"), ("A", "b")])
    let text = shortcutText(app, "/p", "/i.png", none(DesktopMetadata), options)
    check "Exec=\"env\" \"APPIMAGELAUNCHER_DISABLE=0\" \"A=b\" \"/p\" %F\n" in text

  test "a name, a terminal flag and notify false are written":
    let meta = metadataFromGroups(keepKnown(parseGroups(
      "[Desktop Entry]\nTerminal=true\nStartupNotify=false\nExec=x\n")).get)
    let text = shortcutText(app, "/p", "/i.png", some(meta), LaunchOptions(),
                            some("PhotoCraft (AppGlider)"))
    check "Name=PhotoCraft (AppGlider)\n" in text
    check "Terminal=true\n" in text
    check "StartupNotify=false\n" in text

suite "command lines":
  test "shortcut commands quote special characters and reject control characters":
    check desktopExec(["/a path/100%/app", "-m"]) == "\"/a path/100%%/app\" \"-m\""
    check desktopExec(["a\"$`\\b"]) ==
      "\"a" & "\\\\" & "\"" & "\\\\" & "$" & "\\\\" & "`" & "\\\\\\\\" & "b\""
    raisesWith(ValueError, "control characters"):
      discard desktopExec(["/bad\npath"])
    raisesWith(ValueError, "control characters"):
      discard desktopExec(["/bad\x7fpath"])

  test "launcher commands bypass AppImageLauncher":
    check launcherExec(["/home/a b/AppGlider.AppImage"]) ==
      "\"env\" \"APPIMAGELAUNCHER_DISABLE=1\" \"/home/a b/AppGlider.AppImage\""

  test "the program is found past an env prefix":
    check execTarget(@["env", "A=1", "B=2", "/x/app", "--a"]) == "/x/app"
    check execTarget(@["env", "/x/app"]) == "/x/app"
    check execTarget(@["/x/app", "A=1"]) == "/x/app"
    check execTarget(@["env"]) == ""
    check execTarget(newSeq[string]()) == ""

suite "menu entry":
  test "the entry is written for a managed app and never for another":
    let e = newEnv()
    defer: e.cleanup()
    raisesWith(ValueError, "Install this app with AppGlider first."):
      discard e.ctx.createShortcut(app)
    let path = e.place("1.0.0", managed = false)
    raisesWith(ValueError, "Install this app"):
      discard e.ctx.createShortcut(app)
    e.records[app.id].managed = true
    check e.ctx.createShortcut(app) == "PhotoCraft"
    let text = readFile(e.shortcutFile)
    check "Exec=\"env\" \"APPIMAGELAUNCHER_DISABLE=1\" \"" & path & "\" %F\n" in text
    check "Icon=" & e.root / "data" / "icons" / "photocraft.png" & "\n" in text
    check e.held == 0

  test "without details the entry is a working utility entry":
    let e = newEnv()
    defer: e.cleanup()
    let path = e.place("1.0.0")
    discard e.ctx.createShortcut(app)
    let text = readFile(e.shortcutFile)
    check "Categories=Utility;\n" in text
    check "Exec=\"env\" \"APPIMAGELAUNCHER_DISABLE=1\" \"" & path & "\" %F\n" in text
    check not fileExists(e.ctx.metadataPath(app))

  test "the menu entry tracks the active version without duplicates":
    let e = newEnv()
    defer: e.cleanup()
    let first = e.place("1.0.0")
    discard e.ctx.createShortcut(app)
    check "Name=PhotoCraft\n" in readFile(e.shortcutFile)
    check first in readFile(e.shortcutFile)
    let second = e.place("1.1.0")
    discard e.ctx.createShortcut(app)
    check entries(e.ctx.desktopDir) == @[e.shortcutFile]
    check second in readFile(e.shortcutFile)
    check first notin readFile(e.shortcutFile)
    removeFile(e.shortcutFile)
    discard e.ctx.createShortcut(app)
    check entries(e.ctx.desktopDir) == @[e.shortcutFile]

  test "the app's own details come from the verified download":
    let e = newEnv()
    defer: e.cleanup()
    e.groups = some(officeGroups())
    let installed = e.place("1.0.0")
    let download = e.root / "download.AppImage"
    moveFile(installed, download)
    let read = e.ctx.readDesktopMetadata(app, download, installed)
    check read.isSome
    check e.reads == @[download]
    moveFile(download, installed)  # the move keeps the size and time the stamp holds
    e.ctx.saveDesktopMetadata(app, read)
    discard e.ctx.createShortcut(app)
    let text = readFile(e.shortcutFile)
    check "Categories=Office;\n" in text
    check "MimeType=application/pdf;\n" in text
    check "Actions=new;\n" in text
    check "X-AppGlider-Metadata=2\n" in text
    check "Graphics" notin text

  test "cached details do not apply to a changed file":
    let e = newEnv()
    defer: e.cleanup()
    e.groups = some(officeGroups())
    let path = e.place("1.0.0")
    e.ctx.collectDesktopMetadata(app, path, path)
    e.groups = none(Groups)
    discard e.ctx.createShortcut(app)
    check "Categories=Office;" in readFile(e.shortcutFile)
    writeFile(path, imageBytes("changed in place, longer"))
    discard e.ctx.createShortcut(app)
    check "Categories=Utility;" in readFile(e.shortcutFile)

  test "repair reads the details when none are saved, once":
    let e = newEnv()
    defer: e.cleanup()
    discard e.place("1.0.0")
    e.groups = some(officeGroups())
    discard e.ctx.createShortcut(app)
    discard e.ctx.createShortcut(app)  # saved now: not read again
    check e.reads.len == 1
    check "Categories=Office;" in readFile(e.shortcutFile)

  test "tampered cache values are sanitised again":
    let e = newEnv()
    defer: e.cleanup()
    e.groups = some(officeGroups())
    let path = e.place("1.0.0")
    e.ctx.collectDesktopMetadata(app, path, path)
    let cache = e.ctx.metadataPath(app)
    let data = parseJson(readFile(cache))
    data["groups"]["Desktop Entry"]["Categories"] = %"Office;\nExec=evil"
    writeFile(cache, $data)
    e.groups = none(Groups)
    discard e.ctx.createShortcut(app)
    let text = readFile(e.shortcutFile)
    check "evil" notin text
    check "Categories=Utility;" in text
    writeFile(cache, "not json")
    discard e.ctx.createShortcut(app)
    check "Categories=Utility;" in readFile(e.shortcutFile)

  test "the cache is keyed by path, size and mtime_ns":
    let e = newEnv()
    defer: e.cleanup()
    e.groups = some(officeGroups())
    let path = e.place("1.0.0")
    e.ctx.collectDesktopMetadata(app, path, path)
    let data = parseJson(readFile(e.ctx.metadataPath(app)))
    check data["path"].getStr == path
    check data["size"].getInt == getFileSize(path)
    check data["mtime_ns"].getBiggestInt ==
      int64(getLastModificationTime(path).toUnix) * 1_000_000_000 +
      int64(getLastModificationTime(path).nanosecond)
    check toSeq(data.keys) == @["path", "size", "mtime_ns", "groups"]
    check e.ctx.desktopMetadata(app, path).isSome
    check e.ctx.desktopMetadata(app, path & "x").isNone

  test "details that match are not read again and none removes the cache":
    let e = newEnv()
    defer: e.cleanup()
    e.groups = some(officeGroups())
    let path = e.place("1.0.0")
    e.ctx.collectDesktopMetadata(app, path, path)
    check e.ctx.readDesktopMetadata(app, path, path).isNone
    check fileExists(e.ctx.metadataPath(app))
    writeFile(path, imageBytes("a different file entirely"))
    e.groups = none(Groups)
    e.ctx.collectDesktopMetadata(app, path, path)
    check not fileExists(e.ctx.metadataPath(app))

  test "a linked cache folder or file is never trusted or written":
    let e = newEnv()
    defer: e.cleanup()
    e.groups = some(officeGroups())
    let path = e.place("1.0.0")
    let elsewhere = e.root / "elsewhere"
    createDir(elsewhere)
    createDir(e.ctx.dataDir)
    createSymlink(elsewhere, e.ctx.dataDir / "desktop")
    e.ctx.collectDesktopMetadata(app, path, path)
    check toSeq(walkDir(elsewhere)).len == 0
    check e.ctx.desktopMetadata(app, path).isNone

  test "an oversized cache is ignored":
    let e = newEnv()
    defer: e.cleanup()
    e.groups = some(officeGroups())
    let path = e.place("1.0.0")
    e.ctx.collectDesktopMetadata(app, path, path)
    let cache = e.ctx.metadataPath(app)
    writeFile(cache, readFile(cache) & ' '.repeat(300 * 1024))
    check e.ctx.desktopMetadata(app, path).isNone

  test "launch options are read from the options file":
    let e = newEnv()
    defer: e.cleanup()
    let path = e.place("1.0.0")
    setLaunchOptions(e.ctx.launchOptionsPath, app.id,
                     LaunchOptions(arguments: @["--x"], environment: @[("A", "b")]))
    discard e.ctx.createShortcut(app)
    check "Exec=\"env\" \"APPIMAGELAUNCHER_DISABLE=1\" \"A=b\" \"" & path & "\" \"--x\" %F\n" in
      readFile(e.shortcutFile)
    writeFile(e.ctx.launchOptionsPath, "not json")  # launching reports it; the entry is plain
    discard e.ctx.createShortcut(app)
    check "\"" & path & "\" %F\n" in readFile(e.shortcutFile)

  test "foreign and symlinked entries are refused":
    let e = newEnv()
    defer: e.cleanup()
    discard e.place("1.0.0")
    write(e.shortcutFile, "[Desktop Entry]\nName=Someone else's shortcut\n")
    raisesWith(OSError, "not owned"):
      discard e.ctx.createShortcut(app)
    check readFile(e.shortcutFile) == "[Desktop Entry]\nName=Someone else's shortcut\n"
    let target = e.root / "foreign.desktop"
    for existing in [true, false]:
      removeFile(e.shortcutFile)
      removeFile(target)
      if existing: writeFile(target, "[Desktop Entry]\nName=Foreign\nX-AppGlider=true\n")
      createSymlink(target, e.shortcutFile)
      raisesWith(OSError, "not owned"):
        discard e.ctx.createShortcut(app)
      check symlinkExists(e.shortcutFile)
      check fileExists(target) == existing

  test "a linked icon folder or icon is left untouched":
    let e = newEnv()
    defer: e.cleanup()
    discard e.place("1.0.0")
    createDir(e.ctx.dataDir)
    createDir(e.root / "icons-elsewhere")
    createSymlink(e.root / "icons-elsewhere", e.ctx.dataDir / "icons")
    raisesWith(OSError, "symbolic link"):
      discard e.ctx.createShortcut(app)
    check toSeq(walkDir(e.root / "icons-elsewhere")).len == 0

  test "a failed write keeps the previous entry and leaves no temporary file":
    if getuid() == 0: skip()
    else:
      let e = newEnv()
      defer:
        discard chmod(e.ctx.desktopDir.cstring, 0o755)
        e.cleanup()
      discard e.place("1.0.0")
      discard e.ctx.createShortcut(app)
      let before = readFile(e.shortcutFile)
      discard e.place("1.1.0")
      discard chmod(e.ctx.desktopDir.cstring, 0o555)
      expect OSError:
        discard e.ctx.createShortcut(app)
      discard chmod(e.ctx.desktopDir.cstring, 0o755)
      check readFile(e.shortcutFile) == before
      for _, p in walkDir(e.ctx.desktopDir):
        check not extractFilename(p).startsWith(".")

suite "menu names":
  test "the name is plain without a clash":
    let e = newEnv()
    defer: e.cleanup()
    discard e.place("1.0.0")
    discard e.ctx.createShortcut(app)
    check e.mainName == "Name=PhotoCraft"

  test "user and system clashes add a suffix and refresh follows them":
    let e = newEnv()
    defer: e.cleanup()
    let system = e.root / "share" / "applications"
    e.ctx.systemDataDirs = @[system]
    write(e.ctx.desktopDir / "other.desktop", "[Desktop Entry]\nName=photocraft\n")
    discard e.place("1.0.0")
    discard e.ctx.createShortcut(app)
    check e.mainName == "Name=PhotoCraft (AppGlider)"
    removeFile(e.ctx.desktopDir / "other.desktop")
    check e.ctx.refreshShortcutNames() == 1
    check e.mainName == "Name=PhotoCraft"
    write(system / "sys.desktop", "[Desktop Entry]\nName=PHOTOCRAFT\n")
    check e.ctx.refreshShortcutNames() == 1
    check e.mainName == "Name=PhotoCraft (AppGlider)"
    check e.ctx.refreshShortcutNames() == 0

  test "hidden and AppGlider's own entries are ignored":
    let e = newEnv()
    defer: e.cleanup()
    let system = e.root / "share" / "applications"
    e.ctx.systemDataDirs = @[system]
    write(system / "a.desktop", "[Desktop Entry]\nName=PhotoCraft\nNoDisplay=true\n")
    write(system / "b.desktop", "[Desktop Entry]\nName=PhotoCraft\nHidden=true\n")
    write(e.ctx.desktopDir / "appglider.desktop",
          "[Desktop Entry]\nName=PhotoCraft\nX-AppGlider=true\n")
    discard e.place("1.0.0")
    discard e.ctx.createShortcut(app)
    check e.mainName == "Name=PhotoCraft"

  test "a system entry hidden by a user copy is ignored":
    let e = newEnv()
    defer: e.cleanup()
    let system = e.root / "share" / "applications"
    e.ctx.systemDataDirs = @[system]
    write(system / "photo.desktop", "[Desktop Entry]\nName=PhotoCraft\n")
    write(e.ctx.desktopDir / "photo.desktop",
          "[Desktop Entry]\nName=PhotoCraft\nNoDisplay=true\n")
    discard e.place("1.0.0")
    discard e.ctx.createShortcut(app)
    check e.mainName == "Name=PhotoCraft"

  test "the name refresh keeps foreign files and actions":
    let e = newEnv()
    defer: e.cleanup()
    discard e.place("1.0.0")
    discard e.ctx.createShortcut(app)
    writeFile(e.shortcutFile, readFile(e.shortcutFile) &
              "\n[Desktop Action new]\nName=PhotoCraft\nExec=x\n")
    let other = e.ctx.desktopDir / "other.desktop"
    write(other, "[Desktop Entry]\nName=PhotoCraft\n")
    let before = readFile(other)
    check e.ctx.refreshShortcutNames() == 1
    check e.mainName == "Name=PhotoCraft (AppGlider)"
    check "[Desktop Action new]\nName=PhotoCraft\nExec=x" in readFile(e.shortcutFile)
    check readFile(other) == before

  test "an undecodable or oversized foreign entry is skipped":
    let e = newEnv()
    defer: e.cleanup()
    write(e.ctx.desktopDir / "bad.desktop", "[Desktop Entry]\nName=\xff\xfe\n")
    write(e.ctx.desktopDir / "good.desktop", "[Desktop Entry]\nName=Other\n")
    write(e.ctx.desktopDir / "big.desktop",
          "[Desktop Entry]\nName=Big\n#" & 'x'.repeat(MaxDesktopBytes))
    write(e.ctx.desktopDir / "plain.txt", "[Desktop Entry]\nName=Txt\n")
    createSymlink(e.ctx.desktopDir / "good.desktop", e.ctx.desktopDir / "link.desktop")
    check e.ctx.foreignNames() == toHashSet(["other"])

  test "names are compared case-folded":
    let e = newEnv()
    defer: e.cleanup()
    write(e.ctx.desktopDir / "s.desktop", "[Desktop Entry]\nName=Stra\xc3\x9fe\n")
    check menuName(App(name: "STRASSE"), e.ctx.foreignNames()) == "STRASSE (AppGlider)"

suite "startup refresh":
  test "old entries are upgraded once and missing ones stay missing":
    let e = newEnv()
    defer: e.cleanup()
    e.groups = some(officeGroups())
    let path = e.place("1.0.0")
    withPath(e.root / "nobin"):
      write(e.shortcutFile, OldEntry)
      check e.ctx.refreshShortcuts() == 1
      check e.ctx.refreshShortcuts() == 0
    check e.reads.len == 1
    let text = readFile(e.shortcutFile)
    check "Categories=Office;" in text
    check path in text
    check entries(e.ctx.desktopDir) == @[e.shortcutFile]
    removeFile(e.shortcutFile)
    e.reads.setLen 0
    check e.ctx.refreshShortcuts() == 0
    check e.reads.len == 0
    check not fileExists(e.shortcutFile)

  test "the desktop database is refreshed after changes, once":
    let e = newEnv()
    defer: e.cleanup()
    discard e.place("1.0.0")
    write(e.shortcutFile, OldEntry)
    let bin = e.root / "bin"
    createDir(bin)
    discard script(bin, "update-desktop-database", "echo \"$@\" >> \"" & e.root / "calls" & "\"\n")
    withPath(bin & ":" & getEnv("PATH")):
      check e.ctx.refreshShortcuts() == 1
      check e.ctx.refreshShortcuts() == 0
    check readFile(e.root / "calls") == e.ctx.desktopDir & "\n"

  test "entries from the previous marker gain the launcher bypass":
    let e = newEnv()
    defer: e.cleanup()
    let path = e.place("1.0.0")
    write(e.shortcutFile, OldEntry.replace("Exec=x %F", "Exec=\"" & path & "\" %F") &
                          "X-AppGlider-Metadata=1\n")
    check e.ctx.refreshShortcuts() == 1
    check "Exec=\"env\" \"APPIMAGELAUNCHER_DISABLE=1\" \"" & path & "\" %F\n" in
      readFile(e.shortcutFile)

  test "foreign and symlinked entries are not touched":
    let e = newEnv()
    defer: e.cleanup()
    e.groups = some(officeGroups())
    discard e.place("1.0.0")
    for kind in ["foreign", "link"]:
      if fileExists(e.shortcutFile) or symlinkExists(e.shortcutFile): removeFile(e.shortcutFile)
      if kind == "foreign":
        write(e.shortcutFile, "[Desktop Entry]\nName=Mine\n")
      else:
        let target = e.root / "elsewhere.desktop"
        writeFile(target, OldEntry)
        createSymlink(target, e.shortcutFile)
      let before = readFile(e.shortcutFile)
      check e.ctx.refreshShortcuts() == 0
      check readFile(e.shortcutFile) == before
      check symlinkExists(e.shortcutFile) == (kind == "link")

  test "unmanaged and uninstalled apps are skipped":
    let e = newEnv()
    defer: e.cleanup()
    e.groups = some(officeGroups())
    discard e.place("1.0.0", managed = false)
    write(e.shortcutFile, OldEntry)
    check e.ctx.refreshShortcuts() == 0
    e.records.clear()
    check e.ctx.refreshShortcuts() == 0
    check e.reads.len == 0
    check readFile(e.shortcutFile) == OldEntry

  test "an app whose file is not an AppImage is skipped":
    let e = newEnv()
    defer: e.cleanup()
    let path = e.place("1.0.0")
    writeFile(path, "not an appimage")
    write(e.shortcutFile, OldEntry)
    check e.ctx.refreshShortcuts() == 0
    check readFile(e.shortcutFile) == OldEntry

  test "a cancelled refresh stops before the next app":
    let e = newEnv()
    defer: e.cleanup()
    discard e.place("1.0.0")
    write(e.shortcutFile, OldEntry)
    let token = newCancelToken()
    defer: token.free()
    token.cancel()
    check e.ctx.refreshShortcuts(token) == 0
    check readFile(e.shortcutFile) == OldEntry

suite "record loads":
  test "creating and refreshing shortcuts read the records no more than needed":
    let e = newEnv()
    defer: e.cleanup()
    e.groups = some(officeGroups())
    discard e.place("1.0.0")
    var loads = 0
    var second = app
    second.id = "vectorcraft"
    e.ctx.apps = proc (): seq[App] = @[app, second]
    e.ctx.records = proc (): Table[string, Installed] =
      inc loads
      e.records
    withPath(e.root / "nobin"):
      discard e.ctx.createShortcut(app)
      check loads == 2  # one to read the AppImage, one under the lock
      loads = 0
      check e.ctx.refreshShortcuts() == 0
      check loads == 1

suite "desktop database":
  test "the tool runs on the menu folder when it exists":
    let e = newEnv()
    defer: e.cleanup()
    let bin = e.root / "bin"
    createDir(bin)
    discard script(bin, "update-desktop-database", "echo \"$@\" >> \"" & e.root / "calls" & "\"\n")
    withPath(bin & ":" & getEnv("PATH")):
      e.ctx.updateDesktopDatabase()
    check readFile(e.root / "calls") == e.ctx.desktopDir & "\n"

  test "a missing tool, a failing tool and a hanging tool are fine":
    let e = newEnv()
    defer: e.cleanup()
    let bin = e.root / "bin"
    createDir(bin)
    withPath(bin):
      e.ctx.updateDesktopDatabase()
    discard script(bin, "update-desktop-database", "exit 3\n")
    withPath(bin):
      e.ctx.updateDesktopDatabase()
    discard script(bin, "update-desktop-database", "sleep 30\n")
    let saved = databaseMillis
    databaseMillis = 200
    defer: databaseMillis = saved
    let started = epochTime()
    withPath(bin & ":" & getEnv("PATH")):
      e.ctx.updateDesktopDatabase()
    check epochTime() - started < 5

  test "a cancelled token stops a hanging tool or keeps it from starting":
    let e = newEnv()
    defer: e.cleanup()
    let bin = e.root / "bin"
    let marker = e.root / "started"
    createDir(bin)
    discard script(bin, "update-desktop-database", ": > \"" & marker & "\"\nsleep 30\n")
    let token = newCancelToken()
    defer: token.free()
    let started = epochTime()
    var canceller: Thread[(CancelToken, string)]
    withPath(bin & ":" & getEnv("PATH")):
      createThread(canceller, cancelOnceStarted, (token, marker))
      e.ctx.updateDesktopDatabase(token)
      joinThread(canceller)
      check fileExists(marker)
      removeFile(marker)
      e.ctx.updateDesktopDatabase(token)
    check not fileExists(marker)
    check epochTime() - started < 5

  test "the tool runs directly with a cleaned environment":
    let e = newEnv()
    defer: e.cleanup()
    let bin = e.root / "bin"
    let dump = e.root / "env"
    createDir(bin)
    discard script(
      bin,
      "update-desktop-database",
      "printf '%s|%s|%s|%s\\n' \"$APPIMAGE\" \"$LD_LIBRARY_PATH\" " &
      "\"$APPIMAGELAUNCHER_DISABLE\" \"$1\" > \"" & dump & "\"\n",
    )
    withEnv("APPIMAGE", "/fake/AppGlider.AppImage"):
      withEnv("LD_LIBRARY_PATH", "/tmp/.mount_fake/usr/lib"):
        withPath(bin & ":" & getEnv("PATH")):
          e.ctx.updateDesktopDatabase()
    check readFile(dump).strip == "||1|" & e.ctx.desktopDir

suite "launcher shortcut":
  test "the launcher shortcut is stable and preserves foreign entries":
    let e = newEnv()
    defer: e.cleanup()
    let args = ["/usr/bin/nim", "-O", "-m", "appglider"]
    let shortcut = e.ctx.createLauncherShortcut(args)
    let text = readFile(shortcut)
    check "Name=AppGlider\n" in text
    check desktopExec(args) in text
    check "Categories=Utility;\nStartupWMClass=" & AppId & "\nX-AppGlider=true\n" in text
    check readFile(e.ctx.dataDir / "icons" / "appglider.png") == Icon
    check e.ctx.createLauncherShortcut(args) == shortcut
    check entries(e.ctx.desktopDir) == @[shortcut]
    writeFile(shortcut, "[Desktop Entry]\nName=Someone else's shortcut\n")
    raisesWith(OSError, "another application"):
      discard e.ctx.createLauncherShortcut(args)
    check "Someone else's shortcut" in readFile(shortcut)

  test "a packaged shortcut accepts an image path with spaces":
    let e = newEnv()
    defer: e.cleanup()
    let shortcut = e.ctx.createLauncherShortcut(["/home/a b/AppGlider.AppImage"])
    check "Exec=\"env\" \"APPIMAGELAUNCHER_DISABLE=1\" \"/home/a b/AppGlider.AppImage\"\n" in
      readFile(shortcut)

  test "refresh keeps a working shortcut unless a newer image takes over":
    let e = newEnv()
    defer: e.cleanup()
    let (old, newer) = (e.root / "old.AppImage", e.root / "new.AppImage")
    writeFile(old, "old")
    writeFile(newer, "new")
    setLastModificationTime(old, fromUnix(1000))
    setLastModificationTime(newer, fromUnix(2000))
    let shortcut = e.ctx.refreshLauncherShortcut([old], packaged = true)
    check desktopExec([old]) in readFile(shortcut)
    let development = ["/project/.venv/bin/python", "-O", "-m", "appglider"]
    discard e.ctx.refreshLauncherShortcut(development, packaged = false)
    check desktopExec([old]) in readFile(shortcut)
    discard e.ctx.refreshLauncherShortcut([newer], packaged = true)
    check desktopExec([newer]) in readFile(shortcut)
    discard e.ctx.refreshLauncherShortcut([old], packaged = true)
    check desktopExec([newer]) in readFile(shortcut)
    removeFile(newer)
    discard e.ctx.refreshLauncherShortcut(development, packaged = false)
    check desktopExec(development) in readFile(shortcut)

  test "entries from older versions gain the AppImageLauncher bypass":
    let e = newEnv()
    defer: e.cleanup()
    let image = e.root / "AppGlider.AppImage"
    writeFile(image, "image")
    let bypass = "Exec=\"env\" \"APPIMAGELAUNCHER_DISABLE=1\" \"" & image & "\""
    let launcher = e.ctx.desktopDir / "appglider.desktop"
    discard e.ctx.createLauncherShortcut([image])
    writeFile(launcher, readFile(launcher).replace("\"env\" \"APPIMAGELAUNCHER_DISABLE=1\" ", ""))
    check bypass notin readFile(launcher)
    discard e.ctx.refreshLauncherShortcut([image], packaged = true)
    check bypass in readFile(launcher)
    discard e.ctx.enableAutostart([image])
    let auto = e.ctx.autostartFile
    writeFile(auto, readFile(auto).replace("\"env\" \"APPIMAGELAUNCHER_DISABLE=1\" ", ""))
    e.ctx.refreshAutostart([image], packaged = true)
    check bypass in readFile(auto)

  test "refresh replaces a stale icon copy without rewriting the shortcut":
    let e = newEnv()
    defer: e.cleanup()
    let image = e.root / "glider.AppImage"
    writeFile(image, "image")
    let shortcut = e.ctx.refreshLauncherShortcut([image], packaged = true)
    let icon = e.ctx.dataDir / "icons" / "appglider.png"
    writeFile(icon, "icon from an older release")
    let before = readFile(shortcut)
    discard e.ctx.refreshLauncherShortcut([image], packaged = true)
    check readFile(icon) == Icon
    check readFile(shortcut) == before

  test "refresh adds StartupWMClass when an existing entry lacks it":
    let e = newEnv()
    defer: e.cleanup()
    let image = e.root / "AppGlider.AppImage"
    writeFile(image, "image")
    let launcher = e.ctx.desktopDir / "appglider.desktop"
    discard e.ctx.createLauncherShortcut([image])
    let wmLine = "StartupWMClass=" & AppId & "\n"
    writeFile(launcher, readFile(launcher).replace(wmLine, ""))
    check "StartupWMClass=" notin readFile(launcher)
    discard e.ctx.refreshLauncherShortcut([image], packaged = true)
    check wmLine in readFile(launcher)

    # Even when a dev run keeps an existing working packaged Exec, StartupWMClass is added.
    writeFile(launcher, readFile(launcher).replace(wmLine, ""))
    check "StartupWMClass=" notin readFile(launcher)
    discard e.ctx.refreshLauncherShortcut(["/dev/nim", "-m", "appglider"], packaged = false)
    let updated = readFile(launcher)
    check wmLine in updated
    check desktopExec([image]) in updated

  test "refresh still refuses foreign shortcuts":
    let e = newEnv()
    defer: e.cleanup()
    write(e.ctx.desktopDir / "appglider.desktop", "[Desktop Entry]\nExec=/bin/true\n")
    raisesWith(OSError, "another application"):
      discard e.ctx.refreshLauncherShortcut(["/x.AppImage"], packaged = true)

  test "a linked icon is refused":
    let e = newEnv()
    defer: e.cleanup()
    let target = e.root / "other.png"
    writeFile(target, "keep")
    createDir(e.ctx.dataDir / "icons")
    createSymlink(target, e.ctx.dataDir / "icons" / "appglider.png")
    raisesWith(OSError, "symbolic link"):
      discard e.ctx.createLauncherShortcut(["/x"])
    check readFile(target) == "keep"

suite "autostart":
  test "enable writes a marked tray entry and disable removes it":
    let e = newEnv()
    defer: e.cleanup()
    check not e.ctx.autostartEnabled()
    let path = e.ctx.enableAutostart(["/home/a b/AppGlider.AppImage"])
    check path == e.root / "autostart" / "appglider.desktop"
    let lines = readFile(path).splitLines
    check "Exec=\"env\" \"APPIMAGELAUNCHER_DISABLE=1\" \"/home/a b/AppGlider.AppImage\" \"--tray\"" in lines
    for line in ["Type=Application", "Terminal=false", "X-AppGlider=true",
                 "X-GNOME-Autostart-enabled=true", "Name=AppGlider",
                 "Comment=Install, update and launch Linux AppImages"]:
      check line in lines
    check fileExists(e.root / "data" / "icons" / "appglider.png")
    check e.ctx.autostartEnabled()
    e.ctx.disableAutostart()
    check not fileExists(path)
    e.ctx.disableAutostart()  # already off

  test "foreign files and symlinks are left alone":
    let e = newEnv()
    defer: e.cleanup()
    let path = e.ctx.autostartDir / "appglider.desktop"
    write(path, "[Desktop Entry]\nExec=/bin/true\n")
    check not e.ctx.autostartEnabled()
    raisesWith(OSError, "another application"):
      discard e.ctx.enableAutostart(["/x"])
    raisesWith(OSError, "another application"):
      e.ctx.disableAutostart()
    e.ctx.refreshAutostart(["/x"], packaged = true)
    check readFile(path) == "[Desktop Entry]\nExec=/bin/true\n"
    removeFile(path)
    let target = e.root / "target.desktop"
    writeFile(target, "[Desktop Entry]\nX-AppGlider=true\n")
    createSymlink(target, path)
    check not e.ctx.autostartEnabled()
    expect OSError:
      discard e.ctx.enableAutostart(["/x"])
    expect OSError:
      e.ctx.disableAutostart()
    check symlinkExists(path)
    check readFile(target) == "[Desktop Entry]\nX-AppGlider=true\n"

  test "refresh repairs a moved command but never creates the entry":
    let e = newEnv()
    defer: e.cleanup()
    let (old, newer) = (e.root / "old.AppImage", e.root / "new.AppImage")
    e.ctx.refreshAutostart([old], packaged = true)
    check not fileExists(e.ctx.autostartFile)
    discard e.ctx.enableAutostart([old])
    e.ctx.refreshAutostart([newer], packaged = false)  # the old image is gone
    check "\"" & newer & "\" \"--tray\"" in readFile(e.ctx.autostartFile)
    let before = getLastModificationTime(e.ctx.autostartFile)
    e.ctx.refreshAutostart([newer], packaged = true)
    check getLastModificationTime(e.ctx.autostartFile) == before

  test "refresh keeps a working entry for dev runs and older images":
    let e = newEnv()
    defer: e.cleanup()
    let (current, other) = (e.root / "current.AppImage", e.root / "other.AppImage")
    writeFile(current, "current")
    writeFile(other, "other")
    setLastModificationTime(other, fromUnix(1))  # older than the entry's target
    discard e.ctx.enableAutostart([current])
    let entry = readFile(e.ctx.autostartFile)
    e.ctx.refreshAutostart(["/usr/bin/nim", "-O", "-m", "appglider"], packaged = false)
    e.ctx.refreshAutostart([other], packaged = true)
    check readFile(e.ctx.autostartFile) == entry
    setLastModificationTime(other, getLastModificationTime(current) + initDuration(seconds = 1))
    e.ctx.refreshAutostart([other], packaged = true)
    check "\"" & other & "\" \"--tray\"" in readFile(e.ctx.autostartFile)

suite "ownership":
  test "a reopened context rewrites an outdated label and keeps the entry count":
    let e = newEnv()
    defer: e.cleanup()
    discard e.place("1.0.0")
    discard e.ctx.createShortcut(app)
    writeFile(e.shortcutFile, readFile(e.shortcutFile).replace(
      "Name=PhotoCraft", "Name=Outdated application label"))
    discard e.ctx.createShortcut(app)
    check "Name=PhotoCraft\n" in readFile(e.shortcutFile)
    check entries(e.ctx.desktopDir) == @[e.shortcutFile]

  test "ownedShortcut needs a regular file with the literal marker line":
    let e = newEnv()
    defer: e.cleanup()
    let path = e.ctx.desktopDir / "x.desktop"
    write(path, "[Desktop Entry]\nX-AppGlider=true\n")
    check ownedShortcut(path)
    write(path, "[Desktop Entry]\nX-AppGlider=true \n")
    check not ownedShortcut(path)
    write(path, "[Desktop Entry]\n# X-AppGlider=true\n")
    check not ownedShortcut(path)
    write(path, "[Desktop Entry]\nX-AppGlider=true\n\xff")
    check not ownedShortcut(path)
    check not ownedShortcut(e.ctx.desktopDir / "missing.desktop")
    check not ownedShortcut(e.ctx.desktopDir)

  test "removing dangling entries deletes only own entries that launch the removed file":
    let e = newEnv()
    defer: e.cleanup()
    let first = e.place("1.0.0")
    let second = e.place("1.1.0")
    let dir = e.ctx.desktopDir
    proc entry(name, exec: string, own = true): string =
      result = dir / name
      write(result, "[Desktop Entry]\nName=" & name & "\n" & exec & "\n" &
                    (if own: "X-AppGlider=true\n" else: ""))
    let oldVersion = entry("old-version.desktop", "Exec=" & first & " %U")
    let withEnv = entry("with-env.desktop", "Exec=env A=1 \"" & second & "\" %F")
    let foreign = entry("ai.storyteller.photocraft.desktop", "Exec=\"" & second & "\" %F", false)
    let otherApp = entry("other.desktop", "Exec=\"/usr/bin/other\" %F")
    let otherEnv = entry("other-env.desktop", "Exec=env A=1 /usr/bin/other %F")
    let noCommand = entry("none.desktop", "Terminal=false")
    let broken = entry("broken.desktop", "Exec=\"unterminated")
    let linked = dir / "linked.desktop"
    createSymlink(oldVersion, linked)
    check e.ctx.removeDanglingShortcuts([first, second]).len == 0
    check not fileExists(oldVersion)
    check not fileExists(withEnv)
    for kept in [foreign, otherApp, otherEnv, noCommand, broken]:
      check fileExists(kept)
    check symlinkExists(linked)

suite "terminal apps":
  test "terminal apps launch through the desktop":
    let e = newEnv()
    defer: e.cleanup()
    let path = e.place("1.0.0")
    let options = LaunchOptions(arguments: @["--flag"], environment: @[("THEME", "dark")])
    let bin = e.root / "bin"
    createDir(bin)
    for tool in ["kioclient", "gio"]: discard script(bin, tool, "exit 0\n")
    withPath(bin):
      withEnv("XDG_CURRENT_DESKTOP", "KDE"):
        check e.ctx.terminalLaunch(app, path, options).isNone  # no metadata
        e.ctx.saveDesktopMetadata(app, some(DesktopRead(
          stamp: stampOf(path), groups: some(terminalGroups()))))
        let entry = e.ctx.dataDir / "launch" / "photocraft.desktop"
        check e.ctx.terminalLaunch(app, path, options) == some(@[bin / "kioclient", "exec", entry])
        let text = readFile(entry)
        check "Terminal=true" in text
        check "\"THEME=dark\"" in text
        check "\"" & path & "\" \"--flag\"" in text
        check (getFilePermissions(entry) * {fpUserRead, fpUserWrite, fpUserExec}).len == 3
        var info: Stat
        check stat(entry.cstring, info) == 0
        check (info.st_mode.int and 0o777) == 0o700
        check (stat(parentDir(entry).cstring, info) == 0 and (info.st_mode.int and 0o777) == 0o700)
      withEnv("XDG_CURRENT_DESKTOP", "GNOME"):
        check e.ctx.terminalLaunch(app, path, options) ==
          some(@[bin / "gio", "launch", e.ctx.dataDir / "launch" / "photocraft.desktop"])
    createDir(e.root / "empty")
    withPath(e.root / "empty"):
      raisesWith(ValueError, "runs in a terminal"):
        discard e.ctx.terminalLaunch(app, path, options)

  test "KDE tries kioclient, kioclient6 then kioclient5":
    let e = newEnv()
    defer: e.cleanup()
    let bin = e.root / "bin"
    createDir(bin)
    discard script(bin, "kioclient5", "exit 0\n")
    withPath(bin):
      withEnv("XDG_CURRENT_DESKTOP", "X-Cinnamon:KDE"):
        check desktopRunner() == some(@[bin / "kioclient5", "exec"])
        discard script(bin, "kioclient6", "exit 0\n")
        check desktopRunner() == some(@[bin / "kioclient6", "exec"])
        discard script(bin, "kioclient", "exit 0\n")
        check desktopRunner() == some(@[bin / "kioclient", "exec"])
      withEnv("XDG_CURRENT_DESKTOP", "GNOME"):
        check desktopRunner().isNone
        discard script(bin, "gio", "exit 0\n")
        check desktopRunner() == some(@[bin / "gio", "launch"])

  test "a linked launch folder is refused":
    let e = newEnv()
    defer: e.cleanup()
    let path = e.place("1.0.0")
    e.ctx.saveDesktopMetadata(app, some(DesktopRead(
      stamp: stampOf(path), groups: some(terminalGroups()))))
    let bin = e.root / "bin"
    createDir(bin)
    discard script(bin, "gio", "exit 0\n")
    createDir(e.root / "elsewhere")
    createSymlink(e.root / "elsewhere", e.ctx.dataDir / "launch")
    withPath(bin):
      withEnv("XDG_CURRENT_DESKTOP", "GNOME"):
        raisesWith(OSError, "symbolic link"):
          discard e.ctx.terminalLaunch(app, path, LaunchOptions())
    check toSeq(walkDir(e.root / "elsewhere")).len == 0
