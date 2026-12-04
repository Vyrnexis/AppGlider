## Ported from tests/test_desktopentry.py: ParsingTests and ExtractionTests.
## Not ported (they need `install/shortcuts`, step 18): EntryTextTests, three cases
## `test_without_metadata_the_entry_is_plain_but_marked`,
## `test_metadata_fills_the_descriptive_keys_only`,
## `test_launch_options_shape_the_exec_lines`.
## Extra cases cover the helpers (validGroups, identityInTree) and strict UTF-8 reading.

import std/[json, monotimes, options, os, posix, sequtils, strutils, tables, times, unittest]
import appglider/core/catalog
import appglider/install/desktopentry
import ./helpers

const Sample = """# comment
[Desktop Entry]
Type=Application
Name=PhotoCraft
Name[de]=Fotos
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

let app = App(id: "photocraft", name: "PhotoCraft", repo: "storytold/photocraft",
              assetStem: "photocraft")

proc cleanEnv(): seq[(string, string)] =
  ## A stand-in for the library's clean environment: this process's variables.
  for k, v in envPairs(): result.add (k, v)

proc fakeAppImage(dir, body: string): string =
  result = dir / "fake.AppImage"
  writeFile(result, "#!/bin/sh\n" & body)
  setFilePermissions(result, {fpUserRead, fpUserWrite, fpUserExec})

proc metadataOf(text: string): DesktopMetadata =
  metadataFromGroups(keepKnown(parseGroups(text)).get)

proc group(pairs: varargs[(string, string)]): OrderedTable[string, string] =
  for (k, v) in pairs: result[k] = v

suite "desktopentry parsing":
  test "known fields are kept and filtered":
    let m = metadataOf(Sample)
    check m.categories == @["Graphics", "2DGraphics"]
    check m.mimeTypes == @["image/png", "image/jpeg", "x-scheme-handler/photo"]
    check m.keywords == @["photo", "edit"]
    check m.comment == "Edit photos"
    check m.wmClass == "PhotoCraft"
    check m.startupNotify == some(true)
    check m.urls
    check not m.terminal

  test "actions keep their arguments but not the program or field codes":
    let m = metadataOf(Sample)
    check m.actions.len == 1
    check (m.actions[0].id, m.actions[0].name, m.actions[0].arguments) ==
      ("new", "New image", @["--new"])

  test "unwanted keys are dropped before anything is saved":
    let groups = keepKnown(parseGroups(Sample)).get
    for key in ["TryExec", "Icon", "DBusActivatable", "Path", "NoDisplay", "X-Custom", "Name"]:
      check key notin groups["Desktop Entry"]
    check "Desktop Action bad/id" notin groups
    check groups["Desktop Action new"].len == 2

  test "control characters and backslashes discard the value":
    var groups: Groups
    groups["Desktop Entry"] = group(
      ("Comment", "hi\nExec=evil"), ("Categories", "Graphics;\nUtility;"),
      ("MimeType", "image/png;\x01"), ("Keywords", "a\tb;c"),
      ("StartupWMClass", "Bad\nClass"), ("Actions", "new;"))
    groups["Desktop Action new"] = group(("Name", "New\r"), ("Exec", "app --x\n--y"))
    check metadataFromGroups(groups) == DesktopMetadata()
    var other: Groups
    other["Desktop Entry"] = group(("Comment", "a\\sb"))
    check metadataFromGroups(other).comment == ""

  test "lists are capped":
    var groups: Groups
    groups["Desktop Entry"] = group(
      ("Categories", toSeq(0 ..< 50).mapIt("C" & $it).join(";")), ("Actions", ""))
    check metadataFromGroups(groups).categories.len == 12
    var names: seq[string]
    for n in 0 ..< 30: names.add "a" & $n
    var many: Groups
    many["Desktop Entry"] = group(("Actions", names.join(";")))
    for name in names: many["Desktop Action " & name] = group(("Name", name), ("Exec", "app"))
    check metadataFromGroups(many).actions.len == 10

  test "actions with an env wrapper or too many arguments are skipped":
    var groups: Groups
    groups["Desktop Entry"] = group(("Actions", "a;b;c;"))
    groups["Desktop Action a"] = group(("Name", "A"), ("Exec", "env X=1 app"))
    groups["Desktop Action b"] = group(("Name", "B"), ("Exec", "app " & "x ".repeat(40)))
    groups["Desktop Action c"] = group(("Name", "C"), ("Exec", "app \"--title=100%% sure\" %U"))
    let actions = metadataFromGroups(groups).actions
    check actions.mapIt((it.id, it.arguments)) == @[("c", @["--title=100% sure"])]

  test "terminal and notify values":
    let m = metadataOf("[Desktop Entry]\nTerminal=true\nStartupNotify=false\n")
    check m.terminal
    check m.startupNotify == some(false)
    check metadataOf("[Desktop Entry]\nStartupNotify=maybe\n").startupNotify.isNone

  test "text without a desktop entry has no metadata":
    check keepKnown(parseGroups("[Other]\nCategories=Graphics;\n")).isNone

  test "parsing keeps the first of a repeated key and group":
    let groups = parseGroups("[A]\nk=1\nk=2\n[A]\nk=3\n[B]\n Name[de] = x\n x = y \n")
    check groups["A"]["k"] == "1"
    check "Name[de]" notin groups["B"]
    check groups["B"]["x"] == "y"
    check parseGroups("k=1\n[A]\n").len == 1

  test "saved groups are validated":
    let good = %*{"Desktop Entry": {"Comment": "x"}}
    check validGroups(good).isSome
    check validGroups(groupsJson(validGroups(good).get)) == validGroups(good)
    check validGroups(%*[1]).isNone
    check validGroups(%*{"Desktop Entry": {"Comment": 1}}).isNone
    check validGroups(%*{"Desktop Entry": "x"}).isNone
    var big = newJObject()
    for n in 0 .. 11: big["g" & $n] = newJObject()
    check validGroups(big).isNone

suite "desktopentry extraction":
  var root, log, source: string

  setup:
    root = tempRoot()
    log = root / "calls.log"
    source = root / "source"
    createDir(source)

  teardown:
    removeDir(root)

  proc extract(path: string): Option[Groups] =
    extractDesktopGroups(path, app, cleanEnv())

  test "a symlinked desktop file is followed inside the tree":
    writeFile(source / "real.desktop", Sample)
    let path = fakeAppImage(root, """echo "$PWD|$1|$2|$APPIMAGE_EXTRACT_AND_RUN" >> """ & log & """

mkdir -p squashfs-root/usr/share/applications
case "$2" in
  '*.desktop') ln -s usr/share/applications/p.desktop squashfs-root/p.desktop ;;
  *) cp """ & source & """/real.desktop squashfs-root/"$2" ;;
esac
""")
    var groups: typeof(extract(path))
    withEnv("APPIMAGE_EXTRACT_AND_RUN", "1"):
      groups = extract(path)
    check groups.isSome
    check groups.get["Desktop Entry"]["Comment"] == "Edit photos"
    let calls = readFile(log).splitLines.filterIt(it.len > 0).mapIt(it.split('|'))
    check calls.mapIt(it[1]) == @["--appimage-extract", "--appimage-extract"]
    check calls.mapIt(it[2]) == @["*.desktop", "usr/share/applications/p.desktop"]
    check calls.allIt(it[3] == "")
    check "appglider-desktop-" in calls[0][0]
    check not dirExists(calls[0][0])

  test "an icon behind a chain of links is read":
    let path = fakeAppImage(root, """mkdir -p squashfs-root/usr/share/icons
case "$2" in
  '*.desktop') printf '[Desktop Entry]\nName=Chain\n' > squashfs-root/c.desktop ;;
  .DirIcon) ln -s app.png squashfs-root/.DirIcon ;;
  app.png) ln -s usr/share/icons/app.png squashfs-root/app.png ;;
  usr/share/icons/app.png) printf PNGDATA > squashfs-root/usr/share/icons/app.png ;;
esac
""")
    let identity = readIdentity(path, cleanEnv())
    check identity.icon == some("PNGDATA")
    check identity.name == "Chain"

  test "a loop of links ends without an icon":
    let path = fakeAppImage(root, """mkdir -p squashfs-root
case "$2" in
  '*.desktop') printf '[Desktop Entry]\nName=Loop\n' > squashfs-root/c.desktop ;;
  .DirIcon) ln -s a.png squashfs-root/.DirIcon ;;
  a.png) ln -s b.png squashfs-root/a.png ;;
  b.png) ln -s a.png squashfs-root/b.png ;;
esac
""")
    let identity = readIdentity(path, cleanEnv())
    check (identity.name, identity.icon) == ("Loop", none(string))

  test "a link leaving the tree is not followed":
    let path = fakeAppImage(root, """mkdir -p squashfs-root
case "$2" in
  '*.desktop') printf '[Desktop Entry]\nName=Out\n' > squashfs-root/c.desktop ;;
  .DirIcon) ln -s a.png squashfs-root/.DirIcon ;;
  a.png) ln -s ../outside.png squashfs-root/a.png ;;
esac
""")
    check readIdentity(path, cleanEnv()).icon.isNone

  test "a plain top level file needs one call":
    writeFile(source / "a.desktop", "[Desktop Entry]\nCategories=Office;\n")
    let path = fakeAppImage(root, "echo call >> " & log & "\nmkdir -p squashfs-root && cp " &
      source & "/a.desktop squashfs-root/a.desktop\n")
    let groups = extract(path)
    check groups.isSome
    check groups.get["Desktop Entry"]["Categories"] == "Office;"
    check readFile(log).splitLines.filterIt(it.len > 0).len == 1

  test "the file matching the app is preferred":
    let path = fakeAppImage(root, """mkdir -p squashfs-root
printf '[Desktop Entry]\nComment=other\n' > squashfs-root/aaa.desktop
printf '[Desktop Entry]\nComment=mine\n' > squashfs-root/PhotoCraft.desktop
""")
    let groups = extract(path)
    check groups.isSome
    check groups.get["Desktop Entry"]["Comment"] == "mine"

  test "links leaving the tree or chained links are refused":
    let secret = root / "secret.desktop"
    writeFile(secret, "[Desktop Entry]\nComment=secret\n")
    for target in [secret, "../../secret.desktop", "usr/../../secret.desktop", "."]:
      let path = fakeAppImage(root, "mkdir -p squashfs-root\nln -s '" & target &
        "' squashfs-root/a.desktop\n")
      check extract(path).isNone
    let chained = fakeAppImage(root, """mkdir -p squashfs-root/usr
case "$2" in
  '*.desktop') ln -s usr/b.desktop squashfs-root/a.desktop ;;
  *) ln -s "$PWD/squashfs-root/a.desktop" squashfs-root/usr/b.desktop ;;
esac
""")
    check extract(chained).isNone

  test "a link through a directory link cannot escape":
    createDir(root / "outside")
    writeFile(root / "outside" / "a.desktop", "[Desktop Entry]\nComment=out\n")
    let path = fakeAppImage(root, "mkdir -p squashfs-root\ncase \"$2\" in\n" &
      "  '*.desktop') ln -s dir/a.desktop squashfs-root/a.desktop ;;\n" &
      "  *) ln -s " & root & "/outside squashfs-root/dir ;;\nesac\n")
    check extract(path).isNone
    check fileExists(root / "outside" / "a.desktop")

  test "an icon through a directory link cannot escape":
    createDir(root / "outside")
    writeFile(root / "outside" / "private.png", "PRIVATE")
    let path = fakeAppImage(root, "mkdir -p squashfs-root\ncase \"$2\" in\n" &
      "  '*.desktop') printf '[Desktop Entry]\\nName=E\\nIcon=x\\n' > squashfs-root/c.desktop;;\n" &
      "  x.png) ln -s dir/private.png squashfs-root/x.png ;;\n" &
      "  dir/private.png) ln -s " & root & "/outside squashfs-root/dir ;;\nesac\n")
    let identity = readIdentity(path, cleanEnv())
    check (identity.name, identity.icon) == ("E", none(string))
    check fileExists(root / "outside" / "private.png")

  test "failures give none":
    check extract(root / "missing.AppImage").isNone
    check extract(fakeAppImage(root, "exit 3\n")).isNone
    check extract(fakeAppImage(root, "mkdir -p squashfs-root\n")).isNone
    check extract(fakeAppImage(root, "mkdir -p squashfs-root\n" &
      "head -c 70000 /dev/zero | tr '\\0' 'a' > squashfs-root/a.desktop\n")).isNone
    check extract(fakeAppImage(root, "mkdir -p squashfs-root; " &
      "printf '\\377\\376' > squashfs-root/a.desktop\n")).isNone

  test "a runtime that hangs is killed":
    let path = fakeAppImage(root, "echo $$ > " & log & "\nsleep 30\n")
    let saved = extractSeconds
    defer: extractSeconds = saved
    var pid = 0
    defer:
      if pid > 0: discard killpg(Pid(pid), SIGKILL)  # still set: not seen to die
    # A busy host may not get as far as the pid file in time; then allow it longer.
    for seconds in [0.3, 2.0, 10.0]:
      removeFile(log)
      extractSeconds = seconds
      let started = getMonoTime()
      let groups = extract(path)
      check groups.isNone
      check inMilliseconds(getMonoTime() - started) < int(seconds * 1000) + 4700
      pid = readPidFile(log)
      if pid > 0: break
    check pid > 0
    # The shell and its sleep child are gone with the process group.
    if pid > 0:
      let rc = kill(Pid(pid), 0)
      check rc != 0
      if rc != 0: pid = 0

  test "the runtime runs with the cleaned environment and no runtime variables":
    let path = fakeAppImage(root, "mkdir -p squashfs-root\n" &
      "printf '[Desktop Entry]\\nComment=%s\\n' \"$TARGET_APPIMAGE$NO_CLEANUP\" " &
      "> squashfs-root/a.desktop\n")
    var groups: typeof(extract(path))
    withEnv("TARGET_APPIMAGE", "x"):
      groups = extract(path)
    check groups.get["Desktop Entry"]["Comment"] == ""

suite "desktopentry identity":
  test "identityInTree needs the entry only when asked":
    withTempRoot(root):
      let fetch = proc (relative: string): Option[string] = none(string)
      check identityInTree(root, some("a.desktop"), fetch, needEntry = true).isNone
      check identityInTree(root, some("a.desktop"), fetch).get == AppImageIdentity()

  test "name, version and icon come from the tree":
    withTempRoot(root):
      writeFile(root / "a.desktop",
        "[Desktop Entry]\nName=Alpha\nX-AppImage-Version=1.2\nIcon=alpha\n")
      writeFile(root / "alpha.svg", "<svg/>")
      let fetch = proc (relative: string): Option[string] =
        if fileExists(root / relative): some(relative) else: none(string)
      let identity = identityInTree(root, some("a.desktop"), fetch).get
      check (identity.name, identity.version, identity.icon) == ("Alpha", "1.2", some("<svg/>"))

  test "an empty icon file is skipped for the next candidate":
    withTempRoot(root):
      writeFile(root / "a.desktop", "[Desktop Entry]\nName=A\nIcon=alpha\n")
      writeFile(root / "alpha.png", "")
      writeFile(root / ".DirIcon", "ICON")
      let fetch = proc (relative: string): Option[string] =
        if fileExists(root / relative): some(relative) else: none(string)
      check identityInTree(root, some("a.desktop"), fetch).get.icon == some("ICON")
