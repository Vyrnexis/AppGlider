## Small drawing and formatting helpers shared by the UI modules.

import ./toolkit
import ./[theme, tokens, viewlogic]

export viewlogic.primaryButtonLabel, viewlogic.appInitial, viewlogic.formatBytes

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

proc badgePaletteColor*(at: AppTheme, appId: string): string =
  badgeColorHex(appId, at.dark)
