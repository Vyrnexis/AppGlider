## Tests for ui/linkrules: the Link to GitHub dialog's words and buttons.

import std/[options, strutils, unittest]
import appglider/core/catalog
import appglider/github/[assets, releaseinfo]
import appglider/install/linking
import appglider/ui/linkrules

let
  target = customApp("maker/sketchpad", "Sketchpad", appId = some("file-0123456789ab"))
  release = initRelease("1.3.0", "sketchpad-1.3.0.AppImage",
                        "https://github.com/maker/sketchpad/releases/download/v1.3.0/x", 5,
                        repeat("a", 64), published = "2026-12-19")
  finding = LinkFinding(target: target, version: "1.1.0", match: fmFound,
                        latest: ReleaseOption(version: "1.3.0", release: some(release)))

suite "link dialog":
  test "linking waits for a finished lookup of the address shown":
    var state = initLinkState()
    check not state.canLookUp and not state.canLink
    state.setAddress("maker/sketchpad")
    check state.canLookUp
    state.begin()
    check state.busy and not state.canLookUp and not state.canLink
    state.found(finding)
    check state.canLink and state.tone == ltOk
    state.setAddress("maker/other")
    check not state.canLink
    check state.text == LinkPrompt

  test "a refusal is shown and can be tried again":
    var state = initLinkState("maker/sketchpad")
    state.begin()
    state.failed("No releases.")
    check (state.text, state.tone, state.canLookUp, state.canLink) ==
      ("No releases.", ltError, true, false)

  test "a file that is not a published one gets a warning but can be linked":
    for match in [fmNone, fmUnchecked]:
      var other = finding
      other.match = match
      var state = initLinkState("maker/sketchpad")
      state.begin()
      state.found(other)
      check state.tone == ltWarn and state.canLink
      check "kept for Roll back" in state.text

  test "an entry that linking takes away is named":
    check replaceText(finding) == ""
    var other = finding
    other.replaces = some(customApp("maker/sketchpad", "Sketchpad"))
    check "Sketchpad is also in your library" in replaceText(other)
    check "removes that entry" in replaceText(other)

  test "the details name the project, both versions and the download":
    check finding.details == @[("Project", "maker/sketchpad"), ("Your file", "v1.1.0"),
      ("Latest release", "v1.3.0 · 19 Dec 2026"), ("Download", "sketchpad-1.3.0.AppImage")]
    var unsure = finding
    unsure.version = ""
    unsure.latest.release = none(Release)
    check unsure.details[1].value == "unknown"
    check "you choose one" in unsure.details[3].value
    check linkedNote(target) == "Sketchpad now gets updates from maker/sketchpad."
