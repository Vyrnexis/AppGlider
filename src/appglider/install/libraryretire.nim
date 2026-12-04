## Deleting AppImages and folders AppGlider owns, once nothing needs them. Part of
## `install/library`.

import std/[os, posix, sets, tables]
import ../core/catalog
import ./[librarycore, libraryregistry, records]

proc removeEmptyRoot*(lib: Library, root: string) =
  ## Drops the ownership marker and folder only when nothing else is left inside.
  ## Extension point.
  try:
    if dirNames(root) == @[MarkerFile]:
      removeFile(root / MarkerFile)
      removeDir(root)
  except OSError: discard

proc removeFileChecked*(lib: Library, path: string) =
  ## Unlinks one file; an `OSError` from the hook or the system is passed on.
  lib.inject("unlink", path)
  removeFile(path)

proc removeClosedFile(lib: Library, app: App, path: string, running: bool) =
  ## Deletes an owned AppImage unless it was found `running`.
  if running:
    let error = newException(AppRunning,
      app.name & " is running. Close it before removing this version.")
    error.appId = app.id
    raise error
  lib.removeFileChecked(path)
  try:
    if rmdir(parentDir(path).cstring) != 0: raiseLast(path)
  except OSError: discard

proc removeAppFile*(lib: Library, app: App, path: string) =
  ## Deletes one superseded AppImage when it is closed. Extension point.
  discard lib.owned(app, path)
  lib.removeClosedFile(app, path, lib.isRunning(path))

proc retireFiles*(lib: Library, app: App, installed: Installed, candidates: openArray[string],
                  records: ptr OrderedTable[string, Installed] = nil): Installed =
  ## Deletes superseded copies when closed; keeps any still-running ones tracked.
  ## Extension point.
  var superseded: seq[string]
  for path in uniquePaths(candidates):
    if path == installed.path or path == installed.previous: continue
    try: discard lib.owned(app, path)
    except ValueError: continue
    superseded.add path
  let busy = lib.runningAmong(superseded)
  var remaining: seq[string]
  for path in superseded:
    try:
      discard lib.owned(app, path)  # checked again right before deleting
      lib.removeClosedFile(app, path, path in busy)
    except OSError, IOError, ValueError:
      if isFile(path): remaining.add path
  result = installed
  if remaining != installed.retired:
    result.retired = remaining
    try:
      if records != nil:
        records[][app.id] = result
        lib.saveRecords(records[])
      else:
        var current = lib.records
        current[app.id] = result
        lib.saveRecords(current)
    except OSError, IOError, ValueError: discard
