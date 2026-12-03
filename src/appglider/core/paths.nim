## Shared path helpers.

import std/os

proc resolvePath*(path: string): string =
  ## Resolves symlinks on existing ancestors while keeping non-existent tails,
  ## matching Python's `Path.resolve()`.
  let absPath = normalizedPath(absolutePath(path))
  try:
    return expandFilename(absPath)
  except OSError:
    discard
  var cur = absPath
  var tail: seq[string]
  while cur.len > 0:
    let (parent, name) = splitPath(cur)
    if name.len > 0:
      tail.add(name)
    if parent.len == 0 or parent == cur:
      break
    cur = parent
    try:
      var resolved = expandFilename(cur)
      for i in countdown(tail.high, 0):
        resolved = resolved / tail[i]
      return resolved
    except OSError:
      discard
  absPath
