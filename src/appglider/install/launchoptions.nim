## Per-app launch arguments and environment variables, kept apart from the catalog.

import std/[json, os, tables, unicode]
import ../core/[shlex, storage]

const
  MaxArguments* = 32
  MaxVariables* = 32
  MaxValue* = 1024
  MaxFileBytes* = 1024 * 1024
  MaxAppIdLen* = 256

type
  LaunchOptions* = object
    arguments*: seq[string]
    environment*: seq[(string, string)]

proc isEmpty*(options: LaunchOptions): bool =
  ## True when neither arguments nor environment variables are set.
  options.arguments.len == 0 and options.environment.len == 0

proc isValidEnvName*(name: string): bool =
  ## Matches `[A-Za-z_][A-Za-z0-9_]{0,127}` without using a regex library.
  if name.len == 0 or name.len > 128:
    return false
  if name[0] notin {'A'..'Z', 'a'..'z', '_'}:
    return false
  for i in 1 ..< name.len:
    if name[i] notin {'A'..'Z', 'a'..'z', '0'..'9', '_'}:
      return false
  true

proc textLen(value: string): int =
  if validateUtf8(value) == -1: runeLen(value) else: value.len

proc isPlain(value: string): bool =
  if textLen(value) > MaxValue:
    return false
  for c in value:
    if ord(c) < 32 or ord(c) == 127:
      return false
  true

proc parseArguments*(text: string): seq[string] =
  ## Splits one line of arguments the way a shell would; raises `ValueError` with a reason.
  try:
    result = shlexSplit(text)
  except ValueError as e:
    raise newException(ValueError, "The arguments could not be read: " & e.msg & ".")
  if result.len > MaxArguments:
    raise newException(ValueError, "Use at most " & $MaxArguments & " arguments.")
  for arg in result:
    if not isPlain(arg):
      raise newException(ValueError, "Arguments must be plain text of up to 1024 characters.")

proc parseEnvironment*(text: string): seq[(string, string)] =
  ## Reads space-separated NAME=value pairs; a later pair replaces an earlier one.
  var words: seq[string]
  try:
    words = shlexSplit(text)
  except ValueError as e:
    raise newException(ValueError, "The environment could not be read: " & e.msg & ".")

  var variables = initOrderedTable[string, string]()
  for word in words:
    var eq = -1
    for i, c in word:
      if c == '=':
        eq = i
        break
    let name = if eq >= 0: word[0 ..< eq] else: word
    if eq < 0 or not isValidEnvName(name):
      raise newException(
        ValueError,
        "\"" & name & "\" is not a valid variable. Write NAME=value, with letters, " &
        "digits and underscores in the name."
      )
    let value = word[eq + 1 .. ^1]
    if not isPlain(value):
      raise newException(
        ValueError,
        "The value of " & name & " must be plain text of up to 1024 characters."
      )
    variables[name] = value

  if variables.len > MaxVariables:
    raise newException(ValueError, "Use at most " & $MaxVariables & " variables.")

  for name, value in variables:
    result.add (name, value)

proc formatArguments*(options: LaunchOptions): string =
  shlexJoin(options.arguments)

proc formatEnvironment*(options: LaunchOptions): string =
  for i, pair in options.environment:
    if i > 0:
      result.add ' '
    result.add shlexQuote(pair[0] & "=" & pair[1])

proc parseOptionsNode(data: JsonNode): LaunchOptions =
  if data == nil or data.kind != JObject:
    raise newException(ValueError, "Invalid launch options.")

  if data.hasKey("args"):
    let argsNode = data["args"]
    if argsNode.kind != JArray or argsNode.len > MaxArguments:
      raise newException(ValueError, "Invalid launch options.")
    for item in argsNode:
      if item.kind != JString or not isPlain(item.getStr):
        raise newException(ValueError, "Invalid launch options.")
      result.arguments.add item.getStr

  if data.hasKey("env"):
    let envNode = data["env"]
    if envNode.kind != JObject or envNode.len > MaxVariables:
      raise newException(ValueError, "Invalid launch options.")
    for name, val in envNode:
      if not isValidEnvName(name) or val.kind != JString or not isPlain(val.getStr):
        raise newException(ValueError, "Invalid launch options.")
      result.environment.add (name, val.getStr)

proc optionsJson*(options: OrderedTable[string, LaunchOptions]): JsonNode =
  ## Serializes launch options to the JSON shape `{"<id>": {"args": [...], "env": {...}}}`.
  result = newJObject()
  for key, value in options:
    let argsNode = newJArray()
    for arg in value.arguments:
      argsNode.add %arg
    let envNode = newJObject()
    for (name, val) in value.environment:
      envNode[name] = %val
    let entry = newJObject()
    entry["args"] = argsNode
    entry["env"] = envNode
    result[key] = entry

proc loadLaunchOptions*(path: string): OrderedTable[string, LaunchOptions] =
  ## Reads `launch-options.json`. Returns an empty table when missing; preserves the
  ## file on error and raises `ValueError` with the reason.
  result = initOrderedTable[string, LaunchOptions]()
  if not fileExists(path) and not dirExists(path) and not symlinkExists(path):
    return
  try:
    if getFileSize(path) > MaxFileBytes:
      raise newException(ValueError, "The launch options file is too large.")
    let raw = readFile(path)
    let data = parseJson(raw)
    if data.kind != JObject:
      raise newException(ValueError, "Invalid launch options.")
    for key, val in data:
      if textLen(key) > MaxAppIdLen:
        raise newException(ValueError, "Invalid launch options.")
      result[key] = parseOptionsNode(val)
  except OSError, IOError, ValueError:
    raise newException(
      ValueError,
      "Cannot read " & path & ". The file was preserved: " & getCurrentExceptionMsg()
    )

proc saveLaunchOptions*(path: string, options: OrderedTable[string, LaunchOptions]) =
  ## Atomically writes `options` to `path`.
  atomicJson(path, optionsJson(options))

proc setLaunchOptions*(path: string, appId: string, options: LaunchOptions) =
  ## Updates `appId` in `path`, keeping existing entries and preserving corrupt files on error.
  if textLen(appId) > MaxAppIdLen:
    raise newException(ValueError, "Invalid launch options.")
  var saved = loadLaunchOptions(path)
  if not options.isEmpty:
    saved[appId] = options
  else:
    saved.del(appId)
  if saved.len > 0 or fileExists(path):
    saveLaunchOptions(path, saved)
