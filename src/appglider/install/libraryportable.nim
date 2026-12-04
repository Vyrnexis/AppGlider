## The AppImage portable-mode folders, and saving a new active file together with them.
## Part of `install/library`.

import std/[sequtils, tables]
import ../core/catalog
import ./[librarycore, libraryprefs, libraryregistry, records]

const
  PortableSuffixes* = [".home", ".config"]  ## folders next to an AppImage in portable mode

# --- portable folders --------------------------------------------------------------------

proc portableMoves*(source, target: string): seq[(string, string)] =
  ## The AppImage portable-mode folders next to `source` and where they would go.
  ##
  ## The AppImage runtime uses `<file>.home` and `<file>.config` next to the file as the
  ## app's home and settings folders. Each version has its own folder, so these follow the
  ## active version, as settings in ~/.config are shared by every version. A folder that
  ## already exists at the target is never overwritten; both are then left as they are.
  for suffix in PortableSuffixes:
    let folder = source & suffix
    let moved = target & suffix
    if folder != moved and isDir(folder) and not isLink(folder) and not lexists(moved):
      result.add (folder, moved)

proc requireClosed*(lib: Library, app: App, source, target, purpose: string) =
  ## Raises `AppRunning` when portable data would move from a running app. Extension point.
  if portableMoves(source, target).len > 0 and lib.isRunning(source):
    let error = newException(AppRunning,
      "Close " & app.name & " first: its portable data moves to " & purpose & ".")
    error.appId = app.id
    raise error

proc undoMoves(lib: Library, moves: seq[(string, string)]) =
  for i in countdown(moves.high, 0):
    try: renamePath(moves[i][1], moves[i][0])
    except OSError: discard

proc carryPortable(lib: Library, app: App, source, target, purpose: string
                  ): seq[(string, string)] =
  ## Moves the portable-mode folders; returns the moves so a failed next step can undo them.
  lib.requireClosed(app, source, target, purpose)
  try:
    for (folder, moved) in portableMoves(source, target):
      lib.inject("rename", folder)
      renamePath(folder, moved)
      result.add (folder, moved)
  except OSError, IOError:
    lib.undoMoves(result)
    raise

proc commitActive*(lib: Library, app: App, records: var OrderedTable[string, Installed],
                   installed: Installed, source, purpose: string) =
  ## Saves `installed` as the app's active file, moving portable data from `source` ("" for
  ## none). An app added from a file is named after the file in use, so its entry follows.
  ## When saving fails, the folders are moved back and the entry is restored.
  ## Extension point.
  records[app.id] = installed
  let moved = if source.len == 0: @[] else: lib.carryPortable(app, source, installed.path, purpose)
  let known = lib.apps
  let renamed = app.manual and nameOf(installed.path) != app.file
  try:
    if renamed:
      lib.saveRepositories(known.mapIt(
        if it.id == app.id: (var changed = it; changed.file = nameOf(installed.path); changed)
        else: it))
    lib.saveRecords(records)
  except CatchableError:
    lib.undoMoves(moved)
    if renamed: lib.saveRepositories(known)
    raise
