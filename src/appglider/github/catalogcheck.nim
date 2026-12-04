## Checks community catalog files before they are merged
## (`appglider_cli check-catalog`).
##
## For each file this confirms that it parses with no skipped entry, that no app
## is also in the built-in example catalog, and, for every app, that the
## repository exists and has a release with an AppImage that AppGlider would
## install. It asks GitHub only for release information, using AppGlider's own
## release discovery; no AppImage is downloaded, and nothing is written outside a
## temporary folder. A token in the environment is sent to GitHub's API only, for
## its larger request limit.

import std/[options, os, sets, strutils, tempfiles, unicode]
import ../core/[catalog, catalogfile]
import ./[assets, http, releaseinfo]

const
  ExitOk* = 0
  ExitProblems* = 1
  ExitLimited* = 2
    ## GitHub's request limit stopped the check; run it again later.
  CheckUsage* = "Usage: appglider check-catalog CATALOG.toml [CATALOG.toml ...]"
  ChooseBuild* = "several x86_64 AppImages are published; add build = \"…\" to choose one"
  NoAppImage = "no x86_64 AppImage that AppGlider can install was found"
  MaxReason = 300

type
  Say* = proc (line: string) {.closure.}

  Discover* = proc (app: App, cacheDir: string): ReleaseInfo {.closure.}
    ## Finds the releases of an app. Tests put their own here.

proc exampleRepos*(): HashSet[string] =
  ## The repositories of the built-in example catalog, in lower case.
  for entry in parse(ExampleCatalogText).entries:
    result.incl entry.repo.toLowerAscii

proc discoverWith*(client: GitHubClient): Discover =
  ## Release discovery through `client`, always asking GitHub afresh.
  result = proc (app: App, cacheDir: string): ReleaseInfo =
    client.discoverReleases(app, nil, cacheDir, force = true)

proc shortened(text: string): string =
  if text.runeLen > MaxReason: text.runeSubStr(0, MaxReason) else: text

proc entryProblem*(entry: CatalogEntry, cacheDir: string, discover: Discover): string =
  ## Why this app cannot be installed, or an empty string when it can.
  ## Raises `RateLimited` when GitHub's request limit is reached.
  var info: ReleaseInfo
  try:
    let app = customApp(entry.repo, entry.name, not entry.stableOnly, entry.build,
                        entry.description)
    info = discover(app, cacheDir)
  except RateLimited as limited:
    raise limited
  except RepositoryMoved as moved:
    return "the repository moved to " & moved.newRepo & "; update repo to the new address"
  except BuildChoiceRequired:
    return ChooseBuild
  except ValueError as error:  # includes Unreachable
    return shortened(error.msg)
  let choice = info.choice(not entry.stableOnly)
  if choice.isNone: return info.error(not entry.stableOnly)
  if choice.get.buildRequired: return ChooseBuild
  if choice.get.release.isNone:
    return if choice.get.error.len > 0: choice.get.error else: NoAppImage

proc checkFile*(path: string, builtin: HashSet[string], cacheDir: string,
                discover: Discover, say: Say): tuple[passed, problems: int] =
  ## Checks one catalog file: the apps that passed and the problems found.
  ## Raises `RateLimited` when GitHub's request limit is reached.
  say(path)
  var parsed: ParsedCatalog
  try:
    parsed = catalogfile.read(path)
  except CatalogError as error:
    say("  PROBLEM  the file cannot be used: " & error.msg)
    return (0, 1)
  for skipped in parsed.skipped:
    say("  PROBLEM  " & skipped)
    inc result.problems
  for entry in parsed.entries:
    let problem =
      if entry.repo.toLowerAscii in builtin: "already in the built-in example catalog"
      else: entryProblem(entry, cacheDir, discover)
    if problem.len > 0:
      say("  PROBLEM  " & entry.repo & ": " & problem)
      inc result.problems
    else:
      say("  OK       " & entry.repo)
      inc result.passed

proc checkCatalogs*(paths: openArray[string], discover: Discover, say: Say): int =
  ## Checks the files and returns the exit status: `ExitOk` when everything
  ## passes, `ExitProblems` when an entry has a problem, `ExitLimited` when
  ## GitHub's request limit stopped the check.
  if paths.len == 0:
    say(CheckUsage)
    return ExitProblems
  let builtin = exampleRepos()
  var passed, problems = 0
  let folder = createTempDir("appglider-catalog-check-", "")
  try:
    for path in paths:
      try:
        let (ok, bad) = checkFile(path, builtin, folder, discover, say)
        passed += ok
        problems += bad
      except RateLimited as error:
        say("WARNING  GitHub's request limit was reached: " & error.msg)
        say("The check is incomplete. Run it again later; this is not a pass.")
        return ExitLimited
  finally:
    removeDir(folder)
  say($passed & " passed, " & $problems & " with problems.")
  if problems > 0: ExitProblems else: ExitOk

proc runCatalogCheck*(paths: openArray[string], say: Say): int =
  ## `checkCatalogs` against GitHub itself. The client keeps no files of its own,
  ## and the user's library is never opened.
  let client = newGitHubClient("", useToken = true)
  try:
    checkCatalogs(paths, discoverWith(client), say)
  finally:
    free(client)
