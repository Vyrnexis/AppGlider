## Ports of the Python cases that read or write core/preferences.py, on a
## file shared with the Python app.

import std/[os, sets, strutils, tables, unittest]
import appglider/core/[preferences, qtini]
import ./helpers

proc ini(text = ""): QtIni = parseQtIni(text)

proc reopen(s: QtIni): QtIni = parseQtIni(s.toText)

suite "appearance":
  test "defaults are System and Blue":
    check appearanceChoice(ini()) == (theme: "System", accent: "Blue")

  test "retired themes and unknown values are migrated on read, never written":
    for (stored, expected) in [
        ("Forest", (theme: "Dark", accent: "Green")),
        ("Earthy", (theme: "Dark", accent: "Amber")),
        ("Sandstone", (theme: "Dark", accent: "Amber")),
        ("Unknown", (theme: "System", accent: "Blue")),
        ("Light", (theme: "Light", accent: "Blue"))]:
      var s = ini()
      s.setStr("appearance/theme", stored)
      let before = s.toText
      check appearanceChoice(s) == expected
      check s.getStr("appearance/theme") == stored
      check not s.contains("appearance/accent")
      check s.toText == before
    var s = ini()
    s.setStr("appearance/theme", "Dark")
    s.setStr("appearance/accent", "Mauve")
    check appearanceChoice(s) == (theme: "Dark", accent: "Blue")
    s.setStr("appearance/accent", "Amber")
    check appearanceChoice(s) == (theme: "Dark", accent: "Amber")
    s.setStr("appearance/accent", "Clay")  # retired accent
    check appearanceChoice(s) == (theme: "Dark", accent: "Amber")
    check s.getStr("appearance/accent") == "Clay"  # read never writes

  test "a retired theme keeps a valid accent that was saved":
    var s = ini()
    s.setStr("appearance/theme", "Forest")
    s.setStr("appearance/accent", "Teal")
    check appearanceChoice(s) == (theme: "Dark", accent: "Teal")

  test "choices persist across a restart":
    var s = ini()
    s.setAppearance("Dark", "Green")
    check appearanceChoice(reopen(s)) == (theme: "Dark", accent: "Green")
    check s.toText == "[appearance]\naccent=Green\ntheme=Dark\n"

  test "accents have a colour per theme":
    check accentColors("Green") == (dark: "#6fcf97", light: "#1f8a4c")
    check accentColors("nope") == accentColors("Blue")

suite "check interval":
  test "defaults to six hours and saves":
    var s = ini()
    check checkIntervalHours(s) == 6
    for hours in [1, 3, 12, 24, 0]:
      s.setCheckIntervalHours(hours)
      check checkIntervalHours(s) == hours
      check s.getInt("General/check-interval-hours", -1) == hours

  test "garbage and values outside the menu mean six hours":
    for stored in ["garbage", "5", "-1", "", "2.5", "99999999999999999999"]:
      var s = ini()
      s.setStr("General/check-interval-hours", stored)
      check checkIntervalHours(s) == 6

  test "padded numbers are read like Python's int()":
    check checkIntervalHours(ini("[%General]\ncheck-interval-hours=\" 12 \"\n")) == 12
    check checkIntervalHours(ini("[%General]\ncheck-interval-hours=+3\n")) == 3

  test "General settings persist in one section across restarts":
    var s = ini()
    s.setStr("General/check-interval-hours", "12")
    for hours in [12, 3]:  # each restart reads the saved value, then saves another
      s = reopen(s)
      check checkIntervalHours(s) == hours
      s.setCheckIntervalHours(if hours == 12: 3 else: 1)
    let text = s.toText
    check text.toLowerAscii.count("[%general]") + text.count("[General]") == 1
    check checkIntervalHours(reopen(s)) == 1

  test "the file written by the Python app is read":
    let s = loadQtIni(fixture("qtini/pyside-app.conf"))
    check checkIntervalHours(s) == 1
    check closeToTray(s)
    check notifyUpdates(s)
    check firstHideSeen(s)
    check appearanceChoice(s) == (theme: "Dark", accent: "Green")
    check installFolder(s, "/x") == "/home/me/.local/share/appglider/apps"

suite "switches":
  test "notifications default off and save":
    var s = ini()
    check not notifyUpdates(s)
    s.setNotifyUpdates(true)
    check notifyUpdates(reopen(s))
    s.setNotifyUpdates(false)
    check not notifyUpdates(reopen(s))
    check s.getStr("notifications/updates") == "false"

  test "close to tray defaults on":
    var s = ini()
    check closeToTray(s)
    s.setCloseToTray(false)
    check not closeToTray(reopen(s))
    check s.getStr("General/close-to-tray") == "false"
    check s.toText == "[%General]\nclose-to-tray=false\n"

  test "the install folder falls back to the default":
    var s = ini()
    check installFolder(s, "/d") == "/d"
    s.setInstallFolder("/mine")
    check installFolder(s, "/d") == "/mine"

suite "install commands":
  test "unreadable values are ignored":
    check installCommands(ini()) == InstallCommands()
    var s = ini()
    s.setStr("install/before-command", "a,b")  # stored as a quoted string
    check installCommands(s).before == "a,b"
    # a list in the file (two items) is not a command, like Python's list value
    let listed = ini("[install]\nbefore-command=a, b\nafter-command=\"  x  \"\n")
    check installCommands(listed) == InstallCommands(before: "", after: "x")

  test "commands round trip and are trimmed on read":
    var s = ini()
    s.setInstallCommands(InstallCommands(before: "echo {file}", after: "  echo hi "))
    let back = installCommands(reopen(s))
    check back == InstallCommands(before: "echo {file}", after: "echo hi")

suite "library lists":
  test "unreadable pinned and order settings are ignored":
    for garbage in ["not json", "{}", "[1, 2]", "[\"a\", 3]", "", "null"]:
      var s = ini()
      s.setStr("library/pinned", garbage)
      s.setStr("library/order", garbage)
      check pinnedApps(s).len == 0
      check customOrder(s).len == 0

  test "pinned apps are a set; saved ids come back sorted":
    var s = ini()
    s.setStr("library/pinned", """["a", "b", "a"]""")
    check pinnedApps(s) == toHashSet(["a", "b"])
    s.setPinnedApps(toHashSet(["solidcraft", "photocraft"]))
    check s.getStr("library/pinned") == """["photocraft", "solidcraft"]"""
    check pinnedApps(reopen(s)) == toHashSet(["solidcraft", "photocraft"])

  test "custom order drops repeats and long ids, and keeps the order":
    var s = ini()
    s.setStr("library/order", "[\"b\", \"a\", \"b\", \"" & repeat('x', 300) & "\"]")
    check customOrder(s) == @["b", "a"]
    s.setStr("library/order", "[\"" & repeat('x', 256) & "\"]")
    check customOrder(s).len == 1
    s.setCustomOrder(["solidcraft", "photocraft"])
    check customOrder(reopen(s)) == @["solidcraft", "photocraft"]

  test "ids are measured in characters, not bytes":
    var s = ini()
    s.setCustomOrder([repeat("é", 256), repeat("é", 257)])
    check customOrder(s) == @[repeat("é", 256)]

  test "lists are written the way Python's json.dumps writes them":
    var s = ini()
    s.setCustomOrder(["a", "b"])
    check s.toText == "[library]\norder=\"[\\\"a\\\", \\\"b\\\"]\"\n"
    s.setCustomOrder(["café", "\u{1F600}", "q\"\\\n"])
    check s.getStr("library/order") ==
      "[\"caf\\u00e9\", \"\\ud83d\\ude00\", \"q\\\"\\\\\\n\"]"
    check customOrder(reopen(s)) == @["café", "\u{1F600}", "q\"\\\n"]
    s.setCustomOrder([])
    check s.getStr("library/order") == "[]"

  test "the legacy sort choice is read and then forgotten":
    var s = ini("[library]\nsort=updates\n")
    check legacySort(s) == "updates"
    s.forgetLegacySort()
    check legacySort(s) == ""
    check s.toText == ""

suite "version maps":
  test "notified versions ignore unreadable data":
    check notifiedVersions(ini()).len == 0
    for garbage in ["not json", "[]", """{"a": 1}"""]:
      var s = ini()
      s.setStr("notifications/seen", garbage)
      check notifiedVersions(s).len == 0
    var s = ini()
    s.setStr("notifications/seen", """{"a": "1.0", "b": 2}""")
    check notifiedVersions(s) == {"a": "1.0"}.toOrderedTable

  test "dismissed versions save and read back":
    var s = ini()
    var m = initOrderedTable[string, string]()
    m["solidcraft"] = "0.16.3"
    s.setDismissedVersions(m)
    check s.getStr("banners/dismissed") == """{"solidcraft": "0.16.3"}"""
    check dismissedVersions(reopen(s)) == m
    m[NotifySelfId] = "0.9.1"
    s.setNotifiedVersions(m)
    check notifiedVersions(reopen(s))[NotifySelfId] == "0.9.1"
    check notifiedVersions(reopen(s)).len == 2

  test "long keys and values are dropped":
    var s = ini()
    s.setStr("banners/dismissed",
      "{\"" & repeat('k', 257) & "\": \"1\", \"ok\": \"" & repeat('v', 129) &
      "\", \"fine\": \"" & repeat('v', 128) & "\"}")
    check dismissedVersions(s).len == 1
    check "fine" in dismissedVersions(s)

  test "the file written by the Python app is read":
    let s = loadQtIni(fixture("qtini/pyside-app.conf"))
    check dismissedVersions(s)["github-example__one"] == "26.44.2"
    check notifiedVersions(s).len == 0
    check customOrder(s).len == 4
    check pinnedApps(s) == toHashSet(["github-example__one", "solidcraft"])

suite "self update":
  test "record keeps three keys and clears the moved flag":
    var s = ini()
    s.setSelfMoved(true)
    s.recordSelfUpdate("/a/old.AppImage", "/a/new.AppImage", "0.8.1")
    check selfReplaced(s) == "/a/old.AppImage"
    check selfReady(s) == "/a/new.AppImage"
    check selfVersion(s) == "0.8.1"
    check not selfMoved(s)
    check not s.contains("selfupdate/moved")

  test "record_move sets the moved flag and clears the version":
    var s = ini()
    s.recordSelfUpdate("/a/old", "/a/new", "0.8.1")
    s.recordSelfMove("/a/old", "/b/new")
    check selfReplaced(s) == "/a/old"
    check selfReady(s) == "/b/new"
    check selfMoved(s)
    check selfVersion(s) == ""
    check not s.contains("selfupdate/version")

  test "forget drops the named keys, or all of them":
    var s = ini()
    s.recordSelfUpdate("/a/old", "/a/new", "0.8.1")
    s.forgetSelfUpdate(SelfReadyKey, SelfVersionKey)
    check selfReady(s) == ""
    check selfReplaced(s) == "/a/old"
    s.forgetSelfUpdate()
    check s.allKeys.len == 0
    check s.toText == ""

  test "paths with spaces and commas survive a restart":
    var s = ini()
    s.recordSelfUpdate("/a b/old, 1.AppImage", " /c;d/new=2.AppImage", "1.0")
    let back = reopen(s)
    check selfReplaced(back) == "/a b/old, 1.AppImage"
    check selfReady(back) == " /c;d/new=2.AppImage"

  test "saved through a file next to other settings":
    withTempRoot root:
      let path = root / "AppGlider.conf"
      writeFile(path, readFixture("qtini/pyside-app.conf"))
      var s = loadQtIni(path)
      s.recordSelfUpdate("/a/old", "/a/new", "0.8.1")
      s.save(path)
      let text = readFile(path)
      check "[selfupdate]\nmoved" notin text
      check "[selfupdate]\nready=/a/new\nreplaced=/a/old\nversion=0.8.1\n" in text
      check text.find("[notifications]") < text.find("[selfupdate]")
      check text.find("[selfupdate]") < text.find("[tray]")
      check "geometry=@ByteArray(" in text
