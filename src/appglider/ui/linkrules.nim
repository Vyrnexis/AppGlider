## The Link to GitHub dialog, without a window: what it says and allows at each moment.
## Pure Nim with no SDL or nimvcl dependencies so it can be tested headless.

import std/options
import ../core/catalog
import ../github/[assets, releaseinfo]
import ../install/linking
import ./[addrules, appstatus, pagedetails]

const
  LinkLabel* = "GitHub updates"
  LinkHint* = "Link this app to its GitHub project to get updates"
  LinkButton* = "Link to GitHub…"
  LinkPrompt* = "Paste the address of the project that publishes this app."
  LinkLookUp* = "Look up"
  LinkConfirm* = "Link app"

type
  LinkTone* = enum
    ltPlain, ltOk, ltWarn, ltError

  LinkState* = object
    address*: string
    finding*: Option[LinkFinding]
    busy*: bool  ## a lookup is running
    text*: string
    tone*: LinkTone

proc say(state: var LinkState, text: string, tone = ltPlain) =
  state.text = text
  state.tone = tone

proc initLinkState*(address = ""): LinkState =
  result.address = address
  result.say(LinkPrompt)

proc setAddress*(state: var LinkState, text: string) =
  ## Another address: what was found no longer applies.
  if text == state.address: return
  state.address = text
  state.finding = none(LinkFinding)
  if not state.busy: state.say(LinkPrompt)

proc canLookUp*(state: LinkState): bool = not state.busy and state.address.len > 0
proc canLink*(state: LinkState): bool = not state.busy and state.finding.isSome

proc begin*(state: var LinkState) =
  state.finding = none(LinkFinding)
  state.busy = true
  state.say(CheckingText)

proc matchText*(finding: LinkFinding): string =
  case finding.match
  of fmFound: "✓ Your file is the published " & versionText(finding.version) & "."
  of fmNone:
    "⚠ Your file doesn't match any release found there. Check that this is the right " &
      "project. If you update, your current file is kept for Roll back."
  of fmUnchecked:
    "⚠ AppGlider couldn't compare your file with the releases. Check that this is the right " &
      "project. If you update, your current file is kept for Roll back."

proc replaceText*(finding: LinkFinding): string =
  ## What linking takes away; empty when nothing.
  if finding.replaces.isNone: return ""
  finding.replaces.get.name & " is also in your library from GitHub, but not installed. " &
    "Linking this app removes that entry."

proc found*(state: var LinkState, finding: LinkFinding) =
  state.busy = false
  state.finding = some(finding)
  state.say(matchText(finding), if finding.match == fmFound: ltOk else: ltWarn)

proc failed*(state: var LinkState, text: string) =
  state.busy = false
  state.finding = none(LinkFinding)
  state.say(text, ltError)

proc details*(finding: LinkFinding): seq[tuple[label, value: string]] =
  ## What was found, line by line.
  let latest = finding.latest
  var release = versionText(latest.version)
  if latest.release.isSome and latest.release.get.published.len > 0:
    release.add " · " & formatReleaseDate(latest.release.get.published)
  if finding.target.includePrereleases: release.add " · previews only"
  @[("Project", finding.target.repo),
    ("Your file", versionText(finding.version)),
    ("Latest release", release),
    ("Download", if latest.release.isSome: latest.release.get.name
                 else: "Several builds; you choose one when updating")]

proc linkedNote*(app: App): string =
  app.name & " now gets updates from " & app.repo & "."
