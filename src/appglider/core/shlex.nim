## POSIX shell-style splitting and quoting compatible with Python's `shlex`.

import std/strutils

const
  Whitespace = {' ', '\t', '\r', '\n'}
  SafeChars = {
    '%', '+', ',', '-', '.', '/',
    '0'..'9', ':', '=', '@',
    'A'..'Z', '_', 'a'..'z',
  }

type
  LexState = enum
    stSpace
    stWord
    stSingle
    stDouble
    stEscape

proc shlexSplit*(s: string): seq[string] =
  ## Splits `s` using POSIX shell rules (`posix=True, comments=False`).
  ## Raises `ValueError` on unbalanced quotes or trailing backslash escapes.
  var
    token = ""
    quoted = false
    state = stSpace
    escapedState = stSpace

  for c in s:
    case state
    of stSpace:
      if c in Whitespace:
        discard
      elif c == '\\':
        escapedState = stWord
        state = stEscape
      elif c == '\'':
        state = stSingle
      elif c == '"':
        state = stDouble
      else:
        token.add c
        state = stWord
    of stSingle:
      quoted = true
      if c == '\'':
        state = stWord
      else:
        token.add c
    of stDouble:
      quoted = true
      if c == '"':
        state = stWord
      elif c == '\\':
        escapedState = stDouble
        state = stEscape
      else:
        token.add c
    of stEscape:
      # Inside double quotes only `\` and `"` lose their special meaning;
      # any other escaped character keeps its backslash.
      if escapedState == stDouble and c != '\\' and c != '"':
        token.add '\\'
      token.add c
      state = escapedState
    of stWord:
      if c in Whitespace:
        if token.len > 0 or quoted:
          result.add token
          token = ""
          quoted = false
        state = stSpace
      elif c == '\'':
        state = stSingle
      elif c == '"':
        state = stDouble
      elif c == '\\':
        escapedState = stWord
        state = stEscape
      else:
        token.add c

  case state
  of stSingle, stDouble:
    raise newException(ValueError, "No closing quotation")
  of stEscape:
    raise newException(ValueError, "No escaped character")
  of stSpace, stWord:
    if token.len > 0 or quoted:
      result.add token

proc shlexQuote*(s: string): string =
  ## Returns a shell-escaped version of `s`, matching Python's `shlex.quote`.
  if s.len == 0:
    return "''"
  var allSafe = true
  for c in s:
    if c notin SafeChars:
      allSafe = false
      break
  if allSafe:
    return s
  "'" & s.replace("'", "'\"'\"'") & "'"

proc shlexJoin*(args: openArray[string]): string =
  ## Joins `args` into a shell-escaped command string.
  for i, arg in args:
    if i > 0:
      result.add ' '
    result.add shlexQuote(arg)
