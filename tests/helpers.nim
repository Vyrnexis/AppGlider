## Shared test helpers. Every test works in a fresh temporary folder and never
## touches the real HOME, data folder or menu entries.

import std/[os, tempfiles]
import appglider/core/cancel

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

proc cancelOnceStarted*(job: (CancelToken, string)) {.thread.} =
  ## Cancels the token once the file a fake tool creates appears, or after 10 s.
  for _ in 0 ..< 1000:
    if fileExists(job[1]): break
    sleep(10)
  job[0].cancel()
