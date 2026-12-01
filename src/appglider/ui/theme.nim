## AppGlider UI theme: maps pure-Nim design tokens and accent roles onto
## nimvcl `Color` and `Theme` values.

import std/[math, strutils]
import nimvcl
import ../core/preferences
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

proc buildAppTheme*(themeName, accentName: string): AppTheme =
  ## Builds an `AppTheme` from theme and accent names, handling `"Dark"`,
  ## `"Light"`, `"System"` (defaults to Dark), and retired theme/accent names.
  var accent = canonicalAccent(accentName)
  let tLower = themeName.strip().toLowerAscii
  var dark = true
  case tLower
  of "light":
    dark = false
  of "dark", "system", "":
    dark = true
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
  result.borderStrong = mix(at.line, at.text, 0.14'f32)
  result.focusRing = at.accentText
  result.selection = parseColor(blend(at.accentFill.toHex, at.surface.toHex, 0.28))
  result.selectionText = at.text
  result.selectionInactive = at.raised
  result.hover = at.raised
  result.pressed = mix(at.raised, at.text, 0.08'f32)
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
