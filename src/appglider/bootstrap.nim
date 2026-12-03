## Shared runtime bootstrap for the GUI and CLI entry points (no UI dependencies).

import std/[options, os]
import ./core/[preferences, qtini]
import ./github/http
import ./install/[library, selfupdate]

export qtini.settingsPath

proc dataDir*(): string =
  ## $XDG_DATA_HOME (default ~/.local/share) / appglider.
  var base = getEnv("XDG_DATA_HOME")
  if base.len == 0 or not base.isAbsolute:
    base = getHomeDir() / ".local" / "share"
  base / "appglider"

proc openLibrary*(dataDir: string, settings: QtIni): tuple[lib: Library, client: GitHubClient] =
  ## Opens the Library and GitHubClient configured from `settings`.
  let appsDir = installFolder(settings, dataDir / "apps")
  let cmds = installCommands(settings)

  let lib = newLibrary(dataDir, appsDir)
  let client = newGitHubClient(lib.cacheDir, useToken = true)
  lib.setInstallCommands(cmds)
  lib.runningImage = proc (): string = selfupdate.runningImage().get("")
  lib.useClient(client)
  (lib, client)
