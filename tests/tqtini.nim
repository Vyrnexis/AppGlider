import std/[json, os, random, strutils, unittest]
import appglider/core/qtini
import ./helpers

const fixtures = [
  "example.conf", "pyside-app.conf", "pyside-controls.conf", "pyside-general.conf",
  "pyside-mixed.conf", "pyside-parity.conf", "pyside-values.conf"]

proc fx(name: string): string = readFixture("qtini" / name)

proc lines(s: string): seq[string] = s.splitLines

proc changedLines(a, b: string): seq[string] =
  ## Lines of `b` that differ from the same line of `a` (same line count).
  let x = lines(a)
  let y = lines(b)
  check x.len == y.len
  for i in 0 ..< min(x.len, y.len):
    if x[i] != y[i]: result.add y[i]

suite "qtini round trip":
  test "every fixture saves back byte for byte":
    for name in fixtures:
      let text = fx(name)
      check parseQtIni(text).toText == text
      withTempRoot root:
        let path = root / "conf" / "a.conf"
        loadQtIni(fixture("qtini" / name)).save(path)
        check readFile(path) == text

  test "setting a key to the value it already has changes nothing":
    var ini = parseQtIni(fx("pyside-values.conf"))
    for key in ini.allKeys:
      if ini.kind(key) == vkString:
        ini.setStr(key, ini.getStr(key))
    check ini.toText == fx("pyside-values.conf")

  test "a missing file is empty and save creates the folder":
    withTempRoot root:
      var ini = loadQtIni(root / "none" / "x.conf")
      check ini.allKeys.len == 0
      check ini.toText == ""
      ini.setInt("check-interval-hours", 3)
      ini.setStr("appearance/theme", "Dark")
      ini.save(root / "none" / "x.conf")
      check readFile(root / "none" / "x.conf") ==
        "[General]\ncheck-interval-hours=3\n\n[appearance]\ntheme=Dark\n"
      let again = loadQtIni(root / "none" / "x.conf")
      check again.getInt("check-interval-hours") == 3
      check again.getStr("appearance/theme") == "Dark"

suite "qtini reading":
  test "the example file":
    var ini = loadQtIni(fixture("qtini/example.conf"))
    check ini.getInt("check-interval-hours") == 6
    check ini.getBool("close-to-tray")
    check ini.getStr("appearance/theme") == "dark"
    check ini.getStr("appearance/accent") == "blue"
    check ini.getStr("library/order") == """["solidcraft", "photocraft"]"""
    check ini.getStr("library/pinned") == "[]"
    check ini.kind("window/geometry") == vkOpaque
    check ini.getStr("window/geometry").startsWith("@ByteArray(")
    check ini.contains("library/pinned")
    check not ini.contains("library/sort")
    check ini.getInt("nope", 9) == 9
    check ini.getBool("nope", true)
    check ini.getStr("nope", "x") == "x"

  test "editing one key changes only its line":
    let before = fx("example.conf")
    var ini = parseQtIni(before)
    ini.setStr("appearance/theme", "light")
    check changedLines(before, ini.toText) == @["theme=light"]
    ini = parseQtIni(before)
    ini.setInt("check-interval-hours", 12)
    check changedLines(before, ini.toText) == @["check-interval-hours=12"]
    ini = parseQtIni(before)
    ini.setBool("close-to-tray", false)
    check changedLines(before, ini.toText) == @["close-to-tray=false"]
    ini = parseQtIni(before)
    ini.setStr("library/order", """["a", "b"]""")
    check changedLines(before, ini.toText) ==
      @["order=\"[\\\"a\\\", \\\"b\\\"]\""]

  test "General: a root key is [General], a group named General is [%General]":
    let app = parseQtIni(fx("pyside-app.conf"))
    check app.getInt("General/check-interval-hours") == 1
    check app.getBool("General/close-to-tray")
    check not app.contains("check-interval-hours")
    let g = parseQtIni(fx("pyside-general.conf"))
    check g.getInt("other") == 2
    check g.getInt("General/x") == 1
    check g.getInt("%General/lit") == 3
    check g.allKeys == @["other", "%General/lit", "General/x"]

  test "values the app wrote with PySide6":
    let ini = parseQtIni(fx("pyside-values.conf"))
    template str(key, expected: string) =
      check ini.kind("v/" & key) == vkString
      check ini.getStr("v/" & key, "<default>") == expected
    str "sp", " "
    str "trail", "x "
    str "lead", " x"
    str "tab", "\tx"
    str "quotestart", "\"x"
    str "quoteend", "x\""
    str "onlyquote", "\""
    str "hexafter", "\x01abc"
    str "hexafter2", "\x01zz"
    str "hexcaps", "\x02ABCDEFG"
    str "bell", "\x07"
    str "esc", "\x1b[0m"
    str "ctrl_end", "x\x01"
    str "high", "\u{1F600}x"
    str "bmp", "€uro"
    str "latin", "é"
    str "slashes", "a/b"
    str "backquote", "a\\\"b"
    str "bsend", "x\\"
    str "cr", "\r"
    str "comma_only", ","
    str "semi_only", ";"
    str "eq", "="
    str "braces", "{a}"
    str "paren", "@ByteArray(x)"
    str "at_only", "@"
    str "atvar", "@Variant(x)"
    str "atinv", "@Invalid()"
    str "dquote_comma", "a,\"b\""
    str "hash_start", "# c"
    str "bracket_start", "[sec]"
    str "sq", "it's"
    str "json", """{"a": "b,c"}"""
    str "jsonlist", """["a", "b"]"""
    str "list1", "only"
    str "listempty", ""
    str "int", "42"
    str "negint", "-7"
    str "dbl", "3.25"
    str "percent", "100%"
    check ini.getInt("v/int") == 42
    check ini.getInt("v/negint") == -7
    check ini.getInt("v/bigint") == 1099511627776
    check ini.getBool("v/boolt")
    check ini.getInt("v/dbl", 5) == 5

  test "lists, blobs and invalid values":
    let ini = parseQtIni(fx("pyside-values.conf"))
    check ini.kind("v/list2") == vkList
    check ini.getStrList("v/list2") == @["a", "b"]
    check ini.getStrList("v/listq") == @["say \"x\"", "c;d"]
    check ini.getStrList("v/listsp") == @[" a", "b "]
    check ini.getStrList("v/list_at") == @["@x", "y"]
    check ini.getStrList("v/list1") == @["only"]
    check ini.getStr("v/list2") == "a,b"
    for key in ["ba", "ba_empty", "size", "point", "dict", "tuple", "nul"]:
      check ini.kind("v/" & key) == vkOpaque
    check ini.getStrList("v/ba").len == 0
    check ini.getStr("v/ba_empty") == "@ByteArray()"
    check ini.kind("v/none") == vkMissing
    check not ini.contains("v/none")
    check ini.getStr("v/none", "d") == "d"

  test "names written with %XX, %UXXXX and backslashes":
    let ini = parseQtIni(fx("pyside-values.conf"))
    let keys = ini.allKeys
    check "k/a b" in keys
    check "k/café" in keys
    check "k/x\u{1F600}" in keys
    check "k/€" in keys
    check "k/a\\b" in keys           # a literal backslash in the name
    check "k/a,b" in keys
    check "k/~tilde" in keys
    check "deep/a/b/c" in keys
    check "lead" in keys             # "//lead" is the root key "lead"
    check ini.getInt("deep/a/b/c") == 1
    check ini.getStr("k//a b/", "") == "v0"
    let parity = parseQtIni(fx("pyside-parity.conf"))
    check parity.getStr("ünï/k") == "v"
    check parity.getStr("%General/lit") == "v"
    check parity.getStr("sec%/k") == "v"

  test "control characters and the odd escapes":
    let ini = parseQtIni(fx("pyside-controls.conf"))
    template str(key, expected: string) =
      check ini.getStr("t/" & key, "<default>") == expected
    str "bs", "\x08"
    str "vt", "\x0b"
    str "ff", "\x0c"
    str "del", "\x7f"
    str "nl_end", "a\n"
    str "us", "\x1f"
    str "x1f_a", "\x1fa"
    str "x10_0", "\x100"
    str "tabq", "a\tb,c"
    str "unic_spc", "　x"
    str "sp_in", " a b "
    str "x1_then_ctrl", "\x01\x02"
    str "bs_x", "\\x41"
    str "dq2", "\"\""
    str "perc", "%41"
    str "eq_key", "a=b=c"
    str "q_mid", "a\"b\"c"
    check ini.getStrList("t/ba_hi") == @["x", "y,z"]
    check ini.getStrList("t/list3") == @["", ""]
    check ini.getStr("t/list_comma_in") == "a,b"
    check ini.kind("t/list_comma_in") == vkString

  test "lenient input: spaces, comments, CRLF, unquoted ;":
    let ini = parseQtIni("; note\r\n[a]\r\nx = 5 \r\ny=\"q\" ; trailing\r\nz=1;2\r\n")
    check ini.getInt("a/x") == 5
    check ini.getStr("a/y") == "q"
    check ini.getStr("a/z") == "1"
    check ini.toText == "; note\r\n[a]\r\nx = 5 \r\ny=\"q\" ; trailing\r\nz=1;2\r\n"
    check parseQtIni("k=v\n[a]\nk=w").getStr("k") == "v"
    check parseQtIni("[a]\nk=1\nk=2\n").getInt("a/k") == 2  # last one wins

  test "bool follows Qt's string rules":
    let ini = parseQtIni("[b]\na=true\nb=false\nc=0\nd=1\ne=\nf=False\ng=yes\n")
    check ini.getBool("b/a")
    check not ini.getBool("b/b")
    check not ini.getBool("b/c")
    check ini.getBool("b/d")
    check not ini.getBool("b/e", true)
    check not ini.getBool("b/f", true)
    check ini.getBool("b/g")

suite "qtini writing":
  test "a new file matches what PySide6 writes for the same keys":
    let spec = parseJson(fx("parity.json"))
    var keys: seq[string]
    for k, _ in spec: keys.add k
    var rng = initRand(7)
    for round in 0 ..< 4:
      rng.shuffle(keys)
      var ini = initQtIni()
      for k in keys:
        let v = spec[k]
        case v.kind
        of JBool: ini.setBool(k, v.getBool)
        of JInt: ini.setInt(k, v.getInt)
        else: ini.setStr(k, v.getStr)
      check ini.toText == fx("pyside-parity.conf")

  test "keys added to a file go to their sorted place":
    var ini = parseQtIni(fx("example.conf"))
    ini.setStr("appearance/density", "x")     # before accent? no: after accent
    ini.setStr("appearance/zoom", "z")        # after theme
    ini.setStr("library/pinned2", "p")
    ini.setStr("a/first", "1")                # new section before appearance
    ini.setStr("tray/hint-seen", "true")      # new section between library and window
    ini.setStr("zeta/x", "1")                 # new section at the end
    ini.setStr("rootkey", "r")                # General section
    check ini.toText == """
[General]
check-interval-hours=6
close-to-tray=true
rootkey=r

[a]
first=1

[appearance]
accent=blue
density=x
theme=dark
zoom=z

[library]
order="[\"solidcraft\", \"photocraft\"]"
pinned=[]
pinned2=p

[tray]
hint-seen=true

[window]
geometry=@ByteArray(\x1\xd9\xd0\xcb\0\x3)

[zeta]
x=1
"""

  test "the General section is created first":
    var ini = parseQtIni("[b]\nx=1\n")
    ini.setInt("n", 2)
    check ini.toText == "[General]\nn=2\n\n[b]\nx=1\n"
    ini = parseQtIni("[b]\nx=1\n")
    ini.setInt("General/n", 2)       # a group named General sorts as "General"
    check ini.toText == "[%General]\nn=2\n\n[b]\nx=1\n"

  test "nested keys are written with a backslash":
    var ini = initQtIni()
    ini.setStr("a/b/c", "v")
    check ini.toText == "[a]\nb\\c=v\n"
    check ini.getStr("a/b/c") == "v"

  test "an unknown value is replaced only when asked":
    let before = fx("example.conf")
    var ini = parseQtIni(before)
    ini.setStr("window/geometry", "plain")
    check changedLines(before, ini.toText) == @["geometry=plain"]
    check ini.kind("window/geometry") == vkString

  test "the original key spelling is kept":
    var ini = parseQtIni("[k]\nca%66e=old\n")
    ini.setStr("k/cafe", "new")
    check ini.toText == "[k]\nca%66e=new\n"

  test "remove drops the key, empty sections and keys below a group":
    var ini = parseQtIni(fx("example.conf"))
    ini.remove("window/geometry")
    check ini.toText == """
[General]
check-interval-hours=6
close-to-tray=true

[appearance]
accent=blue
theme=dark

[library]
order="[\"solidcraft\", \"photocraft\"]"
pinned=[]
"""
    ini.remove("appearance")
    check not ini.contains("appearance/theme")
    check not ini.toText.contains("[appearance]")
    ini.remove("library/pinned")
    check ini.getStr("library/order") != ""
    ini.remove("check-interval-hours")
    ini.remove("close-to-tray")
    check ini.toText == "[library]\norder=\"[\\\"solidcraft\\\", \\\"photocraft\\\"]\"\n"
    ini.remove("library/order")
    check ini.toText == ""
    ini.remove("never/there")
    check ini.toText == ""

  test "remove keeps the rest of the file untouched":
    var ini = parseQtIni(fx("pyside-app.conf"))
    ini.remove("tray/hint-seen")
    check ini.toText == fx("pyside-app.conf").replace("[tray]\nhint-seen=true\n\n", "")

  test "settingsPath follows XDG_CONFIG_HOME":
    let old = getEnv("XDG_CONFIG_HOME")
    putEnv("XDG_CONFIG_HOME", "/x/cfg")
    check settingsPath() == "/x/cfg/AppGlider/AppGlider.conf"
    putEnv("XDG_CONFIG_HOME", "relative")
    check settingsPath() == getHomeDir() / ".config" / "AppGlider" / "AppGlider.conf"
    delEnv("XDG_CONFIG_HOME")
    check settingsPath() == getHomeDir() / ".config" / "AppGlider" / "AppGlider.conf"
    if old.len > 0: putEnv("XDG_CONFIG_HOME", old)
