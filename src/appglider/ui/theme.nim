## AppGlider UI theme: maps pure-Nim design tokens and accent roles onto
## nimvcl `Color` and `Theme` values.

import std/[math, options, strtabs, strutils]
import ./toolkit
import ../core/preferences
import ../install/[appimage, subprocess]
import ./tokens

export tokens.ThemeTokens, tokens.DarkTokens, tokens.LightTokens

type
  AppTheme* = object
    dark*: bool
    accentName*: string
    tokens*: ThemeTokens
    accentText*, accentFill*, onAccent*: Color
    bg*, surface*, surface2*, raised*, line*: Color
    text*, muted*, faint*: Color
    ok*, warn*, held*, danger*, pin*: Color

proc tint*(c: Color, alpha: float32): Color =
  ## Returns `c` with its opacity set to `alpha` (0.0 .. 1.0).
  let a = int(round(clamp(alpha, 0'f32, 1'f32) * 255.0'f32))
  c.withAlpha(a)

proc canonicalAccent(name: string): string =
  let trimmed = name.strip()
  if cmpIgnoreCase(trimmed, "Clay") == 0:
    return "Amber"
  for (n, _) in Accents:
    if cmpIgnoreCase(n, trimmed) == 0:
      return n
  ""

proc parseBusctlColorScheme*(output: string): Option[bool] =
  ## Parses `busctl ... ReadOne ... org.freedesktop.appearance color-scheme` output:
  ## `u 1` -> dark (`some(true)`), `u 2` -> light (`some(false)`),
  ## `u 0` or unrecognized -> `none(bool)`.
  let parts = output.strip().splitWhitespace()
  if parts.len >= 2 and parts[^2] == "u":
    case parts[^1]
    of "1": return some(true)
    of "2": return some(false)
    else: discard
  none(bool)

proc parseGsettingsColorScheme*(output: string): Option[bool] =
  ## Parses `gsettings get org.gnome.desktop.interface color-scheme` output:
  ## `'prefer-dark'` -> `some(true)`, `'prefer-light'` -> `some(false)`,
  ## `'default'` or unrecognized -> `none(bool)`.
  let cleaned = output.strip().strip(chars = {'\'', '"'}).toLowerAscii
  case cleaned
  of "prefer-dark": some(true)
  of "prefer-light": some(false)
  else: none(bool)

proc runColorSchemeQuery(program: string, args: openArray[string]): string =
  let exe = whichProgram(program)
  if exe.len == 0:
    return ""
  var env: seq[(string, string)]
  for k, v in cleanEnvironment().pairs:
    env.add (k, v)
  var captured = ""
  const MaxCaptureBytes = 4096
  try:
    var child = start(ProcSpec(
      argv: @[exe] & @args,
      env: env,
      output: omCapture,
      mergeStderr: false,
      newSession: true,
    ))
    let res = child.wait(1.0, onOutput = proc(data: openArray[char]) =
      if captured.len < MaxCaptureBytes:
        let take = min(data.len, MaxCaptureBytes - captured.len)
        for i in 0 ..< take:
          captured.add data[i])
    if res.timedOut or res.cancelled or res.exitCode != 0:
      return ""
    captured
  except OSError, IOError:
    ""

proc detectSystemDark*(): bool =
  ## Detects desktop dark/light preference via XDG portal, then gsettings,
  ## falling back to Dark when neither reports a preference.
  let portalOut = runColorSchemeQuery("busctl", [
    "--user", "call",
    "org.freedesktop.portal.Desktop",
    "/org/freedesktop/portal/desktop",
    "org.freedesktop.portal.Settings",
    "ReadOne", "ss",
    "org.freedesktop.appearance", "color-scheme",
  ])
  let portalChoice = parseBusctlColorScheme(portalOut)
  if portalChoice.isSome:
    return portalChoice.get

  let gnomeOut = runColorSchemeQuery("gsettings", [
    "get", "org.gnome.desktop.interface", "color-scheme",
  ])
  let gnomeChoice = parseGsettingsColorScheme(gnomeOut)
  if gnomeChoice.isSome:
    return gnomeChoice.get

  true

proc buildAppTheme*(themeName, accentName: string): AppTheme =
  ## Builds an `AppTheme` from theme and accent names, handling `"Dark"`,
  ## `"Light"`, `"System"` (follows the desktop, defaulting to Dark),
  ## and retired theme/accent names.
  var accent = canonicalAccent(accentName)
  let tLower = themeName.strip().toLowerAscii
  var dark = true
  case tLower
  of "light":
    dark = false
  of "dark":
    dark = true
  of "system", "":
    dark = detectSystemDark()
  of "forest":
    dark = true
    if accent.len == 0:
      accent = "Green"
  of "earthy", "sandstone":
    dark = true
    if accent.len == 0:
      accent = "Amber"
  else:
    dark = true

  if accent.len == 0:
    accent = DefaultAccent

  let toks = themeTokens(dark)
  let rawPair = accentColors(accent)
  let rawHex = if dark: rawPair.dark else: rawPair.light
  let roles = accentRoles(toks, rawHex, dark)

  let bgCol = parseColor(toks.bg)
  let onAccentCol = if dark: bgCol else: clWhite

  AppTheme(
    dark: dark,
    accentName: accent,
    tokens: toks,
    accentText: parseColor(roles.text),
    accentFill: parseColor(roles.fill),
    onAccent: onAccentCol,
    bg: bgCol,
    surface: parseColor(toks.surface),
    surface2: parseColor(toks.surface2),
    raised: parseColor(toks.raised),
    line: parseColor(toks.line),
    text: parseColor(toks.text),
    muted: parseColor(toks.muted),
    faint: parseColor(toks.faint),
    ok: parseColor(toks.ok),
    warn: parseColor(toks.warn),
    held: parseColor(toks.held),
    danger: parseColor(toks.danger),
    pin: parseColor(toks.pin),
  )

proc toNimvclTheme*(at: AppTheme): Theme =
  ## Maps an `AppTheme` onto nimvcl's `Theme` so stock controls match AppGlider.
  result = if at.dark: themeDark() else: themeLight()
  result.name = if at.dark: "appglider-dark" else: "appglider-light"
  result.window = at.bg
  result.surface = at.surface
  result.surfaceAlt = at.surface2
  result.text = at.text
  result.textMuted = at.muted
  result.textDisabled = at.faint
  result.accent = at.accentFill
  result.accentText = at.onAccent
  result.border = at.line
  result.borderStrong = mixOklch(at.line, at.text, 0.14'f32)
  result.focusRing = at.accentText
  # The surface is made gray first so the mix takes the accent's hue: from the
  # blue-tinted dark surface, the hue path to amber would pass through purple.
  result.selection = mixOklch(scaleChroma(at.surface, 0'f32), at.accentFill, 0.28'f32)
  result.selectionText = at.text
  result.selectionInactive = at.raised
  result.hover = at.raised
  result.pressed = mixOklch(at.raised, at.text, 0.08'f32)
  result.danger = at.danger
  result.scrollTrack = at.surface
  result.scrollThumb = at.line
  result.scrollThumbHover = at.muted
  result.menuBg = at.surface
  result.menuHover = at.surface2
  result.menuHoverText = at.text
  result.menuSeparator = at.line
  result.menuBorder = at.line
  result.tooltipBg = if at.dark: at.raised else: at.text
  result.tooltipText = if at.dark: at.text else: at.surface
  result.tooltipBorder = at.line
  result.radius = 8
  result.borderWidth = 1
  result.controlHeight = 32
  result.spacing = 8
  result.focusRingWidth = 2
  result.font = font(DefaultFamily, 14'f32)
  result.monoFont = font(MonoFamily, 13'f32)
