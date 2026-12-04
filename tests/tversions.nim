## Ported from tests/test_releases.py, test_builds.py, test_prereleases.py and
## test_library.py (version parts), plus extra cases for the Nim helpers.

import std/[unittest, algorithm, options, json, strutils]
import appglider/core/catalog
import appglider/github/versions

proc sortedByKey(items: seq[string]): seq[string] =
  ## Sorts a reversed copy by `versionKey`, as the Python tests do.
  result = items
  result.reverse
  result.sort(proc (a, b: string): int = cmp(versionKey(a), versionKey(b)))

suite "versions":
  test "tag versions accept unambiguous prefixes and short versions":
    for (tag, version) in [
      ("studio-v0.6.0", "0.6.0"),
      ("release-1.2.3", "1.2.3"),
      ("app/v1.2.3-beta.10+build.4", "1.2.3-beta.10+build.4"),
      ("v0.6", "0.6"),
      ("V1.2.3", "1.2.3"),
      ("v02.08.02.61", "02.08.02.61"),
    ]:
      check releaseVersion(tag) == some(version)
    for tag in [
      "nightly", "v1", "1.2.3.4.5", "1.2.3/v2.3.4", "v1.2.3 trailing",
      "../v1.2.3", "v1.2.3\n", "v1.2.3-../../bad", repeat('x', 129) & "-v1.2.3",
    ]:
      check releaseVersion(tag).isNone
    check releaseVersion(newJNull()).isNone
    check releaseVersion(newJInt(123)).isNone
    check releaseVersion(nil.JsonNode).isNone
    check releaseVersion(%"v1.2.3") == some("1.2.3")
    check versionKey("0.6") == versionKey("0.6.0")
    check versionKey("0.10") > versionKey("0.9.9")

  test "four part versions preserve numeric and preview ordering":
    let ordered = @[
      "02.08.02.9", "2.8.2.10-beta.2", "2.8.2.10-beta.10", "02.08.02.10",
      "02.08.02.61", "2.8.3", "02.09.00.12",
    ]
    check sortedByKey(ordered) == ordered
    check versionKey("2.8.2") == versionKey("02.08.02.0")

  test "semantic prerelease ordering and build metadata":
    let ordered = @[
      "1.2.3-alpha.1", "1.2.3-beta.2", "1.2.3-beta.10", "1.2.3-rc.2",
      "1.2.3-rc.10", "1.2.3", "1.2.4-beta.1",
    ]
    check sortedByKey(ordered) == ordered
    check versionKey("1.2.3+build.2") == versionKey("1.2.3+build.10")

  test "dated prereleases order by date when the label is renamed":
    let ordered = @[
      "0.1.10-preview.20261111.4547", "0.1.10-preview.20261112.4571",
      "0.1.10-nightly.20261113.4616", "0.1.10-nightly.20261116.4761", "0.1.10",
    ]
    check sortedByKey(ordered) == ordered
    # Same day: the build number after the date decides.
    check versionKey("1.0.0-nightly.20261115.4723") < versionKey("1.0.0-nightly.20261115.4749")
    # Numbers that are not dates leave label ordering alone.
    check versionKey("1.0.0-beta.12345678") < versionKey("1.0.0-rc.1")
    # A release candidate without a date follows earlier dated builds of the version.
    for dated in ["1.0.0-nightly.20261115.1", "1.0.0-alpha.20260101"]:
      check versionKey(dated) < versionKey("1.0.0-rc.1")
      check versionKey("1.0.0-rc.1") < versionKey("1.0.0")
    # Only ASCII digits count as numbers.
    check versionKey("1.0-²") < versionKey("1.0")
    check versionKey("1.0-9") < versionKey("1.0-²")
    check versionKey("1.0-²").identifiers == @[Identifier(isText: true, number: "0", text: "²")]
    check not asciiDigits("²")
    check versionKey("١.0") == versionKey("")
    let none = versionKey("١.0")
    check (none.major, none.minor, none.patch, none.build) == ("0", "0", "0", "0")
    check none.stable == 0 and none.date == 0 and none.identifiers.len == 0

  test "versions compare numerically and do not guess unknown versions":
    check versionKey("1.10.0") > versionKey("1.9.0")
    check versionKey("1.0.0") > versionKey("1.0.0-rc.1")

  test "extra: huge numbers compare by value without overflow":
    check versionKey("1.99999999999999999999.0") < versionKey("1.100000000000000000000.0")
    check versionKey("1.0.0-rc.99999999999999999999") < versionKey("1.0.0-rc.100000000000000000000")

  test "extra: a shorter identifier list is less than its extension":
    check versionKey("1.0.0-rc") < versionKey("1.0.0-rc.1")
    check versionKey("1.0.0-1") < versionKey("1.0.0-a")

  test "extra: malformed strings get the zero key":
    for text in ["", "1", "1.", "1.0-", "1.0-+x", "1.0+a\nb", "1.0.x", "1.0 "]:
      check versionKey(text) == versionKey("")

  test "extra: prereleaseDate":
    check prereleaseDate(["nightly", "20261115", "4723"]) == 20261115
    check prereleaseDate(["20261301"]) == 0
    check prereleaseDate(["19691231"]) == 0
    check prereleaseDate(["2261115"]) == 0
    check prereleaseDate(["21991231"]) == 21991231
    check prereleaseDate(newSeq[string]()) == 0

  test "extra: stems":
    check stems("photocraft", "") == @["photocraft"]
    check stems("photocraft", "photo") == @["photo"]
    check stems("pdfcraft", "") == @["pdfcraft", "printcraft"]
    check stems("solidcraft", "solid") == @["solid", "solvecraft"]
    check stems("github-new__old", "new") == @["new", "old"]
    check stems("github-new__new", "new") == @["new"]
    check stems("github-plain", "plain") == @["plain"]
    check stems(App(id: "photocraft")) == @["photocraft"]
    check stems(App(id: "pdfcraft", assetStem: "pdfcraft")) == @["pdfcraft", "printcraft"]
    check stems(customApp("new/renamed", none(string), appId = some("github-old__orig"))) ==
      @["renamed", "orig"]

  test "extra: architecture names":
    check architectureFor("AMD64") == "x86_64"
    check architectureFor("x86_64") == "x86_64"
    check architectureFor("arm64") == "aarch64"
    check architectureFor("aarch64") == "aarch64"
    expect ValueError: discard architectureFor("riscv64")
    check architecture() in ["x86_64", "aarch64"]

  test "extra: cancellation is available from this module":
    let token = newCancelToken()
    defer: free(token)
    checkCancel(token)
    cancel(token)
    expect Cancelled: checkCancel(token)
