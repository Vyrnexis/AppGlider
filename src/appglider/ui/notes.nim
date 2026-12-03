## Release notes: untrusted GitHub Markdown sanitized and converted into a
## `nimvcl` `RichDocument` for `RichView`.
##
## Ported from AppGlider's `ui/notes.py`: raw HTML is stripped (preserving
## inline and fenced code verbatim), only `http://` and `https://` links with
## a non-empty host are kept as clickable runs, control characters are removed,
## input length is bounded, and collapsed previews cap output to 5 lines.

import std/[sets, strutils, unicode]
import nimvcl/controls/richview

export richview.RichDocument, richview.RichBlock, richview.RichRun,
       richview.RichBlockKind, richview.RichRunStyle

const
  NotesPreviewLines* = 5
  MaxNotesLength* = 20_000

  # HTML tags GitHub or untrusted release notes may contain. Known tags are
  # stripped (with block tags producing paragraph breaks, `<summary>` becoming
  # bold, and `<br>` becoming a line break), while unknown angle-bracket forms
  # such as `<repo>` in a path are preserved as literal text.
  HtmlTags = toHashSet([
    "a", "abbr", "address", "article", "aside", "b", "base", "bdi", "bdo",
    "big", "blockquote", "br", "button", "caption", "center", "cite", "code",
    "col", "colgroup", "dd", "del", "details", "dfn", "div", "dl", "dt", "em",
    "embed", "figcaption", "figure", "font", "footer", "form", "h1", "h2",
    "h3", "h4", "h5", "h6", "header", "hr", "i", "iframe", "img", "input",
    "ins", "kbd", "li", "link", "main", "mark", "math", "meta", "nav",
    "noscript", "object", "ol", "p", "picture", "pre", "q", "rp", "rt", "ruby",
    "s", "samp", "script", "section", "select", "small", "source", "span",
    "strike", "strong", "style", "sub", "summary", "sup", "svg", "table",
    "tbody", "td", "template", "textarea", "tfoot", "th", "thead", "time",
    "tr", "tt", "u", "ul", "var", "video", "wbr",
  ])

  BlockTags = toHashSet([
    "address", "article", "aside", "blockquote", "center", "details", "div",
    "dl", "figure", "footer", "form", "h1", "h2", "h3", "h4", "h5", "h6",
    "header", "hr", "iframe", "main", "nav", "ol", "p", "picture", "pre",
    "section", "table", "ul",
  ])

  EscapablePunct = {
    '\\', '`', '*', '_', '{', '}', '[', ']', '(', ')', '#', '+', '-', '.',
    '!', '~', '<', '>', '|',
  }

# ------------------------------------------------------------------ URL safety

proc startsWithAsciiIgnoreCase(s: string, start, stop: int, prefix: string): bool =
  if stop - start < prefix.len:
    return false
  for k in 0 ..< prefix.len:
    if toLowerAscii(s[start + k]) != prefix[k]:
      return false
  true

proc hasHttpPrefix(s: string, start, stop: int): bool =
  startsWithAsciiIgnoreCase(s, start, stop, "https://") or
    startsWithAsciiIgnoreCase(s, start, stop, "http://")

proc isSafeWebUrlTrimmed(s: string, a, b: int): bool =
  ## Checks `http://` / `https://` URLs with a non-empty host on an already
  ## trimmed, control-char-free slice `s[a ..< b]`.
  var restStart = 0
  if startsWithAsciiIgnoreCase(s, a, b, "https://"):
    restStart = a + 8
  elif startsWithAsciiIgnoreCase(s, a, b, "http://"):
    restStart = a + 7
  else:
    return false
  if restStart >= b:
    return false

  var authEnd = b
  for k in restStart ..< b:
    if s[k] in {'/', '?', '#'}:
      authEnd = k
      break
  if authEnd <= restStart:
    return false

  # Strip optional userinfo (`user:pass@host`)
  var hostStart = restStart
  for k in countdown(authEnd - 1, restStart):
    if s[k] == '@':
      hostStart = k + 1
      break
  if hostStart >= authEnd:
    return false

  # IPv6 literal `[::1]` or `[::1]:8080`
  if s[hostStart] == '[':
    for k in hostStart + 1 ..< authEnd:
      if s[k] == ']':
        return k - hostStart > 1
    return false

  # Strip optional `:port`
  for k in hostStart ..< authEnd:
    if s[k] == ':':
      return k > hostStart
  true

proc isSafeWebUrl*(url: string): bool =
  ## Returns true only for `http://` and `https://` URLs with a non-empty host
  ## and no whitespace or control characters.
  var a = 0
  while a < url.len and url[a] in Whitespace:
    inc a
  var b = url.len
  while b > a and url[b - 1] in Whitespace:
    dec b
  if a >= b:
    return false
  for k in a ..< b:
    if ord(url[k]) <= 0x20 or ord(url[k]) == 0x7F:
      return false
  isSafeWebUrlTrimmed(url, a, b)

# --------------------------------------------------------------- normalization

proc capAndClean(raw: string): tuple[text: string, capped: bool] =
  ## Normalizes line endings, strips control characters (keeping `\n` and `\t`),
  ## and caps the input to `MaxNotesLength` Unicode code points.
  result.text = newStringOfCap(min(raw.len, MaxNotesLength))
  var runes = 0
  var i = 0
  while i < raw.len:
    if runes >= MaxNotesLength:
      result.capped = true
      break
    let c = raw[i]
    if c == '\r':
      if i + 1 < raw.len and raw[i + 1] == '\n':
        inc i
      result.text.add '\n'
      inc i
      inc runes
    elif c == '\n' or c == '\t':
      result.text.add c
      inc i
      inc runes
    elif ord(c) < 0x20 or ord(c) == 0x7F:
      inc i
    elif ord(c) < 0x80:
      result.text.add c
      inc i
      inc runes
    else:
      let rLen = runeLenAt(raw, i)
      if rLen <= 0 or i + rLen > raw.len:
        inc i
        continue
      let r = runeAt(raw, i)
      let cp = int32(r)
      # Skip Unicode C1 control characters (U+0080..U+009F).
      if cp >= 0x80 and cp <= 0x9F:
        i += rLen
        continue
      result.text.add raw[i ..< i + rLen]
      i += rLen
      inc runes

# ----------------------------------------------------------- HTML sanitization

proc matchFenceOpen(s: string, lineStart: int): tuple[ok: bool, ch: char, count: int, lineEnd: int] =
  var i = lineStart
  var spaces = 0
  while i < s.len and s[i] == ' ' and spaces < 3:
    inc i
    inc spaces
  if i >= s.len or s[i] notin {'`', '~'}:
    return (false, '\0', 0, lineStart)
  let fenceChar = s[i]
  var count = 0
  while i < s.len and s[i] == fenceChar:
    inc i
    inc count
  if count < 3:
    return (false, '\0', 0, lineStart)
  var nl = s.find('\n', i)
  if nl < 0:
    nl = s.len
  # Info string for backtick fences cannot contain backticks (CommonMark).
  if fenceChar == '`':
    for k in i ..< nl:
      if s[k] == '`':
        return (false, '\0', 0, lineStart)
  (true, fenceChar, count, nl)

proc isFenceClose(s: string, lineStart: int, fenceChar: char, minCount: int): tuple[ok: bool, nextPos: int] =
  var i = lineStart
  var spaces = 0
  while i < s.len and s[i] == ' ' and spaces < 3:
    inc i
    inc spaces
  var count = 0
  while i < s.len and s[i] == fenceChar:
    inc i
    inc count
  if count < minCount:
    return (false, lineStart)
  while i < s.len and s[i] in {' ', '\t'}:
    inc i
  if i == s.len:
    return (true, i)
  if s[i] == '\n':
    return (true, i + 1)
  (false, lineStart)

proc findInlineCodeEnd(s: string, startAfterTicks: int, tickCount: int): int =
  ## Finds the closing run of exactly `tickCount` backticks without crossing a
  ## blank line (`\n[ \t]*\n`). Returns the index right after the closing ticks,
  ## or -1 if no match exists.
  var i = startAfterTicks
  while i < s.len:
    if s[i] == '\n':
      var j = i + 1
      while j < s.len and s[j] in {' ', '\t'}:
        inc j
      if j < s.len and s[j] == '\n':
        return -1
      inc i
    elif s[i] == '`':
      var count = 0
      let runStart = i
      while i < s.len and s[i] == '`':
        inc i
        inc count
      if count == tickCount and runStart > startAfterTicks:
        return i
    else:
      inc i
  -1

proc parseHtmlTag(s: string, start: int): tuple[ok: bool, endPos: int, closing: bool, name: string] =
  ## Parses `<[/]tagName[ attrs][/]>` starting at `start` (where `s[start] == '<'`).
  var i = start + 1
  if i >= s.len:
    return (false, start, false, "")
  var closing = false
  if s[i] == '/':
    closing = true
    inc i
  if i >= s.len or s[i] notin {'A'..'Z', 'a'..'z'}:
    return (false, start, false, "")
  let nameStart = i
  while i < s.len and s[i] in {'A'..'Z', 'a'..'z', '0'..'9', '-'}:
    inc i
  let name = s[nameStart ..< i].toLowerAscii
  if i >= s.len:
    return (false, start, false, "")
  if s[i] == '>':
    return (true, i + 1, closing, name)
  if s[i] == '/' and i + 1 < s.len and s[i + 1] == '>':
    return (true, i + 2, closing, name)
  if s[i] notin {' ', '\t', '\n'}:
    return (false, start, false, "")
  # Scan attributes until `>` (abort if `<` appears inside).
  while i < s.len and s[i] notin {'<', '>'}:
    inc i
  if i < s.len and s[i] == '>':
    return (true, i + 1, closing, name)
  (false, start, false, "")

proc readableNotes*(text: string): string =
  ## Strips known HTML tags and comments from release notes while preserving
  ## fenced code blocks, inline code spans, and unknown `<placeholder>` text.
  result = newStringOfCap(text.len)
  var i = 0
  var atLineStart = true
  while i < text.len:
    if atLineStart:
      let fence = matchFenceOpen(text, i)
      if fence.ok:
        # Copy the entire fenced block verbatim.
        var pos = if fence.lineEnd < text.len: fence.lineEnd + 1 else: text.len
        while pos < text.len:
          let closeMatch = isFenceClose(text, pos, fence.ch, fence.count)
          if closeMatch.ok:
            pos = closeMatch.nextPos
            break
          let nl = text.find('\n', pos)
          if nl < 0:
            pos = text.len
          else:
            pos = nl + 1
        result.add text[i ..< pos]
        i = pos
        atLineStart = true
        continue

    let c = text[i]
    if c == '`':
      let tickStart = i
      while i < text.len and text[i] == '`':
        inc i
      let tickCount = i - tickStart
      let closePos = findInlineCodeEnd(text, i, tickCount)
      if closePos > 0:
        result.add text[tickStart ..< closePos]
        atLineStart = text[closePos - 1] == '\n'
        i = closePos
      else:
        result.add text[tickStart ..< i]
        atLineStart = false
    elif c == '<':
      if text.continuesWith("<!--", i):
        let commentEnd = text.find("-->", i + 4)
        if commentEnd >= 0:
          i = commentEnd + 3
          continue
      let tag = parseHtmlTag(text, i)
      if tag.ok and tag.name in HtmlTags:
        if tag.name == "summary":
          if tag.closing:
            result.add "**\n\n"
            atLineStart = true
          else:
            result.add "\n\n**"
            atLineStart = false
        elif tag.name == "br":
          result.add "  \n"
          atLineStart = true
        elif tag.name in BlockTags:
          result.add "\n\n"
          atLineStart = true
        i = tag.endPos
      else:
        result.add c
        inc i
        atLineStart = false
    else:
      result.add c
      atLineStart = (c == '\n')
      inc i

# ------------------------------------------------------------- inline parsing

const MaxInlineDepth = 16
  ## How far emphasis and links nest; past it their delimiters are plain text.

type
  Delim = enum
    dlBoldItalic, dlBold, dlBoldUnder, dlItalic, dlItalicUnder

  InlineMemo = object
    ## What failed or nested searches already learned about one string, so that
    ## unmatched delimiters are not scanned to the end over and over.
    dead: array[Delim, seq[bool]]  ## scan positions that lead to no closer
    brackets, parens: seq[int]     ## per opener: its closer, -1 none, 0 unknown
    nextGt, gtTrimEnd, nextUrlStop: int  ## forward caches for `<...>` autolinks

proc appendRun(runs: var seq[RichRun], text: string, styles: set[RichRunStyle], href: string) =
  if text.len == 0:
    return
  if runs.len > 0 and runs[^1].styles == styles and runs[^1].href == href:
    runs[^1].text.add text
  else:
    runs.add RichRun(text: text, styles: styles, href: href)

proc isWordChar(c: char): bool =
  c in {'A'..'Z', 'a'..'z', '0'..'9'}

proc findClosingDelim(s: string, start: int, delim: string, dead: var seq[bool],
                      checkBoundary = false): int =
  ## Finds the closing delimiter `delim` starting at `start`, skipping inline
  ## code spans and escaped characters. Returns index of closing delimiter or -1.
  let dLen = delim.len
  if start >= s.len or s[start] in {' ', '\t', '\n'}:
    return -1
  var i = start
  var visited: seq[int]
  while i <= s.len - dLen:
    # An earlier search went on from here and found nothing, so this one would too.
    if i < dead.len and dead[i]:
      break
    visited.add i
    if s[i] == '\\' and i + 1 < s.len:
      i += 2
      continue
    if s[i] == '`':
      var ticks = 0
      while i < s.len and s[i] == '`':
        inc i
        inc ticks
      let closeCode = findInlineCodeEnd(s, i, ticks)
      if closeCode > 0:
        i = closeCode
      continue
    if s.continuesWith(delim, i):
      # Do not match a single `*` or `_` inside a double delimiter run.
      if dLen == 1 and i + 1 < s.len and s[i + 1] == delim[0]:
        i += 2
        continue
      if i > start and s[i - 1] notin {' ', '\t', '\n'}:
        if not checkBoundary or i + dLen >= s.len or not isWordChar(s[i + dLen]):
          return i
    inc i
  if dead.len == 0:
    dead = newSeq[bool](s.len)
  # `start` itself is left out: only there is a closer refused for its position.
  for p in visited:
    if p > start:
      dead[p] = true
  -1

proc matchingClose(s: string, opener: int, closeCh: char, skipCode: bool,
                   memo: var seq[int]): int =
  ## The `closeCh` that balances the bracket at `opener`, or -1. Openers nested
  ## inside are settled by the same pass.
  if memo.len == 0:
    memo = newSeq[int](s.len)
  if memo[opener] != 0:
    return memo[opener]
  let openCh = s[opener]
  var pending = @[opener]
  var i = opener + 1
  while i < s.len and pending.len > 0:
    if s[i] == '\\' and i + 1 < s.len:
      i += 2
      continue
    if skipCode and s[i] == '`':
      var ticks = 0
      while i < s.len and s[i] == '`':
        inc i
        inc ticks
      let closeCode = findInlineCodeEnd(s, i, ticks)
      if closeCode > 0:
        i = closeCode
      continue
    if s[i] == openCh:
      pending.add i
    elif s[i] == closeCh:
      memo[pending.pop()] = i
    inc i
  for unclosed in pending:
    memo[unclosed] = -1
  memo[opener]

proc parseBracketed(s: string, openBracket: int, memo: var InlineMemo): tuple[ok: bool, label: string, url: string, nextPos: int] =
  ## Parses `[label](url)` starting at `openBracket` (where `s[openBracket] == '['`).
  let i = matchingClose(s, openBracket, ']', true, memo.brackets)
  if i < 0:
    return (false, "", "", openBracket)
  let openParen = i + 1
  if openParen >= s.len or s[openParen] != '(':
    return (false, "", "", openBracket)
  let j = matchingClose(s, openParen, ')', false, memo.parens)
  if j < 0:
    return (false, "", "", openBracket)
  var rawStart = openParen + 1
  while rawStart < j and s[rawStart] in {' ', '\t'}:
    inc rawStart

  var rawTarget = s[rawStart ..< j].strip()
  # Strip optional link title after whitespace (e.g. `https://x.org "Title"`).
  if rawTarget.len > 0 and rawTarget[0] == '<':
    let gt = rawTarget.find('>')
    if gt > 0:
      rawTarget = rawTarget[1 ..< gt].strip()
  else:
    for k in 0 ..< rawTarget.len:
      if rawTarget[k] in {' ', '\t', '\n'}:
        rawTarget = rawTarget[0 ..< k]
        break

  (true, s[openBracket + 1 ..< i], rawTarget, j + 1)

proc findNextGt(s: string, after: int, nextGt, gtTrimEnd: var int): int =
  if nextGt == -1:
    return -1
  if after > nextGt:
    nextGt = s.find('>', after)
    gtTrimEnd = -1
  nextGt

proc getGtTrimEnd(s: string, gt: int, gtTrimEnd: var int): int =
  if gtTrimEnd < 0:
    var b = gt
    while b > 0 and s[b - 1] in Whitespace:
      dec b
    gtTrimEnd = b
  gtTrimEnd

proc findNextUrlStop(s: string, fromPos: int, nextStop: var int): int =
  if nextStop == -1:
    return -1
  if fromPos > nextStop:
    nextStop = -1
    for k in fromPos ..< s.len:
      if ord(s[k]) <= 0x20 or ord(s[k]) == 0x7F:
        nextStop = k
        break
  nextStop

proc parseInline(s: string, styles: set[RichRunStyle], href: string, runs: var seq[RichRun],
                 depth = 0) =
  var i = 0
  var buf = ""
  var memo: InlineMemo
  let mayNest = depth < MaxInlineDepth

  template flushBuf() =
    if buf.len > 0:
      appendRun(runs, buf, styles, href)
      buf.setLen 0

  while i < s.len:
    let c = s[i]

    # Backslash escape
    if c == '\\' and i + 1 < s.len and s[i + 1] in EscapablePunct:
      buf.add s[i + 1]
      i += 2
      continue

    # Inline code span
    if c == '`':
      let tickStart = i
      while i < s.len and s[i] == '`':
        inc i
      let tickCount = i - tickStart
      let closePos = findInlineCodeEnd(s, i, tickCount)
      if closePos > 0:
        flushBuf()
        var codeText = s[i ..< closePos - tickCount]
        if codeText.len >= 2 and codeText[0] == ' ' and codeText[^1] == ' ' and
            codeText.strip(chars = {' '}).len > 0:
          codeText = codeText[1 .. ^2]
        appendRun(runs, codeText, styles + {rsCode}, href)
        i = closePos
        continue
      else:
        buf.add s[tickStart ..< i]
        continue

    # Markdown image `![alt](url)`: strip completely so no resource is fetched
    # and the inner `[alt](url)` is never turned into a link.
    if c == '!' and i + 1 < s.len and s[i + 1] == '[':
      let img = parseBracketed(s, i + 1, memo)
      if img.ok:
        i = img.nextPos
        continue

    # Markdown link `[label](url)`
    if c == '[' and mayNest:
      let link = parseBracketed(s, i, memo)
      if link.ok:
        flushBuf()
        if isSafeWebUrl(link.url):
          let labelText = if link.label.len > 0: link.label else: link.url
          parseInline(labelText, styles + {rsLink}, link.url, runs, depth + 1)
        else:
          # Unsafe URL: drop href and render link text as plain/formatted text.
          parseInline(link.label, styles, href, runs, depth + 1)
        i = link.nextPos
        continue

    # Autolink `<https://...>` or `<http://...>`
    if c == '<':
      let gt = findNextGt(s, i + 1, memo.nextGt, memo.gtTrimEnd)
      if gt > i + 1:
        var a = i + 1
        while a < gt and s[a] in Whitespace:
          inc a
        if hasHttpPrefix(s, a, gt):
          let b = getGtTrimEnd(s, gt, memo.gtTrimEnd)
          if a < b:
            let stop = findNextUrlStop(s, a, memo.nextUrlStop)
            if (stop < 0 or stop >= b) and isSafeWebUrlTrimmed(s, a, b):
              let inner = s[i + 1 ..< gt]
              flushBuf()
              appendRun(runs, inner, styles + {rsLink}, inner)
              i = gt + 1
              continue

    # Bold + Italic `***...***`
    if mayNest and c == '*' and i + 2 < s.len and s[i + 1] == '*' and s[i + 2] == '*':
      let closePos = findClosingDelim(s, i + 3, "***", memo.dead[dlBoldItalic])
      if closePos > i + 3:
        flushBuf()
        parseInline(s[i + 3 ..< closePos], styles + {rsBold, rsItalic}, href, runs, depth + 1)
        i = closePos + 3
        continue

    # Bold `**...**`
    if mayNest and c == '*' and i + 1 < s.len and s[i + 1] == '*':
      let closePos = findClosingDelim(s, i + 2, "**", memo.dead[dlBold])
      if closePos > i + 2:
        flushBuf()
        parseInline(s[i + 2 ..< closePos], styles + {rsBold}, href, runs, depth + 1)
        i = closePos + 2
        continue

    # Bold `__...__` (word-boundary guarded)
    if mayNest and c == '_' and i + 1 < s.len and s[i + 1] == '_' and
        (i == 0 or not isWordChar(s[i - 1])):
      let closePos = findClosingDelim(s, i + 2, "__", memo.dead[dlBoldUnder], checkBoundary = true)
      if closePos > i + 2:
        flushBuf()
        parseInline(s[i + 2 ..< closePos], styles + {rsBold}, href, runs, depth + 1)
        i = closePos + 2
        continue

    # Italic `*...*`
    if mayNest and c == '*' and (i + 1 >= s.len or s[i + 1] != '*'):
      let closePos = findClosingDelim(s, i + 1, "*", memo.dead[dlItalic])
      if closePos > i + 1:
        flushBuf()
        parseInline(s[i + 1 ..< closePos], styles + {rsItalic}, href, runs, depth + 1)
        i = closePos + 1
        continue

    # Italic `_..._` (word-boundary guarded)
    if mayNest and c == '_' and (i + 1 >= s.len or s[i + 1] != '_') and
        (i == 0 or not isWordChar(s[i - 1])):
      let closePos = findClosingDelim(s, i + 1, "_", memo.dead[dlItalicUnder], checkBoundary = true)
      if closePos > i + 1:
        flushBuf()
        parseInline(s[i + 1 ..< closePos], styles + {rsItalic}, href, runs, depth + 1)
        i = closePos + 1
        continue

    buf.add c
    inc i

  flushBuf()

proc parseInlineRuns(text: string): seq[RichRun] =
  parseInline(text, {}, "", result)

# -------------------------------------------------------------- block parsing

proc parseAtxHeading(line: string): tuple[ok: bool, level: int, text: string] =
  var i = 0
  var spaces = 0
  while i < line.len and line[i] == ' ' and spaces < 3:
    inc i
    inc spaces
  var hashes = 0
  while i < line.len and line[i] == '#' and hashes < 6:
    inc i
    inc hashes
  if hashes == 0:
    return (false, 0, "")
  if i < line.len and line[i] notin {' ', '\t'}:
    return (false, 0, "")
  var content = line[i .. ^1].strip()
  # Strip optional closing `#` sequence preceded by whitespace.
  var endIdx = content.len
  while endIdx > 0 and content[endIdx - 1] == '#':
    dec endIdx
  if endIdx == 0:
    content = ""
  elif endIdx < content.len and content[endIdx - 1] in {' ', '\t'}:
    content = content[0 ..< endIdx].strip()
  (true, hashes, content)

proc isThematicBreak(line: string): bool =
  let trimmed = line.strip()
  if trimmed.len < 3:
    return false
  let ch = trimmed[0]
  if ch notin {'-', '*', '_'}:
    return false
  var count = 0
  for c in trimmed:
    if c == ch:
      inc count
    elif c notin {' ', '\t'}:
      return false
  count >= 3

proc parseListItem(line: string): tuple[ok: bool, text: string] =
  var i = 0
  while i < line.len and line[i] in {' ', '\t'}:
    inc i
  if i >= line.len:
    return (false, "")
  # Unordered: `- `, `* `, `+ `
  if line[i] in {'-', '*', '+'}:
    if i + 1 < line.len and line[i + 1] in {' ', '\t'}:
      return (true, line[i + 2 .. ^1].strip(trailing = false))
    return (false, "")
  # Ordered: `1. ` or `1) `
  if line[i] in {'0'..'9'}:
    var j = i
    while j < line.len and line[j] in {'0'..'9'} and j - i < 9:
      inc j
    if j < line.len and line[j] in {'.', ')'} and
        j + 1 < line.len and line[j + 1] in {' ', '\t'}:
      return (true, line[j + 2 .. ^1].strip(trailing = false))
  (false, "")

proc stripBlockquotePrefix(line: string): string =
  var i = 0
  var spaces = 0
  while i < line.len and line[i] == ' ' and spaces < 3:
    inc i
    inc spaces
  if i < line.len and line[i] == '>':
    inc i
    if i < line.len and line[i] == ' ':
      inc i
    return line[i .. ^1]
  line

proc lineHasHardBreak(line: string): bool =
  line.len >= 2 and line[^1] == ' ' and line[^2] == ' '

proc parseBlocks(text: string): seq[RichBlock] =
  let lines = text.split('\n')
  var i = 0
  var paraLines: seq[string] = @[]

  template flushParagraph() =
    if paraLines.len > 0:
      var joined = ""
      for idx, ln in paraLines:
        let trimmed = ln.strip()
        if trimmed.len == 0:
          continue
        if joined.len > 0:
          if lineHasHardBreak(paraLines[idx - 1]):
            joined.add '\n'
          else:
            joined.add ' '
        joined.add trimmed
      paraLines.setLen 0
      if joined.len > 0:
        let runs = parseInlineRuns(joined)
        if runs.len > 0:
          result.add RichBlock(kind: rbParagraph, runs: runs)

  while i < lines.len:
    let rawLine = lines[i]
    let line = stripBlockquotePrefix(rawLine)

    # Blank line
    if line.strip().len == 0:
      flushParagraph()
      inc i
      continue

    # Fenced code block
    let fence = matchFenceOpen(line, 0)
    if fence.ok:
      flushParagraph()
      inc i
      var codeLines: seq[string] = @[]
      while i < lines.len:
        let cur = stripBlockquotePrefix(lines[i])
        let closed = isFenceClose(cur, 0, fence.ch, fence.count)
        if closed.ok:
          inc i
          break
        codeLines.add cur
        inc i
      result.add RichBlock(kind: rbCodeBlock, code: codeLines.join("\n"))
      continue

    # ATX heading
    let heading = parseAtxHeading(line)
    if heading.ok:
      flushParagraph()
      if heading.text.len > 0:
        let runs = parseInlineRuns(heading.text)
        if runs.len > 0:
          result.add RichBlock(kind: rbHeading, level: heading.level, runs: runs)
      inc i
      continue

    # Thematic break (`---`, `***`, `___`)
    if isThematicBreak(line):
      flushParagraph()
      inc i
      continue

    # List item (`- `, `* `, `+ `, `1. `)
    let item = parseListItem(line)
    if item.ok:
      flushParagraph()
      let runs = parseInlineRuns(item.text.strip())
      if runs.len > 0:
        result.add RichBlock(kind: rbListItem, runs: runs)
      inc i
      continue

    # Paragraph line
    paraLines.add line
    inc i

  flushParagraph()

# ------------------------------------------------------------- line truncation

proc blockLineCount(blk: RichBlock): int =
  case blk.kind
  of rbCodeBlock:
    blk.code.count('\n') + 1
  of rbHeading, rbParagraph, rbListItem:
    var n = 1
    for run in blk.runs:
      n += run.text.count('\n')
    n

proc truncateRuns(runs: seq[RichRun], keepLines: int): seq[RichRun] =
  var linesLeft = keepLines
  for run in runs:
    if linesLeft <= 0:
      break
    var start = 0
    var pos = 0
    while pos < run.text.len:
      if run.text[pos] == '\n':
        dec linesLeft
        if linesLeft <= 0:
          if pos > start:
            result.add RichRun(text: run.text[start ..< pos], styles: run.styles, href: run.href)
          return result
      inc pos
    if start < run.text.len:
      result.add RichRun(text: run.text[start .. ^1], styles: run.styles, href: run.href)

proc truncateDocument(doc: RichDocument, maxLines: int): tuple[doc: RichDocument, truncated: bool] =
  if maxLines <= 0:
    return (doc, false)
  var used = 0
  for idx, blk in doc.blocks:
    if used >= maxLines:
      return (result.doc, true)
    let count = blockLineCount(blk)
    if used + count <= maxLines:
      result.doc.blocks.add blk
      used += count
    else:
      let remain = maxLines - used
      if blk.kind == rbCodeBlock:
        let codeLines = blk.code.split('\n')
        let kept = codeLines[0 ..< min(remain, codeLines.len)].join("\n")
        result.doc.blocks.add RichBlock(kind: rbCodeBlock, code: kept)
      else:
        let keptRuns = truncateRuns(blk.runs, remain)
        if keptRuns.len > 0:
          result.doc.blocks.add RichBlock(kind: blk.kind, level: blk.level, runs: keptRuns)
      return (result.doc, true)
  (result.doc, false)

# ------------------------------------------------------------------ public API

proc plainText*(doc: RichDocument): string =
  ## Renders a `RichDocument` to plain text lines (one line per block, keeping
  ## internal line breaks). Useful for testing and accessibility summaries.
  var parts: seq[string] = @[]
  for blk in doc.blocks:
    case blk.kind
    of rbCodeBlock:
      parts.add blk.code
    of rbHeading, rbParagraph, rbListItem:
      var line = ""
      for run in blk.runs:
        line.add run.text
      parts.add line
  parts.join("\n")

proc markdownToRichDoc*(markdown: string, maxLines = 0): tuple[doc: RichDocument, truncated: bool] =
  ## Sanitizes untrusted Markdown release notes and converts them into a
  ## `RichDocument` for `RichView`. When `maxLines > 0`, truncates the output
  ## to at most `maxLines` logical lines and reports `truncated = true`.
  if markdown.len == 0:
    return (RichDocument(blocks: @[]), false)
  let cleaned = capAndClean(markdown)
  let sanitized = readableNotes(cleaned.text)
  let fullDoc = RichDocument(blocks: parseBlocks(sanitized))
  if maxLines > 0:
    let cut = truncateDocument(fullDoc, maxLines)
    (cut.doc, cut.truncated or cleaned.capped)
  else:
    (fullDoc, cleaned.capped)

proc releaseNotesDoc*(markdown: string, expanded = false): tuple[doc: RichDocument, truncated: bool] =
  ## Builds the release-notes `RichDocument` for the App page: collapsed to a
  ## 5-line preview when `expanded = false`, or the full notes when `true`.
  let limit = if expanded: 0 else: NotesPreviewLines
  markdownToRichDoc(markdown, maxLines = limit)
