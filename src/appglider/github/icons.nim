## Discover bounded repository artwork and turn it into a local PNG icon.

import std/[algorithm, heapqueue, json, math, monotimes, options, os, parsexml, sets,
            streams, strutils, tables, unicode]
import sdl3
import sdl3_image as img
import ../core/[cancel, catalog]
import ./http

const
  MaxIconBytes* = 2 * 1024 * 1024
  MaxIconDimension* = 4096
  TargetIconSize* = 512
  MaxUses* = 64
  MaxListings* = 40
  WalkSeconds* = 60.0
  ListingPause* = 0.1
  ExtraPages* = 6  ## after a strong candidate appears, look at this many more pages (at least)
  MaxXmlDepth = 256

  # Folder words, matched as whole words, that suggest artwork; and ones that never do.
  IconWords = [
    "icon", "icons", "logo", "logos", "brand", "branding", "hicolor", "exports", "pixmaps",
  ]
  FolderWords = [
    "icon", "icons", "logo", "logos", "brand", "branding", "hicolor", "exports", "pixmaps",
    "asset", "assets", "resource", "resources", "res", "image", "images", "img", "linux",
    "packaging", "share", "apps", "app", "desktop", "appimage", "static", "public", "art",
    "media", "build", "scalable", "artwork", "data",
  ]
  SkippedWords = [
    "3rdparty", "thirdparty", "third", "party", "external", "extern", "deps", "dependencies",
    "vendor", "vendors", "node", "modules", "test", "tests", "testing", "docs", "doc", "macos",
    "darwin", "mac", "windows", "win", "win32", "android", "ios", "git", "fonts", "locale",
    "locales", "translations", "i18n", "example", "examples", "sample", "samples", "flatpak",
    "snap", "cmake", "contrib", "tools", "scripts", "script", "website", "web",
  ]
  # Words in a file name that mark a variant (another platform, a banner...), not the app icon.
  VariantWords = [
    "mac", "macos", "osx", "win", "windows", "ios", "android", "title", "about", "gradient",
    "grayscale", "splash", "badge", "banner", "screenshot", "wordmark",
  ]
  # Folders or names for a project's preview builds, whose logo is often a recoloured variant.
  PreviewWords = [
    "insider", "insiders", "nightly", "canary", "beta", "alpha", "preview", "unstable",
  ]

  PngMagic = "\x89PNG\r\n\x1a\n"

type
  IconCandidate* = object
    name*: string
    png*: string

  IconProgress* = proc (text: string) {.closure, gcsafe.}
  PageCallback* = proc (pages: int) {.closure, gcsafe.}
  MonoClock* = proc (): float {.nimcall, gcsafe.}

when defined(appgliderTesting):
  var
    testMaxListings* = MaxListings
    testWalkSeconds* = WalkSeconds
    testListingPause* = ListingPause
    testExtraPages* = ExtraPages
    testMonoClock*: MonoClock = nil
    testDisableUserDecode* = false

  proc resetWalkTestLimits*() =
    testMaxListings = MaxListings
    testWalkSeconds = WalkSeconds
    testListingPause = ListingPause
    testExtraPages = ExtraPages
    testMonoClock = nil
    testDisableUserDecode = false

proc monoNow(): float =
  when defined(appgliderTesting):
    {.cast(gcsafe).}:
      if testMonoClock != nil:
        return testMonoClock()
  getMonoTime().ticks.float / 1_000_000_000.0

proc currentMaxListings(): int =
  when defined(appgliderTesting):
    {.cast(gcsafe).}:
      return testMaxListings
  else:
    MaxListings

proc currentWalkSeconds(): float =
  when defined(appgliderTesting):
    {.cast(gcsafe).}:
      return testWalkSeconds
  else:
    WalkSeconds

proc currentListingPause(): float =
  when defined(appgliderTesting):
    {.cast(gcsafe).}:
      return testListingPause
  else:
    ListingPause

proc currentExtraPages(): int =
  when defined(appgliderTesting):
    {.cast(gcsafe).}:
      return testExtraPages
  else:
    ExtraPages

# --------------------------------------------------------- SVG sanitisation

func isAsciiSpace(c: char): bool {.inline.} =
  c in {' ', '\t', '\r', '\n', '\f', '\v'}

proc removePlainDoctype(text: string): string =
  ## Removes at most one standard SVG DOCTYPE without an internal subset.
  var i = 0
  while i < text.len:
    if text[i] == '<' and i + 9 <= text.len and
        cmpIgnoreCase(text[i ..< i + 9], "<!DOCTYPE") == 0:
      var j = i + 9
      let ws1 = j
      while j < text.len and text[j].isAsciiSpace: inc j
      if j > ws1 and j + 3 <= text.len and cmpIgnoreCase(text[j ..< j + 3], "svg") == 0:
        j += 3
        let ws2 = j
        while j < text.len and text[j].isAsciiSpace: inc j
        var ok = true
        if j > ws2 and j + 6 <= text.len and cmpIgnoreCase(text[j ..< j + 6], "PUBLIC") == 0:
          j += 6
          for _ in 0 ..< 2:
            let wsQ = j
            while j < text.len and text[j].isAsciiSpace: inc j
            if j == wsQ or j >= text.len or text[j] != '"':
              ok = false
              break
            inc j
            while j < text.len and text[j] notin {'"', '<', '>', '[', ']'}:
              inc j
            if j >= text.len or text[j] != '"':
              ok = false
              break
            inc j
          if ok:
            while j < text.len and text[j].isAsciiSpace: inc j
        if ok and j < text.len and text[j] == '>':
          return text[0 ..< i] & text[j + 1 .. ^1]
    inc i
  text

proc withoutInstructions*(text: string): string =
  ## The SVG without processing instructions, keeping a leading XML declaration.
  ##
  ## Editors add harmless ones (Adobe's xpacket metadata), but XML renderers may
  ## also act on xml-stylesheet, which can name any local file, so all of them
  ## are dropped.
  var headLen = 0
  var i = 0
  while i < text.len and text[i].isAsciiSpace: inc i
  if i + 6 <= text.len and text[i ..< i + 5] == "<?xml" and text[i + 5].isAsciiSpace:
    var j = i + 6
    while j < text.len and text[j] != '?': inc j
    if j + 1 < text.len and text[j] == '?' and text[j + 1] == '>':
      headLen = j + 2
  let head = text[0 ..< headLen]
  var body = text[headLen .. ^1]
  while true:
    var stripped = newStringOfCap(body.len)
    var pos = 0
    while pos < body.len:
      let start = body.find("<?", pos)
      if start < 0:
        stripped.add body[pos .. ^1]
        break
      let stop = body.find("?>", start + 2)
      if stop < 0:
        stripped.add body[pos .. ^1]
        break
      stripped.add body[pos ..< start]
      pos = stop + 2
    if stripped == body: break
    body = stripped  # removing one must not leave another behind
  if "<?" in body:
    raise newException(ValueError, "The SVG icon is malformed.")
  head & body

type
  SvgNode = ref object
    tag: string
    attrs: seq[(string, string)]
    text: string
    tail: string
    children: seq[SvgNode]

func localName(name: string): string =
  let colon = name.rfind(':')
  let base = if colon >= 0: name[colon + 1 .. ^1] else: name
  let brace = base.rfind('}')
  if brace >= 0: base[brace + 1 .. ^1] else: base

proc getAttr(node: SvgNode, name: string): string =
  for (k, v) in node.attrs:
    if k == name: return v
  ""

proc hasAttr(node: SvgNode, name: string): bool =
  for (k, _) in node.attrs:
    if k == name: return true
  false

proc parseSvgDocument(text: string): SvgNode =
  ## Builds a lightweight element tree from cleaned SVG text, rejecting malformed XML.
  var parser: XmlParser
  let stream = newStringStream(text)
  parser.open(stream, "icon.svg", {reportWhitespace})
  defer: parser.close()

  var root: SvgNode = nil
  var stack: seq[SvgNode] = @[]
  while true:
    parser.next()
    case parser.kind
    of xmlEof:
      break
    of xmlElementStart, xmlElementOpen:
      if stack.len >= MaxXmlDepth:
        raise newException(ValueError, "The SVG icon is malformed.")
      let node = SvgNode(tag: parser.elementName)
      if stack.len == 0:
        if root != nil:
          raise newException(ValueError, "The SVG icon is malformed.")
        root = node
      else:
        stack[^1].children.add node
      stack.add node
    of xmlAttribute:
      if stack.len == 0:
        raise newException(ValueError, "The SVG icon is malformed.")
      stack[^1].attrs.add (parser.attrKey, parser.attrValue)
    of xmlElementClose:
      discard
    of xmlElementEnd:
      if stack.len == 0 or stack[^1].tag != parser.elementName:
        raise newException(ValueError, "The SVG icon is malformed.")
      discard stack.pop()
    of xmlCharData, xmlWhitespace, xmlCData:
      if stack.len == 0:
        for c in parser.charData:
          if not c.isAsciiSpace:
            raise newException(ValueError, "The SVG icon is malformed.")
      else:
        let parent = stack[^1]
        if parent.children.len == 0:
          parent.text.add parser.charData
        else:
          parent.children[^1].tail.add parser.charData
    of xmlPI:
      if root != nil or stack.len != 0 or parser.piName != "xml":
        raise newException(ValueError, "The SVG icon is malformed.")
    of xmlComment:
      discard
    of xmlSpecial:
      let upper = parser.charData.toUpperAscii
      if "DOCTYPE" in upper or "ENTITY" in upper:
        raise newException(ValueError, "SVG icons must not contain document types or entities.")
      raise newException(ValueError, "The SVG icon is malformed.")
    of xmlEntity, xmlError:
      raise newException(ValueError, "The SVG icon is malformed.")
  if stack.len != 0 or root == nil:
    raise newException(ValueError, "The SVG icon is malformed.")
  root

proc iterNodes(root: SvgNode): seq[SvgNode] =
  var stack = @[root]
  while stack.len > 0:
    let node = stack.pop()
    result.add node
    for i in countdown(node.children.high, 0):
      stack.add node.children[i]

proc iterText(root: SvgNode): string =
  proc walk(n: SvgNode, acc: var string) =
    if n.text.len > 0: acc.add n.text
    for child in n.children:
      walk(child, acc)
      if child.tail.len > 0: acc.add child.tail
  walk(root, result)

proc hasExternalUrl(text: string): bool =
  ## True when any CSS `url(...)` value does not point at a local `#id`.
  let lower = text.toLowerAscii
  var i = 0
  while i < lower.len:
    let at = lower.find("url", i)
    if at < 0: break
    var j = at + 3
    while j < lower.len and lower[j].isAsciiSpace: inc j
    if j < lower.len and lower[j] == '(':
      let close = lower.find(')', j + 1)
      if close < 0:
        return true
      let inner = text[j + 1 ..< close].strip(chars = {' ', '\t', '\r', '\n', '"', '\''})
      if not inner.startsWith("#"):
        return true
      i = close + 1
    else:
      i = at + 3
  false

proc checkSvgElements(document: SvgNode) =
  ## Refuse links to anything outside the file, and `<use>` chains that multiply.
  let nodes = iterNodes(document)
  var ids = initTable[string, SvgNode]()
  for element in nodes:
    let id = element.getAttr("id")
    if id.len > 0:
      ids[id] = element
  var uses = 0
  for element in nodes:
    let tag = localName(element.tag)
    for (key, value) in element.attrs:
      if localName(key) == "href" and not value.startsWith("#"):
        raise newException(ValueError, "SVG icons must not reference external images or files.")
    # Text after a child element (its tail) is part of the parent's content, so a
    # <style> split by an empty element still counts as one stylesheet.
    var parts = newSeqOfCap[string](element.attrs.len + 2)
    for (_, value) in element.attrs:
      parts.add value
    parts.add element.text
    parts.add element.tail
    let text = parts.join(" ")
    if "@import" in text.toLowerAscii or hasExternalUrl(text):
      raise newException(ValueError, "SVG icons must not load external resources.")
    # CSS escapes (\69mport) would hide the words checked above.
    let styleBody = if tag == "style": iterText(element) else: ""
    if '\\' in styleBody or '\\' in element.getAttr("style"):
      raise newException(ValueError, "SVG icons must not load external resources.")
    if tag == "use":
      inc uses
      var nested = false
      for (key, value) in element.attrs:
        if localName(key) == "href":
          let target = ids.getOrDefault(value[1 .. ^1], nil)
          if target != nil:
            for inner in iterNodes(target):
              if localName(inner.tag) == "use":
                nested = true
                break
          if nested: break
      if uses > MaxUses or nested:
        raise newException(ValueError, "The SVG icon repeats its shapes too many times.")

proc parseSvgLength(raw: string): tuple[ok: bool, value: float, isPercent: bool] =
  let s = raw.strip()
  if s.len == 0: return (false, 0.0, false)
  var i = 0
  if i < s.len and s[i] in {'+', '-'}: inc i
  var hasDigit = false
  while i < s.len and s[i] in {'0'..'9'}:
    hasDigit = true
    inc i
  if i < s.len and s[i] == '.':
    inc i
    while i < s.len and s[i] in {'0'..'9'}:
      hasDigit = true
      inc i
  if not hasDigit: return (false, 0.0, false)
  if i < s.len and s[i] in {'e', 'E'}:
    let ePos = i
    inc i
    if i < s.len and s[i] in {'+', '-'}: inc i
    var hasExp = false
    while i < s.len and s[i] in {'0'..'9'}:
      hasExp = true
      inc i
    if not hasExp: i = ePos
  var val: float
  try:
    val = parseFloat(s[0 ..< i])
  except ValueError:
    return (false, 0.0, false)
  if classify(val) in {fcNan, fcInf, fcNegInf}:
    return (false, 0.0, false)
  let unit = s[i .. ^1].strip().toLowerAscii
  case unit
  of "", "px": (true, val, false)
  of "in": (true, val * 96.0, false)
  of "cm": (true, val * 96.0 / 2.54, false)
  of "mm": (true, val * 96.0 / 25.4, false)
  of "pt": (true, val * 96.0 / 72.0, false)
  of "pc": (true, val * 96.0 / 6.0, false)
  of "em": (true, val * 16.0, false)
  of "ex": (true, val * 8.0, false)
  of "%": (true, val, true)
  else: (false, 0.0, false)

proc parseViewBox(raw: string): tuple[ok: bool, w, h: float] =
  var nums: seq[float]
  var i = 0
  while i < raw.len:
    while i < raw.len and (raw[i].isAsciiSpace or raw[i] == ','): inc i
    if i >= raw.len: break
    let start = i
    while i < raw.len and not raw[i].isAsciiSpace and raw[i] != ',': inc i
    try:
      let v = parseFloat(raw[start ..< i])
      if classify(v) in {fcNan, fcInf, fcNegInf}: return (false, 0.0, 0.0)
      nums.add v
    except ValueError:
      return (false, 0.0, 0.0)
  if nums.len != 4: return (false, 0.0, 0.0)
  (true, nums[2], nums[3])

proc checkSvgDimensions(root: SvgNode) =
  ## Validates declared SVG dimensions before rasterising so huge inputs are refused early.
  const dimError = "Icon dimensions must be between 1 and 4096 pixels."
  if localName(root.tag) != "svg":
    raise newException(ValueError, dimError)
  let hasW = root.hasAttr("width")
  let hasH = root.hasAttr("height")
  let hasVb = root.hasAttr("viewBox")
  let wLen = if hasW: parseSvgLength(root.getAttr("width")) else: (false, 0.0, false)
  let hLen = if hasH: parseSvgLength(root.getAttr("height")) else: (false, 0.0, false)
  let vb = if hasVb: parseViewBox(root.getAttr("viewBox")) else: (false, 0.0, 0.0)
  if (hasW and not wLen.ok) or (hasH and not hLen.ok) or (hasVb and not vb.ok):
    raise newException(ValueError, dimError)
  var haveW, haveH = false
  var w, h = 0.0
  if hasW and not wLen.isPercent:
    haveW = true
    w = wLen.value
  if hasH and not hLen.isPercent:
    haveH = true
    h = hLen.value
  if hasVb:
    if vb.w <= 0.0 or vb.h <= 0.0:
      if not (haveW and haveH):
        raise newException(ValueError, dimError)
    else:
      if hasW and wLen.isPercent:
        haveW = true
        w = vb.w * (wLen.value / 100.0)
      if hasH and hLen.isPercent:
        haveH = true
        h = vb.h * (hLen.value / 100.0)
      if not haveW and not haveH:
        haveW = true
        haveH = true
        w = vb.w
        h = vb.h
      elif not haveW and haveH:
        haveW = true
        w = h * (vb.w / vb.h)
      elif haveW and not haveH:
        haveH = true
        h = w * (vb.h / vb.w)
  if haveW and (w <= 0.0 or w > float(MaxIconDimension)):
    raise newException(ValueError, dimError)
  if haveH and (h <= 0.0 or h > float(MaxIconDimension)):
    raise newException(ValueError, dimError)

# ------------------------------------------------------- PNG / SVG decode

const
  DimError = "Icon dimensions must be between 1 and 4096 pixels."
  UserImageError = "Choose a valid PNG, SVG, JPG, BMP, or ICO image."

type
  IconFormat = enum
    ifUnknown
    ifPng
    ifSvg
    ifJpg
    ifBmp
    ifGif
    ifWebp
    ifIco

func readBeUint16(data: string, offset: int): uint16 {.inline.} =
  (uint16(ord(data[offset])) shl 8) or uint16(ord(data[offset + 1]))

func readBeUint32(data: string, offset: int): uint32 {.inline.} =
  (uint32(ord(data[offset])) shl 24) or
  (uint32(ord(data[offset + 1])) shl 16) or
  (uint32(ord(data[offset + 2])) shl 8) or
  uint32(ord(data[offset + 3]))

func readLeUint16(data: string, offset: int): uint16 {.inline.} =
  uint16(ord(data[offset])) or (uint16(ord(data[offset + 1])) shl 8)

func readLeUint32(data: string, offset: int): uint32 {.inline.} =
  uint32(ord(data[offset])) or
  (uint32(ord(data[offset + 1])) shl 8) or
  (uint32(ord(data[offset + 2])) shl 16) or
  (uint32(ord(data[offset + 3])) shl 24)

func readLeInt32(data: string, offset: int): int32 {.inline.} =
  cast[int32](readLeUint32(data, offset))

proc checkBoundedDimensions(w, h: uint32) =
  if w == 0 or h == 0 or w > uint32(MaxIconDimension) or h > uint32(MaxIconDimension):
    raise newException(ValueError, DimError)

proc checkSignedDimensions(w, h: int32, absHeight = false) =
  if w <= 0 or h == 0 or h == low(int32):
    raise newException(ValueError, DimError)
  let effectiveH = if absHeight and h < 0: -h else: h
  if effectiveH <= 0 or w > int32(MaxIconDimension) or effectiveH > int32(MaxIconDimension):
    raise newException(ValueError, DimError)

proc checkPngDimensions(data: string, offset = 0, limit = -1) =
  let endPos = if limit < 0: data.len else: offset + limit
  if offset + 24 > endPos or data[offset ..< offset + 8] != PngMagic or
      data[offset + 12 ..< offset + 16] != "IHDR":
    raise newException(ValueError, DimError)
  checkBoundedDimensions(readBeUint32(data, offset + 16), readBeUint32(data, offset + 20))

proc checkGifDimensions(data: string) =
  if data.len < 10 or (data[0 ..< 6] != "GIF87a" and data[0 ..< 6] != "GIF89a"):
    raise newException(ValueError, UserImageError)
  checkBoundedDimensions(uint32(readLeUint16(data, 6)), uint32(readLeUint16(data, 8)))
  if data.len < 13:
    return
  var pos = 13
  if (ord(data[10]) and 0x80) != 0:
    pos += 3 * (1 shl ((ord(data[10]) and 0x07) + 1))
  while pos < data.len:
    let blockId = ord(data[pos])
    inc pos
    case blockId
    of 0x3B:
      break
    of 0x21:
      if pos >= data.len: break
      inc pos
      while pos < data.len:
        let subLen = ord(data[pos])
        inc pos
        if subLen == 0: break
        pos += subLen
    of 0x2C:
      if pos + 9 > data.len: break
      let imgW = uint32(readLeUint16(data, pos + 4))
      let imgH = uint32(readLeUint16(data, pos + 6))
      checkBoundedDimensions(imgW, imgH)
      pos += 9
      if (ord(data[pos - 1]) and 0x80) != 0:
        pos += 3 * (1 shl ((ord(data[pos - 1]) and 0x07) + 1))
      if pos >= data.len: break
      inc pos
      while pos < data.len:
        let subLen = ord(data[pos])
        inc pos
        if subLen == 0: break
        pos += subLen
    else:
      break

proc checkBmpDimensions(data: string) =
  if data.len < 22 or data[0] != 'B' or data[1] != 'M':
    raise newException(ValueError, UserImageError)
  let dibSize = readLeUint32(data, 14)
  if dibSize == 12'u32:
    checkBoundedDimensions(uint32(readLeUint16(data, 18)), uint32(readLeUint16(data, 20)))
  elif dibSize >= 40'u32 and data.len >= 26:
    checkSignedDimensions(readLeInt32(data, 18), readLeInt32(data, 22), absHeight = true)
  else:
    raise newException(ValueError, UserImageError)

proc checkJpegDimensions(data: string) =
  if data.len < 4 or ord(data[0]) != 0xFF or ord(data[1]) != 0xD8:
    raise newException(ValueError, UserImageError)
  var pos = 2
  while pos < data.len:
    if ord(data[pos]) != 0xFF:
      break
    while pos < data.len and ord(data[pos]) == 0xFF:
      inc pos
    if pos >= data.len:
      break
    let marker = ord(data[pos])
    inc pos
    if marker == 0x01 or (marker >= 0xD0 and marker <= 0xD8):
      continue
    if marker == 0xD9 or marker == 0xDA:
      break
    if pos + 2 > data.len:
      break
    let segLen = int(readBeUint16(data, pos))
    if segLen < 2 or pos + segLen > data.len:
      break
    if marker in {0xC0..0xC3, 0xC5..0xC7, 0xC9..0xCB, 0xCD..0xCF}:
      if segLen < 7:
        break
      let h = uint32(readBeUint16(data, pos + 3))
      let w = uint32(readBeUint16(data, pos + 5))
      checkBoundedDimensions(w, h)
      return
    pos += segLen
  raise newException(ValueError, UserImageError)

proc checkWebpDimensions(data: string) =
  if data.len < 20 or data[0 ..< 4] != "RIFF" or data[8 ..< 12] != "WEBP":
    raise newException(ValueError, UserImageError)
  let chunk = data[12 ..< 16]
  let chunkSize = readLeUint32(data, 16)
  case chunk
  of "VP8 ":
    if data.len < 30 or chunkSize < 10'u32 or
        ord(data[23]) != 0x9D or ord(data[24]) != 0x01 or ord(data[25]) != 0x2A:
      raise newException(ValueError, UserImageError)
    let w = uint32(readLeUint16(data, 26) and 0x3FFF'u16)
    let h = uint32(readLeUint16(data, 28) and 0x3FFF'u16)
    checkBoundedDimensions(w, h)
  of "VP8L":
    if data.len < 25 or chunkSize < 5'u32 or ord(data[20]) != 0x2F:
      raise newException(ValueError, UserImageError)
    let bits = readLeUint32(data, 21)
    let w = (bits and 0x3FFF'u32) + 1'u32
    let h = ((bits shr 14) and 0x3FFF'u32) + 1'u32
    checkBoundedDimensions(w, h)
  of "VP8X":
    if data.len < 30 or chunkSize < 10'u32:
      raise newException(ValueError, UserImageError)
    let w = (uint32(ord(data[24])) or (uint32(ord(data[25])) shl 8) or
      (uint32(ord(data[26])) shl 16)) + 1'u32
    let h = (uint32(ord(data[27])) or (uint32(ord(data[28])) shl 8) or
      (uint32(ord(data[29])) shl 16)) + 1'u32
    checkBoundedDimensions(w, h)
  else:
    raise newException(ValueError, UserImageError)

proc checkIcoDimensions(data: string) =
  if data.len < 6:
    raise newException(ValueError, UserImageError)
  let reserved = readLeUint16(data, 0)
  let resType = readLeUint16(data, 2)
  let count = int(readLeUint16(data, 4))
  if reserved != 0'u16 or resType != 1'u16 or count == 0:
    raise newException(ValueError, UserImageError)
  let dirEnd = 6 + count * 16
  if dirEnd > data.len:
    raise newException(ValueError, UserImageError)
  for idx in 0 ..< count:
    let entryOff = 6 + idx * 16
    let bytesInRes = uint64(readLeUint32(data, entryOff + 8))
    let imgOff = uint64(readLeUint32(data, entryOff + 12))
    if bytesInRes == 0'u64 or imgOff < uint64(dirEnd) or
        imgOff + bytesInRes > uint64(data.len):
      raise newException(ValueError, UserImageError)
    let off = int(imgOff)
    let sz = int(bytesInRes)
    if sz >= 8 and data[off ..< off + 8] == PngMagic:
      checkPngDimensions(data, off, sz)
    elif sz >= 40:
      let dibSize = readLeUint32(data, off)
      if dibSize < 40'u32:
        raise newException(ValueError, UserImageError)
      let w = readLeInt32(data, off + 4)
      let hRaw = readLeInt32(data, off + 8)
      if w <= 0 or hRaw == 0 or hRaw == low(int32):
        raise newException(ValueError, DimError)
      let hAbs = if hRaw < 0: -hRaw else: hRaw
      # The height covers the image and its mask. Bounding it here also keeps the
      # rounding-up division below from overflowing int32.
      if hAbs < 2 or hAbs > int32(2 * MaxIconDimension):
        raise newException(ValueError, DimError)
      checkSignedDimensions(w, (hAbs + 1) div 2)
    else:
      raise newException(ValueError, UserImageError)

proc probeIconFormat(data: string, allowOtherFormats: bool): IconFormat =
  if data.len == 0:
    return ifUnknown
  if data.len >= PngMagic.len and data[0 ..< PngMagic.len] == PngMagic:
    return ifPng
  let io = ioFromConstMem(unsafeAddr data[0], csize_t(data.len))
  if io == nil:
    raise newException(ValueError, "The icon image could not be read.")
  defer: discard closeIO(io)
  if img.isSVG(io):
    return ifSvg
  if not allowOtherFormats:
    return ifUnknown
  if data.len >= 3 and data[0] == '\xFF' and data[1] == '\xD8' and data[2] == '\xFF':
    return ifJpg
  if data.len >= 2 and data[0] == 'B' and data[1] == 'M':
    return ifBmp
  if data.len >= 6 and (data[0 ..< 6] == "GIF87a" or data[0 ..< 6] == "GIF89a"):
    return ifGif
  if data.len >= 12 and data[0 ..< 4] == "RIFF" and data[8 ..< 12] == "WEBP":
    return ifWebp
  if data.len >= 4 and data[0 ..< 4] == "\x00\x00\x01\x00":
    return ifIco
  ifUnknown

proc encodePng(surface: ptr Surface): string =
  let mem = ioFromDynamicMem()
  if mem == nil:
    raise newException(ValueError, "The icon could not be converted to PNG.")
  defer: discard closeIO(mem)
  if not img.savePNG_IO(surface, mem, false):
    raise newException(ValueError, "The icon could not be converted to PNG.")
  let size = getIOSize(mem)
  let props = getIOProperties(mem)
  let bufPtr = getPointerProperty(props, PROP_IOSTREAM_DYNAMIC_MEMORY_POINTER, nil)
  if size <= 0 or bufPtr == nil:
    raise newException(ValueError, "The icon could not be converted to PNG.")
  result = newString(int(size))
  copyMem(addr result[0], bufPtr, int(size))

proc fitSize(w, h, bound: int): tuple[w, h: int] =
  if w >= h:
    (bound, max(1, int(round(h.float * bound.float / w.float))))
  else:
    (max(1, int(round(w.float * bound.float / h.float))), bound)

proc shrinkAndEncode(surface: var ptr Surface): string =
  if surface.w <= 0 or surface.h <= 0 or max(int(surface.w), int(surface.h)) > MaxIconDimension:
    raise newException(ValueError, "Icon dimensions must be between 1 and 4096 pixels.")
  # Raster icons are only ever shrunk, never enlarged.
  if max(int(surface.w), int(surface.h)) > TargetIconSize:
    let (tw, th) = fitSize(int(surface.w), int(surface.h), TargetIconSize)
    if surface.format != PIXELFORMAT_RGBA32:
      let rgba = convertSurface(surface, PIXELFORMAT_RGBA32)
      if rgba == nil:
        raise newException(ValueError, "The icon image could not be read.")
      destroySurface(surface)
      surface = rgba
    while int(surface.w) div 2 >= tw and int(surface.h) div 2 >= th:
      let half = scaleSurface(surface, surface.w div 2, surface.h div 2, SCALEMODE_LINEAR)
      if half == nil:
        raise newException(ValueError, "The icon image could not be read.")
      destroySurface(surface)
      surface = half
    if int(surface.w) != tw or int(surface.h) != th:
      let scaled = scaleSurface(surface, cint(tw), cint(th), SCALEMODE_LINEAR)
      if scaled == nil:
        raise newException(ValueError, "The icon image could not be read.")
      destroySurface(surface)
      surface = scaled
  encodePng(surface)

proc normaliseKnownIcon(data: string, format: IconFormat): string =
  var surface: ptr Surface = nil
  defer:
    if surface != nil:
      destroySurface(surface)

  case format
  of ifSvg:
    # Rasterise self-contained artwork; never resolve links into local files or the network.
    if validateUtf8(data) != -1:
      raise newException(ValueError, "SVG icons must use UTF-8 encoding.")
    var textSvg = if data.startsWith("\xEF\xBB\xBF"): data[3 .. ^1] else: data
    # Editors often write the standard SVG 1.1 declaration; one without an internal
    # subset defines nothing, so it is removed rather than refused.
    textSvg = removePlainDoctype(textSvg)
    textSvg = withoutInstructions(textSvg)
    let upper = textSvg.toUpperAscii
    if "<!DOCTYPE" in upper or "<!ENTITY" in upper:
      raise newException(ValueError, "SVG icons must not contain document types or entities.")
    let document = parseSvgDocument(textSvg)
    checkSvgElements(document)
    checkSvgDimensions(document)
    let svgIo = ioFromConstMem(unsafeAddr textSvg[0], csize_t(textSvg.len))
    if svgIo == nil:
      raise newException(ValueError, "The icon image could not be read.")
    surface = img.loadSizedSVG_IO(svgIo, cint(TargetIconSize), cint(TargetIconSize))
    discard closeIO(svgIo)
    if surface == nil:
      raise newException(ValueError, "The icon image could not be read.")
    if surface.w <= 0 or surface.h <= 0:
      raise newException(ValueError, DimError)
    return encodePng(surface)
  of ifPng:
    checkPngDimensions(data)
    let pngIo = ioFromConstMem(unsafeAddr data[0], csize_t(data.len))
    if pngIo == nil:
      raise newException(ValueError, "The icon image could not be read.")
    surface = img.loadPNG_IO(pngIo)
    discard closeIO(pngIo)
    if surface == nil:
      raise newException(ValueError, "The icon image could not be read.")
    return shrinkAndEncode(surface)
  of ifJpg, ifBmp, ifGif, ifWebp, ifIco:
    case format
    of ifJpg: checkJpegDimensions(data)
    of ifBmp: checkBmpDimensions(data)
    of ifGif: checkGifDimensions(data)
    of ifWebp: checkWebpDimensions(data)
    of ifIco: checkIcoDimensions(data)
    else: discard
    var disabled = false
    when defined(appgliderTesting):
      {.cast(gcsafe).}:
        disabled = testDisableUserDecode
    if not disabled:
      let io = ioFromConstMem(unsafeAddr data[0], csize_t(data.len))
      if io == nil:
        raise newException(ValueError, "The icon image could not be read.")
      surface =
        case format
        of ifJpg: img.loadJPG_IO(io)
        of ifBmp: img.loadBMP_IO(io)
        of ifGif: img.loadGIF_IO(io)
        of ifWebp: img.loadWEBP_IO(io)
        of ifIco: img.loadICO_IO(io)
        else: nil
      discard closeIO(io)
    if surface == nil:
      raise newException(ValueError, UserImageError)
    return shrinkAndEncode(surface)
  of ifUnknown:
    raise newException(ValueError, UserImageError)

proc normaliseIcon*(data: string): string =
  ## Validates a PNG or SVG icon and converts it into a bounded PNG.
  ## SVGs scale losslessly to 512 px; raster PNGs are only shrunk, never enlarged.
  if data.len == 0 or data.len > MaxIconBytes:
    raise newException(ValueError, "Choose a PNG or SVG icon smaller than 2 MiB.")
  let format = probeIconFormat(data, allowOtherFormats = false)
  if format notin {ifPng, ifSvg}:
    raise newException(ValueError, "The icon must be a valid PNG or SVG image.")
  normaliseKnownIcon(data, format)

proc normaliseUserIcon*(data: string): string =
  ## Normalises a locally chosen user icon (PNG, SVG, JPG, BMP, ICO, GIF, WebP) to PNG.
  if data.len == 0 or data.len > MaxIconBytes:
    raise newException(ValueError, "Choose an image smaller than 2 MiB.")
  let format = probeIconFormat(data, allowOtherFormats = true)
  if format == ifUnknown:
    raise newException(ValueError, UserImageError)
  normaliseKnownIcon(data, format)

# ------------------------------------------------------- path & word rules

func posixSplit(path: string): tuple[stem, suffix: string] =
  ## Splits a POSIX path's file name into stem and suffix like `PurePosixPath`.
  let slash = path.rfind('/')
  let name = if slash >= 0: path[slash + 1 .. ^1] else: path
  let dot = name.rfind('.')
  if dot > 0 and dot < name.len - 1:
    var allDots = true
    for i in 0 ..< dot:
      if name[i] != '.':
        allDots = false
        break
    if not allDots:
      return (name[0 ..< dot], name[dot .. ^1])
  (name, "")

func alnumLower(text: string): string =
  for c in text:
    if c in {'a'..'z', '0'..'9'}: result.add c
    elif c in {'A'..'Z'}: result.add c.toLowerAscii

func words*(path: string): seq[string] =
  ## Splits a path into lower-case alphanumeric words, breaking camelCase boundaries.
  var current = ""
  var prevAlnum = false
  for c in path:
    if c in {'a'..'z', '0'..'9'}:
      current.add c
      prevAlnum = true
    elif c in {'A'..'Z'}:
      if prevAlnum and current.len > 0:
        result.add current
        current = ""
      current.add c.toLowerAscii
      prevAlnum = false
    else:
      if current.len > 0:
        result.add current
        current = ""
      prevAlnum = false
  if current.len > 0:
    result.add current

func allDigits(s: string): bool =
  if s.len == 0: return false
  for c in s:
    if c notin {'0'..'9'}: return false
  true

func folderPriority*(path: string): int =
  let found = words(path)
  var icons, folders = 0
  for w in found:
    if w in IconWords: inc icons
    if w in FolderWords or w.allDigits: inc folders
  2 * icons + folders

func worthOpening*(path: string, depth: int): bool =
  let found = words(path)
  for w in found:
    if w in SkippedWords: return false
  if depth <= 1: return true
  for w in found:
    if w in FolderWords: return true
  false

func sizeFolderValue(name: string): tuple[ok: bool, size: int] =
  ## Matches `<digits>x<digits>` as the whole folder name.
  let xPos = name.find('x')
  if xPos <= 0 or xPos >= name.len - 1: return (false, 0)
  let left = name[0 ..< xPos]
  let right = name[xPos + 1 .. ^1]
  if not left.allDigits or not right.allDigits: return (false, 0)
  try:
    (true, parseInt(left))
  except ValueError:
    (false, 0)

func isStrong*(path, slug: string): bool =
  ## A file very likely to be the app's own icon: named after the project, or in hicolor.
  let (stemRaw, suffix) = posixSplit(path)
  if suffix.toLowerAscii notin [".png", ".svg"]:
    return false
  for w in words(stemRaw):
    if w in VariantWords: return false
  let stem = alnumLower(stemRaw)
  (slug.len >= 4 and slug in stem) or "hicolor" in path.toLowerAscii

func squarish*(png: string): bool =
  ## Whether a PNG from `normaliseIcon` is close to square, read from its header.
  if png.len < 24: return false
  let width = readBeUint32(png, 16)
  let height = readBeUint32(png, 20)
  width > 0 and height > 0 and float(max(width, height)) <= 1.2 * float(min(width, height))

# ------------------------------------------------------- repository search

proc repoSlug(repo: string): string =
  let parts = repo.split('/')
  if parts.len >= 2: alnumLower(parts[1]) else: alnumLower(repo)

proc apiFiles*(client: GitHubClient, app: App, cancel: CancelToken = nil):
    Option[OrderedTable[string, Option[int]]] =
  ## Every small regular file of the repository from one API request, or none if unusable.
  checkCancel(cancel)
  var tree: JsonNode
  try:
    let body = client.readMetadata(
      "https://api.github.com/repos/" & app.repo & "/git/trees/HEAD?recursive=1",
      cancel,
    )
    tree = parseJson(body)
  except ValueError, JsonParsingError:
    return none(OrderedTable[string, Option[int]])
  if tree.kind != JObject:
    return none(OrderedTable[string, Option[int]])
  let truncated = tree.getOrDefault("truncated")
  if truncated != nil and (
      (truncated.kind == JBool and truncated.getBool) or
      (truncated.kind == JInt and truncated.getInt != 0) or
      (truncated.kind == JString and truncated.getStr.len > 0)):
    return none(OrderedTable[string, Option[int]])
  let entries = tree.getOrDefault("tree")
  if entries == nil or entries.kind != JArray:
    return none(OrderedTable[string, Option[int]])
  var files = initOrderedTable[string, Option[int]]()
  for item in entries:
    if item.kind != JObject: continue
    let pathNode = item.getOrDefault("path")
    let sizeNode = item.getOrDefault("size")
    let typeNode = item.getOrDefault("type")
    let modeNode = item.getOrDefault("mode")
    if pathNode == nil or pathNode.kind != JString or
        sizeNode == nil or sizeNode.kind != JInt or
        typeNode == nil or typeNode.kind != JString or
        modeNode == nil or modeNode.kind != JString:
      continue
    let path = pathNode.getStr
    let size = sizeNode.getBiggestInt
    if path.runeLen > 512 or hasControl(path): continue
    var badSegment = false
    for part in path.split('/'):
      if part in ["", ".", ".."]:
        badSegment = true
        break
    if badSegment: continue
    if size > 0 and size <= MaxIconBytes and
        typeNode.getStr == "blob" and modeNode.getStr in ["100644", "100755"]:
      files[path] = some(int(size))
  some(files)

proc waitCancelable(seconds: float, cancel: CancelToken) =
  if seconds <= 0.0: return
  let deadline = monoNow() + seconds
  while monoNow() < deadline:
    if cancel.isCancelled: return
    let remainingMs = int((deadline - monoNow()) * 1000.0)
    if remainingMs <= 0: break
    sleep(min(25, remainingMs))

proc webFiles*(client: GitHubClient, app: App, cancel: CancelToken = nil,
               notify: PageCallback = nil):
    tuple[files: OrderedTable[string, Option[int]], repo: string] =
  ## Find files by browsing the repository's web folders, without any API request.
  ##
  ## Every top-level and second-level folder is opened; deeper ones only when their path
  ## looks like artwork, most promising first. The walk is capped in pages and in time.
  ## It stops early once a strong candidate has been seen on page N after opening at least
  ## `max(ExtraPages, N)` more pages, or as soon as GitHub refuses more requests.
  var repo = app.repo
  let slug = repoSlug(app.repo)
  var strongAt = none(int)
  var files = initOrderedTable[string, Option[int]]()
  type WebQueueItem = tuple[negPriority: int, depth: int, order: int, path: string]
  var queue = initHeapQueue[WebQueueItem]()
  var nextOrder = 0
  queue.push((0, 0, nextOrder, ""))
  inc nextOrder
  let started = monoNow()
  var opened = 0
  let maxListings = currentMaxListings()
  let walkSeconds = currentWalkSeconds()
  let extraPages = currentExtraPages()
  let listingPause = currentListingPause()
  while queue.len > 0 and opened < maxListings and monoNow() - started < walkSeconds:
    if strongAt.isSome and opened >= strongAt.get + max(extraPages, strongAt.get):
      break
    checkCancel(cancel)
    let (_, depth, _, path) = queue.pop()
    var items: seq[tuple[name, path, contentType: string]]
    try:
      let listed = client.webListing(repo, path, cancel)
      items = listed.items
      repo = listed.repo
    except ValueError as e:
      # Asking on after a refusal could prolong GitHub's limit; other bad pages are skipped.
      let refused = e of RateLimited or
        (e of StatusFailure and (ref StatusFailure)(e).code in [403, 429])
      if opened == 0 or refused: break
      continue
    inc opened
    if notify != nil:
      notify(opened)
    var sizes: seq[tuple[size: int, name: string]]
    for item in items:
      if item.contentType == "directory":
        let parsed = sizeFolderValue(item.name)
        if parsed.ok:
          sizes.add (parsed.size, item.name)
    sizes.sort(proc (a, b: tuple[size: int, name: string]): int =
      result = cmp(a.size, b.size)
      if result == 0: result = cmp(a.name, b.name))
    var biggest = initHashSet[string]()
    let startIdx = max(0, sizes.len - 2)
    for idx in startIdx ..< sizes.len:
      biggest.incl sizes[idx].name
    for item in items:
      if item.contentType == "file":
        files[item.path] = none(int)
        if strongAt.isNone and isStrong(item.path, slug):
          strongAt = some(opened)
      elif depth < 8 and worthOpening(item.path, depth) and
          (not sizeFolderValue(item.name).ok or item.name in biggest):
        queue.push((-folderPriority(item.path), depth + 1, nextOrder, item.path))
        inc nextOrder
    waitCancelable(listingPause, cancel)
  (files, repo)

proc desktopIconName(data: string): Option[string] =
  ## Reads `[Desktop Entry]` `Icon` like Python's `ConfigParser(interpolation=None, strict=False)`.
  if validateUtf8(data) != -1: return none(string)
  let text = if data.startsWith("\xEF\xBB\xBF"): data[3 .. ^1] else: data
  var section = ""
  var found = none(string)
  for rawLine in text.splitLines():
    let stripped = rawLine.strip()
    if stripped.len == 0 or stripped[0] in {'#', ';'}: continue
    if stripped[0] == '[' and stripped[^1] == ']':
      section = stripped[1 ..< stripped.len - 1]
      continue
    if section == "": return none(string)  # MissingSectionHeaderError
    if section != "Desktop Entry": continue
    var delim = -1
    for idx, c in stripped:
      if c in {'=', ':'}:
        delim = idx
        break
    if delim < 0: continue
    let key = stripped[0 ..< delim].strip().toLowerAscii
    if key == "icon":
      var name = stripped[delim + 1 .. ^1].strip().toLowerAscii
      for ext in [".png", ".svg", ".xpm", ".ico"]:
        if name.endsWith(ext):
          name = name[0 ..< name.len - ext.len]
          break
      found = some(name)
  found

func resolutionOf(lower: string): int =
  ## A size written in the path: a 512x512 folder, or a name like icon_192px or icon-256.
  for segment in lower.split('/'):
    let parsed = sizeFolderValue(segment)
    if parsed.ok:
      result = max(result, parsed.size)
  var pos = 0
  while pos < lower.len:
    let at = lower.find("px", pos)
    if at < 0: break
    var start = at
    while start > 0 and lower[start - 1] in {'0'..'9'} and at - start < 4:
      dec start
    if at - start >= 2:
      try:
        result = max(result, parseInt(lower[start ..< at]))
      except ValueError: discard
    pos = at + 2
  let dot = lower.rfind('.')
  if dot >= 3 and dot < lower.len - 1:
    var extOk = true
    for i in dot + 1 ..< lower.len:
      if lower[i] notin {'a'..'z'}:
        extOk = false
        break
    if extOk:
      var start = dot
      while start > 0 and lower[start - 1] in {'0'..'9'}:
        dec start
      let digits = dot - start
      if digits in 2 .. 4 and start > 0 and lower[start - 1] in {'-', '_'}:
        try:
          result = max(result, parseInt(lower[start ..< dot]))
        except ValueError: discard

proc discoverIcons*(client: GitHubClient, app: App, cancel: CancelToken = nil,
                    progress: IconProgress = nil): seq[IconCandidate] =
  ## Offer up to four icon candidates found in the repository.
  ##
  ## With plenty of GitHub API allowance left, one API request lists the files.
  ## Otherwise the files are found by browsing the repository's web pages. Either way
  ## the images themselves are read from raw.githubusercontent.com.
  checkCancel(cancel)
  template say(msg: string) =
    if progress != nil: progress(msg)

  var repo = app.repo
  var filesOpt = none(OrderedTable[string, Option[int]])
  if not client.status.quotaLow():
    say("Reading " & app.name & "'s file list…")
    filesOpt = apiFiles(client, app, cancel)
  if filesOpt.isNone:
    say("Looking through " & app.name & "'s folders… (large projects can take up to half a minute)")
    let appName = app.name
    let notify: PageCallback =
      if progress != nil:
        proc (pages: int) {.closure, gcsafe.} =
          progress("Looking through " & appName & "'s folders… " & $pages & " pages so far")
      else:
        nil
    let walked = webFiles(client, app, cancel, notify)
    filesOpt = some(walked.files)
    repo = walked.repo
  say("Checking the possible icons…")

  let files = filesOpt.get
  var desktopPaths: seq[string]
  for path in files.keys:
    if path.endsWith(".desktop"):
      desktopPaths.add path
  desktopPaths.sort()

  var declared = initHashSet[string]()
  for i in 0 ..< min(2, desktopPaths.len):
    try:
      let raw = client.rawBytes(repo, desktopPaths[i], MaxIconBytes, cancel)
      let name = desktopIconName(raw)
      if name.isSome:
        declared.incl name.get
    except OSError, IOError, ValueError:
      continue

  let slug = repoSlug(app.repo)
  const excludedPathParts = [
    "screenshot", "banner", "wordmark", "node_modules", "vendor/",
    "macos", "darwin", "windows", "win32",
  ]
  const includedPathParts = ["icon", "logo", "brand/"]

  var candidates: seq[string]
  for path in files.keys:
    let (stemRaw, suffix) = posixSplit(path)
    if suffix.toLowerAscii notin [".png", ".svg"]: continue
    let lower = path.toLowerAscii
    var excluded = false
    for bad in excludedPathParts:
      if bad in lower:
        excluded = true
        break
    if excluded: continue
    var variant = false
    for w in words(stemRaw):
      if w in VariantWords:
        variant = true
        break
    if variant: continue
    let stemLower = posixSplit(lower).stem
    var matches = stemLower in declared or
      (slug.len >= 4 and slug in alnumLower(stemRaw))
    if not matches:
      for good in includedPathParts:
        if good in lower:
          matches = true
          break
    if matches:
      candidates.add path

  proc rankKey(path: string): tuple[a, b, c, d, e, f: int, g: string] =
    let lower = path.toLowerAscii
    let (stem, suffix) = posixSplit(lower)
    let resolution = resolutionOf(lower)
    var isPreview = 0
    for w in words(path):
      if w in PreviewWords:
        isPreview = 1
        break
    (
      (if stem notin declared: 1 else: 0),
      isPreview,
      (if slug notin alnumLower(stem): 1 else: 0),
      (if "linux" notin lower and "hicolor" notin lower: 1 else: 0),
      (if suffix != ".png": 1 else: 0),
      -min(resolution, TargetIconSize),
      lower,
    )

  type RankEntry = tuple[key: tuple[a, b, c, d, e, f: int, g: string], path: string]
  var ranked = newSeqOfCap[RankEntry](candidates.len)
  for path in candidates:
    ranked.add (rankKey(path), path)
  ranked.sort(proc (x, y: RankEntry): int = cmp(x.key, y.key))

  var seen = initHashSet[string]()
  var attempts = 0
  for entry in ranked:
    let path = entry.path
    let stem = posixSplit(path).stem.toLowerAscii
    if stem in seen: continue
    if attempts >= 8: break
    inc attempts
    var png: string
    try:
      png = normaliseIcon(client.rawBytes(repo, path, MaxIconBytes, cancel))
    except OSError, IOError, ValueError:
      continue
    # Only a usable icon hides others with the same name; a broken one must not.
    seen.incl stem
    result.add IconCandidate(name: path, png: png)
    if result.len == 4: break
  checkCancel(cancel)
  # Artwork far from square (page corners, wide logos) goes after the real icons.
  result.sort(proc (a, b: IconCandidate): int =
    cmp(not squarish(a.png), not squarish(b.png)))
