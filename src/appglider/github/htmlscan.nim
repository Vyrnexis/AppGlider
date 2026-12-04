## A small tolerant HTML tokenizer that follows Python's `html.parser` (3.14, with
## character references converted): tags, attributes, text and comments. It never
## raises and always moves forward, so malformed or truncated input is safe.
##
## Differences: only a table of common named entities is decoded (the Latin-1
## names and a few punctuation ones, not the full HTML 5 list), tag names are
## lowered as ASCII, and "whitespace" for trimming is ASCII.

import std/[strutils, unicode]

type
  HtmlKind* = enum
    hkStart   ## a start tag; `<a/>` gives hkStart then hkEnd
    hkEnd     ## an end tag
    hkData    ## text, with character references decoded
    hkComment ## a comment, declaration, processing instruction or CDATA section

  HtmlAttr* = object
    name*: string   ## lower case
    value*: string  ## decoded; "" when `hasValue` is false
    hasValue*: bool

  HtmlEvent* = object
    kind*: HtmlKind
    name*: string   ## the tag name, lower case (hkStart, hkEnd)
    attrs*: seq[HtmlAttr]
    text*: string   ## hkData and hkComment

const
  ws = {' ', '\t', '\n', '\r', '\f'}
  tagStop = ws + {'/', '>'}
  nameStop = ws + {'/', '=', '>'}
  wsSlash = ws + {'/'}
  quoteWsSlash = wsSlash + {'\'', '"'}
  rawElements = ["script", "style", "xmp", "iframe", "noembed", "noframes"]
  escapableElements = ["textarea", "title"]
  entities: array[119, (string, int, bool)] = [
    ("AElig", 0xc6, true), ("AMP", 0x26, true), ("Aacute", 0xc1, true), ("Acirc", 0xc2, true),
    ("Agrave", 0xc0, true), ("Aring", 0xc5, true), ("Atilde", 0xc3, true), ("Auml", 0xc4, true),
    ("COPY", 0xa9, true), ("Ccedil", 0xc7, true), ("ETH", 0xd0, true), ("Eacute", 0xc9, true),
    ("Ecirc", 0xca, true), ("Egrave", 0xc8, true), ("Euml", 0xcb, true), ("GT", 0x3e, true),
    ("Iacute", 0xcd, true), ("Icirc", 0xce, true), ("Igrave", 0xcc, true), ("Iuml", 0xcf, true),
    ("LT", 0x3c, true), ("Ntilde", 0xd1, true), ("Oacute", 0xd3, true), ("Ocirc", 0xd4, true),
    ("Ograve", 0xd2, true), ("Oslash", 0xd8, true), ("Otilde", 0xd5, true),
    ("Ouml", 0xd6, true), ("QUOT", 0x22, true), ("REG", 0xae, true), ("THORN", 0xde, true),
    ("Uacute", 0xda, true), ("Ucirc", 0xdb, true), ("Ugrave", 0xd9, true), ("Uuml", 0xdc, true),
    ("Yacute", 0xdd, true), ("aacute", 0xe1, true), ("acirc", 0xe2, true),
    ("acute", 0xb4, true), ("aelig", 0xe6, true), ("agrave", 0xe0, true), ("amp", 0x26, true),
    ("apos", 0x27, false), ("aring", 0xe5, true), ("atilde", 0xe3, true), ("auml", 0xe4, true),
    ("brvbar", 0xa6, true), ("bull", 0x2022, false), ("ccedil", 0xe7, true),
    ("cedil", 0xb8, true), ("cent", 0xa2, true), ("copy", 0xa9, true), ("curren", 0xa4, true),
    ("deg", 0xb0, true), ("divide", 0xf7, true), ("eacute", 0xe9, true), ("ecirc", 0xea, true),
    ("egrave", 0xe8, true), ("eth", 0xf0, true), ("euml", 0xeb, true), ("euro", 0x20ac, false),
    ("frac12", 0xbd, true), ("frac14", 0xbc, true), ("frac34", 0xbe, true), ("gt", 0x3e, true),
    ("hellip", 0x2026, false), ("iacute", 0xed, true), ("icirc", 0xee, true),
    ("iexcl", 0xa1, true), ("igrave", 0xec, true), ("iquest", 0xbf, true), ("iuml", 0xef, true),
    ("laquo", 0xab, true), ("larr", 0x2190, false), ("ldquo", 0x201c, false),
    ("lsquo", 0x2018, false), ("lt", 0x3c, true), ("macr", 0xaf, true),
    ("mdash", 0x2014, false), ("micro", 0xb5, true), ("middot", 0xb7, true),
    ("nbsp", 0xa0, true), ("ndash", 0x2013, false), ("not", 0xac, true), ("ntilde", 0xf1, true),
    ("oacute", 0xf3, true), ("ocirc", 0xf4, true), ("ograve", 0xf2, true), ("ordf", 0xaa, true),
    ("ordm", 0xba, true), ("oslash", 0xf8, true), ("otilde", 0xf5, true), ("ouml", 0xf6, true),
    ("para", 0xb6, true), ("plusmn", 0xb1, true), ("pound", 0xa3, true), ("quot", 0x22, true),
    ("raquo", 0xbb, true), ("rarr", 0x2192, false), ("rdquo", 0x201d, false),
    ("reg", 0xae, true), ("rsquo", 0x2019, false), ("sect", 0xa7, true), ("shy", 0xad, true),
    ("sup1", 0xb9, true), ("sup2", 0xb2, true), ("sup3", 0xb3, true), ("szlig", 0xdf, true),
    ("thorn", 0xfe, true), ("times", 0xd7, true), ("trade", 0x2122, false),
    ("uacute", 0xfa, true), ("ucirc", 0xfb, true), ("ugrave", 0xf9, true), ("uml", 0xa8, true),
    ("uuml", 0xfc, true), ("yacute", 0xfd, true), ("yen", 0xa5, true), ("yuml", 0xff, true)
  ]  ## name, code point, whether it is also valid without the semicolon
  windows1252: array[32, int] = [
   0x20ac, 0x81, 0x201a, 0x192, 0x201e, 0x2026, 0x2020, 0x2021,
   0x2c6, 0x2030, 0x160, 0x2039, 0x152, 0x8d, 0x17d, 0x8f,
   0x90, 0x2018, 0x2019, 0x201c, 0x201d, 0x2022, 0x2013, 0x2014,
   0x2dc, 0x2122, 0x161, 0x203a, 0x153, 0x9d, 0x17e, 0x178
  ]  ## what `&#128;` to `&#159;` stand for

proc entityAt(name: string): int =
  ## The index of `name` in `entities`, or -1.
  var lo = 0
  var hi: int = entities.high
  while lo <= hi:
    let mid = (lo + hi) div 2
    let c = cmp(entities[mid][0], name)
    if c == 0: return mid
    if c < 0: lo = mid + 1 else: hi = mid - 1
  -1

proc isNoncharacter(n: int): bool =
  n in 1 .. 8 or n in 0xe .. 0x1f or n in 0x7f .. 0x9f or n in 0xfdd0 .. 0xfdef or
    n == 0xb or (n and 0xfffe) == 0xfffe

proc numericRef(n: int): string =
  ## The text a numeric reference stands for (Python's `html.unescape` rules).
  if n == 0: return "\xEF\xBF\xBD"
  if n == 0xd: return "\r"
  if n in 0x80 .. 0x9f: return Rune(windows1252[n - 0x80]).toUTF8
  if n in 0xd800 .. 0xdfff or n > 0x10ffff: return "\xEF\xBF\xBD"
  if isNoncharacter(n): return ""
  Rune(n).toUTF8

proc numberAt(s: string, start: int, hex: bool): (int, int) =
  ## The value and end index of the digits at `start`; the value saturates.
  var p = start
  var value = 0
  while p < s.len and (if hex: s[p] in HexDigits else: s[p] in Digits):
    if value <= 0x10ffff:
      value = value * (if hex: 16 else: 10) + parseHexInt($s[p])
    inc p
  (value, p)

proc numericAt(s: string, at: int): (int, int, bool) =
  ## Reads `#123` or `#x1F` after the ampersand at `at`: value, end index, found.
  let p = at + 1
  if p < s.len and s[p] == '#':
    if p + 1 < s.len and s[p + 1] in Digits:
      let (v, e) = numberAt(s, p + 1, false)
      return (v, e, true)
    if p + 2 < s.len and s[p + 1] in {'x', 'X'} and s[p + 2] in HexDigits:
      let (v, e) = numberAt(s, p + 2, true)
      return (v, e, true)
  (0, at, false)

proc unescapeHtml*(s: string): string =
  ## Python's `html.unescape` for the numeric references and the named table.
  if '&' notin s: return s
  var i = 0
  while i < s.len:
    if s[i] != '&':
      result.add s[i]
      inc i
      continue
    var (value, e, found) = numericAt(s, i)
    if found:
      result.add numericRef(value)
      if e < s.len and s[e] == ';': inc e
      i = e
      continue
    # A named reference: up to 32 characters, then an optional semicolon.
    var p = i + 1
    while p < s.len and p - i - 1 < 32 and s[p] notin {'\t', '\n', '\f', ' ', '<', '&', '#', ';'}:
      inc p
    if p == i + 1:
      result.add '&'
      inc i
      continue
    var whole = s[i + 1 ..< p]
    if p < s.len and s[p] == ';':
      whole.add ';'
      inc p
    var done = false
    if whole.endsWith(";"):
      let at = entityAt(whole[0 ..< whole.high])
      if at >= 0:
        result.add Rune(entities[at][1]).toUTF8
        done = true
    else:
      let at = entityAt(whole)
      if at >= 0 and entities[at][2]:
        result.add Rune(entities[at][1]).toUTF8
        done = true
    if not done:
      # The longest legacy name that starts the text, as `html.unescape` does.
      for x in countdown(whole.high, 2):
        let at = entityAt(whole[0 ..< x])
        if at >= 0 and entities[at][2]:
          result.add Rune(entities[at][1]).toUTF8
          result.add whole[x .. ^1]
          done = true
          break
    if not done:
      result.add '&'
      result.add whole
    i = p

proc unescapeAttr(s: string): string =
  ## Character references in an attribute value: numeric ones always, named ones
  ## only when exact (with `;`, or a legacy name) and not followed by `=`.
  if '&' notin s: return s
  var i = 0
  while i < s.len:
    if s[i] != '&':
      result.add s[i]
      inc i
      continue
    let (value, e0, found) = numericAt(s, i)
    if found:
      var e = e0
      result.add numericRef(value)
      if e < s.len and s[e] == ';': inc e
      elif e < s.len and s[e] == '=':
        result.add '='
        inc e
      i = e
      continue
    var p = i + 1
    if p < s.len and s[p] in Letters:
      while p < s.len and s[p] in Letters + Digits: inc p
      let name = s[i + 1 ..< p]
      let at = entityAt(name)
      let trail = if p < s.len and s[p] in {';', '='}: s[p] else: '\0'
      if trail != '=' and at >= 0 and (trail == ';' or entities[at][2]):
        result.add Rune(entities[at][1]).toUTF8
        if trail == ';': inc p
        i = p
      else:
        if trail != '\0': inc p
        result.add s[i ..< p]
        i = p
    else:
      result.add '&'
      inc i

proc attrValue*(attrs: openArray[HtmlAttr], name: string): string =
  ## The value of the last attribute called `name`; "" when missing or without a value.
  for a in attrs:
    if a.name == name: result = a.value

type Scanner = object
  ## The state between constructs. The text is passed beside it: reading it out
  ## of a `var` object would copy the whole page on every tag.
  events: seq[HtmlEvent]
  rawElement: string   ## the element whose text is raw ("" outside one)
  escapable: bool      ## whether character references work inside it

proc data(sc: var Scanner, text: string) =
  sc.events.add HtmlEvent(kind: hkData, text: text)

proc comment(sc: var Scanner, text: string) =
  sc.events.add HtmlEvent(kind: hkComment, text: text)

proc isLetter(c: char): bool = c in {'a' .. 'z', 'A' .. 'Z'}

proc valueEnd(s: string, p: int): (int, int) =
  ## The optional `= value` part after an attribute name at `p`: where it ends
  ## and where the value itself starts, or (-1, -1) when there is none.
  var q = p
  while q < s.len and s[q] in ws: inc q
  if q >= s.len or s[q] != '=': return (-1, -1)
  inc q
  let afterEquals = q
  while q < s.len and s[q] in ws: inc q
  if q < s.len and s[q] in {'\'', '"'}:
    let close = s.find(s[q], q + 1)
    if close >= 0: return (close + 1, q)
    # An unterminated quote: give back one blank so an empty value matches.
    if q > afterEquals: return (q - 1, q - 1)
    return (-1, -1)
  var e = q
  while e < s.len and s[e] notin ws + {'>'}: inc e
  (e, q)

proc locateTagEnd(s: string, start: int): int =
  ## Where a tag whose name starts at `start` ends, as Python's `locatetagend`.
  var p = start + 1
  while p < s.len and s[p] notin tagStop: inc p
  while p < s.len and s[p] in wsSlash: inc p
  while p < s.len and s[p - 1] in quoteWsSlash and s[p] notin tagStop:
    inc p
    while p < s.len and s[p] notin nameStop: inc p
    let (e, _) = valueEnd(s, p)
    if e >= 0: p = e
    while p < s.len and s[p] in wsSlash: inc p
  if p < s.len and s[p] == '>': inc p
  p

proc skipSpaces(s: string, p: int): int =
  ## Blanks and slashes that do not begin `/>`.
  result = p
  while result < s.len:
    if s[result] in ws: inc result
    elif s[result] == '/' and not (result + 1 < s.len and s[result + 1] == '>'): inc result
    else: break

proc stripped(s: string): string =
  s.strip(chars = {' ', '\t', '\n', '\r', '\f', '\v', '\x1c', '\x1d', '\x1e', '\x1f'})

proc parseStartTag(sc: var Scanner, s: string, i: int): int =
  ## Handles the start tag at `i`; returns where it ends, or -1 when unfinished.
  let endpos = locateTagEnd(s, i + 1)
  if s[endpos - 1] != '>': return -1
  var k = i + 2
  while k < s.len and s[k] notin tagStop: inc k
  let tag = s[i + 1 ..< k].toLowerAscii
  k = skipSpaces(s, k)
  var attrs: seq[HtmlAttr]
  while k < endpos:
    if not (s[k - 1] in quoteWsSlash and s[k] notin tagStop): break
    var p = k + 1
    while p < s.len and s[p] notin nameStop: inc p
    var attr = HtmlAttr(name: s[k ..< p].toLowerAscii)
    let (e, vs) = valueEnd(s, p)
    if e >= 0:
      var v = s[vs ..< e]
      if v.len >= 2 and v[0] in {'\'', '"'} and v[^1] == v[0]: v = v[1 ..< v.high]
      attr.hasValue = true
      attr.value = unescapeAttr(v)
      p = e
    attrs.add attr
    k = skipSpaces(s, p)
  let tail = if k < endpos: stripped(s[k ..< endpos]) else: ""
  if tail != ">" and tail != "/>":
    sc.data s[i ..< endpos]
    return endpos
  sc.events.add HtmlEvent(kind: hkStart, name: tag, attrs: attrs)
  if tail == "/>":
    sc.events.add HtmlEvent(kind: hkEnd, name: tag)
  elif tag in rawElements or tag == "plaintext":
    sc.rawElement = tag
    sc.escapable = false
  elif tag in escapableElements:
    sc.rawElement = tag
    sc.escapable = true
  endpos

proc parseEndTag(sc: var Scanner, s: string, i: int): int =
  if s.find('>', i + 2) < 0: return -1
  if not (i + 2 < s.len and isLetter(s[i + 2])):
    if i + 2 < s.len and s[i + 2] == '>': return i + 3
    let pos = s.find('>', i + 2)
    sc.comment s[i + 2 ..< pos]
    return pos + 1
  let j = locateTagEnd(s, i + 2)
  if s[j - 1] != '>': return -1
  var k = i + 3
  while k < s.len and s[k] notin tagStop: inc k
  sc.events.add HtmlEvent(kind: hkEnd, name: s[i + 2 ..< k].toLowerAscii)
  sc.rawElement = ""
  sc.escapable = true
  j

proc parseComment(sc: var Scanner, s: string, i: int): int =
  let a = i + 4
  # An empty comment is closed at once by ">" or "->".
  if a < s.len and s[a] == '>':
    sc.comment ""
    return a + 1
  if a + 1 < s.len and s[a] == '-' and s[a + 1] == '>':
    sc.comment ""
    return a + 2
  var p = a
  while p + 2 < s.len:
    if s[p] == '-' and s[p + 1] == '-':
      if s[p + 2] == '>':
        sc.comment s[a ..< p]
        return p + 3
      if s[p + 2] == '!' and p + 3 < s.len and s[p + 3] == '>':
        sc.comment s[a ..< p]
        return p + 4
    inc p
  -1

proc parseBang(sc: var Scanner, s: string, i: int): int =
  ## `<!` that is not a comment: CDATA, a declaration or a bogus comment.
  if s.continuesWith("<![CDATA[", i):
    let j = s.find("]]>", i + 9)
    if j < 0: return -1
    sc.comment s[i + 3 ..< j]
    return j + 3
  if s.len >= i + 9 and s[i ..< i + 9].toLowerAscii == "<!doctype":
    let g = s.find('>', i + 9)
    if g < 0: return -1
    sc.comment s[i + 2 ..< g]
    return g + 1
  let g = s.find('>', i + 2)
  if g < 0: return -1
  sc.comment s[i + 2 ..< g]
  g + 1

proc finishUnterminated(sc: var Scanner, s: string, i: int) =
  ## What the input's end makes of a construct that never closed.
  if i + 1 < s.len and isLetter(s[i + 1]):
    discard  # an unfinished start tag is dropped
  elif s.continuesWith("</", i):
    if i + 2 == s.len: sc.data "</"
    elif isLetter(s[i + 2]): discard
    else: sc.comment s[i + 2 .. ^1]
  elif s.continuesWith("<!--", i):
    var j = s.len
    for suffix in ["--!", "--", "-"]:
      if i + 4 <= s.len - suffix.len and s.endsWith(suffix):
        j -= suffix.len
        break
    sc.comment s[i + 4 ..< j]
  elif s.continuesWith("<![CDATA[", i):
    sc.comment s[i + 3 .. ^1]
  elif s.len >= i + 9 and s[i ..< i + 9].toLowerAscii == "<!doctype":
    sc.comment s[i + 2 .. ^1]
  elif s.continuesWith("<!", i):
    sc.comment s[i + 2 .. ^1]
  elif s.continuesWith("<?", i):
    sc.comment s[i + 2 .. ^1]

proc rawEnd(sc: Scanner, s: string, from0: int): int =
  ## The next `</name` that ends the raw element, or -1.
  if sc.rawElement == "plaintext": return -1
  let want = "</" & sc.rawElement
  var p = from0
  while true:
    p = s.find("</", p)
    if p < 0: return -1
    let q = p + want.len
    if q < s.len and s[q] in tagStop and s[p ..< q].toLowerAscii == want: return p
    inc p

proc scanHtml*(text: string): seq[HtmlEvent] =
  ## Every event in `text`, in order.
  var sc = Scanner(escapable: true)
  template s: untyped = text   # a `let` would copy the page
  let n = s.len
  var i = 0
  while i < n:
    var j: int
    if sc.rawElement.len == 0:
      j = s.find('<', i)
      if j < 0: j = n
    else:
      j = sc.rawEnd(s, i)
      if j < 0: break
    if i < j:
      sc.data(if sc.escapable: unescapeHtml(s[i ..< j]) else: s[i ..< j])
    i = j
    if i == n: break
    var k: int
    if i + 1 < n and isLetter(s[i + 1]): k = sc.parseStartTag(s, i)
    elif s.continuesWith("</", i): k = sc.parseEndTag(s, i)
    elif s.continuesWith("<!--", i): k = sc.parseComment(s, i)
    elif s.continuesWith("<?", i):
      let g = s.find('>', i + 2)
      if g < 0: k = -1
      else:
        sc.comment s[i + 2 ..< g]
        k = g + 1
    elif s.continuesWith("<!", i): k = sc.parseBang(s, i)
    else:
      sc.data "<"
      k = i + 1
    if k < 0:
      sc.finishUnterminated(s, i)
      k = n
    i = k
  if i < n:
    sc.data(if sc.escapable: unescapeHtml(s[i ..< n]) else: s[i ..< n])
  sc.events
