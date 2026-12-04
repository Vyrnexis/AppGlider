## Shared path helpers.

import std/[os, posix, strutils, tables]

const MaxSymlinkHops = 40

type
  Step = object
    isMarker: bool
    text: string

proc readLinkRaw(path: string, target: var string): bool =
  var size = 1024
  while size <= 65536:
    var buf = newString(size)
    let n = posix.readlink(path.cstring, buf.cstring, size)
    if n < 0:
      return false
    if n < size:
      buf.setLen(n)
      target = move(buf)
      return true
    size *= 2
  false

proc resolvePath*(path: string): string =
  ## Resolves symlinks component by component while keeping missing tails,
  ## matching Python's non-strict `pathlib.Path.resolve()`.
  var cur =
    if path.startsWith('/'): "/"
    else: getCurrentDir()
  var rest: seq[Step]
  let parts = path.split('/')
  for i in countdown(parts.high, 0):
    rest.add(Step(isMarker: false, text: parts[i]))

  var seen = initTable[string, string]()
  var hops = 0
  var capped = false

  while rest.len > 0:
    let step = rest.pop()
    if step.isMarker:
      if not capped:
        seen[step.text] = cur
      continue
    let name = step.text
    if name.len == 0 or name == ".":
      continue
    if name == "..":
      let slash = cur.rfind('/')
      cur = if slash <= 0: "/" else: cur[0 ..< slash]
      continue
    let nextPath = if cur == "/": "/" & name else: cur & "/" & name
    if not capped and nextPath in seen:
      let cached = seen[nextPath]
      if cached.len > 0:
        cur = cached
      else:
        cur = nextPath
      continue
    if hops < MaxSymlinkHops:
      var target: string
      if readLinkRaw(nextPath, target):
        inc hops
        if target.startsWith('/'):
          cur = "/"
        seen[nextPath] = ""
        rest.add(Step(isMarker: true, text: nextPath))
        let targetParts = target.split('/')
        for i in countdown(targetParts.high, 0):
          rest.add(Step(isMarker: false, text: targetParts[i]))
        continue
    else:
      capped = true
    cur = nextPath

  cur
