## Unit tests for `src/appglider/core/textutil.nim`.
## Expected outputs for UTF-8 replacement, splitlines, casefold, percent
## quoting/unquoting and URL splitting were computed with Python 3.

import std/unittest
import appglider/core/textutil

suite "decodeUtf8Replace":
  test "preserves valid ASCII and 2-to-4-byte UTF-8 sequences":
    const validCases = [
      ("", ""),
      ("hello\x00world", "hello\x00world"),
      ("caf\xc3\xa9", "caf\xc3\xa9"),
      ("\xe2\x82\xac\xe4\xb8\xad", "\xe2\x82\xac\xe4\xb8\xad"),
      ("\xf0\x9f\x98\x80\xf0\x9d\x84\x9e", "\xf0\x9f\x98\x80\xf0\x9d\x84\x9e"),
      ("\xc2\x80\xdf\xbf\xe0\xa0\x80\xef\xbf\xbf\xf0\x90\x80\x80\xf4\x8f\xbf\xbf",
       "\xc2\x80\xdf\xbf\xe0\xa0\x80\xef\xbf\xbf\xf0\x90\x80\x80\xf4\x8f\xbf\xbf"),
    ]
    for (raw, expected) in validCases:
      checkpoint raw
      check decodeUtf8Replace(raw) == expected

  test "replaces overlong, surrogate, out-of-range, truncated and bad bytes like Python":
    const invalidCases = [
      # Overlong sequences
      ("\xc0\xaf", "\xef\xbf\xbd\xef\xbf\xbd"),
      ("\xc1\xbf", "\xef\xbf\xbd\xef\xbf\xbd"),
      ("\xc0\x80", "\xef\xbf\xbd\xef\xbf\xbd"),
      ("\xe0\x80\xaf", "\xef\xbf\xbd\xef\xbf\xbd\xef\xbf\xbd"),
      ("\xe0\x9f\xbf", "\xef\xbf\xbd\xef\xbf\xbd\xef\xbf\xbd"),
      ("\xf0\x80\x80\xaf", "\xef\xbf\xbd\xef\xbf\xbd\xef\xbf\xbd\xef\xbf\xbd"),
      ("\xf0\x8f\xbf\xbf", "\xef\xbf\xbd\xef\xbf\xbd\xef\xbf\xbd\xef\xbf\xbd"),
      # UTF-16 surrogates (U+D800..U+DFFF)
      ("\xed\xa0\x80", "\xef\xbf\xbd\xef\xbf\xbd\xef\xbf\xbd"),
      ("\xed\xad\xbf", "\xef\xbf\xbd\xef\xbf\xbd\xef\xbf\xbd"),
      ("\xed\xbf\xbf", "\xef\xbf\xbd\xef\xbf\xbd\xef\xbf\xbd"),
      # Code points > U+10FFFF
      ("\xf4\x90\x80\x80", "\xef\xbf\xbd\xef\xbf\xbd\xef\xbf\xbd\xef\xbf\xbd"),
      ("\xf5\x80\x80\x80", "\xef\xbf\xbd\xef\xbf\xbd\xef\xbf\xbd\xef\xbf\xbd"),
      ("\xf8\x88\x80\x80\x80", "\xef\xbf\xbd\xef\xbf\xbd\xef\xbf\xbd\xef\xbf\xbd\xef\xbf\xbd"),
      # Truncated tails
      ("\xc2", "\xef\xbf\xbd"),
      ("\xe2\x82", "\xef\xbf\xbd"),
      ("\xe0\xa0", "\xef\xbf\xbd"),
      ("\xf0\x90\x80", "\xef\xbf\xbd"),
      ("\xf0\x90", "\xef\xbf\xbd"),
      ("\xf4\x8f\xbf", "\xef\xbf\xbd"),
      # Lone continuation bytes and bad continuations
      ("\x80", "\xef\xbf\xbd"),
      ("\xbf", "\xef\xbf\xbd"),
      ("\xff\xfe", "\xef\xbf\xbd\xef\xbf\xbd"),
      ("a\xc2b", "a\xef\xbf\xbdb"),
      ("a\xe2\x82b", "a\xef\xbf\xbdb"),
      ("a\xe0\x80b", "a\xef\xbf\xbd\xef\xbf\xbdb"),
      ("a\xf0\x90\x80b", "a\xef\xbf\xbdb"),
      ("\xe2\x82\xc2\xac", "\xef\xbf\xbd\xc2\xac"),
      ("\xf0\x90\x80\xe2\x82\xac", "\xef\xbf\xbd\xe2\x82\xac"),
      ("\xed\xa0\x80x", "\xef\xbf\xbd\xef\xbf\xbd\xef\xbf\xbdx"),
    ]
    for (raw, expected) in invalidCases:
      checkpoint raw
      check decodeUtf8Replace(raw) == expected

suite "pySplitLines":
  test "splits on all Python line breaks with keepEnds false and true":
    const cases: seq[(string, seq[string], seq[string])] = @[
      ("", @[], @[]),
      ("\n", @[""], @["\n"]),
      ("\r\n", @[""], @["\r\n"]),
      ("a\nb\nc", @["a", "b", "c"], @["a\n", "b\n", "c"]),
      ("a\nb\n", @["a", "b"], @["a\n", "b\n"]),
      ("a\rb\r\nc\n", @["a", "b", "c"], @["a\r", "b\r\n", "c\n"]),
      ("a\x0bb\x0cc\x1cd\x1de\x1ef",
       @["a", "b", "c", "d", "e", "f"],
       @["a\x0b", "b\x0c", "c\x1c", "d\x1d", "e\x1e", "f"]),
      ("a\xc2\x85b\xe2\x80\xa8c\xe2\x80\xa9d",
       @["a", "b", "c", "d"],
       @["a\xc2\x85", "b\xe2\x80\xa8", "c\xe2\x80\xa9", "d"]),
      ("\n\r\n\r\xc2\x85\xe2\x80\xa8",
       @["", "", "", "", ""],
       @["\n", "\r\n", "\r", "\xc2\x85", "\xe2\x80\xa8"]),
    ]
    for (raw, withoutEnds, withEnds) in cases:
      checkpoint raw
      check pySplitLines(raw, keepEnds = false) == withoutEnds
      check pySplitLines(raw, keepEnds = true) == withEnds

suite "casefold":
  test "folds ASCII, sharp s and Latin non-ASCII characters":
    const cases = [
      ("", ""),
      ("Hello World 123!", "hello world 123!"),
      ("Stra\xc3\x9fe", "strasse"),
      ("GROSS", "gross"),
      ("\xc3\x9cBER caf\xc3\xa9", "\xc3\xbcber caf\xc3\xa9"),
      ("A\xc3\x9fB", "assb"),
    ]
    for (raw, expected) in cases:
      checkpoint raw
      check casefold(raw) == expected

  test "full Unicode casefold for capital sharp S, final sigma and ligatures":
    const unicodeCases = [
      ("\xe1\xba\x9e", "ss"),
      ("\xce\xa3\xce\xaf\xcf\x83\xcf\x85\xcf\x86\xce\xbf\xcf\x82",
       "\xcf\x83\xce\xaf\xcf\x83\xcf\x85\xcf\x86\xce\xbf\xcf\x83"),
      ("\xef\xac\x81le", "file"),
      ("\xc5\x89", "\xca\xbcn"),
      ("\xc4\xb0", "i\xcc\x87"),
      ("\xc2\xb5", "\xce\xbc"),
      ("\xef\xac\x83", "ffi"),
      ("\xef\xac\x82", "fl"),
      ("\xef\xac\x80", "ff"),
      ("\xe1\x8f\xb8", "\xe1\x8f\xb0"),
      ("\xe2\x85\xa3", "\xe2\x85\xb3"),
      ("\xe2\x93\x90", "\xe2\x93\x90"),
      ("Gro\xc3\x9f-\xe1\xba\x9e-\xce\xa3\xcf\x82-\xef\xac\x81\xc5\x89-\xc4\xb0",
       "gross-ss-\xcf\x83\xcf\x83-fi\xca\xbcn-i\xcc\x87"),
    ]
    for (raw, expected) in unicodeCases:
      checkpoint raw
      check casefold(raw) == expected

suite "unquoteBytes and unquoteText":
  test "decodes valid escapes, preserves invalid escapes and replaces bad UTF-8":
    const cases = [
      ("", "", ""),
      ("plain+text", "plain+text", "plain+text"),
      ("%20%2F%3F%23", " /?#", " /?#"),
      ("%2f%41%5a%61%7a", "/AZaz", "/AZaz"),
      ("%ZZ", "%ZZ", "%ZZ"),
      ("%2G", "%2G", "%2G"),
      ("%G2", "%G2", "%G2"),
      ("%2", "%2", "%2"),
      ("%", "%", "%"),
      ("100%", "100%", "100%"),
      ("%2%20", "%2 ", "%2 "),
      ("%%41", "%A", "%A"),
      ("%FF", "\xff", "\xef\xbf\xbd"),
      ("%C0%AF", "\xc0\xaf", "\xef\xbf\xbd\xef\xbf\xbd"),
      ("%E2%82", "\xe2\x82", "\xef\xbf\xbd"),
      ("%F0%9F%98%80", "\xf0\x9f\x98\x80", "\xf0\x9f\x98\x80"),
      ("a%80b", "a\x80b", "a\xef\xbf\xbdb"),
      ("a+b%20c", "a+b c", "a+b c"),
    ]
    for (raw, expectedBytes, expectedText) in cases:
      checkpoint raw
      check unquoteBytes(raw) == expectedBytes
      check unquoteText(raw) == expectedText

suite "percentEncode, quoteComponent and quotePath":
  test "quotes components, paths and custom safe sets like Python urllib.parse.quote":
    const cases = [
      ("AZaz09_.-~", "AZaz09_.-~", "AZaz09_.-~", "AZaz09_.-~"),
      ("hello world/a?b=c&d#e",
       "hello%20world%2Fa%3Fb%3Dc%26d%23e",
       "hello%20world/a%3Fb%3Dc%26d%23e",
       "hello%20world/a%3Fb%3Dc%26d%23e"),
      ("caf\xc3\xa9/\xe6\x97\xa5\xe6\x9c\xac\xe8\xaa\x9e",
       "caf%C3%A9%2F%E6%97%A5%E6%9C%AC%E8%AA%9E",
       "caf%C3%A9/%E6%97%A5%E6%9C%AC%E8%AA%9E",
       "caf%C3%A9/%E6%97%A5%E6%9C%AC%E8%AA%9E"),
      ("!*'();:@&=+$,/?#[]",
       "%21%2A%27%28%29%3B%3A%40%26%3D%2B%24%2C%2F%3F%23%5B%5D",
       "%21%2A%27%28%29%3B%3A%40%26%3D%2B%24%2C/%3F%23%5B%5D",
       "%21%2A%27%28%29%3B:%40%26%3D%2B%24%2C/%3F%23%5B%5D"),
    ]
    for (raw, comp, path, safeSlashColon) in cases:
      checkpoint raw
      check quoteComponent(raw) == comp
      check quotePath(raw) == path
      check percentEncode(raw, {'/', ':'}) == safeSlashColon

suite "urlSplit":
  test "matches Python urllib.parse.urlsplit and tracks empty query/fragment":
    const cases = [
      ("https://user:pass@example.com:8080/p/a/t/h?k=v&x=1#frag",
       "https", "user:pass@example.com:8080", "/p/a/t/h", "k=v&x=1", "frag", true, true),
      ("https://example.com/path?",
       "https", "example.com", "/path", "", "", true, false),
      ("https://example.com/path#",
       "https", "example.com", "/path", "", "", false, true),
      ("https://example.com/path?#",
       "https", "example.com", "/path", "", "", true, true),
      ("https://example.com/path#?",
       "https", "example.com", "/path", "", "?", false, true),
      ("https://example.com/path",
       "https", "example.com", "/path", "", "", false, false),
      ("//host/path?q=1#f",
       "", "host", "/path", "q=1", "f", true, true),
      ("//host?q",
       "", "host", "", "q", "", true, false),
      ("//host#f",
       "", "host", "", "", "f", false, true),
      ("HTTP+unix://host/p",
       "http+unix", "host", "/p", "", "", false, false),
      ("my-scheme.1+a://h",
       "my-scheme.1+a", "h", "", "", "", false, false),
      ("1http://example.com",
       "", "", "1http://example.com", "", "", false, false),
      ("ht_tp://example.com",
       "", "", "ht_tp://example.com", "", "", false, false),
      ("ht tp://example.com",
       "", "", "ht tp://example.com", "", "", false, false),
      ("://example.com",
       "", "", "://example.com", "", "", false, false),
      ("http!://example.com",
       "", "", "http!://example.com", "", "", false, false),
      ("/just/path?q=1#frag",
       "", "", "/just/path", "q=1", "frag", true, true),
      ("relative/path",
       "", "", "relative/path", "", "", false, false),
      ("mailto:user@example.com",
       "mailto", "", "user@example.com", "", "", false, false),
      ("https://example.com/p#frag?notquery",
       "https", "example.com", "/p", "", "frag?notquery", false, true),
      ("https://example.com/p?q=1#f?2",
       "https", "example.com", "/p", "q=1", "f?2", true, true),
    ]
    for (raw, scheme, netloc, path, query, fragment, hasQuery, hasFragment) in cases:
      checkpoint raw
      let got = urlSplit(raw)
      check got.scheme == scheme
      check got.netloc == netloc
      check got.path == path
      check got.query == query
      check got.fragment == fragment
      check got.hasQuery == hasQuery
      check got.hasFragment == hasFragment
