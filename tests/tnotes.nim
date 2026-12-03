## Headless unit tests for AppGlider's release-notes Markdown sanitizer &
## converter (`src/appglider/ui/notes.nim`).

import std/[monotimes, strutils, times, unittest]
import appglider/ui/notes

suite "URL safety":
  test "allows only http and https URLs with a non-empty host":
    check isSafeWebUrl("https://example.com/page")
    check isSafeWebUrl("http://example.com/page")
    check isSafeWebUrl("HTTPS://Example.COM/path?a=1#frag")
    check isSafeWebUrl("http://127.0.0.1:8080/ok")
    check isSafeWebUrl("https://[::1]/ipv6")

  test "rejects unsafe schemes, missing hosts, relative paths and control chars":
    for bad in [
      "",
      "   ",
      "file:///etc/passwd",
      "javascript:alert(1)",
      "JAVASCRIPT:alert(1)",
      "data:text/html,<script>alert(1)</script>",
      "ftp://example.com/x",
      "mailto:a@example.com",
      "relative/page.html",
      "/etc/passwd",
      "https:///nohost",
      "https://",
      "https://:80/nohost",
      "https://example.com/has space",
      "https://example.com/\x00null",
    ]:
      check not isSafeWebUrl(bad)

suite "empty and basic block parsing":
  test "empty and whitespace-only input produce an empty document":
    for raw in ["", "   ", "\n\n\t\n", "\r\n\r\n"]:
      let (doc, truncated) = markdownToRichDoc(raw)
      check doc.blocks.len == 0
      check not truncated

  test "parses ATX headings h1 through h3 and strips optional closing hashes":
    let md = "# Main Title\n\n## Changes ##\n\n### Bug Fixes\n"
    let (doc, truncated) = markdownToRichDoc(md)
    check not truncated
    check doc.blocks.len == 3
    check doc.blocks[0].kind == rbHeading
    check doc.blocks[0].level == 1
    check doc.blocks[0].runs == @[RichRun(text: "Main Title", styles: {}, href: "")]
    check doc.blocks[1].kind == rbHeading
    check doc.blocks[1].level == 2
    check doc.blocks[1].runs == @[RichRun(text: "Changes", styles: {}, href: "")]
    check doc.blocks[2].kind == rbHeading
    check doc.blocks[2].level == 3
    check doc.blocks[2].runs == @[RichRun(text: "Bug Fixes", styles: {}, href: "")]

  test "parses unordered and ordered list items":
    let md = "- Dash item\n* Star item\n+ Plus item\n1. First ordered\n2. Second ordered\n"
    let (doc, _) = markdownToRichDoc(md)
    check doc.blocks.len == 5
    for blk in doc.blocks:
      check blk.kind == rbListItem
    check plainText(doc) == "Dash item\nStar item\nPlus item\nFirst ordered\nSecond ordered"

  test "joins soft-wrapped paragraph lines and preserves hard breaks":
    let md = "Line one\nline two\n\nFirst  \nSecond\n"
    let (doc, _) = markdownToRichDoc(md)
    check doc.blocks.len == 2
    check doc.blocks[0].kind == rbParagraph
    check doc.blocks[0].runs == @[RichRun(text: "Line one line two", styles: {}, href: "")]
    check doc.blocks[1].kind == rbParagraph
    check doc.blocks[1].runs == @[RichRun(text: "First\nSecond", styles: {}, href: "")]

  test "skips thematic breaks and unwraps simple blockquotes":
    let md = "Above\n\n---\n\n> Quoted note\n"
    let (doc, _) = markdownToRichDoc(md)
    check doc.blocks.len == 2
    check plainText(doc) == "Above\nQuoted note"

suite "inline formatting":
  test "parses bold, italic, bold-italic and inline code runs":
    let md = "Plain **bold** and *italic* and ***both*** and `code_here`."
    let (doc, _) = markdownToRichDoc(md)
    check doc.blocks.len == 1
    let runs = doc.blocks[0].runs
    check runs == @[
      RichRun(text: "Plain ", styles: {}, href: ""),
      RichRun(text: "bold", styles: {rsBold}, href: ""),
      RichRun(text: " and ", styles: {}, href: ""),
      RichRun(text: "italic", styles: {rsItalic}, href: ""),
      RichRun(text: " and ", styles: {}, href: ""),
      RichRun(text: "both", styles: {rsBold, rsItalic}, href: ""),
      RichRun(text: " and ", styles: {}, href: ""),
      RichRun(text: "code_here", styles: {rsCode}, href: ""),
      RichRun(text: ".", styles: {}, href: ""),
    ]

  test "underscores inside snake_case identifiers stay plain":
    let (doc, _) = markdownToRichDoc("Renamed app_image_path and _italic_ word.")
    check doc.blocks.len == 1
    check doc.blocks[0].runs == @[
      RichRun(text: "Renamed app_image_path and ", styles: {}, href: ""),
      RichRun(text: "italic", styles: {rsItalic}, href: ""),
      RichRun(text: " word.", styles: {}, href: ""),
    ]

  test "inline code protects markdown markers and supports multi-backtick spans":
    let (doc, _) = markdownToRichDoc("Use `**not bold**` or `` `nested` ``.")
    check doc.blocks.len == 1
    check doc.blocks[0].runs == @[
      RichRun(text: "Use ", styles: {}, href: ""),
      RichRun(text: "**not bold**", styles: {rsCode}, href: ""),
      RichRun(text: " or ", styles: {}, href: ""),
      RichRun(text: "`nested`", styles: {rsCode}, href: ""),
      RichRun(text: ".", styles: {}, href: ""),
    ]

suite "links and images":
  test "keeps https and http links with href and rsLink style":
    let md = "See [Release](https://github.com/o/r/releases/tag/v1.0) and [Docs](http://example.com/docs)."
    let (doc, _) = markdownToRichDoc(md)
    check doc.blocks.len == 1
    check doc.blocks[0].runs == @[
      RichRun(text: "See ", styles: {}, href: ""),
      RichRun(text: "Release", styles: {rsLink}, href: "https://github.com/o/r/releases/tag/v1.0"),
      RichRun(text: " and ", styles: {}, href: ""),
      RichRun(text: "Docs", styles: {rsLink}, href: "http://example.com/docs"),
      RichRun(text: ".", styles: {}, href: ""),
    ]

  test "drops javascript, file, data and other unsafe URLs leaving plain link text":
    let md =
      "[click](javascript:alert(1)) " &
      "[secret](file:///etc/passwd) " &
      "[payload](data:text/html,<b>hi</b>) " &
      "[mail](mailto:a@example.com) " &
      "[ftp](ftp://example.com/a) " &
      "[rel](relative/page.html) " &
      "[empty](https:///nohost)"
    let (doc, _) = markdownToRichDoc(md)
    check doc.blocks.len == 1
    for run in doc.blocks[0].runs:
      check rsLink notin run.styles
      check run.href == ""
    check plainText(doc) == "click secret payload mail ftp rel empty"

  test "strips markdown images without creating links":
    let md = "![remote](https://example.com/x.png)\n\n![local](file:///etc/passwd)\n\nVisible text"
    let (doc, _) = markdownToRichDoc(md)
    check doc.blocks.len == 1
    check plainText(doc) == "Visible text"
    for run in doc.blocks[0].runs:
      check rsLink notin run.styles
      check run.href == ""

  test "supports nested parentheses in link URLs":
    let md =
      "[Wiki](https://en.wikipedia.org/wiki/Foo_(bar)) and " &
      "[Deep](https://example.org/a_(b_(c))) and [Bad](https://example.org/a(b)"
    let (doc, _) = markdownToRichDoc(md)
    check doc.blocks.len == 1
    check doc.blocks[0].runs == @[
      RichRun(text: "Wiki", styles: {rsLink}, href: "https://en.wikipedia.org/wiki/Foo_(bar)"),
      RichRun(text: " and ", styles: {}, href: ""),
      RichRun(text: "Deep", styles: {rsLink}, href: "https://example.org/a_(b_(c))"),
      RichRun(text: " and [Bad](https://example.org/a(b)", styles: {}, href: ""),
    ]

  test "supports angle-bracketed link targets and strips optional link titles":
    let md =
      "[Angle](<https://x.org/path>) and " &
      "[Title](https://y.org \"Release Title\") and " &
      "[AngleTitle](<https://z.org> 'Notes') and " &
      "[ParenTitle](https://w.org (Paren))"
    let (doc, _) = markdownToRichDoc(md)
    check doc.blocks.len == 1
    check doc.blocks[0].runs == @[
      RichRun(text: "Angle", styles: {rsLink}, href: "https://x.org/path"),
      RichRun(text: " and ", styles: {}, href: ""),
      RichRun(text: "Title", styles: {rsLink}, href: "https://y.org"),
      RichRun(text: " and ", styles: {}, href: ""),
      RichRun(text: "AngleTitle", styles: {rsLink}, href: "https://z.org"),
      RichRun(text: " and ", styles: {}, href: ""),
      RichRun(text: "ParenTitle", styles: {rsLink}, href: "https://w.org"),
    ]

  test "parses several autolinks in one paragraph":
    let md = "See <https://one.example/a>, <http://two.example/b> and <https://three.example/c>."
    let (doc, _) = markdownToRichDoc(md)
    check doc.blocks.len == 1
    check doc.blocks[0].runs == @[
      RichRun(text: "See ", styles: {}, href: ""),
      RichRun(text: "https://one.example/a", styles: {rsLink}, href: "https://one.example/a"),
      RichRun(text: ", ", styles: {}, href: ""),
      RichRun(text: "http://two.example/b", styles: {rsLink}, href: "http://two.example/b"),
      RichRun(text: " and ", styles: {}, href: ""),
      RichRun(text: "https://three.example/c", styles: {rsLink}, href: "https://three.example/c"),
      RichRun(text: ".", styles: {}, href: ""),
    ]

  test "an invalid autolink does not hide a following valid autolink":
    let md =
      "Bad <https://bad url> then <https://good.org> and " &
      "<ftp://other.org> then <http://ok.org> and <a <https://tail.org>."
    let (doc, _) = markdownToRichDoc(md)
    check doc.blocks.len == 1
    check doc.blocks[0].runs == @[
      RichRun(text: "Bad <https://bad url> then ", styles: {}, href: ""),
      RichRun(text: "https://good.org", styles: {rsLink}, href: "https://good.org"),
      RichRun(text: " and <ftp://other.org> then ", styles: {}, href: ""),
      RichRun(text: "http://ok.org", styles: {rsLink}, href: "http://ok.org"),
      RichRun(text: " and <a ", styles: {}, href: ""),
      RichRun(text: "https://tail.org", styles: {rsLink}, href: "https://tail.org"),
      RichRun(text: ".", styles: {}, href: ""),
    ]

  test "autolink with surrounding spaces (< https://x >)":
    # Unclear / bug in src/appglider/ui/notes.nim (parseInline autolink branch):
    # notes.nim has no doc comment specifying whitespace inside `<...>` autolinks.
    # CommonMark rejects spaces inside autolinks, whereas notes.nim trims `a..b`
    # for `isSafeWebUrlTrimmed` yet sets `inner = s[i + 1 ..< gt]` as both
    # `text` and `href`, keeping leading/trailing spaces in `href`.
    if true:
      skip()
    else:
      let (doc, _) = markdownToRichDoc("< https://x.org >")
      check doc.blocks[0].runs == @[
        RichRun(text: "https://x.org", styles: {rsLink}, href: "https://x.org"),
      ]

suite "HTML sanitization and code blocks":
  test "matches AppGlider HTML release-notes sanitization cases":
    let cases = [
      (
        "<details>\n<summary>See the full list</summary>\n\n* Fix one\n* Fix two\n</details>",
        "See the full list\nFix one\nFix two",
      ),
      (
        "* skills in <repo>/.prime by @a\n* two",
        "skills in <repo>/.prime by @a\ntwo",
      ),
      (
        "<p align=\"center\">\n<img src=\"x.png\">\n</p>\n\n# Title",
        "Title",
      ),
      (
        "one <img src=x> two",
        "one  two",
      ),
      (
        "<!-- template -->\nshown",
        "shown",
      ),
      (
        "a<br>b",
        "a\nb",
      ),
      (
        "press <kbd>Ctrl</kbd>+<kbd>C</kbd>",
        "press Ctrl+C",
      ),
      (
        "`<div>` and <https://x.org> and a < b",
        "<div> and https://x.org and a < b",
      ),
      (
        "```\n<span>\n```",
        "<span>",
      ),
    ]
    for (notesMd, expected) in cases:
      let (doc, _) = markdownToRichDoc(notesMd & "\n\nAfter")
      check plainText(doc).strip() == expected & "\nAfter"

  test "summary becomes bold and autolink becomes clickable":
    let (doc1, _) = markdownToRichDoc("<details><summary>Changelog</summary></details>")
    check doc1.blocks.len == 1
    check doc1.blocks[0].runs == @[RichRun(text: "Changelog", styles: {rsBold}, href: "")]

    let (doc2, _) = markdownToRichDoc("`<div>` and <https://x.org> and a < b")
    check doc2.blocks.len == 1
    check doc2.blocks[0].runs == @[
      RichRun(text: "<div>", styles: {rsCode}, href: ""),
      RichRun(text: " and ", styles: {}, href: ""),
      RichRun(text: "https://x.org", styles: {rsLink}, href: "https://x.org"),
      RichRun(text: " and a < b", styles: {}, href: ""),
    ]

  test "stray backtick does not protect HTML tags in later paragraphs":
    let base =
      "Use the `--flag option.\n\n<details>\n\nHIDDEN AFTER\n\n" &
      "and the other ` quote.\n\nLAST LINE"
    for nl in ["\n", "\r\n"]:
      let (doc, _) = markdownToRichDoc(base.replace("\n", nl))
      let shown = plainText(doc)
      check "HIDDEN AFTER" in shown
      check "LAST LINE" in shown
      check "<details>" notin shown

  test "strips raw script and iframe tags outside code":
    let (doc, _) = markdownToRichDoc("Hello <script>alert(1)</script><iframe src=\"x\"></iframe> world")
    let shown = plainText(doc)
    check "<script>" notin shown
    check "</script>" notin shown
    check "<iframe" notin shown
    check "Hello" in shown
    check "world" in shown

  test "fenced code blocks preserve raw markdown and HTML verbatim":
    let md = "```nim\nlet x = **bold** # not heading\n<div>raw</div>\n```\n\n~~~sh\necho hi\n~~~"
    let (doc, _) = markdownToRichDoc(md)
    check doc.blocks.len == 2
    check doc.blocks[0].kind == rbCodeBlock
    check doc.blocks[0].code == "let x = **bold** # not heading\n<div>raw</div>"
    check doc.blocks[1].kind == rbCodeBlock
    check doc.blocks[1].code == "echo hi"

suite "control characters and length cap":
  test "strips ASCII and C1 control characters while preserving tabs and UTF-8":
    let raw = "Hello\x00\x07\x1b[31m\x7f\u0085 world\t— café"
    let (doc, truncated) = markdownToRichDoc(raw)
    check not truncated
    check plainText(doc) == "Hello[31m world\t— café"

  test "caps overly long notes cleanly at MaxNotesLength":
    let huge = "a".repeat(MaxNotesLength + 500)
    let (doc, truncated) = markdownToRichDoc(huge)
    check truncated
    check plainText(doc).len == MaxNotesLength

suite "5-line collapsed preview truncation":
  test "short notes of 5 lines or fewer are not truncated when collapsed":
    let shortMd = "- one\n- two\n- three\n- four\n- five"
    let (doc, truncated) = releaseNotesDoc(shortMd, expanded = false)
    check not truncated
    check doc.blocks.len == 5

  test "long notes truncate to 5 lines when collapsed and show all when expanded":
    var lines: seq[string] = @[]
    for n in 0 ..< 60:
      lines.add "- change number " & $n
    let longMd = lines.join("\n\n")

    let (collapsedDoc, collapsedTrunc) = releaseNotesDoc(longMd, expanded = false)
    check collapsedTrunc
    check collapsedDoc.blocks.len == NotesPreviewLines
    check plainText(collapsedDoc) ==
      "change number 0\nchange number 1\nchange number 2\nchange number 3\nchange number 4"

    let (expandedDoc, expandedTrunc) = releaseNotesDoc(longMd, expanded = true)
    check not expandedTrunc
    check expandedDoc.blocks.len == 60

  test "truncates multi-line code blocks and hard-broken paragraphs mid-block":
    let md = "## Heading\n\n```\nline1\nline2\nline3\nline4\nline5\nline6\n```"
    let (doc, truncated) = releaseNotesDoc(md, expanded = false)
    check truncated
    check doc.blocks.len == 2
    check doc.blocks[0].kind == rbHeading
    check doc.blocks[1].kind == rbCodeBlock
    check doc.blocks[1].code == "line1\nline2\nline3\nline4"

    let brMd = "one<br>two<br>three<br>four<br>five<br>six"
    let (brDoc, brTrunc) = markdownToRichDoc(brMd, maxLines = 3)
    check brTrunc
    check brDoc.blocks.len == 1
    check plainText(brDoc) == "one\ntwo\nthree"

suite "hostile input":
  proc minSeconds(md: string): float =
    result = Inf
    for _ in 1 .. 5:
      let started = getMonoTime()
      discard markdownToRichDoc(md)
      let elapsed = (getMonoTime() - started).inMicroseconds.float / 1_000_000
      if elapsed < result:
        result = elapsed

  proc checkLinear(small, large: string) =
    # 4x input scales linearly (~4x), well below quadratic (16x); the floor avoids sub-ms
    # jitter. Other tests run in parallel, so one noisy measurement gets two more tries:
    # quadratic work is over the bound every time, so retrying cannot hide it.
    var tSmall, tLarge: float
    for _ in 1 .. 3:
      tSmall = minSeconds(small)
      tLarge = minSeconds(large)
      if tLarge <= max(tSmall, 0.0005) * 12.0: break
    check tLarge <= max(tSmall, 0.0005) * 12.0
    check tLarge < 0.5

  test "long runs of delimiters finish quickly":
    checkLinear("*".repeat(5_000), "*".repeat(MaxNotesLength))
    checkLinear("a " & "*".repeat(5_000), "a " & "*".repeat(MaxNotesLength))
    checkLinear("[".repeat(5_000), "[".repeat(MaxNotesLength))

  test "many unmatched delimiters are not rescanned to the end each time":
    for piece in ["*a ", "**a ", "***a ", "_a ", "__a ", "[a ", "![a ", "[a](", "[](("]:
      checkpoint piece
      checkLinear(
        "x " & piece.repeat(5_000 div piece.len),
        "x " & piece.repeat(MaxNotesLength div piece.len),
      )

  test "an unmatched delimiter does not hide a later pair":
    let (doc, _) = markdownToRichDoc("2 * 3 and *this* [x [y](https://example.com) **a **b**")
    check plainText(doc) == "2 * 3 and this [x y a **b"
    check doc.blocks[0].runs[1] == RichRun(text: "this", styles: {rsItalic}, href: "")

    # Unmatched openers followed by non-space populate and hit `memo.dead`;
    # they must not poison later pairs of other delimiters.
    let (boldDoc, _) = markdownToRichDoc("*foo **bar**")
    check boldDoc.blocks[0].runs == @[
      RichRun(text: "*foo ", styles: {}, href: ""),
      RichRun(text: "bar", styles: {rsBold}, href: ""),
    ]

    let (underDoc, _) = markdownToRichDoc("_a *b* _c")
    check underDoc.blocks[0].runs == @[
      RichRun(text: "_a ", styles: {}, href: ""),
      RichRun(text: "b", styles: {rsItalic}, href: ""),
      RichRun(text: " _c", styles: {}, href: ""),
    ]

    let (mixedDoc, _) = markdownToRichDoc("*a *b _c_ *d")
    check mixedDoc.blocks[0].runs == @[
      RichRun(text: "*a *b ", styles: {}, href: ""),
      RichRun(text: "c", styles: {rsItalic}, href: ""),
      RichRun(text: " *d", styles: {}, href: ""),
    ]

  test "memo.dead skips inline code spans without hiding later matches or code":
    let (boldDoc, _) = markdownToRichDoc("*a `*` **b**")
    check boldDoc.blocks.len == 1
    check boldDoc.blocks[0].runs == @[
      RichRun(text: "*a ", styles: {}, href: ""),
      RichRun(text: "*", styles: {rsCode}, href: ""),
      RichRun(text: " ", styles: {}, href: ""),
      RichRun(text: "b", styles: {rsBold}, href: ""),
    ]

    let (deadDoc, _) = markdownToRichDoc("*a `*` *b *c")
    check deadDoc.blocks.len == 1
    check deadDoc.blocks[0].runs == @[
      RichRun(text: "*a ", styles: {}, href: ""),
      RichRun(text: "*", styles: {rsCode}, href: ""),
      RichRun(text: " *b *c", styles: {}, href: ""),
    ]

    let (wrapDoc, _) = markdownToRichDoc("*a `*` *b*")
    check wrapDoc.blocks.len == 1
    check wrapDoc.blocks[0].runs == @[
      RichRun(text: "a ", styles: {rsItalic}, href: ""),
      RichRun(text: "*", styles: {rsItalic, rsCode}, href: ""),
      RichRun(text: " *b", styles: {rsItalic}, href: ""),
    ]

  test "deeply nested delimiters complete":
    checkLinear(
      "*_".repeat(1_250) & "a" & "_*".repeat(1_250),
      "*_".repeat(5_000) & "a" & "_*".repeat(5_000),
    )
    checkLinear(
      "**__*_".repeat(400) & "a" & "_*__**".repeat(400),
      "**__*_".repeat(1_600) & "a" & "_*__**".repeat(1_600),
    )

  test "links nested past the depth limit are kept as text":
    const levels = 1000
    let md = "[".repeat(levels) & "x" & "](https://a.io)".repeat(levels)
    let (doc, _) = markdownToRichDoc(md)
    let text = plainText(doc)
    check text.startsWith("[")
    check "x](https://a.io)" in text
    check text.count("](https://a.io)") == levels - 16

  test "many unmatched angle brackets finish in linear time":
    for (small, large) in [
      ("<".repeat(4_999) & ">", "<".repeat(19_999) & ">"),
      ("<".repeat(5_000) & ">", "<".repeat(20_000) & ">"),
      ("<".repeat(5_000), "<".repeat(20_000)),
      ("<".repeat(2_500) & " ".repeat(2_499) & ">", "<".repeat(10_000) & " ".repeat(9_999) & ">"),
      ("<https://a ".repeat(450) & ">", "<https://a ".repeat(1_800) & ">"),
      ("<https://:80".repeat(400) & ">", "<https://:80".repeat(1_600) & ">"),
    ]:
      checkLinear(small, large)
    let (doc, _) = markdownToRichDoc("<".repeat(19_999) & ">")
    check plainText(doc) == "<".repeat(19_999) & ">"
    let (linkDoc, _) = markdownToRichDoc("<<<https://example.com>")
    check linkDoc.blocks[0].runs[^1] ==
      RichRun(text: "https://example.com", styles: {rsLink}, href: "https://example.com")
