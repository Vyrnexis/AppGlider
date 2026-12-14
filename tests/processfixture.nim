## Child processes for the launch and process discovery tests.

import std/[os, osproc, streams, strtabs]

proc childEnv*(extra: openArray[(string, string)] = []): StringTableRef =
  result = newStringTable(modeCaseSensitive)
  for k, v in envPairs():
    result[k] = v
  for (k, v) in extra:
    result[k] = v

proc startAppChild*(appimage: string, stubborn = false): Process =
  ## Start a child with APPIMAGE set and optionally ignore SIGTERM.
  # An exec after "ready" can make /proc/<pid>/environ briefly unreadable.
  # Block in the shell on the parent's stdin pipe until signalled or closed.
  let trap = if stubborn: "trap '' TERM; " else: ""
  result = startProcess(
    "/bin/sh",
    args = ["-c", trap & "echo ready; read -r line"],
    env = childEnv({"APPIMAGE": appimage}),
    options = {},
  )
  let line = result.outputStream.readLine()
  doAssert line == "ready", "unexpected child readiness output: " & line
