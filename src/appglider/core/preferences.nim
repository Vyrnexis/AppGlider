## Appearance, update-check and saved library settings, stored in the same
## AppGlider.conf the Python app uses (see qtini). Reading never writes.
## Lists and maps are JSON text, written the way Python's json.dumps does.

import std/[algorithm, json, sets, strutils, tables, unicode]
import qtini

type
  Accent* = tuple[dark, light: string]  ## the accent colour in each theme

  InstallCommands* = object
    before*, after*: string  ## command lines run around an install; "" is off

const
  SystemTheme* = "System"
  ThemeChoices* = [SystemTheme, "Light", "Dark"]
  Accents* = {
    "Blue": (dark: "#8fb3ff", light: "#3563d8"),
    "Green": (dark: "#6fcf97", light: "#1f8a4c"),
    "Amber": (dark: "#d9a35b", light: "#9a6512"),
    "Teal": (dark: "#4fc8c8", light: "#0f7c80")}  ## in menu order
  DefaultAccent* = "Blue"
  CheckIntervals* = [
    (label: "Every hour", hours: 1),
    (label: "Every 3 hours", hours: 3),
    (label: "Every 6 hours", hours: 6),
    (label: "Every 12 hours", hours: 12),
    (label: "Every 24 hours", hours: 24),
    (label: "Only when I choose", hours: 0)]
  DefaultCheckHours* = 6
  MaxPinned* = 100

  ThemeKey* = "appearance/theme"
  AccentKey* = "appearance/accent"
  CheckIntervalKey* = "General/check-interval-hours"
  CloseToTrayKey* = "General/close-to-tray"
  BeforeCommandKey* = "install/before-command"
  AfterCommandKey* = "install/after-command"
  InstallFolderKey* = "installation/folder"
  NotifyUpdatesKey* = "notifications/updates"
  NotifiedKey* = "notifications/seen"
  DismissedKey* = "banners/dismissed"
  PinnedKey* = "library/pinned"
  OrderKey* = "library/order"
  SortKey* = "library/sort"
  FirstHideKey* = "tray/hint-seen"
  SelfReadyKey* = "selfupdate/ready"
  SelfReplacedKey* = "selfupdate/replaced"
  SelfVersionKey* = "selfupdate/version"
  SelfMovedKey* = "selfupdate/moved"
  NotifySelfId* = "AppGlider:self"  ## key of AppGlider itself in the version maps

proc isAccent(name: string): bool =
  for (n, _) in Accents:
    if n == name: return true

proc accentColors*(name: string): Accent =
  ## The colours of a known accent; the default accent for any other name.
  for (n, c) in Accents:
    if n == name: return c
  Accents[0][1]

# ----------------------------------------------------------- appearance

proc appearanceChoice*(s: QtIni): tuple[theme, accent: string] =
  ## The saved (theme, accent), mapping retired themes and accents.
  var theme = s.getStr(ThemeKey, SystemTheme)
  var accent = s.getStr(AccentKey, "")
  if accent == "Clay": accent = "Amber"
  case theme
  of "Forest":
    theme = "Dark"
    if not accent.isAccent: accent = "Green"
  of "Earthy", "Sandstone":
    theme = "Dark"
    if not accent.isAccent: accent = "Amber"
  else: discard
  if theme notin ThemeChoices: theme = SystemTheme
  (theme, if accent.isAccent: accent else: DefaultAccent)

proc setAppearance*(s: var QtIni, theme, accent: string) =
  s.setStr(ThemeKey, theme)
  s.setStr(AccentKey, accent)

proc checkIntervalHours*(s: QtIni): int =
  ## Hours between scheduled update checks; 0 means only when asked.
  let hours = s.getInt(CheckIntervalKey, DefaultCheckHours)
  for c in CheckIntervals:
    if c.hours == hours: return hours
  DefaultCheckHours

proc setCheckIntervalHours*(s: var QtIni, hours: int) =
  s.setInt(CheckIntervalKey, hours)

proc closeToTray*(s: QtIni): bool = s.getBool(CloseToTrayKey, true)
proc setCloseToTray*(s: var QtIni, on: bool) = s.setBool(CloseToTrayKey, on)

proc notifyUpdates*(s: QtIni): bool = s.getBool(NotifyUpdatesKey, false)
proc setNotifyUpdates*(s: var QtIni, on: bool) = s.setBool(NotifyUpdatesKey, on)

proc firstHideSeen*(s: QtIni): bool = s.getBool(FirstHideKey, false)
proc setFirstHideSeen*(s: var QtIni, on: bool) = s.setBool(FirstHideKey, on)

proc installFolder*(s: QtIni, default: string): string =
  s.getStr(InstallFolderKey, default)

proc setInstallFolder*(s: var QtIni, folder: string) =
  s.setStr(InstallFolderKey, folder)

# ------------------------------------------------------- install commands

proc commandText(s: QtIni, key: string): string =
  ## A command line, trimmed; anything that is not one plain string is off.
  if s.kind(key) == vkString: s.getStr(key).strip() else: ""

proc installCommands*(s: QtIni): InstallCommands =
  InstallCommands(before: s.commandText(BeforeCommandKey),
                  after: s.commandText(AfterCommandKey))

proc setInstallCommands*(s: var QtIni, c: InstallCommands) =
  s.setStr(BeforeCommandKey, c.before)
  s.setStr(AfterCommandKey, c.after)

# ------------------------------------------------------------ JSON text

proc pyJsonString(s: string): string =
  ## A JSON string like Python's json.dumps (non-ASCII as \uXXXX).
  result = "\""
  for r in s.runes:
    let c = int(r)
    case c
    of ord('"'): result.add "\\\""
    of ord('\\'): result.add "\\\\"
    of ord('\n'): result.add "\\n"
    of ord('\r'): result.add "\\r"
    of ord('\t'): result.add "\\t"
    of 8: result.add "\\b"
    of 12: result.add "\\f"
    else:
      if c in 0x20 .. 0x7E:
        result.add chr(c)
      elif c < 0x10000:
        result.add "\\u" & toHex(c, 4).toLowerAscii
      else:
        let v = c - 0x10000
        result.add "\\u" & toHex(0xD800 + (v shr 10), 4).toLowerAscii
        result.add "\\u" & toHex(0xDC00 + (v and 0x3FF), 4).toLowerAscii
  result.add '"'

proc jsonList*(items: openArray[string]): string =
  ## `["a", "b"]`, as Python writes it.
  var parts: seq[string]
  for it in items: parts.add pyJsonString(it)
  "[" & parts.join(", ") & "]"

proc jsonMap*(pairs: openArray[(string, string)]): string =
  ## `{"a": "b"}`, as Python writes it.
  var parts: seq[string]
  for (k, v) in pairs: parts.add pyJsonString(k) & ": " & pyJsonString(v)
  "{" & parts.join(", ") & "}"

proc readJson(s: QtIni, key, default: string): JsonNode =
  ## The parsed value, or nil when it is not valid JSON.
  try:
    parseJson(s.getStr(key, default))
  except ValueError, JsonParsingError:
    nil

proc stringList(s: QtIni, key: string): seq[string] =
  ## Items of a JSON list of short strings; anything else counts as none.
  let node = s.readJson(key, "[]")
  if node.isNil or node.kind != JArray: return
  for item in node:
    if item.kind != JString: return @[]
  for item in node:
    let t = item.getStr
    if t.runeLen <= 256: result.add t

proc pinnedApps*(s: QtIni): HashSet[string] =
  ## Ids of the apps pinned to the top.
  for id in s.stringList(PinnedKey): result.incl id

proc setPinnedApps*(s: var QtIni, ids: HashSet[string]) =
  var sorted: seq[string]
  for id in ids: sorted.add id
  sorted.sort(system.cmp)
  s.setStr(PinnedKey, jsonList(sorted))

proc customOrder*(s: QtIni): seq[string] =
  ## Ids in the order the user dragged them into, without repeats.
  var seen = initHashSet[string]()
  for id in s.stringList(OrderKey):
    if not seen.containsOrIncl(id): result.add id

proc setCustomOrder*(s: var QtIni, ids: openArray[string]) =
  s.setStr(OrderKey, jsonList(ids))

proc versions(s: QtIni, key: string): OrderedTable[string, string] =
  result = initOrderedTable[string, string]()
  let node = s.readJson(key, "{}")
  if node.isNil or node.kind != JObject: return
  for k, v in node:
    if v.kind == JString and k.runeLen <= 256 and v.getStr.runeLen <= 128:
      result[k] = v.getStr

proc setVersions(s: var QtIni, key: string, map: OrderedTable[string, string]) =
  var pairs: seq[(string, string)]
  for k, v in map: pairs.add (k, v)
  s.setStr(key, jsonMap(pairs))

proc notifiedVersions*(s: QtIni): OrderedTable[string, string] =
  ## Update versions the user was already told about, by app id.
  s.versions(NotifiedKey)

proc setNotifiedVersions*(s: var QtIni, map: OrderedTable[string, string]) =
  s.setVersions(NotifiedKey, map)

proc dismissedVersions*(s: QtIni): OrderedTable[string, string] =
  ## Update versions whose banner the user closed, by app id.
  s.versions(DismissedKey)

proc setDismissedVersions*(s: var QtIni, map: OrderedTable[string, string]) =
  s.setVersions(DismissedKey, map)

proc legacySort*(s: QtIni): string =
  ## The old Sort choice, "" when there is none.
  if s.contains(SortKey): s.getStr(SortKey, "name") else: ""

proc forgetLegacySort*(s: var QtIni) = s.remove(SortKey)

# ------------------------------------------------------------ self update

proc selfReady*(s: QtIni): string = s.getStr(SelfReadyKey)
proc selfReplaced*(s: QtIni): string = s.getStr(SelfReplacedKey)
proc selfVersion*(s: QtIni): string = s.getStr(SelfVersionKey)
proc selfMoved*(s: QtIni): bool = s.getBool(SelfMovedKey, false)

proc setSelfReady*(s: var QtIni, path: string) = s.setStr(SelfReadyKey, path)
proc setSelfReplaced*(s: var QtIni, path: string) = s.setStr(SelfReplacedKey, path)
proc setSelfVersion*(s: var QtIni, version: string) = s.setStr(SelfVersionKey, version)
proc setSelfMoved*(s: var QtIni, on: bool) = s.setBool(SelfMovedKey, on)

proc recordSelfUpdate*(s: var QtIni, old, new, version: string) =
  ## Remembers a downloaded update: the file it replaces, the new file and its version.
  s.setSelfReplaced(old)
  s.setSelfReady(new)
  s.setSelfVersion(version)
  s.remove(SelfMovedKey)

proc recordSelfMove*(s: var QtIni, old, new: string) =
  ## Remembers a move to another folder, so the next start removes the file left behind.
  s.setSelfReplaced(old)
  s.setSelfReady(new)
  s.setSelfMoved(true)
  s.remove(SelfVersionKey)

proc forgetSelfUpdate*(s: var QtIni, keys: varargs[string]) =
  ## Drops the given selfupdate keys, or all of them when none are named.
  if keys.len == 0:
    for k in [SelfReadyKey, SelfReplacedKey, SelfVersionKey, SelfMovedKey]:
      s.remove(k)
  else:
    for k in keys: s.remove(k)
