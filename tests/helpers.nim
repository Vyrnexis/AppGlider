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

# --- child processes and descriptor limits ------------------------------------

from std/posix import RLimit, RLIMIT_NOFILE, getrlimit, setrlimit
from std/strutils import endsWith, parseInt, strip

type FdRoom* = object
  target*: cint   ## the descriptor number to duplicate onto
  saved: RLimit

proc makeFdRoom*(wanted = 1500): FdRoom =
  ## Picks a high descriptor number for a leak test. A soft RLIMIT_NOFILE too low for
  ## `wanted` is raised to the hard limit until `restore`; where that is not enough, the
  ## number is below the limit, above 1023 if it can be, and a note says so.
  doAssert getrlimit(RLIMIT_NOFILE, result.saved) == 0
  var limit = result.saved
  if limit.rlim_cur <= wanted and limit.rlim_max > limit.rlim_cur:
    var raised = limit
    raised.rlim_cur = raised.rlim_max
    if setrlimit(RLIMIT_NOFILE, raised) == 0: limit = raised
  let soft = int(limit.rlim_cur)
  if soft > wanted:
    result.target = cint(wanted)
  else:
    result.target = cint(if soft > 1024: max(soft - 16, 1024) else: soft - 16)
    echo "  note: RLIMIT_NOFILE is ", soft, "; checking descriptor ", result.target,
         " instead of ", wanted

proc restore*(room: FdRoom) =
  var saved = room.saved
  discard setrlimit(RLIMIT_NOFILE, saved)

proc readPidFile*(path: string): int =
  ## The process id a script wrote with `echo`, or 0 until the whole line is there.
  try:
    let text = readFile(path)
    if text.endsWith("\n"): result = max(parseInt(text.strip()), 0)
  except IOError, OSError, ValueError:
    result = 0

# --- monotonic timing ---------------------------------------------------------

from std/monotimes import MonoTime, getMonoTime, `-`
from std/times import inNanoseconds

proc monoNow*(): float =
  ## Monotonic clock in seconds, for measuring elapsed durations in tests.
  (getMonoTime() - default(MonoTime)).inNanoseconds.float / 1_000_000_000.0
