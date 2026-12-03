## Tests of github/htmlscan. The expected strings are what Python 3.14's
## `html.parser` reports for the same input (starts as `S:tag name=value`,
## `<none>` for an attribute without a value, `E:` ends, `D:` text, `C:`
## comments and declarations; adjacent text is merged).

import std/[monotimes, strutils, times, unittest]
import appglider/github/htmlscan

proc render(text: string): string =
  var parts: seq[string]
  for e in scanHtml(text):
    case e.kind
    of hkStart:
      var line = "S:" & e.name
      for a in e.attrs: line.add " " & a.name & "=" & (if a.hasValue: a.value else: "<none>")
      parts.add line
    of hkEnd: parts.add "E:" & e.name
    of hkData:
      if parts.len > 0 and parts[^1].startsWith("D:"): parts[^1].add e.text
      else: parts.add "D:" & e.text
    of hkComment: parts.add "C:" & e.text
  parts.join(" | ")

const attribute_quoting = [
  ("<a href=\"x\" b='y' c=z d e= f>", "S:a href=x b=y c=z d=<none> e=f"),
  ("<A HREF=\"X\">", "S:a href=X"),
  ("<a b=\"1\"c='2'd>", "S:a b=1 c=2 d=<none>"),
  ("<a b = \"x y\" >", "S:a b=x y"),
  ("<a b=>", "S:a b="),
  ("<a b= >", "S:a b="),
  ("<a b=x/>", "S:a b=x/"),
  ("<a b=\"x\"/>", "S:a b=x | E:a"),
  ("<br/>", "S:br | E:br"),
  ("<p/ >", "S:p"),
  ("<a/b>", "S:a b=<none>"),
  ("<a =x>", "S:a =x=<none>"),
  ("<a \"b\" c>", "S:a \"b\"=<none> c=<none>"),
  ("<a b=\"x>", ""),
  ("<a b= \"c>", "S:a b= \"c=<none>"),
  ("<a b=\"x\ny\">", "S:a b=x\ny"),
  ("<a b=\"\">", "S:a b="),
  ("<a b=''>", "S:a b="),
  ("<a b=a=b>", "S:a b=a=b"),
  ("<a b==c>", "S:a b==c"),
  ("<a a=1 a=2>", "S:a a=1 a=2"),
]

const references = [
  ("<a h=\"&amp;&quot;&#39;&#x27;&lt;&gt;\">", "S:a h=&\"''<>"),
  ("<a h=\"a&amp=b&amp;c&ampx&#38=\">", "S:a h=a&amp=b&c&ampx&="),
  ("<a h=\"&#x41;&#65;&#0;&#128;&#xD800;&#x110000;&#99999999999;&#8;\">", "S:a h=AA�€���"),
  ("<a h=\"&copy &copy; &COPY; &eacute;\">", "S:a h=© © © é"),
  ("<a h=\"&unknown; & &# &#x &\">", "S:a h=&unknown; & &# &#x &"),
  ("x &amp; y &lt;b&gt; &#65;&#x42; &copy &nbsp;z", "D:x & y <b> AB ©  z"),
  ("&#0; &#13; &#128; &#xD800; &#x1F600; &#8; &#xFFFF;", "D:� \r € � 😀  "),
  ("&ampx &ampx; &notit; &amp", "D:&x &x; ¬it; &"),
  ("a&b&&c &#xyz; &#; &;", "D:a&b&&c &#xyz; &#; &;"),
]

const comments_and_declarations = [
  ("<!-- c -->x", "C: c  | D:x"),
  ("<!---->x", "C: | D:x"),
  ("<!-->x", "C: | D:x"),
  ("<!--->x", "C: | D:x"),
  ("<!-- a --!>x", "C: a  | D:x"),
  ("<!-- a -- b -->x", "C: a -- b  | D:x"),
  ("<!-- never closed", "C: never closed"),
  ("<!-- never closed --", "C: never closed "),
  ("<!-- never closed -", "C: never closed "),
  ("<!DOCTYPE html>x", "C:DOCTYPE html | D:x"),
  ("<!doctype html", "C:doctype html"),
  ("<![CDATA[x]]>y", "C:CDATA[x | D:y"),
  ("<![CDATA[x", "C:CDATA[x"),
  ("<!x y>z", "C:x y | D:z"),
  ("<!x y", "C:x y"),
  ("<?xml v?>z", "C:xml v? | D:z"),
  ("<?xml v", "C:xml v"),
  ("</ x>", "C: x"),
  ("</>x", "D:x"),
  ("</3 y>z", "C:3 y | D:z"),
  ("</3 y", "C:3 y"),
]

const raw_text = [
  ("<script>if (a<b && c>d) {}</script>x", "S:script | D:if (a<b && c>d) {} | E:script | D:x"),
  ("<script>a</scripty>b</script >c", "S:script | D:a</scripty>b | E:script | D:c"),
  ("<SCRIPT>a</SCRIPT>b", "S:script | D:a | E:script | D:b"),
  ("<style>a { b: \"<i>\" }</style><i>", "S:style | D:a { b: \"<i>\" } | E:style | S:i"),
  ("<script>no end", "S:script | D:no end"),
  ("<script>x</script", "S:script | D:x</script"),
  ("<title>A &amp; <b> B</title>x", "S:title | D:A & <b> B | E:title | D:x"),
  ("<textarea>&lt;a&gt;</textarea>", "S:textarea | D:<a> | E:textarea"),
  ("<script>&amp;</script>", "S:script | D:&amp; | E:script"),
  ("<plaintext><a>&amp;", "S:plaintext | D:<a>&amp;"),
  ("<xmp><a></xmp>", "S:xmp | D:<a> | E:xmp"),
]

const malformed_input = [
  ("", ""),
  ("<", "D:<"),
  ("<<", "D:<<"),
  ("< a", "D:< a"),
  ("<3", "D:<3"),
  ("a < b", "D:a < b"),
  ("&", "D:&"),
  ("</", "D:</"),
  ("<a", ""),
  ("<a b", ""),
  ("<a b=\"x", ""),
  ("<a b=x", ""),
  ("</a", ""),
  ("<a>", "S:a"),
  ("</a>", "E:a"),
  ("<a/", ""),
  ("<a href=\"x\"", ""),
  ("text<", "D:text<"),
  ("<a\n\t b = c >", "S:a b=c"),
  ("<a b=\"x\"c>", "S:a b=x c=<none>"),
  ("<a \x00b>", "S:a \x00b=<none>"),
  ("<a>b</a c d>", "S:a | D:b | E:a"),
  ("<a b=\"x\" / >", "S:a b=x"),
]

suite "htmlscan":
  test "attribute quoting match html.parser":
    for (input, expected) in attribute_quoting:
      checkpoint input
      check render(input) == expected
  test "references match html.parser":
    for (input, expected) in references:
      checkpoint input
      check render(input) == expected
  test "comments and declarations match html.parser":
    for (input, expected) in comments_and_declarations:
      checkpoint input
      check render(input) == expected
  test "raw text match html.parser":
    for (input, expected) in raw_text:
      checkpoint input
      check render(input) == expected
  test "malformed input match html.parser":
    for (input, expected) in malformed_input:
      checkpoint input
      check render(input) == expected

  test "attributes are found by name, the last one winning":
    let events = scanHtml("<a href=1 class=x href=2 flag>")
    check events.len == 1
    check events[0].attrs.attrValue("href") == "2"
    check events[0].attrs.attrValue("flag") == ""
    check events[0].attrs.attrValue("missing") == ""
    check events[0].attrs[3].hasValue == false

  test "unescapeHtml follows html.unescape":
    check unescapeHtml("no references") == "no references"
    check unescapeHtml("&amp;&lt;&gt;&quot;&apos;") == "&<>\"'"
    check unescapeHtml("&#65;&#x41;&#X41;") == "AAA"
    check unescapeHtml("&ampfoo &amp;foo") == "&foo &foo"
    check unescapeHtml("&#128;&#0;&#xD800;") == "\u20ac\uFFFD\uFFFD"
    check unescapeHtml("&nosuch; &") == "&nosuch; &"

  test "garbage never raises or loops":
    var seed = 12345'u32
    proc next(): uint32 =
      seed = seed * 1664525'u32 + 1013904223'u32
      seed shr 16
    const pieces = ["<", ">", "</", "/>", "<a ", "<!--", "-->", "<![CDATA[", "]]>", "<?", "\"",
                    "'", "=", "&", "&#", "&amp", "<script>", "</script", "<title>", " ", "x"]
    for round in 0 ..< 2000:
      var text = ""
      for _ in 0 ..< int(next() mod 24):
        text.add pieces[int(next() mod uint32(pieces.len))]
      discard scanHtml(text)

  test "long input is read in linear time":
    var text = ""
    for i in 0 ..< 20000:
      text.add "<li><a href=\"/o/r/releases/download/v1/f" & $i & "\">f</a> &amp; <span class=Label>x</span></li>\n"
    check scanHtml(text).len > 100000
    check scanHtml("<a b=\"".repeat(100000)).len <= 1
    check scanHtml("<a ".repeat(100000)).len == 0
    check scanHtml("</".repeat(100000)).len <= 1
    check scanHtml("<!--".repeat(100000)).len <= 1
    check scanHtml("&#".repeat(100000)).len == 1

  test "a tag costs the same however long the page is":
    let page = "x".repeat(4_000_000) & "<a>b</a>".repeat(30_000)
    let started = getMonoTime()
    let events = scanHtml(page)
    check (getMonoTime() - started).inMilliseconds < 3000
    check events.len == 90_001
