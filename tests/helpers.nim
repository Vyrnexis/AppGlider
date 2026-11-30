## Shared test helpers. Every test works in a fresh temporary folder and never
## touches the real HOME, data folder or menu entries.

import std/[os, tempfiles]

proc tempRoot*(prefix = "appglider-test-"): string =
  ## A new empty folder; remove it with `removeDir` when the test ends.
  createTempDir(prefix, "")

template withTempRoot*(name, body: untyped) =
  let name = tempRoot()
  try:
    body
  finally:
    removeDir(name)

proc fixture*(name: string): string =
  currentSourcePath().parentDir / "fixtures" / name

proc readFixture*(name: string): string = readFile(fixture(name))
