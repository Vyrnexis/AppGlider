## Small drawing and formatting helpers shared by the UI modules.

import std/strutils
import nimvcl
import ./[theme, tokens]

proc blendedBg*(fgHex, bgHex: string, alpha: float): Color =
  parseColor(blend(fgHex, bgHex, alpha))

proc stateColorHex*(at: AppTheme, state: string): string =
  case state
  of "ok": at.tokens.ok
  of "update", "build": at.tokens.warn
  of "held": at.tokens.held
  of "failed", "missing": at.tokens.danger
  of "busy", "preview": at.accentText.toHex
  else: at.tokens.muted

proc stateColor*(at: AppTheme, state: string): Color =
  case state
  of "ok": at.ok
  of "update", "build": at.warn
  of "held": at.held
  of "failed", "missing": at.danger
  of "busy", "preview": at.accentText
  else: at.muted

proc primaryButtonLabel*(mode: string): string =
  case mode
  of "update": "Update"
  of "build": "Choose build"
  of "launch": "Launch"
  of "install": "Install"
  of "reinstall": "Reinstall"
  of "replace": "Replace…"
  of "cancel": "Cancel"
  else: "Launch"

proc appInitial*(name: string): string =
  for ch in name:
    if ch in {'A'..'Z', 'a'..'z', '0'..'9'}:
      return $ch.toUpperAscii
  if name.len > 0: $name[0] else: "A"

proc badgePaletteColor*(at: AppTheme, appId: string): string =
  const darkPalette = ["#8fb3ff", "#6fcf97", "#f0b860", "#c7a6ff", "#4fc8c8", "#ff8a8a"]
  const lightPalette = ["#3563d8", "#1f8a4c", "#9a6512", "#7044c4", "#0f7c80", "#b22b2b"]
  var h = 0'u32
  for ch in appId:
    h = h * 31'u32 + uint32(ord(ch))
  let idx = int(h mod uint32(darkPalette.len))
  if at.dark: darkPalette[idx] else: lightPalette[idx]

proc formatBytes*(bytes: int64): string =
  let b = max(bytes, 0'i64)
  if b < 1024:
    return $b & " B"
  let kb = float(b) / 1024.0
  if kb < 1024.0:
    return formatFloat(kb, ffDecimal, 1) & " KB"
  let mb = kb / 1024.0
  if mb < 1024.0:
    return formatFloat(mb, ffDecimal, 1) & " MB"
  let gb = mb / 1024.0
  formatFloat(gb, ffDecimal, 2) & " GB"
