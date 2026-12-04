## Tests for `core/shlex`, verified against Python's `shlex.split` / `quote` / `join`.

import std/unittest
import appglider/core/shlex

suite "shlex":
  test "whitespace and empty inputs":
    check shlexSplit("") == newSeq[string]()
    check shlexSplit("   ") == newSeq[string]()
    check shlexSplit(" \t\r\n ") == newSeq[string]()
    # Vertical tab and form feed are not in shlex whitespace.
    check shlexSplit("a\x0bb") == @["a\x0bb"]
    check shlexSplit("a\x0cb") == @["a\x0cb"]

  test "basic splitting and adjacent quote concatenation":
    check shlexSplit("a") == @["a"]
    check shlexSplit("a b c") == @["a", "b", "c"]
    check shlexSplit("  --flag   value  ") == @["--flag", "value"]
    check shlexSplit("--a \"b c\" d\\ e") == @["--a", "b c", "d e"]
    check shlexSplit("\"a\"b'c'd") == @["abcd"]
    check shlexSplit("foo\"bar baz\"qux") == @["foobar bazqux"]
    check shlexSplit("a=\"1 2\" b='3 4'") == @["a=1 2", "b=3 4"]
    check shlexSplit("\"line1\nline2\" 'tab\there'") == @["line1\nline2", "tab\there"]

  test "empty quoted tokens":
    check shlexSplit("\"\"") == @[""]
    check shlexSplit("''") == @[""]
    check shlexSplit("\"\" \"\"") == @["", ""]
    check shlexSplit("a\"\"b") == @["ab"]
    check shlexSplit("a''b") == @["ab"]
    check shlexSplit("  \"\"  ") == @[""]

  test "backslash escapes outside quotes":
    check shlexSplit("\\\"") == @["\""]
    check shlexSplit("\\'") == @["'"]
    check shlexSplit("\\ ") == @[" "]
    check shlexSplit("\\\\") == @["\\"]
    check shlexSplit("\\n") == @["n"]
    check shlexSplit("\\t") == @["t"]
    check shlexSplit("a\\ b\\ c") == @["a b c"]
    check shlexSplit("a\\\\b") == @["a\\b"]
    check shlexSplit("a\\\\\\ b") == @["a\\ b"]

  test "backslash escapes inside double quotes":
    check shlexSplit("\"\\n\"") == @["\\n"]
    check shlexSplit("\"\\t\"") == @["\\t"]
    check shlexSplit("\"\\\\\"") == @["\\"]
    check shlexSplit("\"\\\"\"") == @["\""]
    check shlexSplit("\"\\'\"") == @["\\'"]
    check shlexSplit("\"\\$\"") == @["\\$"]
    check shlexSplit("\"\\a\"") == @["\\a"]
    check shlexSplit("\"é\\\"\\\\\\n\"") == @["é\"\\\\n"]

  test "single quotes keep backslashes literal":
    check shlexSplit("'\\'") == @["\\"]
    check shlexSplit("'\\n'") == @["\\n"]
    check shlexSplit("'\\\\'") == @["\\\\"]
    check shlexSplit("'\\\"'") == @["\\\""]

  test "comments disabled and punctuation treated as word chars":
    check shlexSplit("#notacomment") == @["#notacomment"]
    check shlexSplit("a #notacomment") == @["a", "#notacomment"]
    check shlexSplit("\"#notacomment\"") == @["#notacomment"]
    let punct = "a;b|c&d$e(f)g<h>i*j?k[l]m{n}~o!p`q"
    check shlexSplit(punct) == @[punct]

  test "unicode and nul bytes":
    check shlexSplit("héllo \"wörld 🚀\" café\\ crème") == @["héllo", "wörld 🚀", "café crème"]
    check shlexSplit("a\0b") == @["a\0b"]

  test "unbalanced quotes raise ValueError matching Python":
    for bad in ["\"", "'", "a \"b", "a 'b", "\"\"\"", "'''", "'a\\", "\\\"\""]:
      var raised = false
      try:
        discard shlexSplit(bad)
      except ValueError as e:
        raised = true
        check e.msg == "No closing quotation"
      check raised

  test "trailing escape raises ValueError matching Python":
    for bad in ["\\", "a\\", "\"a\\", "\"\\\\\\"]:
      var raised = false
      try:
        discard shlexSplit(bad)
      except ValueError as e:
        raised = true
        check e.msg == "No escaped character"
      check raised

  test "shlexQuote matches Python and round-trips":
    let cases = [
      ("", "''"),
      ("plain", "plain"),
      ("AZaz09_%+,-./:=@", "AZaz09_%+,-./:=@"),
      ("hello world", "'hello world'"),
      ("a'b", "'a'\"'\"'b'"),
      ("'", "''\"'\"''"),
      ("a\"b", "'a\"b'"),
      ("a$b", "'a$b'"),
      ("a\\b", "'a\\b'"),
      ("a\nb", "'a\nb'"),
      ("café", "'café'"),
      ("a'b'c", "'a'\"'\"'b'\"'\"'c'"),
    ]
    for (input, expected) in cases:
      let quoted = shlexQuote(input)
      check quoted == expected
      check shlexSplit(quoted) == @[input]

  test "shlexJoin":
    check shlexJoin(newSeq[string]()) == ""
    check shlexJoin(["--a", "b c", "", "x'y"]) == "--a 'b c' '' 'x'\"'\"'y'"
    let parts = @["--flag", "two words", "it's", "a\\b", ""]
    check shlexSplit(shlexJoin(parts)) == parts
