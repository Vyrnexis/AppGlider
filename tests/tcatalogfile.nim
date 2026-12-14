import std/[os, sequtils, sets, algorithm, strutils, tables, unittest]
import appglider/core/[catalog, catalogfile, toml]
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

proc rejects(text, message: string): bool =
  try:
    discard parse(text)
    false
  except CatalogError:
    message in getCurrentExceptionMsg()

proc addressFails(text: string): string =
  try:
    discard catalogAddress(text)
  except ValueError:
    return getCurrentExceptionMsg()

proc starter(): seq[CatalogEntry] = read(ExampleCatalog).entries

proc ents(text: string): TomlValue = parseToml(text)

proc tomlFails(text: string): bool =
  try:
    discard parseToml(text)
    false
  except TomlError:
    true

suite "catalog parse":
  test "minimal and full entries":
    let catalog = parse("""
format = 1
name = "My catalog"

[[app]]
repo = "https://github.com/Owner/Some-App"

[[app]]
repo = "owner/other"
name = "Other"
description = "Does things"
stable_only = false
build = "Other-x86_64.AppImage"
""")
    check catalog.name == "My catalog"
    check catalog.entries == @[
      initEntry("owner/some-app", "Some App"),
      initEntry("owner/other", "Other", "Does things", false, "Other-x86_64.AppImage")]
    check catalog.skipped.len == 0 and catalog.ignored.len == 0

  test "empty catalog is valid":
    check parse("format = 1").entries.len == 0

  test "file-level problems reject everything":
    let cases = {
      "not toml [": "not valid TOML",
      "name = 'x'": "format number",
      "format = '1'": "format number",
      "format = true": "format number",
      "format = 2": "newer AppGlider",
      "format = 0": "reads format 1",
      "format = 1\nname = 5": "catalog name",
      "format = 1\nname = ''.join": "not valid TOML",
      "format = 1\napp = 3": "[[app]] tables",
      "format = 1\nname = \"a\\u0007b\"": "catalog name",
    }
    for (text, message) in cases:
      check rejects(text, message)

  test "limits":
    check rejects("format = 1\n" & "[[app]]\nrepo = 'a/b'\n".repeat(MaxApps + 1),
                  "more than 100")
    check rejects("format = 1\n#" & 'x'.repeat(MaxBytes), "256 KiB")
    check rejects("format = 1\nname = '\xff'", "UTF-8")

  test "one repository rule is shared":
    check validRepo("owner/app.name")
    for value in ["owner/.", "owner/..", "-owner/app", "owner/app/extra", "owner"]:
      check not validRepo(value)

  test "reported problems never carry control characters":
    let catalog = parse("""
format = 1
"top\u001b[2J" = 1
[[app]]
repo = "\u001b[31mowner/evil\r\nOK"
"key\u009b1m" = 2
""")
    let reported = catalog.skipped & catalog.ignored
    check reported.len == 3
    for text in reported:
      for c in text:
        check c >= ' ' and c != '\x7f'
      check "\xC2\x9B" notin text
    check "?[31mowner/evil??OK" in catalog.skipped[0]

  test "bad entries are skipped and reported while good ones stay":
    let catalog = parse("""
format = 1
[[app]]
repo = "owner/good"
[[app]]
repo = "https://evil.test/owner/app"
[[app]]
name = "no repo"
[[app]]
repo = "owner/two"
stable_only = "yes"
[[app]]
repo = "owner/three"
build = "../escape"
[[app]]
repo = "owner/four"
description = "line one\nline two"
[[app]]
repo = "OWNER/GOOD"
[[app]]
repo = "owner/five"
name = 5
""")
    check catalog.entries.mapIt(it.repo) == @["owner/good"]
    check catalog.skipped.len == 7
    let joined = catalog.skipped.join("\n")
    for expected in ["GitHub repository address", "repo is required", "stable_only",
                     "Invalid AppImage build", "description", "listed more than once",
                     "name must be text"]:
      check expected in joined

  test "skipped messages keep their exact wording":
    let catalog = parse("format = 1\n[[app]]\nrepo = \"https://evil.test/o/a\"\n" &
                        "[[app]]\nname = \"x\"\n[[app]]\nrepo = \"o/a\"\nbuild = 3\n")
    check catalog.skipped == @[
      "app 1 (https://evil.test/o/a): Use a public GitHub repository address, such as " &
        "github.com/owner/app.",
      "app 2: repo is required and must be text",
      "app 3 (o/a): build must be text"]

  test "unknown keys are ignored and reported":
    let catalog = parse(
      "format = 1\nextra = 1\n[[app]]\nrepo = \"owner/app\"\nicon = \"x.png\"\nnote = 2\n")
    check catalog.entries.len == 1
    check catalog.ignored == @["extra", "app 1: icon", "app 1: note"]

  test "text is not interpreted":
    let catalog = parse(
      "format = 1\n[[app]]\nrepo = \"owner/app\"\nname = \"<b>Bold</b> & \\\"quoted\\\"\"\n" &
      "description = \"<a href=\\\"http://x\\\">click</a>\"\n")
    check catalog.entries[0].name == "<b>Bold</b> & \"quoted\""
    check catalog.entries[0].description == "<a href=\"http://x\">click</a>"

  test "app as a static array of inline tables works, other items are skipped":
    let catalog = parse("format = 1\napp = [{repo = \"o/a\"}, 3]\n")
    check catalog.entries.len == 1
    check catalog.skipped == @["app 2: expected a table"]

  test "names and descriptions count characters, not bytes":
    let name = "\xC3\xA9".repeat(128)
    check parse("format = 1\nname = \"" & name & "\"").name == name
    check rejects("format = 1\nname = \"" & name & "e\"", "catalog name")
    let description = "\xE2\x9C\x93".repeat(200)
    let catalog = parse("format = 1\n[[app]]\nrepo = \"o/a\"\ndescription = \"" &
                        description & "\"\n")
    check catalog.entries.len == 1

suite "catalog render":
  test "render round-trips through parse":
    let entries = @[
      initEntry("owner/zeta", "Zeta"),
      initEntry("owner/alpha", "Alpha \"A\" \\ back", "Spaces and \xC3\xBCn\xC3\xAFcode \xE2\x9C\x93",
                false, "A.AppImage")]
    let text = render(entries, "Name with # hash")
    let parsed = parse(text)
    check parsed.name == "Name with # hash"
    check parsed.entries.len == 2
    check entries[0] in parsed.entries and entries[1] in parsed.entries
    check parsed.entries.mapIt(it.repo) == @["owner/alpha", "owner/zeta"]
    check parsed.skipped.len == 0 and parsed.ignored.len == 0
    check text.startsWith("# AppGlider catalog")

  test "render escapes control characters so the file stays valid":
    let nasty = "a\x00b\x07c\x7fd\re\nf"
    let table = parseToml(render([initEntry("owner/app", nasty)]))
    check table.get("app").items[0].get("name").str == nasty

  test "entry_for hides generated descriptions and keeps curated ones":
    let custom = customApp("owner/app", "App", true, "App.AppImage")
    check entryFor(custom) == initEntry("owner/app", "App", "", false, "App.AppImage")
    let built = starter()[0]
    let app = customApp(built.repo, built.name, not built.stableOnly, built.build,
                        built.description)
    check entryFor(app) == built

  test "the starter apps survive export and reimport":
    let apps = starter().mapIt(customApp(it.repo, it.name, not it.stableOnly, it.build,
                                         it.description))
    let parsed = parse(render(apps.mapIt(entryFor(it))))
    check parsed.entries.len == apps.len
    check parsed.skipped.len == 0
    check parsed.entries.mapIt(it.repo).sorted == apps.mapIt(it.repo).sorted

  test "sorting is by lower-case name then repository":
    let text = render([initEntry("o/b", "beta"), initEntry("o/a", "Beta"),
                       initEntry("o/c", "Alpha")])
    check parse(text).entries.mapIt(it.repo) == @["o/c", "o/a", "o/b"]

suite "starter catalog":
  test "the bundled catalog parses to 21 apps without problems":
    let catalog = read(ExampleCatalog)
    check catalog.entries.len == 21
    check catalog.skipped.len == 0 and catalog.ignored.len == 0
    check KnownIds.mapIt(it[0]).toHashSet <= catalog.entries.mapIt(it.repo).toHashSet
    check parse(ExampleCatalogText).entries == catalog.entries

  test "the bundled catalog matches the test fixture":
    check readFile(ExampleCatalog) == readFixture("artcraft.toml")

  test "every historic repository gets its historic id":
    let known = KnownIds.toTable
    for entry in starter():
      if entry.repo in known:
        let app = customApp(entry.repo, entry.name)
        check app.id == known[entry.repo]

  test "render then read gives the same entries":
    withTempRoot root:
      let entries = starter()
      writeFile(root / "c.toml", render(entries, "Round"))
      let back = read(root / "c.toml")
      check back.name == "Round"
      check back.entries.len == 21
      for entry in entries: check entry in back.entries

suite "catalog read":
  test "read file and errors":
    withTempRoot root:
      let path = root / "list.toml"
      writeFile(path, "format = 1\n[[app]]\nrepo = \"owner/app\"\n")
      check read(path).entries[0].repo == "owner/app"
      var message = ""
      try: discard read(root / "missing.toml")
      except CatalogError: message = getCurrentExceptionMsg()
      check message.startsWith("Cannot read ")
      check "No such file" in message
      writeFile(path, "format = 1\n#" & 'x'.repeat(MaxBytes))
      check "256 KiB" in errorOf(read(path))
      check "Cannot read" in errorOf(read(root))

suite "catalog address":
  const raw = "https://raw.githubusercontent.com/owner/repo/main/apps.toml"

  test "accepted forms map to the raw address":
    for text in ["https://github.com/owner/repo/blob/main/apps.toml",
                 "https://github.com/owner/repo/raw/main/apps.toml",
                 "https://raw.githubusercontent.com/owner/repo/main/apps.toml",
                 "github.com/owner/repo/blob/main/apps.toml",
                 "www.github.com/owner/repo/blob/main/apps.toml",
                 "http://github.com/owner/repo/blob/main/apps.toml",
                 "http://www.github.com/owner/repo/blob/main/apps.toml",
                 "raw.githubusercontent.com/owner/repo/main/apps.toml",
                 "  https://github.com/owner/repo/blob/main/apps.toml?plain=1#L1  ",
                 "HTTPS://GITHUB.COM/owner/repo/blob/main/apps.toml"]:
      check catalogAddress(text) == raw

  test "folders and encoded parts are kept":
    check catalogAddress("github.com/owner/repo/blob/v1.0/lists/my%20apps.toml") ==
      "https://raw.githubusercontent.com/owner/repo/v1.0/lists/my%20apps.toml"
    check catalogAddress("github.com/owner/repo/blob/main/my apps/caf\xC3\xA9.toml") ==
      "https://raw.githubusercontent.com/owner/repo/main/my%20apps/caf%C3%A9.toml"

  test "refused forms raise a plain sentence":
    for text in ["", "https://example.com/owner/repo/blob/main/apps.toml",
                 "https://gitlab.com/owner/repo/blob/main/apps.toml",
                 "https://user:pw@github.com/owner/repo/blob/main/apps.toml",
                 "https://github.com:8080/owner/repo/blob/main/apps.toml",
                 "ftp://github.com/owner/repo/blob/main/apps.toml",
                 "https://github.com/owner/repo/blob/main/../apps.toml",
                 "https://github.com/owner/repo/blob/main/./apps.toml",
                 "https://github.com/owner/repo/blob/main/%2e%2e/apps.toml",
                 "https://github.com/owner/repo/blob/main/lists%2F..%2Fapps.toml",
                 "https://github.com/owner/repo/blob/main/lists%5Capps.toml",
                 "https://github.com/owner/repo/blob/main//apps.toml",
                 "https://github.com/owner/repo/blob/main/apps\x00.toml",
                 "https://github.com/owner/repo/blob/main/apps\n.toml",
                 "github.com/owner/repo", "github.com/owner/repo/", "github.com/owner",
                 "github.com/owner/repo/tree/main/lists", "github.com/owner/repo/blob/main",
                 "github.com/owner/repo/releases/latest",
                 "github.com/-bad/repo/blob/main/apps.toml",
                 "github.com/owner/re po/blob/main/apps.toml",
                 "github.com/owner/../blob/main/apps.toml",
                 "raw.githubusercontent.com/owner/repo/main",
                 "raw.githubusercontent.com/owner/repo"]:
      check addressFails(text).len > 0

  test "a bare repository asks for the file":
    check "Link to the catalog file itself" in addressFails("github.com/owner/repo")

suite "toml syntax":
  test "comments and blank lines":
    let t = ents("# top\n\na = 1 # trailing\n\n   # indented\nb = 2\r\nc = 3\r\n")
    check t.get("a").num == 1 and t.get("b").num == 2 and t.get("c").num == 3

  test "bare and quoted keys":
    let t = ents("bare_key-1 = 1\n\"quoted key\" = 2\n'lit key' = 3\n\"\" = 4\n" &
                 "\"\\u00e9\" = 5\n1234 = 6\n")
    check t.get("bare_key-1").num == 1
    check t.get("quoted key").num == 2
    check t.get("lit key").num == 3
    check t.get("").num == 4
    check t.get("\xC3\xA9").num == 5
    check t.get("1234").num == 6

  test "dotted keys":
    let t = ents("a.b.c = 1\na . b . d = 2\n\"x.y\".z = 3\nfruit.apple.color = 'red'\n")
    check t.get("a").get("b").get("c").num == 1
    check t.get("a").get("b").get("d").num == 2
    check t.get("x.y").get("z").num == 3
    check t.get("fruit").get("apple").get("color").str == "red"

  test "dotted keys inside tables and headers":
    let t = ents("[a]\nb.c = 1\n[a.d]\ne = 2\n")
    check t.get("a").get("b").get("c").num == 1
    check t.get("a").get("d").get("e").num == 2

  test "basic strings with every escape":
    let t = ents("s = \"\\b\\t\\n\\f\\r\\\"\\\\ \\u00E9 \\U0001F600 \\u0041\"\n")
    check t.get("s").str == "\b\t\n\f\r\"\\ \xC3\xA9 \xF0\x9F\x98\x80 A"

  test "invalid escapes are rejected":
    for text in ["s = \"\\q\"", "s = \"\\u12\"", "s = \"\\uD800\"", "s = \"\\U00110000\"",
                 "s = \"\\uZZZZ\"", "s = \"abc"]:
      check tomlFails(text)

  test "literal strings":
    let t = ents("a = 'C:\\path\\n'\nb = ''\nc = 'say \"hi\"'\n")
    check t.get("a").str == "C:\\path\\n"
    check t.get("b").str == ""
    check t.get("c").str == "say \"hi\""

  test "multi-line basic strings":
    let t = ents("a = \"\"\"\nRoses\nViolets\"\"\"\n" &
                 "b = \"\"\"one \\\n   two \\\n\n   three\"\"\"\n" &
                 "c = \"\"\"say \"\"hi\"\" \\u00e9\"\"\"\n" &
                 "d = \"\"\"ends with quote\"\"\"\"\n" &
                 "e = \"\"\"a\r\nb\"\"\"\n")
    check t.get("a").str == "Roses\nViolets"
    check t.get("b").str == "one two three"
    check t.get("c").str == "say \"\"hi\"\" \xC3\xA9"
    check t.get("d").str == "ends with quote\""
    check t.get("e").str == "a\nb"

  test "multi-line literal strings":
    let t = ents("a = '''\nraw \\n text\n  keep'''\nb = '''it''s'''\nc = ''''quoted'''''\n")
    check t.get("a").str == "raw \\n text\n  keep"
    check t.get("b").str == "it''s"
    check t.get("c").str == "'quoted''"

  test "control characters in strings are rejected":
    check tomlFails("a = \"x\x01y\"")
    check tomlFails("a = 'x\x7fy'")
    check tomlFails("a = \"line\nbreak\"")
    check not tomlFails("a = \"tab\there\"")

  test "integers":
    let t = ents("a = 42\nb = -17\nc = +5\nd = 1_000_000\ne = 0xDEAD_beef\nf = 0o755\n" &
                 "g = 0b1101\nh = 0\ni = -0\n")
    check t.get("a").num == 42
    check t.get("b").num == -17
    check t.get("c").num == 5
    check t.get("d").num == 1_000_000
    check t.get("e").num == 0xDEADBEEF
    check t.get("f").num == 0o755
    check t.get("g").num == 13
    check t.get("h").num == 0
    check t.get("i").num == 0

  test "invalid integers are rejected":
    for text in ["a = 01", "a = 1__0", "a = _1", "a = 1_", "a = 0x", "a = 0b2", "a = 0o8",
                 "a = 12abc", "a = +", "a = 0x_1", "a = -0x1"]:
      check tomlFails(text)

  test "huge integers do not crash":
    check ents("a = 99999999999999999999999").get("a").num == high(int64)

  test "booleans":
    let t = ents("a = true\nb = false\n")
    check t.get("a").flag and not t.get("b").flag
    check tomlFails("a = True")

  test "floats and dates are accepted loosely":
    let t = ents("a = 3.14\nb = -1e10\nc = 6.02e+23\nd = 1_0.5\ne = inf\nf = nan\n" &
                 "g = 1979-05-27\nh = 1979-05-27T07:32:00Z\ni = 1979-05-27 07:32:00\n" &
                 "j = 07:32:00\nk = 1979-05-27T00:32:00.999-07:00\n")
    check t.get("a").kind == tkFloat and t.get("a").flt == 3.14
    check t.get("b").flt == -1e10
    check t.get("d").flt == 10.5
    check t.get("e").kind == tkFloat
    for key in ["g", "h", "i", "j", "k"]:
      check t.get(key).kind == tkDate
    check t.get("i").str == "1979-05-27 07:32:00"
    for text in ["a = 1.", "a = .5", "a = 1.e3", "a = 1e", "a = 01.5"]:
      check tomlFails(text)

  test "arrays":
    let t = ents("a = [1, 2, 3]\nb = []\nc = [ \"x\", 'y', ]\n" &
                 "d = [\n  1, # one\n  2,\n  # note\n  3\n]\ne = [[1, 2], [\"a\"]]\n" &
                 "f = [1, \"mixed\", true]\n")
    check t.get("a").items.mapIt(it.num) == @[1'i64, 2, 3]
    check t.get("b").items.len == 0
    check t.get("c").items.mapIt(it.str) == @["x", "y"]
    check t.get("d").items.len == 3
    check t.get("e").items[0].items.len == 2
    check t.get("f").items.len == 3
    for text in ["a = [1 2]", "a = [1,, 2]", "a = [1", "a = [,]"]:
      check tomlFails(text)

  test "inline tables":
    let t = ents("a = { x = 1, y = \"two\", z.w = 3 }\nb = {}\nc = { arr = [1, 2], t = { k = true } }\n")
    check t.get("a").get("x").num == 1
    check t.get("a").get("y").str == "two"
    check t.get("a").get("z").get("w").num == 3
    check t.get("b").fields.len == 0
    check t.get("c").get("t").get("k").flag
    for text in ["a = { x = 1,}", "a = { x = 1\n}", "a = { x = 1, x = 2 }", "a = { x }",
                 "a = { x = 1"]:
      check tomlFails(text)

  test "inline tables and static arrays are closed":
    check tomlFails("a = {x = 1}\n[a.y]\n")
    check tomlFails("a = {x = 1}\na.z = 2\n")
    check tomlFails("a = [{x = 1}]\n[[a]]\n")
    check tomlFails("a = [1]\n[[a]]\n")

  test "table headers":
    let t = ents("[server]\nhost = \"h\"\n[server.limits]\nmax = 5\n[ \"quoted\" . 'pieces' ]\nv = 1\n")
    check t.get("server").get("host").str == "h"
    check t.get("server").get("limits").get("max").num == 5
    check t.get("quoted").get("pieces").get("v").num == 1

  test "a super-table may be declared after its sub-table":
    let t = ents("[a.b]\nx = 1\n[a]\ny = 2\n")
    check t.get("a").get("y").num == 2
    check t.get("a").get("b").get("x").num == 1

  test "arrays of tables":
    let t = ents("[[app]]\nname = \"one\"\n[app.sub]\nk = 1\n[[app]]\nname = \"two\"\n" &
                 "[[app.items]]\nid = 1\n[[app.items]]\nid = 2\n[[app]]\n")
    let apps = t.get("app").items
    check apps.len == 3
    check apps[0].get("name").str == "one"
    check apps[0].get("sub").get("k").num == 1
    check apps[1].get("items").items.len == 2
    check apps[2].fields.len == 0

  test "duplicate keys and tables are errors":
    for text in ["a = 1\na = 2", "a = 1\n\"a\" = 2", "a.b = 1\na.b = 2", "a = 1\na.b = 2",
                 "[a]\n[a]", "[a]\nb = 1\n[a]\nc = 2", "a.b = 1\n[a]", "a = 1\n[a]",
                 "[a]\nb = 1\n[a.b]", "[[a]]\n[a]", "[a]\n[[a]]", "a.b.c = 1\n[a.b]",
                 "a = {}\na = {}"]:
      check tomlFails(text)

  test "statement shape errors":
    for text in ["a", "a =", "= 1", "a = 1 b = 2", "[a", "[a]]", "[[a]", "[]", "[a.]",
                 "a = 1 # ok\nb", "a b = 1", "a = \"x\" \"y\"", "\xEF\xBB\xBFa = 1",
                 "a = 1\r b = 2", "a = # c\n"]:
      check tomlFails(text)

  test "error messages carry a position":
    try:
      discard parseToml("a = 1\nb = ?\n")
      check false
    except TomlError:
      check "line 2" in getCurrentExceptionMsg()

  test "deep nesting is refused rather than overflowing":
    check tomlFails("a = " & "[".repeat(5000) & "]".repeat(5000))
    check tomlFails("a = " & "{a=".repeat(5000))

  test "control characters in comments are rejected":
    check tomlFails("# bad \x01\na = 1")
    check not tomlFails("# tab\there\na = 1")

  test "a realistic catalog written with every string form":
    let catalog = parse("""
# comment
format = 1
name = '''Multi line'''
app = [
  { repo = 'o/inline', name = "In\u006cine" },
]
""")
    check catalog.name == "Multi line"
    check catalog.entries[0].name == "Inline"
