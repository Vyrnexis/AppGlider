## Shared text, UTF-8 and URL helpers (no network or UI dependencies).

import std/[strutils, unicode]
import ./casefoldtable

const ReplacementChar = "\xEF\xBF\xBD"

type
  UrlParts* = object
    scheme*, netloc*, path*, query*, fragment*: string
    hasQuery*, hasFragment*: bool

proc decodeUtf8Replace*(data: string): string =
  ## Decodes UTF-8 bytes, replacing invalid sequences with U+FFFD like Python's
  ## `bytes.decode("utf-8", "replace")`.
  result = newStringOfCap(data.len)
  var i = 0
  let n = data.len
  while i < n:
    let b0 = uint8(data[i])
    if b0 < 0x80'u8:
      result.add char(b0)
      inc i
    elif b0 in 0xc2'u8 .. 0xdf'u8:
      if i + 1 < n and (uint8(data[i + 1]) and 0xc0'u8) == 0x80'u8:
        result.add data[i]
        result.add data[i + 1]
        i += 2
      else:
        result.add ReplacementChar
        inc i
    elif b0 in 0xe0'u8 .. 0xef'u8:
      let lo = if b0 == 0xe0'u8: 0xa0'u8 else: 0x80'u8
      let hi = if b0 == 0xed'u8: 0x9f'u8 else: 0xbf'u8
      if i + 1 < n and uint8(data[i + 1]) in lo .. hi:
        if i + 2 < n and (uint8(data[i + 2]) and 0xc0'u8) == 0x80'u8:
          result.add data[i]
          result.add data[i + 1]
          result.add data[i + 2]
          i += 3
        else:
          result.add ReplacementChar
          i += 2
      else:
        result.add ReplacementChar
        inc i
    elif b0 in 0xf0'u8 .. 0xf4'u8:
      let lo = if b0 == 0xf0'u8: 0x90'u8 else: 0x80'u8
      let hi = if b0 == 0xf4'u8: 0x8f'u8 else: 0xbf'u8
      if i + 1 < n and uint8(data[i + 1]) in lo .. hi:
        if i + 2 < n and (uint8(data[i + 2]) and 0xc0'u8) == 0x80'u8:
          if i + 3 < n and (uint8(data[i + 3]) and 0xc0'u8) == 0x80'u8:
            result.add data[i]
            result.add data[i + 1]
            result.add data[i + 2]
            result.add data[i + 3]
            i += 4
          else:
            result.add ReplacementChar
            i += 3
        else:
          result.add ReplacementChar
          i += 2
      else:
        result.add ReplacementChar
        inc i
    else:
      result.add ReplacementChar
      inc i

func hexVal(c: char): int {.inline.} =
  case c
  of '0'..'9': ord(c) - ord('0')
  of 'a'..'f': ord(c) - ord('a') + 10
  of 'A'..'F': ord(c) - ord('A') + 10
  else: -1

func unquoteBytes*(text: string): string =
  ## Percent-decoding to raw bytes (`+` stays `+`).
  result = newStringOfCap(text.len)
  var i = 0
  while i < text.len:
    if text[i] == '%' and i + 2 < text.len:
      let hi = hexVal(text[i + 1])
      let lo = hexVal(text[i + 2])
      if hi >= 0 and lo >= 0:
        result.add char((hi shl 4) or lo)
        i += 3
        continue
    result.add text[i]
    inc i

proc unquoteText*(s: string): string =
  ## Python's `urllib.parse.unquote`: percent escapes decoded as UTF-8, with
  ## U+FFFD for bytes that are not valid.
  if '%' notin s: return s
  decodeUtf8Replace(unquoteBytes(s))

func percentEncode*(text: string, safe: set[char] = {}): string =
  ## Percent-encoding like Python's `urllib.parse.quote`: keeps ASCII letters,
  ## digits, `_.-~` and any characters in `safe`.
  const unreserved = {'A'..'Z', 'a'..'z', '0'..'9', '_', '.', '-', '~'}
  let keep = unreserved + safe
  for c in text:
    if c in keep: result.add c
    else: result.add '%' & toHex(ord(c), 2)

func quoteComponent*(text: string): string =
  ## Percent-encoding like Python's `urllib.parse.quote(text, safe='')`.
  percentEncode(text)

func quotePath*(path: string): string =
  ## Like Python's `quote(path)`: only letters, digits and `_.-~/` stay as written.
  percentEncode(path, {'/'})

func urlSplit*(url: string): UrlParts =
  ## Splits like Python's `urllib.parse.urlsplit`: the netloc is kept as written.
  var rest = url
  let colon = rest.find(':')
  if colon > 0 and rest[0] in {'A'..'Z', 'a'..'z'}:
    var ok = true
    for i in 0 ..< colon:
      if rest[i] notin {'A'..'Z', 'a'..'z', '0'..'9', '+', '-', '.'}:
        ok = false
        break
    if ok:
      result.scheme = rest[0 ..< colon].toLowerAscii
      rest = rest[colon + 1 .. ^1]
  if rest.startsWith("//"):
    var stop = rest.len
    for i in 2 ..< rest.len:
      if rest[i] in {'/', '?', '#'}:
        stop = i
        break
    result.netloc = rest[2 ..< stop]
    rest = rest[stop .. ^1]
  let hash = rest.find('#')
  if hash >= 0:
    result.fragment = rest[hash + 1 .. ^1]
    result.hasFragment = true
    rest = rest[0 ..< hash]
  let question = rest.find('?')
  if question >= 0:
    result.query = rest[question + 1 .. ^1]
    result.hasQuery = true
    rest = rest[0 ..< question]
  result.path = rest

proc pySplitLines*(text: string, keepEnds = false): seq[string] =
  ## Splits like Python's `str.splitlines`.
  var start = 0
  var i = 0
  while i < text.len:
    var skip = 0
    let c = text[i]
    if c in {'\n', '\x0b', '\x0c', '\x1c', '\x1d', '\x1e'}: skip = 1
    elif c == '\r': skip = if i + 1 < text.len and text[i + 1] == '\n': 2 else: 1
    elif c == '\xc2' and i + 1 < text.len and text[i + 1] == '\x85': skip = 2
    elif c == '\xe2' and i + 2 < text.len and text[i + 1] == '\x80' and
         text[i + 2] in {'\xa8', '\xa9'}: skip = 3
    if skip > 0:
      result.add text[start ..< (if keepEnds: i + skip else: i)]
      i += skip
      start = i
    else:
      inc i
  if start < text.len: result.add text[start .. ^1]

func lookupCasefold(cp: int32): int {.inline.} =
  var lo = 0
  var hi: int = CasefoldTable.high
  while lo <= hi:
    let mid = (lo + hi) shr 1
    let key = CasefoldTable[mid].cp
    if key == cp: return mid
    if key < cp: lo = mid + 1
    else: hi = mid - 1
  -1

proc casefold*(s: string): string =
  ## Full Unicode case folding matching Python's `str.casefold()`.
  result = newStringOfCap(s.len)
  for r in runes(s):
    let idx = if int32(r) >= 0x80'i32: lookupCasefold(int32(r)) else: -1
    if idx >= 0:
      result.add CasefoldTable[idx].folded
    else:
      result.add $toLower(r)
