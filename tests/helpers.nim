## Shared test helpers. Every test works in a fresh temporary folder and never
## touches the real HOME, data folder or menu entries.

import std/[net, options, os, tempfiles]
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

proc applyEnv*(pairs: openArray[(string, Option[string])]): seq[(string, Option[string])] =
  ## Sets each variable, or deletes it for `none`, and returns what was there before.
  for (name, value) in pairs:
    result.add (name, if existsEnv(name): some(getEnv(name)) else: none(string))
    if value.isSome: putEnv(name, value.get)
    else: delEnv(name)

proc restoreEnv*(saved: seq[(string, Option[string])]) =
  ## Puts back the state `applyEnv` returned, unset variables included.
  for i in countdown(saved.high, 0):
    let (name, value) = saved[i]
    if value.isSome: putEnv(name, value.get)
    else: delEnv(name)

template withEnv*(pairs: openArray[(string, Option[string])], body: untyped) =
  ## Runs `body` with each variable set, or deleted for `none`; the previous state
  ## returns afterwards, also when `body` raises.
  let saved = applyEnv(pairs)
  try:
    body
  finally:
    restoreEnv(saved)

template withEnv*(name, value: string, body: untyped) =
  ## `withEnv` for setting one variable.
  withEnv([(name, some(value))]):
    body

var heldPort: Socket  # bound but never listening, kept until the process ends

proc deadPort*(): int =
  ## A local port that refuses connections: it stays bound without listening, so
  ## nothing else can take it while the tests run.
  if heldPort == nil:
    heldPort = newSocket()
    heldPort.bindAddr(Port(0), "127.0.0.1")
  int(heldPort.getLocalAddr()[1])

proc cancelOnceStarted*(job: (CancelToken, string)) {.thread.} =
  ## Cancels the token once the file a fake tool creates appears, or after 10 s.
  for _ in 0 ..< 1000:
    if fileExists(job[1]): break
    sleep(10)
  job[0].cancel()
