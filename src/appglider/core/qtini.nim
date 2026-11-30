## Reader and writer for Qt's QSettings IniFormat, so the Nim app and the
## Python app can share ~/.config/AppGlider/AppGlider.conf.
##
## The file is kept as its original lines. Reading never changes anything, and
## writing a key rewrites only that key's line, so values this code does not
## understand (`@ByteArray(...)`, `@Variant(...)`, lists, odd escapes) come
## back byte for byte. New keys are placed in sorted order, like Qt does.
##
## Rules, checked against files written by PySide6 (Qt 6):
## - A key `a/b` lives in section `[a]` as `b`; deeper keys use `\` inside the
##   key (`a/b/c` is `b\c` in `[a]`). A key without a group is in `[General]`,
##   while a group literally named General is written `[%General]`.
## - Names escape everything except letters, digits and `_-.` as `%XX`
##   (up to U+00FF) or `%UXXXX` (UTF-16 units), uppercase hex.
## - Values escape `\\ \" \a \b \f \n \r \t \v` and other control characters as
##   `\x<hex>` (a hex digit right after one is escaped too). Values with `,`
##   `;` `=` or a leading or trailing space are double-quoted. A leading `@`
##   is doubled. A value with a NUL becomes `@String(...)`.

import std/[os, strutils, unicode]
import storage

type
  LineKind = enum lkOther, lkSection, lkKey

  Line = object
    kind: LineKind
    raw: string      ## the line as it is in the file, without the newline
    group: string    ## section name; "" is the General section
    name: string     ## key inside the group, "/" between nested parts
    rawKey: string   ## the key text as written
    rawVal: string   ## the value text as written

  QtIni* = object
    lines: seq[Line]
    finalNewline: bool

  ValueKind* = enum
    vkMissing, vkString, vkList, vkOpaque

const
  generalName = "General"
  keySafe = {'a'..'z', 'A'..'Z', '0'..'9', '_', '-', '.'}

proc trimmed(s: string): string =
  ## Strips ASCII whitespace only (not the Unicode spaces `unicode` would).
  strutils.strip(s)

# ---------------------------------------------------------------- names

proc hexUpper(n, width: int): string =
  const digits = "0123456789ABCDEF"
  result = newString(width)
  var v = n
  for i in countdown(width - 1, 0):
    result[i] = digits[v and 15]
    v = v shr 4

proc hexMin(n: int): string =
  ## Lowercase hex without leading zeros.
  const digits = "0123456789abcdef"
  if n == 0: return "0"
  var v = n
  while v > 0:
    result.insert($digits[v and 15])
    v = v shr 4

proc escapeName(s: string): string =
  ## Qt's escaping of a section or key name; "/" becomes "\".
  for r in s.runes:
    let c = int(r)
    if c == int('/'):
      result.add '\\'
    elif c < 128 and chr(c) in keySafe:
      result.add chr(c)
    elif c <= 0xFF:
      result.add "%" & hexUpper(c, 2)
    elif c <= 0xFFFF:
      result.add "%U" & hexUpper(c, 4)
    else:
      let v = c - 0x10000
      result.add "%U" & hexUpper(0xD800 + (v shr 10), 4)
      result.add "%U" & hexUpper(0xDC00 + (v and 0x3FF), 4)

proc hexVal(c: char): int =
  case c
  of '0'..'9': ord(c) - ord('0')
  of 'a'..'f': ord(c) - ord('a') + 10
  of 'A'..'F': ord(c) - ord('A') + 10
  else: -1

proc readHex(s: string, at, count: int): int =
  ## The value of `count` hex digits at `at`, or -1.
  if at + count > s.len: return -1
  for i in at ..< at + count:
    let h = hexVal(s[i])
    if h < 0: return -1
    result = result * 16 + h

proc unescapeName(s: string): string =
  ## Undoes `escapeName`; "\" becomes "/".
  var i = 0
  var high = -1
  proc flush(res: var string, high: var int) =
    if high >= 0:
      res.add "\xEF\xBF\xBD"
      high = -1
  while i < s.len:
    let c = s[i]
    var unit = -1
    if c == '%':
      if i + 1 < s.len and s[i + 1] == 'U':
        let v = readHex(s, i + 2, 4)
        if v >= 0:
          unit = v
          i += 6
      if unit < 0:
        let v = readHex(s, i + 1, 2)
        if v >= 0:
          unit = v
          i += 3
    if unit < 0:
      flush(result, high)
      result.add (if c == '\\': '/' else: c)
      inc i
    elif unit in 0xD800 .. 0xDBFF:
      flush(result, high)
      high = unit
    elif unit in 0xDC00 .. 0xDFFF and high >= 0:
      result.add $Rune(0x10000 + ((high - 0xD800) shl 10) + (unit - 0xDC00))
      high = -1
    else:
      flush(result, high)
      result.add $Rune(unit)
  flush(result, high)

proc normKey(key: string): string =
  ## Drops empty parts, so "//a///b/" is "a/b".
  var parts: seq[string]
  for p in key.split('/'):
    if p.len > 0: parts.add p
  parts.join("/")

proc splitKey(key: string): tuple[group, name: string] =
  let k = normKey(key)
  let slash = k.find('/')
  if slash < 0: ("", k) else: (k[0 ..< slash], k[slash + 1 .. ^1])

proc sectionText(group: string): string =
  if group == "": generalName
  elif group == generalName: "%" & generalName
  else: escapeName(group)

# --------------------------------------------------------------- values

type Decoded = object
  items: seq[string]
  isList: bool

proc unescapeValue(raw: string): Decoded =
  ## Splits a value on unquoted commas and removes quotes and escapes. An
  ## unquoted `;` starts a comment.
  let s = raw.trimmed()
  var buf = ""
  var keep = 0
  var inQuotes = false
  var i = 0
  template finish() =
    buf.setLen(keep)
    result.items.add buf
    buf = ""
    keep = 0
  while i < s.len:
    let c = s[i]
    if c == '\\' and i + 1 < s.len:
      inc i
      let e = s[i]
      case e
      of 'a': buf.add '\a'
      of 'b': buf.add '\b'
      of 'f': buf.add '\f'
      of 'n': buf.add '\n'
      of 'r': buf.add '\r'
      of 't': buf.add '\t'
      of 'v': buf.add '\v'
      of 'x':
        var v = 0
        var n = 0
        while i + 1 < s.len and hexVal(s[i + 1]) >= 0:
          v = (v * 16 + hexVal(s[i + 1])) and 0x1FFFFF
          inc i
          inc n
        if n == 0: buf.add 'x' else: buf.add $Rune(v)
      of '0'..'7':
        var v = ord(e) - ord('0')
        var n = 1
        while n < 3 and i + 1 < s.len and s[i + 1] in {'0'..'7'}:
          v = v * 8 + (ord(s[i + 1]) - ord('0'))
          inc i
          inc n
        buf.add $Rune(v)
      else: buf.add e
      keep = buf.len
    elif c == '"':
      inQuotes = not inQuotes
      keep = buf.len
    elif inQuotes:
      buf.add c
      keep = buf.len
    elif c == ',':
      result.isList = true
      finish()
    elif c == ';':
      break
    elif c in {' ', '\t'}:
      if buf.len > 0: buf.add c
    else:
      buf.add c
      keep = buf.len
    inc i
  finish()

proc escapeValue(s: string): string =
  ## Qt's text for a string value.
  let hasNul = '\0' in s
  var body = ""
  if s.len > 0 and s[0] == '@' and not hasNul:
    body.add '@'
  var afterHex = false
  for c in s:
    case c
    of '\\': body.add "\\\\"; afterHex = false
    of '"': body.add "\\\""; afterHex = false
    of '\a': body.add "\\a"; afterHex = false
    of '\b': body.add "\\b"; afterHex = false
    of '\f': body.add "\\f"; afterHex = false
    of '\n': body.add "\\n"; afterHex = false
    of '\r': body.add "\\r"; afterHex = false
    of '\t': body.add "\\t"; afterHex = false
    of '\v': body.add "\\v"; afterHex = false
    of '\0': body.add "\\0"; afterHex = true
    elif ord(c) < 0x20:
      body.add "\\x" & hexMin(ord(c))
      afterHex = true
    elif afterHex and hexVal(c) >= 0:
      body.add "\\x" & hexMin(ord(c))
    else:
      body.add c
      afterHex = false
  if hasNul:
    body = "@String(" & body & ")"
  let quoted = s.len > 0 and (s[0] == ' ' or s[^1] == ' ' or
    s.find({',', ';', '='}) >= 0)
  if quoted: "\"" & body & "\"" else: body

type Classified = object
  kind: ValueKind
  text: string        ## the string, or the list joined by ","
  items: seq[string]

proc classify(raw: string): Classified =
  let d = unescapeValue(raw)
  if d.isList:
    var items: seq[string]
    for it in d.items:
      items.add (if it.startsWith("@@"): it[1 .. ^1] else: it)
    return Classified(kind: vkList, text: items.join(","), items: items)
  let s = if d.items.len > 0: d.items[0] else: ""
  if s.startsWith("@@"):
    Classified(kind: vkString, text: s[1 .. ^1], items: @[s[1 .. ^1]])
  elif s.startsWith("@") and s.endsWith(")"):
    Classified(kind: (if s == "@Invalid()": vkMissing else: vkOpaque),
               text: s, items: @[s])
  else:
    Classified(kind: vkString, text: s, items: @[s])

# -------------------------------------------------------------- parsing

proc parseLine(raw: string, group: var string): Line =
  result = Line(kind: lkOther, raw: raw)
  let t = raw.trimmed()
  if t.len == 0 or t[0] == ';':
    return
  if t[0] == '[':
    let close = t.rfind(']')
    if close > 0:
      let inner = t[1 ..< close]
      group =
        if inner == generalName: ""
        elif inner == "%" & generalName: generalName
        else: unescapeName(inner)
      result.kind = lkSection
      result.group = group
    return
  let eq = t.find('=')
  if eq <= 0:
    return
  result.kind = lkKey
  result.group = group
  result.rawKey = t[0 ..< eq].trimmed()
  result.rawVal = t[eq + 1 .. ^1].trimmed()
  result.name = normKey(unescapeName(result.rawKey))
  if result.name.len == 0:
    result.kind = lkOther

proc initQtIni*(): QtIni =
  ## An empty settings object.
  QtIni(finalNewline: true)

proc parseQtIni*(text: string): QtIni =
  ## Parses the text of an INI file.
  var parts = text.split('\n')
  if parts[^1] == "":
    parts.setLen(parts.len - 1)
    result.finalNewline = true
  var group = ""
  for p in parts:
    result.lines.add parseLine(p, group)

proc loadQtIni*(path: string): QtIni =
  ## Loads `path`; a missing file gives an empty settings object.
  if fileExists(path): parseQtIni(readFile(path))
  else: initQtIni()

proc toText*(ini: QtIni): string =
  ## The file text.
  var rows: seq[string]
  for l in ini.lines: rows.add l.raw
  result = rows.join("\n")
  if ini.lines.len > 0 and ini.finalNewline:
    result.add '\n'

proc save*(ini: QtIni, path: string) =
  ## Writes the file atomically, creating the folder if needed.
  atomicBytes(path, ini.toText)

proc settingsPath*(): string =
  ## $XDG_CONFIG_HOME (default ~/.config) / AppGlider/AppGlider.conf.
  var base = getEnv("XDG_CONFIG_HOME")
  if base.len == 0 or not base.isAbsolute:
    base = getHomeDir() / ".config"
  base / "AppGlider" / "AppGlider.conf"

# -------------------------------------------------------------- queries

proc fullPath(l: Line): string =
  if l.group.len == 0: l.name else: l.group & "/" & l.name

proc find(ini: QtIni, key: string): int =
  ## Index of the last line holding `key` (Qt keeps the last duplicate), or -1.
  let k = normKey(key)
  result = -1
  for i, l in ini.lines:
    if l.kind == lkKey and fullPath(l) == k:
      result = i

proc kind*(ini: QtIni, key: string): ValueKind =
  ## What the key holds: nothing, one string, a list or a Qt blob.
  let i = ini.find(key)
  if i < 0: vkMissing else: classify(ini.lines[i].rawVal).kind

proc contains*(ini: QtIni, key: string): bool =
  ini.kind(key) != vkMissing

proc allKeys*(ini: QtIni): seq[string] =
  ## Every key, in file order, as "group/name".
  for l in ini.lines:
    if l.kind == lkKey: result.add fullPath(l)

proc getStr*(ini: QtIni, key: string, default = ""): string =
  ## The value as text; a list is joined with ",", a blob is returned as written.
  let i = ini.find(key)
  if i < 0: return default
  let c = classify(ini.lines[i].rawVal)
  if c.kind == vkMissing: default else: c.text

proc getStrList*(ini: QtIni, key: string): seq[string] =
  ## The value as a list (one item for a plain string).
  let i = ini.find(key)
  if i < 0: return
  let c = classify(ini.lines[i].rawVal)
  if c.kind in {vkString, vkList}: c.items else: @[]

proc getBool*(ini: QtIni, key: string, default = false): bool =
  ## Like Qt: empty, "0" and "false" (any case) are false, other text is true.
  let i = ini.find(key)
  if i < 0: return default
  let c = classify(ini.lines[i].rawVal)
  if c.kind == vkMissing: return default
  not (c.text.len == 0 or c.text == "0" or c.text.toLowerAscii == "false")

proc getInt*(ini: QtIni, key: string, default = 0): int =
  ## The value as an integer; `default` when missing or not a number.
  let i = ini.find(key)
  if i < 0: return default
  let c = classify(ini.lines[i].rawVal)
  if c.kind == vkMissing: return default
  try:
    parseInt(c.text.trimmed())
  except ValueError:
    default

# ------------------------------------------------------------- changing

proc newKeyLine(group, name, value: string): Line =
  var parts: seq[string]
  for p in name.split('/'): parts.add escapeName(p)
  let rawKey = parts.join("\\")
  let rawVal = escapeValue(value)
  Line(kind: lkKey, raw: rawKey & "=" & rawVal, group: group, name: name,
       rawKey: rawKey, rawVal: rawVal)

proc insertKey(ini: var QtIni, group, name, value: string) =
  let line = newKeyLine(group, name, value)
  var firstKey = -1   # first key line of the group
  var lastKey = -1
  var before = -1     # first key line of the group sorting after `name`
  var header = -1     # last section line of the group
  for i, l in ini.lines:
    if l.group != group: continue
    if l.kind == lkKey:
      if firstKey < 0: firstKey = i
      lastKey = i
      if before < 0 and l.name > name: before = i
    elif l.kind == lkSection:
      header = i
  if before >= 0:
    ini.lines.insert(line, before)
  elif lastKey >= 0:
    ini.lines.insert(line, lastKey + 1)
  elif header >= 0:
    ini.lines.insert(line, header + 1)
  else:
    let head = Line(kind: lkSection, raw: "[" & sectionText(group) & "]",
                    group: group)
    let blank = Line(kind: lkOther, raw: "")
    var at = ini.lines.len
    if group.len == 0:
      at = 0
    else:
      for i, l in ini.lines:
        if l.kind == lkSection and l.group.len > 0 and
            l.group & "/" > group & "/":
          at = i
          break
    if at < ini.lines.len:
      ini.lines.insert(blank, at)
      ini.lines.insert(line, at)
      ini.lines.insert(head, at)
    else:
      if ini.lines.len > 0 and ini.lines[^1].raw.trimmed().len > 0:
        ini.lines.add blank
      ini.lines.add head
      ini.lines.add line
      if ini.lines.len == 2: ini.finalNewline = true

proc setStr*(ini: var QtIni, key, value: string) =
  ## Sets a string. An existing line that already holds the same string is left
  ## exactly as it is.
  let (group, name) = splitKey(key)
  if name.len == 0: return
  let i = ini.find(key)
  if i >= 0:
    let c = classify(ini.lines[i].rawVal)
    if c.kind == vkString and c.text == value: return
    let rawVal = escapeValue(value)
    ini.lines[i].rawVal = rawVal
    ini.lines[i].raw = ini.lines[i].rawKey & "=" & rawVal
  else:
    ini.insertKey(group, name, value)

proc setBool*(ini: var QtIni, key: string, value: bool) =
  ini.setStr(key, if value: "true" else: "false")

proc setInt*(ini: var QtIni, key: string, value: int) =
  ini.setStr(key, $value)

proc dropEmptySection(ini: var QtIni, group: string) =
  ## Removes the section of `group` when nothing but blank lines is left in it.
  var i = 0
  while i < ini.lines.len:
    if ini.lines[i].kind == lkSection and ini.lines[i].group == group:
      var j = i + 1
      var blank = true
      while j < ini.lines.len and ini.lines[j].kind != lkSection:
        if ini.lines[j].raw.trimmed().len > 0: blank = false
        inc j
      if blank:
        for _ in i ..< j: ini.lines.delete(i)
        if i >= ini.lines.len:  # it was the last section: drop its separator
          while i > 0 and ini.lines[i - 1].raw.trimmed().len == 0:
            dec i
            ini.lines.delete(i)
        continue
    inc i

proc remove*(ini: var QtIni, key: string) =
  ## Removes the key and everything below it (`remove("a")` drops "a/b").
  ## A section left with no keys is dropped too.
  let k = normKey(key)
  if k.len == 0: return
  var kept: seq[Line]
  var touched: seq[string]
  for l in ini.lines:
    if l.kind == lkKey and (fullPath(l) == k or fullPath(l).startsWith(k & "/")):
      if l.group notin touched: touched.add l.group
    else:
      kept.add l
  ini.lines = kept
  for g in touched:
    var left = false
    for l in ini.lines:
      if l.kind == lkKey and l.group == g: left = true
    if not left: ini.dropEmptySection(g)
