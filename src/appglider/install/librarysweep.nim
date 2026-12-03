## Sweeping what a crash or an interrupted change left behind. Part of `install/library`.

import std/[json, options, os, posix, sequtils, strutils, tables, times]
import ../core/[cancel, catalog]
import ./[librarycore, libraryprefs, libraryregistry, libraryretire, records]

const
  StaleStageSeconds* = 24 * 60 * 60

# --- stale leftovers ---------------------------------------------------------------------

proc mtimeSeconds(info: Stat): float =
  float(info.st_mtim.tv_sec) + float(info.st_mtim.tv_nsec) / 1e9

proc isStaleFile(path: string, now: float): bool =
  var info: Stat
  if lstat(path.cstring, info) != 0: return false
  S_ISREG(info.st_mode) and now - mtimeSeconds(info) > StaleStageSeconds

proc isStageName(name: string): bool =
  name.startsWith(".download-") or name.startsWith(".uninstall-") or
    (name.startsWith(".appglider-") and name.endsWith(".part"))

proc clearStaleStages*(lib: Library, root: string) =
  # Interrupted downloads leave hidden staging files; only old regular files qualify.
  let now = epochTime()
  try:
    for name in dirNames(root):
      if name.startsWith(".download-") and isStaleFile(root / name, now):
        removeFile(root / name)
  except OSError: discard

proc ownedRoots(lib: Library, app: App, record: Option[Installed]): seq[string] =
  var candidates = @[lib.appsDir / app.id, resolved(lib.appsDir) / app.id]
  if record.isSome and record.get.managed:
    let item = record.get
    for reference in @[item.path, item.previous] & item.retired:
      if reference.len > 0: candidates.add parentDir(parentDir(reference))
  for root in candidates:
    if root notin result and nameOf(root) == app.id and not isLink(root) and isDir(root) and
        hasMarker(root, app):
      result.add root

proc sweepVersionFolder(lib: Library, app: App, folder: string, record: Option[Installed],
                        now: float): int =
  var names: seq[string]
  try: names = dirNames(folder)
  except OSError: return 0
  for name in names:
    if name.startsWith(".appglider-") and name.endsWith(".part") and
        isStaleFile(folder / name, now):
      try:
        removeFile(folder / name)
        inc result
      except OSError: discard
  for name in names:
    let stage = folder / name
    if not name.startsWith(".uninstall-") or not isStaleFile(stage, now): continue
    var target = ""
    if record.isSome and record.get.managed:
      for path in [record.get.path, record.get.previous]:
        if path.len > 0 and parentDir(path) == folder and not lexists(path):
          target = path
          break
    try:
      var info: Stat
      if lstat(stage.cstring, info) != 0: raiseLast(stage)
      if target.len > 0 and info.st_size > 0:
        discard lib.owned(app, target)
        renamePath(stage, target)
      else:
        removeFile(stage)
      inc result
    except OSError, ValueError: discard
  try:
    var info: Stat
    if lstat(folder.cstring, info) != 0: raiseLast(folder)
    if result > 0 or now - mtimeSeconds(info) > StaleStageSeconds:
      if rmdir(folder.cstring) != 0: raiseLast(folder)
  except OSError: discard

proc sweepAppRoot(lib: Library, app: App, root: string, record: Option[Installed],
                  now: float): int =
  try:
    for name in dirNames(root):
      let entry = root / name
      if name.startsWith(".download-") or (name.startsWith(".appglider-") and name.endsWith(".part")):
        if isStaleFile(entry, now):
          try:
            removeFile(entry)
            inc result
          except OSError: discard
      elif not isLink(entry) and isDir(entry) and validVersionFolder(name):
        result += lib.sweepVersionFolder(app, entry, record, now)
  except OSError: discard
  if record.isNone and (result > 0 or isStaleFile(root / MarkerFile, now)):
    lib.removeEmptyRoot(root)

proc sweepAbandonedManualRoot(lib: Library, root: string, now: float): int =
  let marker = root / MarkerFile
  try:
    if not isStaleFile(marker, now): return 0
    if readFile(marker) != "AppGlider\n" & nameOf(root) & "\n\n": return 0
    var stages, folders: seq[string]
    for name in dirNames(root):
      let entry = root / name
      if name == MarkerFile: continue
      if isStageName(name) and isStaleFile(entry, now):
        stages.add entry
      elif not isLink(entry) and isDir(entry) and validVersionFolder(name):
        let children = dirNames(entry)
        if children.len == 0:
          var info: Stat
          if lstat(entry.cstring, info) != 0: raiseLast(entry)
          if now - mtimeSeconds(info) <= StaleStageSeconds: return 0
          folders.add entry
        elif children.allIt(isStageName(it) and isStaleFile(entry / it, now)):
          for child in children: stages.add entry / child
          folders.add entry
        else:
          return 0
      else:
        return 0
    for stage in stages: removeFile(stage)
    for folder in folders: removeDir(folder)
    removeFile(marker)
    removeDir(root)
    return max(1, stages.len)
  except OSError, IOError: return 0

proc cleanupStale*(lib: Library, cancel: CancelToken = nil): int =
  ## Sweeps stale crash leftovers in owned folders and next to the running AppImage.
  ## Run it in a background worker at startup; returns how many leftovers were handled.
  if cancel.isCancelled: return 0
  let now = epochTime()
  try:
    libLocked(lib):
      let known = lib.apps
      var records = lib.records
      let saved = lib.sharedEntries
      for app in known:
        if cancel.isCancelled: return result
        var record = if app.id in records: some(records[app.id]) else: none(Installed)
        if record.isSome and record.get.managed and record.get.retired.len > 0:
          let before = record.get.retired.len
          record = some(lib.retireFiles(app, record.get, record.get.retired, addr records))
          result += before - record.get.retired.len
        for root in lib.ownedRoots(app, record):
          result += lib.sweepAppRoot(app, root, record, now)
      for appsDir in uniquePaths([lib.appsDir, resolved(lib.appsDir)]):
        if isLink(appsDir) or not isDir(appsDir): continue
        for name in dirNames(appsDir):
          if cancel.isCancelled: return result
          let root = appsDir / name
          if isManualId(name) and not known.anyIt(it.id == name) and not saved.hasKey(name) and
              not isLink(root) and isDir(root):
            result += lib.sweepAbandonedManualRoot(root, now)
  except OSError, IOError, ValueError: discard
  let image = if lib.runningImage != nil: lib.runningImage() else: ""
  if image.len > 0 and not isLink(parentDir(image)) and isDir(parentDir(image)):
    try:
      for name in dirNames(parentDir(image)):
        if cancel.isCancelled: break
        let stage = parentDir(image) / name
        if name.startsWith(".AppGlider-update-") and stage != image and isStaleFile(stage, now):
          try:
            removeFile(stage)
            inc result
          except OSError: discard
    except OSError: discard
