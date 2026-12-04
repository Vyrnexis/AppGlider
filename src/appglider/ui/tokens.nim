## Colour tokens, WCAG contrast math and accent role derivation.
## Pure Nim with no SDL or nimvcl dependencies so it can be tested headless.

import std/[math, strutils]

type
  ThemeTokens* = object
    bg*, surface*, surface2*, raised*, line*: string
    text*, muted*, faint*: string
    ok*, warn*, held*, danger*, pin*: string

const
  DarkTokens* = ThemeTokens(
    bg: "#15181e",
    surface: "#1c2028",
    surface2: "#232833",
    raised: "#2a303c",
    line: "#2f3542",
    text: "#e8eaef",
    muted: "#9ba2ae",
    faint: "#888f9b",
    ok: "#6fcf97",
    warn: "#f0b860",
    held: "#c7a6ff",
    danger: "#ff8a8a",
    pin: "#e6a817",
  )

  LightTokens* = ThemeTokens(
    bg: "#eef0f4",
    surface: "#ffffff",
    surface2: "#f5f6f9",
    raised: "#eceef3",
    line: "#dde0e7",
    text: "#1b1f27",
    muted: "#5a616f",
    faint: "#666d7c",
    ok: "#196e3d",
    warn: "#8a5408",
    held: "#7044c4",
    danger: "#b22b2b",
    pin: "#8a5408",
  )

proc themeTokens*(dark: bool): ThemeTokens =
  ## Returns the dark or light token set.
  if dark: DarkTokens else: LightTokens

proc parseHexRgb*(hex: string): tuple[r, g, b: int] =
  ## Parses an opaque `#rrggbb` (or `rrggbb`) hex colour into 0..255 channels.
  var s = hex
  if s.startsWith("#"):
    s = s[1 .. ^1]
  if s.len != 6:
    raise newException(ValueError, "Invalid hex colour: " & hex)
  (
    r: parseHexInt(s[0 .. 1]),
    g: parseHexInt(s[2 .. 3]),
    b: parseHexInt(s[4 .. 5]),
  )

proc formatHexRgb*(r, g, b: int): string =
  ## Formats 0..255 RGB channels as a lowercase `#rrggbb` string.
  "#" &
    toHex(clamp(r, 0, 255), 2).toLowerAscii &
    toHex(clamp(g, 0, 255), 2).toLowerAscii &
    toHex(clamp(b, 0, 255), 2).toLowerAscii

proc luminance(rgb: tuple[r, g, b: int]): float =
  proc channel(v: int): float =
    let c = float(v) / 255.0
    if c <= 0.03928: c / 12.92 else: pow((c + 0.055) / 1.055, 2.4)
  0.2126 * channel(rgb.r) + 0.7152 * channel(rgb.g) + 0.0722 * channel(rgb.b)

proc contrast*(first, second: string): float =
  ## WCAG relative luminance contrast ratio between two opaque hex colours.
  let l1 = luminance(parseHexRgb(first))
  let l2 = luminance(parseHexRgb(second))
  let high = max(l1, l2)
  let low = min(l1, l2)
  (high + 0.05) / (low + 0.05)

proc blend*(colour, backdrop: string, alpha: float): string =
  ## Returns the hex colour of `colour` at `alpha` opacity over an opaque `backdrop`.
  let over = parseHexRgb(colour)
  let under = parseHexRgb(backdrop)
  let r = int(round(float(over.r) * alpha + float(under.r) * (1.0 - alpha)))
  let g = int(round(float(over.g) * alpha + float(under.g) * (1.0 - alpha)))
  let b = int(round(float(over.b) * alpha + float(under.b) * (1.0 - alpha)))
  formatHexRgb(r, g, b)

proc rgbToHsl(rgb: tuple[r, g, b: int]): tuple[h, s, l: float] =
  let r = float(rgb.r) / 255.0
  let g = float(rgb.g) / 255.0
  let b = float(rgb.b) / 255.0
  let maxC = max(r, max(g, b))
  let minC = min(r, min(g, b))
  let d = maxC - minC
  let l = (maxC + minC) / 2.0
  if d == 0.0:
    return (0.0, 0.0, l)
  let s = if l > 0.5: d / (2.0 - maxC - minC) else: d / (maxC + minC)
  var h: float
  if maxC == r:
    h = ((g - b) / d + (if g < b: 6.0 else: 0.0)) / 6.0
  elif maxC == g:
    h = ((b - r) / d + 2.0) / 6.0
  else:
    h = ((r - g) / d + 4.0) / 6.0
  (h, s, l)

proc hslToHex(h, s, l: float): string =
  if s == 0.0:
    let v = int(round(l * 255.0))
    return formatHexRgb(v, v, v)
  let q = if l < 0.5: l * (1.0 + s) else: l + s - l * s
  let p = 2.0 * l - q
  proc hue2rgb(p, q, t0: float): float =
    var t = t0
    if t < 0.0: t += 1.0
    if t > 1.0: t -= 1.0
    if t < 1.0 / 6.0: return p + (q - p) * 6.0 * t
    if t < 0.5: return q
    if t < 2.0 / 3.0: return p + (q - p) * (2.0 / 3.0 - t) * 6.0
    p
  let r = int(round(hue2rgb(p, q, h + 1.0 / 3.0) * 255.0))
  let g = int(round(hue2rgb(p, q, h) * 255.0))
  let b = int(round(hue2rgb(p, q, h - 1.0 / 3.0) * 255.0))
  formatHexRgb(r, g, b)

proc readable*(colour: string, backdrops: proc (c: string): seq[string],
               dark: bool, minimum = 4.5): string =
  ## Nudges a colour's HSL lightness (same hue) by +/-0.002 until it reaches
  ## `minimum` contrast on every backdrop returned by `backdrops(candidate)`.
  ## A colour that already passes is returned unchanged.
  let (hue, saturation, startLightness) = rgbToHsl(parseHexRgb(colour))
  var lightness = startLightness
  var candidate = colour
  while true:
    var passes = true
    for backdrop in backdrops(candidate):
      if contrast(candidate, backdrop) < minimum:
        passes = false
        break
    if passes:
      break
    lightness += (if dark: 0.002 else: -0.002)
    if lightness < 0.0 or lightness > 1.0:
      break
    candidate = hslToHex(hue, saturation, lightness)
  candidate

proc accentRoles*(tokens: ThemeTokens, accent: string, dark: bool):
    tuple[text, fill: string] =
  ## Returns (text, fill) variants of an accent that meet 4.5:1 where text sits on them.
  ## `text` is for links, hover colours and chips on the theme's surfaces and their 14%
  ## tint; `fill` is for filled buttons and selections carrying `onAccent` text.
  let surfaces = @[tokens.bg, tokens.surface, tokens.surface2]
  let textBackdrops = proc (c: string): seq[string] =
    result = surfaces
    for surface in surfaces:
      result.add blend(c, surface, 0.14)
  let text = readable(accent, textBackdrops, dark)
  let onAccent = if dark: tokens.bg else: "#ffffff"
  let fill = readable(accent, proc (_: string): seq[string] = @[onAccent], dark)
  (text: text, fill: fill)
