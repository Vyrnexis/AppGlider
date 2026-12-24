## Tests of github/icons: SVG security checks, PNG/SVG normalisation, and
## bounded repository icon discovery via API trees and public web listings.
##
## Skipped Python test cases from tests/test_icons.py:
## - test_changed_icon_files_are_read_again_despite_the_pixmap_cache: GUI-only
##   (tests Qt's QPixmap cache `icon_pixmap`).
## - test_saved_icon_survives_restart_and_failed_replacement: tests
##   `Library.set_icon`/`icon_path` (belongs to install/library.nim).
## - test_unknown_and_symlinked_icon_locations_are_preserved: tests
##   `Library.set_icon`/`icon_path` (belongs to install/library.nim).

import std/[algorithm, json, monotimes, options, os, sequtils, sets, strutils, tables, times, unittest]
import sdl3
import sdl3_image as img
import appglider/core/[cancel, catalog]
import appglider/github/[http, icons]
import ./fakegithub
import ./helpers

const
  Svg =
    """<svg xmlns="http://www.w3.org/2000/svg" width="64" height="64">""" &
    """<path d="M0 0H64V64H0Z" fill="#39b3d7"/></svg>"""
  PngMagic = "\x89PNG\r\n\x1a\n"

var
  fake = startFake()
  fakeClockTicks: seq[float] = @[]
  fakeClockIndex = 0
  fakeNow = 1000.0

proc statusClock(): float {.nimcall, gcsafe.} =
  {.cast(gcsafe).}:
    fakeNow

proc scriptedMonoClock(): float {.nimcall, gcsafe.} =
  {.cast(gcsafe).}:
    if fakeClockIndex < fakeClockTicks.len:
      result = fakeClockTicks[fakeClockIndex]
      inc fakeClockIndex
    else:
      result = fakeClockTicks[^1]

proc makePng(w, h: int, r, g, b, a: uint8): string =
  let surf = createSurface(cint(w), cint(h), PIXELFORMAT_RGBA32)
  assert surf != nil
  defer: destroySurface(surf)
  let details = getPixelFormatDetails(surf.format)
  doAssert fillSurfaceRect(surf, nil, mapRGBA(details, nil, r, g, b, a))
  let mem = ioFromDynamicMem()
  assert mem != nil
  defer: discard closeIO(mem)
  doAssert img.savePNG_IO(surf, mem, false)
  let sz = getIOSize(mem)
  let ptrBuf = getPointerProperty(getIOProperties(mem), PROP_IOSTREAM_DYNAMIC_MEMORY_POINTER, nil)
  result = newString(int(sz))
  copyMem(addr result[0], ptrBuf, int(sz))

proc makeAlphaPng(w, h: int): string =
  ## Transparent canvas with a translucent coloured square in the middle.
  let surf = createSurface(cint(w), cint(h), PIXELFORMAT_RGBA32)
  assert surf != nil
  defer: destroySurface(surf)
  doAssert clearSurface(surf, 0, 0, 0, 0)
  let details = getPixelFormatDetails(surf.format)
  var box = Rect(x: cint(w div 4), y: cint(h div 4), w: cint(w div 2), h: cint(h div 2))
  doAssert fillSurfaceRect(surf, addr box, mapRGBA(details, nil, 0x39, 0xb3, 0xd7, 0x80))
  let mem = ioFromDynamicMem()
  assert mem != nil
  defer: discard closeIO(mem)
  doAssert img.savePNG_IO(surf, mem, false)
  let sz = getIOSize(mem)
  let ptrBuf = getPointerProperty(getIOProperties(mem), PROP_IOSTREAM_DYNAMIC_MEMORY_POINTER, nil)
  result = newString(int(sz))
  copyMem(addr result[0], ptrBuf, int(sz))

proc decodePng(data: string): tuple[w, h: int, surf: ptr Surface] =
  let io = ioFromConstMem(unsafeAddr data[0], csize_t(data.len))
  assert io != nil
  let surf = img.loadPNG_IO(io)
  discard closeIO(io)
  assert surf != nil
  (int(surf.w), int(surf.h), surf)

proc pixelRgba(surf: ptr Surface, x, y: int): tuple[r, g, b, a: uint8] =
  doAssert readSurfacePixel(surf, cint(x), cint(y), result.r, result.g, result.b, result.a)

proc listingJson(items: seq[tuple[name, path, contentType: string]]): string =
  var arr = newJArray()
  for it in items:
    arr.add %*{"name": it.name, "path": it.path, "contentType": it.contentType}
  $(%*{"payload": {"codeViewTreeRoute": {"tree": {"items": arr}}}})

proc quotePathLocal(path: string): string =
  for c in path:
    if c in {'A'..'Z', 'a'..'z', '0'..'9', '_', '.', '-', '~', '/'}: result.add c
    else: result.add '%' & toHex(ord(c), 2)

proc setupRepo(files: OrderedTable[string, string], repo = "owner/example-app",
               overrideTree: Option[Reply] = none(Reply),
               symlinkPaths: HashSet[string] = initHashSet[string]()) =
  var entries = newJArray()
  var dirs = initTable[string, seq[tuple[name, path, contentType: string]]]()
  var seenChildren = initHashSet[string]()
  dirs[""] = @[]
  for path, data in files:
    let mode = if path in symlinkPaths: "120000" else: "100644"
    entries.add %*{"path": path, "sha": repeat('a', 40), "mode": mode, "type": "blob", "size": data.len}
    fake.route("raw.githubusercontent.com/" & repo & "/HEAD/" & quotePathLocal(path), reply(200, data))
    let parts = path.split('/')
    var prefix = ""
    for i, part in parts:
      let full = if prefix.len == 0: part else: prefix & "/" & part
      let kind = if i < parts.high: "directory" else: "file"
      let key = prefix & "\0" & part
      if key notin seenChildren:
        seenChildren.incl key
        if prefix notin dirs: dirs[prefix] = @[]
        dirs[prefix].add (part, full, kind)
      if kind == "directory" and full notin dirs:
        dirs[full] = @[]
      prefix = full
  let treeReply =
    if overrideTree.isSome: overrideTree.get
    else: reply(200, $(%*{"tree": entries, "truncated": false}))
  fake.route("api.github.com/repos/" & repo & "/git/trees/HEAD?recursive=1", treeReply)
  for dirPath, rawItems in dirs:
    var items = rawItems
    items.sort(proc (a, b: tuple[name, path, contentType: string]): int = cmp(a.name, b.name))
    let routeKey =
      if dirPath.len == 0: "github.com/" & repo & "/tree/HEAD"
      else: "github.com/" & repo & "/tree/HEAD/" & quotePathLocal(dirPath)
    fake.route(routeKey, reply(200, listingJson(items)))

proc setupEndless(strongOnPage: int, repo = "owner/example-app", maxPages = 45) =
  ## Populates the deterministic priority-queue expansion of an endless 3-child tree,
  ## placing `ExampleApp.png` on the `strongOnPage`-th opened page (1-based).
  var queue: seq[tuple[path: string, depth: int]] = @[("", 0)]
  var opened = 0
  while queue.len > 0 and opened < maxPages:
    queue.sort(proc (a, b: tuple[path: string, depth: int]): int =
      result = cmp(-folderPriority(a.path), -folderPriority(b.path))
      if result == 0: result = cmp(a.depth, b.depth))
    let (path, depth) = queue[0]
    queue.delete(0)
    inc opened
    var items: seq[tuple[name, path, contentType: string]]
    for name in ["assets", "icons", "images"]:
      let child = if path.len == 0: name else: path & "/" & name
      items.add (name, child, "directory")
      if depth < 8 and worthOpening(child, depth):
        queue.add (child, depth + 1)
    if opened == strongOnPage:
      items.add ("ExampleApp.png", "ExampleApp.png", "file")
    let routeKey =
      if path.len == 0: "github.com/" & repo & "/tree/HEAD"
      else: "github.com/" & repo & "/tree/HEAD/" & quotePathLocal(path)
    fake.route(routeKey, reply(200, listingJson(items)))
  fake.route("raw.githubusercontent.com/" & repo & "/HEAD/ExampleApp.png", reply(200, Svg))

template withIconClient(c, body: untyped) =
  block:
    fake.clearRoutes()
    resetWalkTestLimits()
    testListingPause = 0.0
    fakeNow = 1000.0
    let c = fake.newTestClient("")
    c.status.setClock(statusClock)
    try:
      body
    finally:
      resetWalkTestLimits()
      free(c)

let custom = customApp("owner/example-app")

let layout = {
  "packaging/application.desktop": "[Desktop Entry]\nIcon=actual-app\n",
  "assets/logo.svg": Svg.replace("39b3d7", "112233"),
  "assets/linux/hicolor/512x512/apps/actual-app.svg": Svg,
  "assets/screenshot.svg": Svg,
}.toOrderedTable

suite "normalisation and SVG security":
  test "png and svg are normalised to bounded png":
    let bigPng = makePng(1024, 1024, 0x39, 0xb3, 0xd7, 0xff)
    for data in [Svg, bigPng]:
      let png = normaliseIcon(data)
      check png.startsWith(PngMagic)
      let (w, h, surf) = decodePng(png)
      defer: destroySurface(surf)
      check max(w, h) == 512

  test "the standard svg document type line is accepted":
    let doctype =
      "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n" &
      "<!DOCTYPE svg PUBLIC \"-//W3C//DTD SVG 1.1//EN\"" &
      " \"http://www.w3.org/Graphics/SVG/1.1/DTD/svg11.dtd\">\n"
    let png = normaliseIcon(doctype & Svg)
    let (w, h, surf) = decodePng(png)
    defer: destroySurface(surf)
    check w == 512 and h == 512

  test "processing instructions are dropped so no local file is read":
    withTempRoot dir:
      let css = dir / "local.css"
      writeFile(css, "path { fill: #ff0000; }")
      let stylesheet = "<?xml-stylesheet type=\"text/css\" href=\"" & css & "\"?>"
      let declaration = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
      for data in [
        stylesheet & Svg,
        declaration & stylesheet & Svg,
        declaration & "<?xpacket begin='' id='W5M0'?>" & Svg,
      ]:
        let png = normaliseIcon(data)
        let (_, _, surf) = decodePng(png)
        defer: destroySurface(surf)
        check pixelRgba(surf, 256, 256) == (0x39'u8, 0xb3'u8, 0xd7'u8, 0xff'u8)
      try:
        discard normaliseIcon("<?xml-stylesheet href='x'" & Svg)
        fail()
      except ValueError as e:
        check "malformed" in e.msg
    # Removing one instruction must not leave another behind.
    check withoutInstructions("<svg><<?a?>?xml-stylesheet href='x'?>") == "<svg>"

  test "raster icons are shrunk but never enlarged and alpha is preserved":
    for (side, expected) in [(32, 32), (1024, 512)]:
      let source = makePng(side, side, 0x39, 0xb3, 0xd7, 0xff)
      let png = normaliseIcon(source)
      let (w, h, surf) = decodePng(png)
      defer: destroySurface(surf)
      check (w, h) == (expected, expected)
      check pixelRgba(surf, expected div 2, expected div 2) == (0x39'u8, 0xb3'u8, 0xd7'u8, 0xff'u8)
    # Non-square PNG keeps aspect ratio and transparency.
    let alphaSrc = makeAlphaPng(1024, 512)
    let alphaOut = normaliseIcon(alphaSrc)
    let (aw, ah, asurf) = decodePng(alphaOut)
    defer: destroySurface(asurf)
    check (aw, ah) == (512, 256)
    check pixelRgba(asurf, 0, 0).a == 0'u8
    let mid = pixelRgba(asurf, 256, 128)
    check mid.a == 0x80'u8 and mid.r == 0x39'u8 and mid.g == 0xb3'u8 and mid.b == 0xd7'u8

  test "invalid, large and external resource images are rejected":
    let invalid = [
      "",
      "not an image",
      repeat('x', MaxIconBytes + 1),
      Svg.replace("width=\"64\"", "width=\"100000\""),
      Svg.replace("<path", "<image href=\"file:///etc/passwd\"/><path"),
      Svg.replace("<path", "<image xlink:href=\"file:///etc/passwd\"/><path"),
      Svg.replace("<path", "<image href=\"https://example.com/icon.png\"/><path"),
      "<!DOCTYPE svg [<!ENTITY x \"hello\">]>" & Svg,
      "<!DOCTYPE svg PUBLIC \"a\" \"b\" [<!ENTITY x \"hello\">]>" & Svg,
      "<!DOCTYPE svg PUBLIC \"a\" \"b\"><!DOCTYPE svg [<!ENTITY x \"y\">]>" & Svg,
      Svg.replace("<path", "<style>@import \"https://example.com/a.css\";</style><path"),
      Svg.replace("fill=\"#39b3d7\"", "fill=\"url(file:///tmp/image)\""),
      Svg.replace("fill=\"#39b3d7\"", "fill=\"url(http://x\""),
      Svg.replace("<path", "<style><x/>@import url(\"/tmp/evil.css\");</style><path"),
      Svg.replace("<path", "<style>@\\69mport \"/tmp/evil.css\";</style><path"),
      Svg.replace("<path", "<path style=\"fill: u\\72l(/tmp/image)\"/><path"),
      Svg.replace("<path", "<style>@&#x69;mport \"/tmp/evil.css\";</style><path"),
      "\xFF\xFE<svg xmlns=\"http://www.w3.org/2000/svg\"></svg>",
    ]
    for data in invalid:
      expect(ValueError):
        discard normaliseIcon(data)
    # Huge PNG dimensions in IHDR are refused before decoding.
    var hugePng = makePng(8, 8, 1, 2, 3, 255)
    hugePng[16] = '\x00'; hugePng[17] = '\x00'; hugePng[18] = '\x20'; hugePng[19] = '\x00' # 8192
    try:
      discard normaliseIcon(hugePng)
      fail()
    except ValueError as e:
      check e.msg == "Icon dimensions must be between 1 and 4096 pixels."

  test "shared shapes are accepted but repeated reuse is refused before drawing":
    let shared = Svg.replace(
      "<path",
      "<defs><linearGradient id=\"g\"><stop offset=\"0\" stop-color=\"#39b3d7\"/></linearGradient>" &
      "<rect id=\"r\" width=\"8\" height=\"8\" fill=\"url(#g)\"/></defs>" &
      "<use href=\"#r\"/><use href=\"#r\"/><path",
    )
    check normaliseIcon(shared).startsWith(PngMagic)
    # Non-square SVG keeps aspect ratio and transparent canvas outside drawn shapes.
    let wideSvg =
      """<svg xmlns="http://www.w3.org/2000/svg" width="200" height="64">""" &
      """<rect x="50" y="16" width="100" height="32" fill="#39b3d7"/></svg>"""
    let widePng = normaliseIcon(wideSvg)
    check not squarish(widePng)
    let (ww, wh, wsurf) = decodePng(widePng)
    defer: destroySurface(wsurf)
    check (ww, wh) == (512, 164)
    check pixelRgba(wsurf, 0, 0).a == 0'u8
    check pixelRgba(wsurf, 256, 82) == (0x39'u8, 0xb3'u8, 0xd7'u8, 0xff'u8)
    # Each level uses the one before it four times: 4**12 copies from a tiny file.
    var levels = @["<g id=\"l0\"><rect width=\"1\" height=\"1\"/></g>"]
    for depth in 1 .. 12:
      let uses = repeat("<use href=\"#l" & $(depth - 1) & "\"/>", 4)
      levels.add "<g id=\"l" & $depth & "\">" & uses & "</g>"
    let bomb =
      "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"64\" height=\"64\"><defs>" &
      levels.join("") &
      "</defs><use href=\"#l12\"/></svg>"
    let flat = Svg.replace(
      "<path", "<rect id=\"r\" width=\"1\" height=\"1\"/>" & repeat("<use href=\"#r\"/>", 65) & "<path"
    )
    for data in [bomb, flat]:
      let started = getMonoTime()
      try:
        discard normaliseIcon(data)
        fail()
      except ValueError as e:
        check "repeats" in e.msg
      check (getMonoTime() - started).inMilliseconds < 1000

suite "repository icon discovery":
  test "with plenty of allowance one api request lists files and images come from raw":
    withIconClient(c):
      var files = layout
      files["assets/linked-icon.svg"] = Svg
      setupRepo(files, symlinkPaths = toHashSet(["assets/linked-icon.svg"]))
      let result = discoverIcons(c, custom)
      check result.mapIt(it.name) == [
        "assets/linux/hicolor/512x512/apps/actual-app.svg",
        "assets/logo.svg",
      ]
      check result.allIt(it.png.startsWith(PngMagic))
      let reqs = fake.requests
      let apiReqs = reqs.filterIt(it.host == "api.github.com")
      let webReqs = reqs.filterIt(it.host == "github.com")
      let rawReqs = reqs.filterIt(it.host == "raw.githubusercontent.com")
      check apiReqs.len == 1
      check "/repos/owner/example-app/git/trees/HEAD" in apiReqs[0].target
      check webReqs.len == 0
      let readPaths = rawReqs.mapIt(it.target)
      check not readPaths.anyIt("linked-icon.svg" in it)
      check not readPaths.anyIt("screenshot.svg" in it)

  test "the web walk finds the same icons without any api request":
    let cases = [
      ("low allowance", true, none(Reply)),
      ("rate limited", false, some(reply(429, "", {"Retry-After": "60"}))),
      ("too big for the listing", false, some(reply(200, """{"tree": [], "truncated": true}"""))),
      ("unusable listing", false, some(reply(200, "[]"))),
    ]
    for (label, quotaLow, treeOverride) in cases:
      withIconClient(c):
        if quotaLow:
          c.status.observeHeaders([
            ("X-RateLimit-Remaining", "5"),
            ("X-RateLimit-Limit", "60"),
            ("X-RateLimit-Reset", "2000"),
          ])
        setupRepo(layout, overrideTree = treeOverride)
        let result = discoverIcons(c, custom)
        check result.mapIt(it.name) == [
          "assets/linux/hicolor/512x512/apps/actual-app.svg",
          "assets/logo.svg",
        ]
        check fake.requests.anyIt(it.host == "github.com")
        if quotaLow:
          check not fake.requests.anyIt(it.host == "api.github.com")

  test "reverse dns icon names and project names decide the ranking":
    withIconClient(c):
      let files = {
        "app.desktop": "[Desktop Entry]\nIcon=ai.vendor.example-app\n",
        "assets/icons/zzz-logo.png": Svg,
        "assets/icons/ai.vendor.example-app.svg": Svg,
        "assets/icons/example-app-icon.svg": Svg,
        "assets/icons/aaa-icon.svg": Svg,
      }.toOrderedTable
      setupRepo(files)
      let result = discoverIcons(c, custom)
      let names = result.mapIt(it.name)
      check names[0] == "assets/icons/ai.vendor.example-app.svg"  # declared name
      check names[1] == "assets/icons/example-app-icon.svg"       # matches the project
    withIconClient(c):
      let plain = {
        "assets/icons/zzz-logo.png": Svg,
        "assets/icons/example-app-icon.svg": Svg,
        "assets/icons/aaa-icon.svg": Svg,
      }.toOrderedTable
      setupRepo(plain)
      let result = discoverIcons(c, custom)
      check result[0].name == "assets/icons/example-app-icon.svg"

  test "images named after the project count and platform variants do not":
    withIconClient(c):
      var files = initOrderedTable[string, string]()
      for name in [
        "ExampleApp.svg",
        "ExampleApp.png",
        "ExampleApp_192px.png",
        "ExampleApp_128px.png",
        "ExampleApp_32px.png",
        "ExampleApp-mac_128px.png",
        "ExampleApp_about.svg",
        "ExampleApp_gradient.svg",
        "ExampleApp_192px_grayscale.png",
        "ExampleAppTitle.png",
        "unrelated.png",
        "ams_icon.svg",
      ]:
        files["resources/images/" & name] = Svg
      setupRepo(files)
      let result = discoverIcons(c, custom)
      let names = result.mapIt(it.name.rsplit('/', maxsplit = 1)[1])
      check names[0 .. 2] == ["ExampleApp_192px.png", "ExampleApp_128px.png", "ExampleApp_32px.png"]
      check "ExampleApp-mac_128px.png" notin names
      check "ExampleApp_about.svg" notin names
      check "ExampleApp_192px_grayscale.png" notin names
      check "unrelated.png" notin names

  test "preview build logos and non-square artwork come after the icon":
    withIconClient(c):
      let wide = Svg.replace("width=\"64\"", "width=\"200\"")
      let files = {
        "icons/insider/example_app.svg": Svg.replace("39b3d7", "ff8800"),
        "icons/stable/example_app.svg": Svg,
        "icons/corner_512.svg": wide,
      }.toOrderedTable
      setupRepo(files)
      let result = discoverIcons(c, custom)
      check result.mapIt(it.name) == ["icons/stable/example_app.svg", "icons/corner_512.svg"]

  test "a very short project name does not match everything containing it":
    withIconClient(c):
      var files = initOrderedTable[string, string]()
      for n in ["app", "happy", "map", "icon"]:
        files["images/" & n & ".png"] = Svg
      setupRepo(files, repo = "owner/app")
      let found = discoverIcons(c, customApp("owner/app")).mapIt(it.name)
      check found == ["images/icon.png"]  # "app" is too short to count as a name

  test "bad candidates are bounded and missing images are skipped":
    withIconClient(c):
      var files = initOrderedTable[string, string]()
      for n in 0 ..< 20:
        files["assets/icon-" & $n & ".png"] = "broken" & char(n)
      setupRepo(files)
      let result = discoverIcons(c, custom)
      check result.len == 0
      check fake.requests.filterIt(it.host == "api.github.com").len == 1
      check fake.requests.filterIt(it.host == "raw.githubusercontent.com").len == 8
    withIconClient(c):
      let files = {"assets/icon.svg": Svg, "assets/icon-b.svg": Svg}.toOrderedTable
      setupRepo(files)
      check discoverIcons(c, custom).len == 2

  test "a broken image does not hide a good one with the same name":
    withIconClient(c):
      let files = {
        "icons/512x512/example_app.png": "broken",
        "icons/scalable/example_app.svg": Svg,
      }.toOrderedTable
      setupRepo(files)
      let result = discoverIcons(c, custom)
      check result.mapIt(it.name) == ["icons/scalable/example_app.svg"]

  test "cancellation is honoured before any request and during the walk":
    withIconClient(c):
      let token = newCancelToken()
      defer: free(token)
      cancel(token)
      expect(Cancelled):
        discard discoverIcons(c, custom, token)
      check fake.requests.len == 0
    withIconClient(c):
      c.status.observeHeaders([
        ("X-RateLimit-Remaining", "5"),
        ("X-RateLimit-Limit", "60"),
        ("X-RateLimit-Reset", "2000"),
      ])
      fake.route("github.com/owner/example-app/tree/HEAD",
                 reply(200, listingJson(@[("a", "a", "directory")])))
      fake.route("github.com/owner/example-app/tree/HEAD/a",
                 reply(200, listingJson(@[])))
      let token = newCancelToken()
      defer: free(token)
      let onProgress: IconProgress = proc (msg: string) {.closure, gcsafe.} =
        if "1 pages so far" in msg:
          cancel(token)
      expect(Cancelled):
        discard discoverIcons(c, custom, token, onProgress)
      check fake.hits("github.com/owner/example-app/tree/HEAD/a") == 0

  test "a moved repository is followed by its new name":
    withIconClient(c):
      c.status.observeHeaders([
        ("X-RateLimit-Remaining", "5"),
        ("X-RateLimit-Limit", "60"),
        ("X-RateLimit-Reset", "2000"),
      ])
      fake.route("github.com/owner/example-app/tree/HEAD",
                 reply(301, "", {"Location": "https://github.com/new-owner/new-name/tree/HEAD"}))
      fake.route("github.com/new-owner/new-name/tree/HEAD",
                 reply(200, listingJson(@[
                   ("assets", "assets", "directory"),
                   ("logo.svg", "logo.svg", "file"),
                 ])))
      fake.route("github.com/new-owner/new-name/tree/HEAD/assets",
                 reply(200, listingJson(@[])))
      fake.route("raw.githubusercontent.com/new-owner/new-name/HEAD/logo.svg",
                 reply(200, Svg))
      let result = discoverIcons(c, custom)
      check result.mapIt(it.name) == ["logo.svg"]
      let webReqs = fake.requests.filterIt(it.host == "github.com")
      check webReqs[0].target == "/owner/example-app/tree/HEAD"
      check webReqs[1].target == "/new-owner/new-name/tree/HEAD"
      check webReqs[2].target == "/new-owner/new-name/tree/HEAD/assets"
      let rawReqs = fake.requests.filterIt(it.host == "raw.githubusercontent.com")
      check rawReqs.len == 1
      check rawReqs[0].target == "/new-owner/new-name/HEAD/logo.svg"

  test "a listing too large for the api falls back to the web walk":
    withIconClient(c):
      c.setMetadataLimit(50)
      setupRepo(layout, overrideTree = some(reply(200, repeat(' ', 100))))
      let result = discoverIcons(c, custom)
      check result.len == 2
      check fake.requests.filterIt(it.host == "api.github.com").len == 1
      check fake.requests.anyIt(it.host == "github.com")
    withIconClient(c):
      setupRepo(layout, overrideTree = some(reply(429, "", {"Retry-After": "60"})))
      let result = discoverIcons(c, custom)
      check result.len == 2
      check fake.requests.filterIt(it.host == "api.github.com").len == 1
      check fake.requests.anyIt(it.host == "github.com")

suite "web folder walk":
  test "the walk opens top levels then only artwork-like folders and skips dependencies":
    withIconClient(c):
      testExtraPages = 1000  # no early stop here
      let tree = {
        "": @["src", "docs", "assets", "3rdParty", "packaging", "README.md"],
        "src": @["Gui", "Mod", "3rdParty", "main.cpp"],
        "src/Gui": @["Icons", "Dialogs", "x.cpp"],
        "src/Gui/Icons": @["app.svg"],
        "src/Gui/Dialogs": @["dialog.cpp"],
        "src/Mod": @["Part", "a.py"],
        "src/Mod/Part": @["part.svg"],
        "assets": @["icons", "notes.md"],
        "assets/icons": @["app", "ui"],
        "assets/icons/app": @["linux/exports/hicolor"],
        "assets/icons/app/linux/exports/hicolor": @["16x16", "128x128", "512x512", "scalable"],
        "assets/icons/app/linux/exports/hicolor/512x512": @["apps"],
        "assets/icons/app/linux/exports/hicolor/512x512/apps": @["app.png"],
        "assets/icons/app/linux/exports/hicolor/128x128": @["apps"],
        "assets/icons/app/linux/exports/hicolor/128x128/apps": @["app.png"],
        "assets/icons/app/linux/exports/hicolor/16x16": @["apps"],
        "assets/icons/app/linux/exports/hicolor/16x16/apps": @["app.png"],
        "assets/icons/app/linux/exports/hicolor/scalable": @["apps"],
        "assets/icons/app/linux/exports/hicolor/scalable/apps": @["app.svg"],
        "packaging": @["linux"],
        "packaging/linux": @["app.desktop"],
      }.toTable
      for path, children in tree:
        var items: seq[tuple[name, path, contentType: string]]
        for name in children:
          let full = if path.len == 0: name else: path & "/" & name
          let base = name.rsplit('/', maxsplit = 1)[^1]
          let kind = if full in tree: "directory" else: "file"
          items.add (base, full, kind)
        let key =
          if path.len == 0: "github.com/owner/example-app/tree/HEAD"
          else: "github.com/owner/example-app/tree/HEAD/" & quotePathLocal(path)
        fake.route(key, reply(200, listingJson(items)))

      let (files, _) = webFiles(c, custom)
      var opened: seq[string]
      const prefix = "/owner/example-app/tree/HEAD"
      for req in fake.requests:
        if req.host == "github.com" and req.target.startsWith(prefix):
          var p = req.target[prefix.len .. ^1]
          if p.startsWith("/"): p = p[1 .. ^1]
          opened.add p

      check "3rdParty" notin opened
      check "docs" notin opened
      check "src/3rdParty" notin opened
      check "src/Gui" in opened          # second-level folders are all looked at
      check "src/Gui/Icons" in opened    # then the artwork-like one inside
      check "src/Gui/Dialogs" notin opened
      check "src/Mod/Part" notin opened
      const hicolor = "assets/icons/app/linux/exports/hicolor"
      check (hicolor & "/512x512/apps") in opened
      check (hicolor & "/128x128/apps") in opened
      check (hicolor & "/16x16") notin opened  # only the largest sizes
      check "src/Gui/Icons/app.svg" in files
      for _, size in files:
        check size.isNone
      check opened[0] == ""

  test "the walk stops a little after the first strong candidate":
    for (page, total) in [(2, 8), (4, 10), (12, 24)]:  # page + max(6, page)
      withIconClient(c):
        setupEndless(page)
        let (files, _) = webFiles(c, custom)
        check fake.requests.len == total
        check "ExampleApp.png" in files
    withIconClient(c):
      setupEndless(99)  # none: the page cap applies
      discard webFiles(c, custom)
      check fake.requests.len == 40

  test "the walk stops when GitHub refuses more requests and keeps what it found":
    for (code, asked) in [(429, 2), (403, 2), (404, 4)]:  # a missing folder is only skipped
      withIconClient(c):
        const root = "github.com/owner/example-app/tree/HEAD"
        fake.route(root, reply(200, listingJson(@[
          ("a", "a", "directory"), ("b", "b", "directory"), ("c", "c", "directory"),
          ("logo.svg", "logo.svg", "file")])))
        for name in ["a", "b", "c"]:
          fake.route(root & "/" & name, reply(code))
        let (files, _) = webFiles(c, custom)
        check fake.requests.len == asked
        check "logo.svg" in files
        check c.retryTable.len == 0  # an icon search never blocks downloads
    withIconClient(c):
      c.setRetryUntil("github.com", 1e12)
      check webFiles(c, custom).files.len == 0
      check fake.requests.len == 0

  test "what counts as a strong candidate":
    for (path, strong) in [
      ("res/ExampleApp.png", true),
      ("res/example_app_128px.svg", true),
      ("assets/hicolor/512x512/apps/whatever.png", true),
      ("res/ExampleApp-mac_128px.png", false),
      ("res/ExampleApp_about.svg", false),
      ("res/ExampleApp.ico", false),
      ("res/other.png", false),
    ]:
      check isStrong(path, "exampleapp") == strong
    check not isStrong("res/app.png", "app")  # names under four letters never match
    check isStrong("x/hicolor/app.png", "app")

  test "the search reports what it is doing so a slow one does not look frozen":
    proc checkReports() =
      withIconClient(c):
        setupEndless(2)
        fake.route("api.github.com/repos/owner/example-app/git/trees/HEAD?recursive=1",
                   reply(429, "", {"Retry-After": "60"}))
        var messages: seq[string]
        let cb: IconProgress = proc (msg: string) {.closure, gcsafe.} =
          messages.add msg
        discard discoverIcons(c, custom, progress = cb)
        check messages[0] == "Reading Example App's file list…"
        check "up to half a minute" in messages[1]
        let pages = messages.filterIt("pages so far" in it)
        var expectedPages: seq[string]
        for n in 1 .. 8:
          expectedPages.add "Looking through Example App's folders… " & $n & " pages so far"
        check pages == expectedPages
        check messages[^1] == "Checking the possible icons…"
      withIconClient(c):
        c.status.observeHeaders([
          ("X-RateLimit-Remaining", "5"),
          ("X-RateLimit-Limit", "60"),
          ("X-RateLimit-Reset", "2000"),
        ])
        fake.route("github.com/owner/example-app/tree/HEAD", reply(200, listingJson(@[])))
        discard discoverIcons(c, custom)  # progress is optional
    checkReports()

  test "the walk is capped in pages and time and survives page failures":
    proc setupDTree(depthLimit = 3) =
      proc addNode(path: string, depth: int) =
        var items: seq[tuple[name, path, contentType: string]]
        for i in 0 ..< 3:
          let name = "d" & $i
          let child = if path.len == 0: name else: path & "/" & name
          items.add (name, child, "directory")
          if depth < depthLimit:
            addNode(child, depth + 1)
        let key =
          if path.len == 0: "github.com/owner/example-app/tree/HEAD"
          else: "github.com/owner/example-app/tree/HEAD/" & quotePathLocal(path)
        fake.route(key, reply(200, listingJson(items)))
      addNode("", 0)

    withIconClient(c):
      testMaxListings = 7
      setupDTree()
      discard webFiles(c, custom)
      check fake.requests.len == 7

    withIconClient(c):
      fakeClockTicks = @[0.0, 0.0, 100.0, 100.0]
      fakeClockIndex = 0
      testMonoClock = scriptedMonoClock
      setupDTree()
      discard webFiles(c, custom)
      check fake.requests.len == 1  # the time budget ended it

    withIconClient(c):
      fake.route("github.com/owner/example-app/tree/HEAD", reply(500))
      let (files, _) = webFiles(c, custom)
      check files.len == 0
      check fake.requests.len == 1
      check fake.requests[0].target == "/owner/example-app/tree/HEAD"

    withIconClient(c):
      fake.route("github.com/owner/example-app/tree/HEAD",
                 reply(200, listingJson(@[
                   ("assets", "assets", "directory"),
                   ("logo.svg", "logo.svg", "file"),
                 ])))
      fake.route("github.com/owner/example-app/tree/HEAD/assets", reply(500))
      let (files, _) = webFiles(c, custom)
      var keys: seq[string]
      for k in files.keys: keys.add k
      check keys == ["logo.svg"]  # what was learnt before the failure stays

  test "normaliseUserIcon accepts BMP while normaliseIcon stays strict PNG/SVG":
    # Minimal 1x1 24-bit uncompressed BMP (58 bytes).
    let bmpBytes = @[
      0x42'u8, 0x4D, 0x3A, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x36, 0x00, 0x00, 0x00,
      0x28, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x00,
      0x18, 0x00, 0x00, 0x00, 0x00, 0x00, 0x04, 0x00, 0x00, 0x00, 0x13, 0x0B, 0x00, 0x00,
      0x13, 0x0B, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
      0xFF, 0x00, 0x00, 0x00,
    ]
    var bmp = newString(bmpBytes.len)
    for i, b in bmpBytes: bmp[i] = char(b)
    expect ValueError:
      discard normaliseIcon(bmp)
    let png = normaliseUserIcon(bmp)
    check png.startsWith("\x89PNG\r\n\x1a\n")
    expect ValueError:
      discard normaliseUserIcon("not an image")
    # Unsized raster formats (such as PNM/PPM) are refused rather than decoded blind.
    expect ValueError:
      discard normaliseUserIcon("P6\n1 1\n255\n\x00\x00\x00")
    # Valid tiny GIF89a (1x1) is accepted by normaliseUserIcon.
    let tinyGifBytes = @[
      0x47'u8, 0x49, 0x46, 0x38, 0x39, 0x61,  # GIF89a
      0x01, 0x00, 0x01, 0x00,                 # 1x1
      0x80, 0x00, 0x00,                       # GCT flag (2 colours)
      0x39, 0xb3, 0xd7, 0x00, 0x00, 0x00,     # colour 0, colour 1
      0x2c, 0x00, 0x00, 0x00, 0x00,           # Image descriptor
      0x01, 0x00, 0x01, 0x00, 0x00,           # 1x1
      0x02, 0x02, 0x44, 0x01, 0x00,           # LZW image data
      0x3b,                                   # Trailer
    ]
    var tinyGif = newString(tinyGifBytes.len)
    for i, b in tinyGifBytes: tinyGif[i] = char(b)
    let gifPng = normaliseUserIcon(tinyGif)
    check gifPng.startsWith(PngMagic)

  test "oversize raster headers are rejected before decoding":
    const expectedMsg = "Icon dimensions must be between 1 and 4096 pixels."
    # Hand-made GIF89a declaring 30000x30000 (0x7530 LE) with a tiny body.
    let hugeGif = "GIF89a\x30\x75\x30\x75\x00\x00\x00;"
    # GIF with 16x16 logical screen but 30000x30000 image descriptor.
    let hugeGifFrame =
      "GIF89a\x10\x00\x10\x00\x00\x00\x00" &
      "\x2c\x00\x00\x00\x00\x30\x75\x30\x75\x00;"
    # Hand-made BMP declaring 30000x30000 in BITMAPINFOHEADER.
    let hugeBmpBytes = @[
      0x42'u8, 0x4D, 0x3A, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x36, 0x00, 0x00, 0x00,
      0x28, 0x00, 0x00, 0x00, 0x30, 0x75, 0x00, 0x00, 0x30, 0x75, 0x00, 0x00, 0x01, 0x00,
      0x18, 0x00, 0x00, 0x00, 0x00, 0x00, 0x04, 0x00, 0x00, 0x00, 0x13, 0x0B, 0x00, 0x00,
      0x13, 0x0B, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
      0xFF, 0x00, 0x00, 0x00,
    ]
    var hugeBmp = newString(hugeBmpBytes.len)
    for i, b in hugeBmpBytes: hugeBmp[i] = char(b)
    # Hand-made JPEG with SOI + APP0 + SOF0 declaring 30000x30000.
    let hugeJpg =
      "\xFF\xD8" &
      "\xFF\xE0\x00\x10JFIF\x00\x01\x01\x00\x00\x01\x00\x01\x00\x00" &
      "\xFF\xC0\x00\x0B\x08\x75\x30\x75\x30\x01\x01\x11\x00" &
      "\xFF\xD9"
    # Hand-made WebP VP8X declaring 30000x30000 (29999 = 0x00752F LE).
    let hugeWebp =
      "RIFF\x16\x00\x00\x00WEBP" &
      "VP8X\x0A\x00\x00\x00" &
      "\x00\x00\x00\x00" &
      "\x2F\x75\x00" &
      "\x2F\x75\x00"
    # Hand-made ICO with a single PNG entry declaring 30000x30000 in IHDR.
    var tinyPngHdr = makePng(8, 8, 1, 2, 3, 255)
    tinyPngHdr[16] = '\x00'; tinyPngHdr[17] = '\x00'
    tinyPngHdr[18] = '\x75'; tinyPngHdr[19] = '\x30'
    tinyPngHdr[20] = '\x00'; tinyPngHdr[21] = '\x00'
    tinyPngHdr[22] = '\x75'; tinyPngHdr[23] = '\x30'
    let sz = uint32(tinyPngHdr.len)
    let hugeIco =
      "\x00\x00\x01\x00\x01\x00" &
      "\x00\x00\x00\x00\x01\x00\x20\x00" &
      char(sz and 0xFF'u32) & char((sz shr 8) and 0xFF'u32) &
      char((sz shr 16) and 0xFF'u32) & char((sz shr 24) and 0xFF'u32) &
      "\x16\x00\x00\x00" &
      tinyPngHdr

    for sample in [hugeGif, hugeGifFrame, hugeBmp, hugeJpg, hugeWebp, hugeIco]:
      let started = getMonoTime()
      try:
        discard normaliseUserIcon(sample)
        fail()
      except ValueError as e:
        check e.msg == expectedMsg
      check (getMonoTime() - started).inMilliseconds < 1000

  test "mixed repository paths follow the deterministic ranking order":
    withIconClient(c):
      let files = {
        "app.desktop": "[Desktop Entry]\nIcon=declared-icon\n",
        "assets/icons/z-plain-icon.svg": Svg,
        "assets/icons/a-plain-icon.png": Svg,
        "assets/icons/example-app-32.png": Svg,
        "assets/icons/example-app-128.png": Svg,
        "assets/linux/example-app.svg": Svg,
        "assets/linux/example-app-256.png": Svg,
        "assets/insider/declared-icon.svg": Svg,
        "assets/declared-icon-2.png": Svg,
        "assets/declared-icon.svg": Svg,
      }.toOrderedTable
      setupRepo(files)
      let result = discoverIcons(c, custom)
      check result.mapIt(it.name) == [
        "assets/declared-icon.svg",
        "assets/linux/example-app-256.png",
        "assets/linux/example-app.svg",
        "assets/icons/example-app-128.png",
      ]

  test "web walk expands mixed folders in priority, depth, and insertion order":
    withIconClient(c):
      testExtraPages = 1000
      let tree = {
        "": @["zeta", "icons", "assets", "alpha"],
        "zeta": @["sub"],
        "zeta/sub": @[],
        "icons": @["deep", "logo"],
        "icons/deep": @[],
        "icons/logo": @[],
        "assets": @["icons", "other"],
        "assets/icons": @[],
        "assets/other": @[],
        "alpha": @[],
      }.toTable
      for path, children in tree:
        var items: seq[tuple[name, path, contentType: string]]
        for name in children:
          let full = if path.len == 0: name else: path & "/" & name
          items.add (name, full, "directory")
        let key =
          if path.len == 0: "github.com/owner/example-app/tree/HEAD"
          else: "github.com/owner/example-app/tree/HEAD/" & quotePathLocal(path)
        fake.route(key, reply(200, listingJson(items)))

      discard webFiles(c, custom)
      var opened: seq[string]
      const prefix = "/owner/example-app/tree/HEAD"
      for req in fake.requests:
        if req.host == "github.com" and req.target.startsWith(prefix):
          var p = req.target[prefix.len .. ^1]
          if p.startsWith("/"): p = p[1 .. ^1]
          opened.add p
      check opened == [
        "",
        "icons",
        "icons/logo",
        "icons/deep",
        "assets",
        "assets/icons",
        "assets/other",
        "zeta",
        "alpha",
        "zeta/sub",
      ]

func le16(v: uint16): string =
  result = newString(2)
  result[0] = char(v and 0xFF'u16)
  result[1] = char((v shr 8) and 0xFF'u16)

func le32(v: uint32): string =
  result = newString(4)
  result[0] = char(v and 0xFF'u32)
  result[1] = char((v shr 8) and 0xFF'u32)
  result[2] = char((v shr 16) and 0xFF'u32)
  result[3] = char((v shr 24) and 0xFF'u32)

func leI32(v: int32): string = le32(cast[uint32](v))

func be16(v: uint16): string =
  result = newString(2)
  result[0] = char((v shr 8) and 0xFF'u16)
  result[1] = char(v and 0xFF'u16)

func be32(v: uint32): string =
  result = newString(4)
  result[0] = char((v shr 24) and 0xFF'u32)
  result[1] = char((v shr 16) and 0xFF'u32)
  result[2] = char((v shr 8) and 0xFF'u32)
  result[3] = char(v and 0xFF'u32)

proc makeJpg(w, h: int, r, g, b: uint8): string =
  let surf = createSurface(cint(w), cint(h), PIXELFORMAT_RGBA32)
  assert surf != nil
  defer: destroySurface(surf)
  let details = getPixelFormatDetails(surf.format)
  doAssert fillSurfaceRect(surf, nil, mapRGBA(details, nil, r, g, b, 0xFF'u8))
  let mem = ioFromDynamicMem()
  assert mem != nil
  defer: discard closeIO(mem)
  doAssert img.saveJPG_IO(surf, mem, false, 90)
  let sz = getIOSize(mem)
  let ptrBuf = getPointerProperty(getIOProperties(mem), PROP_IOSTREAM_DYNAMIC_MEMORY_POINTER, nil)
  result = newString(int(sz))
  copyMem(addr result[0], ptrBuf, int(sz))

proc makeIcoSingle(payload: string, wByte = 0'u8, hByte = 0'u8): string =
  "\x00\x00\x01\x00\x01\x00" &
    char(wByte) & char(hByte) & "\x00\x00\x01\x00\x20\x00" &
    le32(uint32(payload.len)) &
    le32(22'u32) &
    payload

proc makeDibIco(dibSize: uint32, w, hRaw: int32): string =
  let dib = le32(dibSize) & leI32(w) & leI32(hRaw) & repeat('\x00', 28)
  makeIcoSingle(dib, 16'u8, 16'u8)

proc makeInfoBmp(w, h: int32, dibSize = 40'u32): string =
  "BM" & le32(58'u32) & "\x00\x00\x00\x00" & le32(54'u32) &
    le32(dibSize) & leI32(w) & leI32(h) &
    le16(1'u16) & le16(24'u16) & repeat('\x00', 24) &
    "\xD7\xB3\x39\x00"

proc makeCoreBmp(w, h: uint16): string =
  "BM" & le32(30'u32) & "\x00\x00\x00\x00" & le32(26'u32) &
    le32(12'u32) & le16(w) & le16(h) &
    le16(1'u16) & le16(24'u16) &
    "\xD7\xB3\x39\x00"

proc makeVp8Webp(wRaw, hRaw: uint16, sync = "\x9D\x01\x2A", chunkSize = 10'u32): string =
  "RIFF" & le32(22'u32) & "WEBP" &
    "VP8 " & le32(chunkSize) &
    "\x00\x00\x00" & sync & le16(wRaw) & le16(hRaw)

proc makeVp8lWebp(w, h: uint32, sig = '\x2F', chunkSize = 5'u32): string =
  let bits = ((w - 1'u32) and 0x3FFF'u32) or (((h - 1'u32) and 0x3FFF'u32) shl 14)
  "RIFF" & le32(17'u32) & "WEBP" &
    "VP8L" & le32(chunkSize) &
    $sig & le32(bits)

proc makeSofJpg(w, h: uint16): string =
  "\xFF\xD8" &
    "\xFF\xE0\x00\x10JFIF\x00\x01\x01\x00\x00\x01\x00\x01\x00\x00" &
    "\xFF\xC0\x00\x0B\x08" & be16(h) & be16(w) & "\x01\x01\x11\x00" &
    "\xFF\xD9"

proc patchPngDims(png: string, w, h: uint32): string =
  result = png
  let wb = be32(w)
  let hb = be32(h)
  for i in 0 ..< 4:
    result[16 + i] = wb[i]
    result[20 + i] = hb[i]

suite "user image formats and header validation":
  const
    DimErr = "Icon dimensions must be between 1 and 4096 pixels."
    UserImgErr = "Choose a valid PNG, SVG, JPG, BMP, or ICO image."
    # Minimal valid 1x1 grayscale JPEG (331 bytes).
    TinyJpg =
      "\xFF\xD8\xFF\xE0\x00\x10\x4A\x46\x49\x46\x00\x01\x01\x00\x00\x01" &
      "\x00\x01\x00\x00\xFF\xDB\x00\x43\x00\x08\x06\x06\x07\x06\x05\x08" &
      "\x07\x07\x07\x09\x09\x08\x0A\x0C\x14\x0D\x0C\x0B\x0B\x0C\x19\x12" &
      "\x13\x0F\x14\x1D\x1A\x1F\x1E\x1D\x1A\x1C\x1C\x20\x24\x2E\x27\x20" &
      "\x22\x2C\x23\x1C\x1C\x28\x37\x29\x2C\x30\x31\x34\x34\x34\x1F\x27" &
      "\x39\x3D\x38\x32\x3C\x2E\x33\x34\x32\xFF\xC0\x00\x0B\x08\x00\x01" &
      "\x00\x01\x01\x01\x11\x00\xFF\xC4\x00\x1F\x00\x00\x01\x05\x01\x01" &
      "\x01\x01\x01\x01\x00\x00\x00\x00\x00\x00\x00\x00\x01\x02\x03\x04" &
      "\x05\x06\x07\x08\x09\x0A\x0B\xFF\xC4\x00\xB5\x10\x00\x02\x01\x03" &
      "\x03\x02\x04\x03\x05\x05\x04\x04\x00\x00\x01\x7D\x01\x02\x03\x00" &
      "\x04\x11\x05\x12\x21\x31\x41\x06\x13\x51\x61\x07\x22\x71\x14\x32" &
      "\x81\x91\xA1\x08\x23\x42\xB1\xC1\x15\x52\xD1\xF0\x24\x33\x62\x72" &
      "\x82\x09\x0A\x16\x17\x18\x19\x1A\x25\x26\x27\x28\x29\x2A\x34\x35" &
      "\x36\x37\x38\x39\x3A\x43\x44\x45\x46\x47\x48\x49\x4A\x53\x54\x55" &
      "\x56\x57\x58\x59\x5A\x63\x64\x65\x66\x67\x68\x69\x6A\x73\x74\x75" &
      "\x76\x77\x78\x79\x7A\x83\x84\x85\x86\x87\x88\x89\x8A\x92\x93\x94" &
      "\x95\x96\x97\x98\x99\x9A\xA2\xA3\xA4\xA5\xA6\xA7\xA8\xA9\xAA\xB2" &
      "\xB3\xB4\xB5\xB6\xB7\xB8\xB9\xBA\xC2\xC3\xC4\xC5\xC6\xC7\xC8\xC9" &
      "\xCA\xD2\xD3\xD4\xD5\xD6\xD7\xD8\xD9\xDA\xE1\xE2\xE3\xE4\xE5\xE6" &
      "\xE7\xE8\xE9\xEA\xF1\xF2\xF3\xF4\xF5\xF6\xF7\xF8\xF9\xFA\xFF\xDA" &
      "\x00\x08\x01\x01\x00\x00\x3F\x00\x2B\xFF\xD9"
    # Minimal valid 1x1 lossless WebP (VP8L).
    TinyWebp =
      "\x52\x49\x46\x46\x1A\x00\x00\x00" &
      "\x57\x45\x42\x50" &
      "\x56\x50\x38\x4C\x0D\x00\x00\x00" &
      "\x2F\x00\x00\x00\x10\x07\x10\x11" &
      "\x11\x88\x88\xFE\x07\x00"

  template canDecode(data: string, loader: untyped): bool =
    block:
      var ok = false
      let bytes = data
      if bytes.len > 0:
        let io = ioFromConstMem(unsafeAddr bytes[0], csize_t(bytes.len))
        if io != nil:
          let surf = loader(io)
          discard closeIO(io)
          if surf != nil:
            destroySurface(surf)
            ok = true
      ok

  proc makeDibIco1x1(): string =
    # Valid 1x1 32-bit BGRA BMP/DIB ICO (biHeight = 2: XOR bitmap + AND mask).
    let dibPayload =
      le32(40'u32) & leI32(1) & leI32(2) & le16(1'u16) & le16(32'u16) &
      le32(0'u32) & le32(8'u32) & repeat('\x00', 16) &
      "\xD7\xB3\x39\xFF" & "\x00\x00\x00\x00"
    makeIcoSingle(dibPayload, 1'u8, 1'u8)

  test "normaliseIcon rejects valid JPEG, WebP and ICO headers":
    let pngIco = makeIcoSingle(makePng(32, 32, 0x39, 0xb3, 0xd7, 0xFF), 32'u8, 32'u8)
    let dibIco = makeDibIco1x1()
    for sample in [TinyJpg, TinyWebp, pngIco, dibIco]:
      expect ValueError:
        discard normaliseIcon(sample)

  test "normaliseUserIcon accepts valid JPEG":
    if not canDecode(TinyJpg, img.loadJPG_IO):
      echo "  [SKIP] SDL3_image built without JPEG decode support"
      skip()
    else:
      let smallJpg = makeJpg(32, 32, 0x39, 0xb3, 0xd7)
      let largeJpg = makeJpg(600, 600, 0x39, 0xb3, 0xd7)

      let jpgOut = normaliseUserIcon(smallJpg)
      let (jw, jh, jsurf) = decodePng(jpgOut)
      defer: destroySurface(jsurf)
      check (jw, jh) == (32, 32)

      let bigJpgOut = normaliseUserIcon(largeJpg)
      let (bw, bh, bsurf) = decodePng(bigJpgOut)
      defer: destroySurface(bsurf)
      check (bw, bh) == (512, 512)

  test "normaliseUserIcon accepts valid WebP":
    if not canDecode(TinyWebp, img.loadWEBP_IO):
      echo "  [SKIP] SDL3_image built without WebP decode support"
      skip()
    else:
      let webpOut = normaliseUserIcon(TinyWebp)
      let (ww, wh, wsurf) = decodePng(webpOut)
      defer: destroySurface(wsurf)
      check (ww, wh) == (1, 1)

  test "normaliseUserIcon accepts valid ICO":
    let pngIco = makeIcoSingle(makePng(32, 32, 0x39, 0xb3, 0xd7, 0xFF), 32'u8, 32'u8)
    let dibIco = makeDibIco1x1()
    if not canDecode(dibIco, img.loadICO_IO) or not canDecode(pngIco, img.loadICO_IO):
      echo "  [SKIP] SDL3_image built without ICO decode support"
      skip()
    else:
      let pngIcoOut = normaliseUserIcon(pngIco)
      let (pw, ph, psurf) = decodePng(pngIcoOut)
      defer: destroySurface(psurf)
      check (pw, ph) == (32, 32)
      check pixelRgba(psurf, 16, 16) == (0x39'u8, 0xb3'u8, 0xd7'u8, 0xFF'u8)

      let dibIcoOut = normaliseUserIcon(dibIco)
      let (dw, dh, dsurf) = decodePng(dibIcoOut)
      defer: destroySurface(dsurf)
      check (dw, dh) == (1, 1)
      check pixelRgba(dsurf, 0, 0) == (0x39'u8, 0xb3'u8, 0xd7'u8, 0xFF'u8)

  test "oversize WebP headers are rejected with dimension error even when decoding is unsupported":
    testDisableUserDecode = true
    try:
      try:
        discard normaliseUserIcon(TinyWebp)
        fail()
      except ValueError as e:
        check e.msg == UserImgErr

      let hugeVp8x =
        "RIFF\x16\x00\x00\x00WEBP" &
        "VP8X\x0A\x00\x00\x00" &
        "\x00\x00\x00\x00" &
        "\x2F\x75\x00" &
        "\x2F\x75\x00"
      for oversize in [
        makeVp8Webp(4097'u16, 16'u16),
        makeVp8lWebp(4097'u32, 16'u32),
        hugeVp8x,
      ]:
        try:
          discard normaliseUserIcon(oversize)
          fail()
        except ValueError as e:
          check e.msg == DimErr
    finally:
      testDisableUserDecode = false

  test "WebP VP8 and VP8L dimensions and header errors are validated":
    for oversize in [
      makeVp8Webp(4097'u16, 16'u16),
      makeVp8Webp(16'u16, 4097'u16),
      makeVp8Webp(0xC000'u16 or 16'u16, 4097'u16),
      makeVp8lWebp(4097'u32, 16'u32),
      makeVp8lWebp(16'u32, 4097'u32),
    ]:
      try:
        discard normaliseUserIcon(oversize)
        fail()
      except ValueError as e:
        check e.msg == DimErr

    # Scale bits in top two bits of VP8 dimensions are masked out before checking bounds,
    # so 16x16 with scale bits passes header validation and fails later in the decoder.
    try:
      discard normaliseUserIcon(makeVp8Webp(0xC000'u16 or 16'u16, 0xC000'u16 or 16'u16))
      fail()
    except ValueError as e:
      check e.msg == UserImgErr

    for malformed in [
      makeVp8Webp(16'u16, 16'u16, sync = "\x00\x00\x00"),
      makeVp8Webp(16'u16, 16'u16, chunkSize = 9'u32),
      makeVp8Webp(16'u16, 16'u16)[0 ..< 29],
      makeVp8lWebp(16'u32, 16'u32, sig = '\x00'),
      makeVp8lWebp(16'u32, 16'u32, chunkSize = 4'u32),
      makeVp8lWebp(16'u32, 16'u32)[0 ..< 24],
      "RIFF\x10\x00\x00\x00WEBPJUNK\x04\x00\x00\x00abcd",
    ]:
      try:
        discard normaliseUserIcon(malformed)
        fail()
      except ValueError as e:
        check e.msg == UserImgErr

  test "ICO BMP/DIB entries validate header size and height edge cases":
    for badDim in [
      makeDibIco(40'u32, 0, 32),
      makeDibIco(40'u32, -1, 32),
      makeDibIco(40'u32, 16, 0),
      makeDibIco(40'u32, 16, low(int32)),
      makeDibIco(40'u32, 16, 1),
      makeDibIco(40'u32, 16, -1),
      makeDibIco(40'u32, 16, 8193),
      makeDibIco(40'u32, 16, -8193),
      makeDibIco(40'u32, 4097, 32),
    ]:
      try:
        discard normaliseUserIcon(badDim)
        fail()
      except ValueError as e:
        check e.msg == DimErr

    for malformed in [
      makeDibIco(12'u32, 16, 32),
      makeIcoSingle(repeat('\x00', 20), 16'u8, 16'u8),
    ]:
      try:
        discard normaliseUserIcon(malformed)
        fail()
      except ValueError as e:
        check e.msg == UserImgErr

  test "ICO DIB height high(int32) is rejected without integer overflow":
    for sample in [makeDibIco(40'u32, 16, high(int32)), makeDibIco(40'u32, 16, -high(int32))]:
      try:
        discard normaliseUserIcon(sample)
        fail()
      except ValueError as e:
        check e.msg == DimErr

  test "BMP BITMAPCOREHEADER and negative or low(int32) heights are validated":
    let coreOut = normaliseUserIcon(makeCoreBmp(1'u16, 1'u16))
    let (cw, ch, csurf) = decodePng(coreOut)
    defer: destroySurface(csurf)
    check (cw, ch) == (1, 1)
    check pixelRgba(csurf, 0, 0) == (0x39'u8, 0xb3'u8, 0xd7'u8, 0xFF'u8)

    let topDownOut = normaliseUserIcon(makeInfoBmp(1, -1))
    let (tw, th, tsurf) = decodePng(topDownOut)
    defer: destroySurface(tsurf)
    check (tw, th) == (1, 1)
    check pixelRgba(tsurf, 0, 0) == (0x39'u8, 0xb3'u8, 0xd7'u8, 0xFF'u8)

    for badDim in [
      makeCoreBmp(5000'u16, 16'u16),
      makeCoreBmp(16'u16, 5000'u16),
      makeInfoBmp(16, -4097),
      makeInfoBmp(16, low(int32)),
      makeInfoBmp(-16, 16),
    ]:
      try:
        discard normaliseUserIcon(badDim)
        fail()
      except ValueError as e:
        check e.msg == DimErr

    for malformed in [
      makeInfoBmp(1, 1, dibSize = 20'u32),
      makeInfoBmp(1, 1)[0 ..< 25],
      "BM" & repeat('\x00', 18),
    ]:
      try:
        discard normaliseUserIcon(malformed)
        fail()
      except ValueError as e:
        check e.msg == UserImgErr

  test "zero dimensions are rejected in every supported format":
    let basePng = makePng(8, 8, 1, 2, 3, 255)
    let zeroPngW = patchPngDims(basePng, 0'u32, 16'u32)
    let zeroPngH = patchPngDims(basePng, 16'u32, 0'u32)
    for sample in [zeroPngW, zeroPngH]:
      try:
        discard normaliseIcon(sample)
        fail()
      except ValueError as e:
        check e.msg == DimErr

    let samples = [
      zeroPngW,
      zeroPngH,
      "GIF89a\x00\x00\x10\x00\x00\x00\x00;",
      "GIF89a\x10\x00\x00\x00\x00\x00\x00;",
      "GIF89a\x10\x00\x10\x00\x00\x00\x00\x2C\x00\x00\x00\x00\x00\x00\x10\x00\x00;",
      "GIF89a\x10\x00\x10\x00\x00\x00\x00\x2C\x00\x00\x00\x00\x10\x00\x00\x00\x00;",
      makeInfoBmp(0, 16),
      makeInfoBmp(16, 0),
      makeCoreBmp(0'u16, 16'u16),
      makeCoreBmp(16'u16, 0'u16),
      makeSofJpg(0'u16, 16'u16),
      makeSofJpg(16'u16, 0'u16),
      makeVp8Webp(0'u16, 16'u16),
      makeVp8Webp(16'u16, 0'u16),
      makeIcoSingle(zeroPngW),
      makeDibIco(40'u32, 0, 32),
      makeDibIco(40'u32, 16, 0),
      """<svg xmlns="http://www.w3.org/2000/svg" width="0" height="64"><rect width="1" height="1"/></svg>""",
      """<svg xmlns="http://www.w3.org/2000/svg" width="64" height="0"><rect width="1" height="1"/></svg>""",
      """<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 0 64"><rect width="1" height="1"/></svg>""",
      """<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 64 0"><rect width="1" height="1"/></svg>""",
    ]
    for sample in samples:
      try:
        discard normaliseUserIcon(sample)
        fail()
      except ValueError as e:
        check e.msg == DimErr

  test "truncated and malformed JPEG, GIF and ICO headers are rejected":
    # GIF with an extension block (0x21) before an oversize image descriptor (0x2C).
    let gifExtOversize =
      "GIF89a\x10\x00\x10\x00\x00\x00\x00" &
      "\x21\xF9\x04\x00\x00\x00\x00\x00" &
      "\x2C\x00\x00\x00\x00\x30\x75\x30\x75\x00;"
    # Same with a 2-colour global colour table (6 bytes) preceding the extension block.
    let gifGctExtOversize =
      "GIF89a\x10\x00\x10\x00\x80\x00\x00" &
      "\x00\x00\x00\xFF\xFF\xFF" &
      "\x21\xFE\x03abc\x00" &
      "\x2C\x00\x00\x00\x00\x30\x75\x30\x75\x00;"
    for sample in [gifExtOversize, gifGctExtOversize]:
      try:
        discard normaliseUserIcon(sample)
        fail()
      except ValueError as e:
        check e.msg == DimErr

    let badJpgNoSof =
      "\xFF\xD8\xFF\xE0\x00\x10JFIF\x00\x01\x01\x00\x00\x01\x00\x01\x00\x00\xFF\xD9"
    let badJpgSosOnly =
      "\xFF\xD8\xFF\xE0\x00\x10JFIF\x00\x01\x01\x00\x00\x01\x00\x01\x00\x00\xFF\xDA\x00\x02\xFF\xD9"
    let badJpgShortSof = "\xFF\xD8\xFF\xC0\x00\x05\x08\x00\x10"
    let badGifTruncated = "GIF89a\x10\x00"
    let badIcoZeroCount = "\x00\x00\x01\x00\x00\x00"
    let badIcoOobOffset =
      "\x00\x00\x01\x00\x01\x00" &
      "\x10\x10\x00\x00\x01\x00\x20\x00" &
      le32(40'u32) & le32(100'u32) & repeat('\x00', 40)
    let badIcoInsideDir =
      "\x00\x00\x01\x00\x01\x00" &
      "\x10\x10\x00\x00\x01\x00\x20\x00" &
      le32(40'u32) & le32(10'u32) & repeat('\x00', 40)
    let badIcoZeroSize =
      "\x00\x00\x01\x00\x01\x00" &
      "\x10\x10\x00\x00\x01\x00\x20\x00" &
      le32(0'u32) & le32(22'u32) & repeat('\x00', 40)
    let badIcoShortDir =
      "\x00\x00\x01\x00\x02\x00" & repeat('\x00', 16)

    for sample in [badJpgNoSof, badJpgSosOnly, badJpgShortSof, badGifTruncated,
                   badIcoZeroCount, badIcoOobOffset, badIcoInsideDir,
                   badIcoZeroSize, badIcoShortDir]:
      try:
        discard normaliseUserIcon(sample)
        fail()
      except ValueError as e:
        check e.msg == UserImgErr

  test "SVG percentage widths, physical units and viewBox aspect overflow are validated":
    proc svgWith(attrs: string): string =
      "<svg xmlns=\"http://www.w3.org/2000/svg\" " & attrs &
        "><rect width=\"16\" height=\"16\" fill=\"#39b3d7\"/></svg>"

    for validAttrs in [
      "width=\"1in\" height=\"1in\"",
      "width=\"2cm\" height=\"2cm\"",
      "width=\"20mm\" height=\"20mm\"",
      "width=\"48pt\" height=\"48pt\"",
      "width=\"4pc\" height=\"4pc\"",
      "width=\"4em\" height=\"4em\"",
      "width=\"8ex\" height=\"8ex\"",
      "width=\"100%\" height=\"100%\" viewBox=\"0 0 64 64\"",
      "width=\"100\" viewBox=\"0 0 64 32\"",
      "viewBox=\"0 0 64 64\"",
    ]:
      check normaliseIcon(svgWith(validAttrs)).startsWith(PngMagic)

    for badAttrs in [
      "width=\"43in\" height=\"1in\"",
      "width=\"110cm\" height=\"1cm\"",
      "width=\"1100mm\" height=\"10mm\"",
      "width=\"3100pt\" height=\"48pt\"",
      "width=\"260pc\" height=\"4pc\"",
      "width=\"257em\" height=\"4em\"",
      "width=\"513ex\" height=\"8ex\"",
      "width=\"64foo\" height=\"64\"",
      "width=\"200%\" height=\"100%\" viewBox=\"0 0 3000 64\"",
      "width=\"0%\" height=\"100%\" viewBox=\"0 0 64 64\"",
      "width=\"100\" viewBox=\"0 0 1 100\"",
      "height=\"100\" viewBox=\"0 0 100 1\"",
      "viewBox=\"0 0 5000 64\"",
      "viewBox=\"0 0 64\"",
    ]:
      try:
        discard normaliseIcon(svgWith(badAttrs))
        fail()
      except ValueError as e:
        check e.msg == DimErr

stopFake(fake)
