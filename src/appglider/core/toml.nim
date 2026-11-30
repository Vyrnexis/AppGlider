## A small TOML 1.0 reader for catalog files.
##
## It accepts what Python's tomllib accepts for the shapes a catalog uses:
## comments, bare, quoted and dotted keys, every string form, integers, floats,
## booleans, date-times (kept as text), arrays, inline tables, `[table]` and
## `[[array-of-tables]]` headers. Duplicate keys and redefined tables are errors.
## Input must already be valid UTF-8.

import std/[tables, strutils]

type
  TomlError* = object of ValueError
    ## The text is not valid TOML.

  TomlKind* = enum
    tkString, tkInt, tkFloat, tkBool, tkDate, tkArray, tkTable

  TomlValue* = ref object
    frozen: bool
    case kind*: TomlKind
    of tkString, tkDate:
      str*: string
    of tkInt:
      num*: int64
    of tkFloat:
      flt*: float
    of tkBool:
      flag*: bool
    of tkArray:
      items*: seq[TomlValue]
      aot: bool
    of tkTable:
      fields*: OrderedTable[string, TomlValue]
      declared: bool  # written as a [header]
      dotted: bool    # created by a dotted key

  Parser = object
    text: string
    pos: int
    depth: int

const MaxDepth = 100

proc newTable(): TomlValue =
  TomlValue(kind: tkTable)

proc get*(table: TomlValue, key: string): TomlValue =
  ## The value under `key`, or nil when the table has none.
  if table.kind == tkTable: table.fields.getOrDefault(key) else: nil

proc fail(p: Parser, message: string) {.noreturn.} =
  var line = 1
  var col = 1
  for i in 0 ..< min(p.pos, p.text.len):
    if p.text[i] == '\n':
      inc line
      col = 1
    else:
      inc col
  if p.pos >= p.text.len:
    raise newException(TomlError, message & " (at end of document)")
  raise newException(TomlError, message & " (at line " & $line & ", column " & $col & ")")

func atEnd(p: Parser): bool = p.pos >= p.text.len
func peek(p: Parser, offset = 0): char =
  if p.pos + offset < p.text.len: p.text[p.pos + offset] else: '\0'

func isControl(c: char): bool = (c < ' ' and c != '\t') or c == '\x7f'

proc skipBlanks(p: var Parser) =
  while not p.atEnd and p.peek in {' ', '\t'}: inc p.pos

proc skipComment(p: var Parser) =
  ## At a '#': skips to the end of the line, which stays unread.
  while not p.atEnd and p.peek != '\n':
    let c = p.peek
    if c == '\r' and p.peek(1) == '\n': break
    if isControl(c): p.fail("Illegal character in comment")
    inc p.pos

proc skipSpaceAndComments(p: var Parser) =
  ## Blank space, newlines and comments (inside arrays).
  while not p.atEnd:
    case p.peek
    of ' ', '\t', '\n': inc p.pos
    of '\r':
      if p.peek(1) == '\n': inc p.pos else: p.fail("Illegal character")
    of '#': p.skipComment()
    else: break

proc addUtf8(s: var string, cp: int) =
  if cp < 0x80:
    s.add char(cp)
  elif cp < 0x800:
    s.add char(0xC0 or (cp shr 6))
    s.add char(0x80 or (cp and 0x3F))
  elif cp < 0x10000:
    s.add char(0xE0 or (cp shr 12))
    s.add char(0x80 or ((cp shr 6) and 0x3F))
    s.add char(0x80 or (cp and 0x3F))
  else:
    s.add char(0xF0 or (cp shr 18))
    s.add char(0x80 or ((cp shr 12) and 0x3F))
    s.add char(0x80 or ((cp shr 6) and 0x3F))
    s.add char(0x80 or (cp and 0x3F))

proc readEscape(p: var Parser, s: var string) =
  ## At the character after a backslash.
  let c = p.peek
  inc p.pos
  case c
  of 'b': s.add '\b'
  of 't': s.add '\t'
  of 'n': s.add '\n'
  of 'f': s.add '\f'
  of 'r': s.add '\r'
  of '"': s.add '"'
  of '\\': s.add '\\'
  of 'u', 'U':
    let count = if c == 'u': 4 else: 8
    var cp = 0
    for _ in 1 .. count:
      let h = p.peek
      if h notin HexDigits: p.fail("Invalid hex value in escape")
      cp = cp * 16 + parseHexInt($h)
      inc p.pos
    if cp > 0x10FFFF or cp in 0xD800 .. 0xDFFF:
      dec p.pos
      p.fail("Escaped character is not a Unicode scalar value")
    s.addUtf8 cp
  else:
    dec p.pos
    p.fail("Unescaped backslash in a string")

proc quotesAhead(p: Parser, quote: char): int =
  while p.peek(result) == quote: inc result

proc parseString(p: var Parser): string =
  ## A basic or literal string, single-line or multi-line, at its opening quote.
  let quote = p.peek
  let multi = p.quotesAhead(quote) >= 3
  let basic = quote == '"'
  if multi:
    p.pos += 3
    if p.peek == '\n': inc p.pos
    elif p.peek == '\r' and p.peek(1) == '\n': p.pos += 2
  else:
    inc p.pos
  while true:
    if p.atEnd: p.fail("Unterminated string")
    let c = p.peek
    if c == quote:
      if not multi:
        inc p.pos
        return
      let run = p.quotesAhead(quote)
      if run >= 3:
        if run > 5: p.fail("Too many quotes in a multi-line string")
        for _ in 1 .. run - 3: result.add quote
        p.pos += run
        return
      for _ in 1 .. run: result.add quote
      p.pos += run
    elif c == '\\' and basic:
      inc p.pos
      if multi and p.peek in {' ', '\t', '\r', '\n'}:
        # A backslash at the end of a line removes the line break and the
        # white space that follows.
        var q = p.pos
        while q < p.text.len and p.text[q] in {' ', '\t'}: inc q
        if q >= p.text.len or p.text[q] notin {'\n', '\r'}:
          p.fail("Unescaped backslash in a string")
        p.pos = q
        while not p.atEnd:
          if p.peek in {' ', '\t', '\n'}: inc p.pos
          elif p.peek == '\r' and p.peek(1) == '\n': p.pos += 2
          else: break
      else:
        if p.atEnd: p.fail("Unterminated string")
        p.readEscape(result)
    elif c == '\n':
      if not multi: p.fail("Unterminated string")
      result.add c
      inc p.pos
    elif c == '\r':
      if multi and p.peek(1) == '\n':
        result.add '\n'
        p.pos += 2
      else:
        p.fail("Illegal character in string")
    elif isControl(c):
      p.fail("Illegal character in string")
    else:
      result.add c
      inc p.pos

proc parseKeyPart(p: var Parser): string =
  case p.peek
  of '"', '\'':
    let multi = p.quotesAhead(p.peek) >= 3
    if multi: p.fail("Invalid key")
    p.parseString()
  of 'A' .. 'Z', 'a' .. 'z', '0' .. '9', '_', '-':
    let start = p.pos
    while not p.atEnd and p.peek in {'A' .. 'Z', 'a' .. 'z', '0' .. '9', '_', '-'}:
      inc p.pos
    p.text[start ..< p.pos]
  else:
    p.fail("Invalid key")

proc parseKeyPath(p: var Parser): seq[string] =
  while true:
    p.skipBlanks()
    result.add p.parseKeyPart()
    p.skipBlanks()
    if p.peek == '.': inc p.pos else: break

# ---------------------------------------------------------------- numbers

proc digitsOk(s: string, allowed: set[char], noLeadingZero = false): bool =
  ## Digits with single underscores between them.
  if s.len == 0 or s[0] == '_' or s[^1] == '_': return false
  for i, c in s:
    if c == '_':
      if s[i - 1] == '_': return false
    elif c notin allowed:
      return false
  if noLeadingZero and s.len > 1 and s[0] == '0': return false
  true

proc saturating(digits: string, base: int): int64 =
  var value = 0'u64
  let limit = uint64(high(int64))
  for c in digits:
    if c == '_': continue
    let d = uint64(parseHexInt($c))
    if value > (limit - d) div uint64(base):
      return high(int64)
    value = value * uint64(base) + d
  int64(value)

func isDateLike(tok: string): bool =
  if tok.len < 5: return false
  let dateStart = tok.len >= 10 and tok[0 .. 3].allCharsInSet(Digits) and tok[4] == '-'
  let timeStart = tok[0 .. 1].allCharsInSet(Digits) and tok[2] == ':'
  (dateStart or timeStart) and tok.allCharsInSet(Digits + {'-', ':', '.', 'T', 't', 'Z', 'z', '+', ' '})

proc classify(p: Parser, tok: string): TomlValue =
  case tok
  of "true": return TomlValue(kind: tkBool, flag: true)
  of "false": return TomlValue(kind: tkBool, flag: false)
  of "inf", "+inf": return TomlValue(kind: tkFloat, flt: Inf)
  of "-inf": return TomlValue(kind: tkFloat, flt: -Inf)
  of "nan", "+nan", "-nan": return TomlValue(kind: tkFloat, flt: NaN)
  else: discard
  if isDateLike(tok):
    return TomlValue(kind: tkDate, str: tok)
  if tok.len > 2 and tok[0] == '0' and tok[1] in {'x', 'o', 'b'}:
    let (allowed, base) =
      case tok[1]
      of 'x': ({'0' .. '9', 'a' .. 'f', 'A' .. 'F'}, 16)
      of 'o': ({'0' .. '7'}, 8)
      else: ({'0', '1'}, 2)
    let digits = tok[2 .. ^1]
    if not digitsOk(digits, allowed): p.fail("Invalid number")
    return TomlValue(kind: tkInt, num: saturating(digits, base))
  var body = tok
  var negative = false
  if body.len > 0 and body[0] in {'+', '-'}:
    negative = body[0] == '-'
    body = body[1 .. ^1]
  if body.len == 0 or body[0] notin Digits: p.fail("Invalid value")
  if body.find({'.', 'e', 'E'}) < 0:
    if not digitsOk(body, Digits, noLeadingZero = true): p.fail("Invalid number")
    let magnitude = saturating(body, 10)
    return TomlValue(kind: tkInt, num: if negative: -magnitude else: magnitude)
  # A float: int [. frac] [e [sign] exp]
  var rest = body
  var exp = ""
  let e = rest.find({'e', 'E'})
  if e >= 0:
    exp = rest[e + 1 .. ^1]
    rest = rest[0 ..< e]
    if exp.len > 0 and exp[0] in {'+', '-'}: exp = exp[1 .. ^1]
    if not digitsOk(exp, Digits): p.fail("Invalid number")
  var whole = rest
  var frac = ""
  let dot = rest.find('.')
  if dot >= 0:
    whole = rest[0 ..< dot]
    frac = rest[dot + 1 .. ^1]
    if not digitsOk(frac, Digits): p.fail("Invalid number")
  if not digitsOk(whole, Digits, noLeadingZero = true): p.fail("Invalid number")
  var value = 0.0
  try:
    value = parseFloat(body.replace("_", ""))
  except ValueError:
    p.fail("Invalid number")
  TomlValue(kind: tkFloat, flt: if negative: -value else: value)

proc parseScalar(p: var Parser): TomlValue =
  let start = p.pos
  while not p.atEnd and p.peek notin {' ', '\t', '\r', '\n', ',', ']', '}', '#'}:
    inc p.pos
  if p.pos == start: p.fail("Invalid value")
  var tok = p.text[start ..< p.pos]
  # A date and a time may be separated by a space.
  if tok.len == 10 and isDateLike(tok) and p.peek == ' ' and p.peek(1) in Digits:
    let timeStart = p.pos + 1
    p.pos = timeStart
    while not p.atEnd and p.peek notin {' ', '\t', '\r', '\n', ',', ']', '}', '#'}:
      inc p.pos
    tok = p.text[start ..< p.pos]
  p.pos = start + tok.len
  p.classify(tok)

# ------------------------------------------------------- keys and values

proc setPath(p: Parser, table: TomlValue, path: seq[string], value: TomlValue) =
  ## Stores `value` under a possibly dotted key, rejecting redefinitions.
  var t = table
  for i in 0 ..< path.high:
    let n = t.fields.getOrDefault(path[i])
    if n == nil:
      let created = newTable()
      created.dotted = true
      t.fields[path[i]] = created
      t = created
    elif n.kind != tkTable or n.frozen or n.declared or not n.dotted:
      p.fail("Cannot redefine \"" & path[i] & "\"")
    else:
      t = n
  if t.fields.hasKey(path[^1]):
    p.fail("Cannot overwrite a value")
  t.fields[path[^1]] = value

proc parseValue(p: var Parser): TomlValue

proc parseArray(p: var Parser): TomlValue =
  inc p.pos  # [
  result = TomlValue(kind: tkArray, frozen: true)
  while true:
    p.skipSpaceAndComments()
    if p.peek == ']':
      inc p.pos
      return
    result.items.add p.parseValue()
    p.skipSpaceAndComments()
    case p.peek
    of ',': inc p.pos
    of ']':
      inc p.pos
      return
    else: p.fail("Unclosed array")

proc parseInlineTable(p: var Parser): TomlValue =
  inc p.pos  # {
  result = newTable()
  result.frozen = true
  result.declared = true
  p.skipBlanks()
  if p.peek == '}':
    inc p.pos
    return
  while true:
    p.skipBlanks()
    let path = p.parseKeyPath()
    p.skipBlanks()
    if p.peek != '=': p.fail("Expected '=' after a key")
    inc p.pos
    p.skipBlanks()
    let value = p.parseValue()
    p.setPath(result, path, value)
    p.skipBlanks()
    case p.peek
    of ',': inc p.pos
    of '}':
      inc p.pos
      return
    else: p.fail("Unclosed inline table")

proc parseValue(p: var Parser): TomlValue =
  if p.atEnd: p.fail("Expected a value")
  inc p.depth
  if p.depth > MaxDepth: p.fail("Too deeply nested")
  case p.peek
  of '"', '\'': result = TomlValue(kind: tkString, str: p.parseString())
  of '[': result = p.parseArray()
  of '{': result = p.parseInlineTable()
  else: result = p.parseScalar()
  dec p.depth

proc parseKeyValue(p: var Parser, table: TomlValue) =
  let path = p.parseKeyPath()
  if p.peek != '=': p.fail("Expected '=' after a key")
  inc p.pos
  p.skipBlanks()
  let value = p.parseValue()
  p.setPath(table, path, value)

# ------------------------------------------------------------- headers

proc openTable(p: Parser, root: TomlValue, path: seq[string], isArray: bool): TomlValue =
  ## Finds or creates the table a [header] or [[header]] names.
  var t = root
  for i in 0 ..< path.high:
    let n = t.fields.getOrDefault(path[i])
    if n == nil:
      let created = newTable()
      t.fields[path[i]] = created
      t = created
    elif n.kind == tkTable and not n.frozen and not n.dotted:
      t = n
    elif n.kind == tkArray and n.aot:
      t = n.items[^1]
    else:
      p.fail("Cannot declare \"" & path[i] & "\" as a table")
  let last = path[^1]
  let n = t.fields.getOrDefault(last)
  if isArray:
    if n == nil:
      let fresh = newTable()
      fresh.declared = true
      t.fields[last] = TomlValue(kind: tkArray, aot: true, items: @[fresh])
      return fresh
    if n.kind == tkArray and n.aot:
      let fresh = newTable()
      fresh.declared = true
      n.items.add fresh
      return fresh
    p.fail("Cannot append to \"" & last & "\"")
  if n == nil:
    result = newTable()
    result.declared = true
    t.fields[last] = result
  elif n.kind == tkTable and not n.declared and not n.dotted and not n.frozen:
    n.declared = true
    result = n
  else:
    p.fail("Cannot declare \"" & last & "\" twice")

proc parseHeader(p: var Parser, root: TomlValue): TomlValue =
  let isArray = p.peek(1) == '['
  p.pos += (if isArray: 2 else: 1)
  let path = p.parseKeyPath()
  if p.peek != ']': p.fail("Expected ']' at the end of a table declaration")
  inc p.pos
  if isArray:
    if p.peek != ']': p.fail("Expected ']]' at the end of an array declaration")
    inc p.pos
  p.openTable(root, path, isArray)

proc parseToml*(text: string): TomlValue =
  ## Parses a whole document into a table. Raises `TomlError` with the problem
  ## and its position.
  var p = Parser(text: text)
  let root = newTable()
  root.declared = true
  var current = root
  while true:
    p.skipBlanks()
    if p.peek == '#': p.skipComment()
    if p.atEnd: break
    if p.peek == '\n':
      inc p.pos
      continue
    if p.peek == '\r' and p.peek(1) == '\n':
      p.pos += 2
      continue
    if p.peek == '[':
      current = p.parseHeader(root)
    else:
      p.parseKeyValue(current)
    p.skipBlanks()
    if p.peek == '#': p.skipComment()
    if not p.atEnd and p.peek != '\n' and not (p.peek == '\r' and p.peek(1) == '\n'):
      p.fail("Invalid statement")
  root
