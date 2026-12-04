## Ported from tests/test_launch_options.py (non-GUI, non-Library cases),
## plus extra boundary and persistence cases for `install/launchoptions`.

import std/[json, os, strutils, tables, unittest]
import appglider/install/launchoptions
import ./helpers

template expectValueError(msgPart: string, body: untyped) =
  var raised = false
  try:
    body
  except ValueError as e:
    raised = true
    check msgPart in e.msg
  check raised

suite "launchoptions":
  test "arguments split like a shell":
    check parseArguments("--a \"b c\" d\\ e") == @["--a", "b c", "d e"]
    check parseArguments("   ") == newSeq[string]()

  test "unbalanced quotes and control characters are refused":
    expectValueError("could not be read"):
      discard parseArguments("--a \"b")
    expectValueError("No escaped character"):
      discard parseArguments("--a \\")
    expectValueError("plain text"):
      discard parseArguments("a\x01b")
    expectValueError("plain text"):
      discard parseArguments("a\x7fb")
    expectValueError("at most"):
      discard parseArguments(repeat("x ", 40))

  test "environment pairs are validated":
    check parseEnvironment("A=1 B_2=\"two words\" C= A=3") ==
      @[("A", "3"), ("B_2", "two words"), ("C", "")]
    for bad in ["novalue", "1A=x", "A-B=x", "=x", "A B=x"]:
      expectValueError("not a valid variable"):
        discard parseEnvironment(bad)
    expectValueError("could not be read"):
      discard parseEnvironment("A=\"x")
    expectValueError("No escaped character"):
      discard parseEnvironment("A=\\")
    expectValueError("plain text"):
      discard parseEnvironment("A=x\x01y")
    expectValueError("plain text"):
      discard parseEnvironment("A=x\x7fy")

  test "formatting round trips":
    let options = LaunchOptions(
      arguments: @["--a", "b c"],
      environment: @[("X", "1 2"), ("Y", "")],
    )
    check parseArguments(formatArguments(options)) == options.arguments
    check parseEnvironment(formatEnvironment(options)) == options.environment

  test "options persist per app and clear cleanly":
    withTempRoot root:
      let path = root / "launch-options.json"
      check not loadLaunchOptions(path).hasKey("photocraft")
      setLaunchOptions(path, "photocraft", LaunchOptions())
      check not fileExists(path)

      let options = LaunchOptions(
        arguments: @["--a", "b c"],
        environment: @[("X", "1")],
      )
      setLaunchOptions(path, "photocraft", options)
      check parseJson(readFile(path)) == %*{
        "photocraft": {"args": ["--a", "b c"], "env": {"X": "1"}}
      }
      let loaded = loadLaunchOptions(path)
      check loaded.len == 1
      check loaded["photocraft"] == options

      setLaunchOptions(path, "photocraft", LaunchOptions())
      check parseJson(readFile(path)) == newJObject()

  test "a corrupt file is preserved and reported":
    withTempRoot root:
      let path = root / "launch-options.json"
      for text in ["{", "{\"a\": 1}", "{\"a\": {\"env\": {\"1x\": \"y\"}}}", "{\"a\": {\"args\": [1]}}"]:
        writeFile(path, text)
        expectValueError("file was preserved"):
          setLaunchOptions(path, "photocraft", LaunchOptions(arguments: @["x"]))
        check readFile(path) == text

  test "extra: environment name and size boundaries":
    check isValidEnvName("A")
    check isValidEnvName("_")
    check isValidEnvName(repeat('A', 128))
    check not isValidEnvName("")
    check not isValidEnvName(repeat('A', 129))
    check not isValidEnvName("1A")
    check not isValidEnvName("A-B")
    check not isValidEnvName("A\n")

    # Max arguments = 32, max arg length = 1024
    check parseArguments(repeat("x ", 32)).len == 32
    expectValueError("Use at most 32 arguments."):
      discard parseArguments(repeat("x ", 33))
    check parseArguments(repeat('a', 1024)) == @[repeat('a', 1024)]
    check parseArguments(repeat("é", 1024)) == @[repeat("é", 1024)]
    expectValueError("Arguments must be plain text of up to 1024 characters."):
      discard parseArguments(repeat('a', 1025))

    # Max variables = 32 (after deduplication), max value length = 1024
    var pairs: seq[string]
    for i in 0 ..< 32:
      pairs.add("V_" & $i & "=" & $i)
    pairs.add("V_0=updated")
    let parsed = parseEnvironment(pairs.join(" "))
    check parsed.len == 32
    check parsed[0] == ("V_0", "updated")
    expectValueError("Use at most 32 variables."):
      discard parseEnvironment((pairs & @["V_32=extra"]).join(" "))

    check parseEnvironment("A=" & repeat('v', 1024)) == @[("A", repeat('v', 1024))]
    check parseEnvironment("A=1=2") == @[("A", "1=2")]
    expectValueError("The value of A must be plain text of up to 1024 characters."):
      discard parseEnvironment("A=" & repeat('v', 1025))

  test "extra: file size cap, invalid shapes, and defaults":
    withTempRoot root:
      let path = root / "launch-options.json"

      # Exactly 1 MiB valid JSON loads cleanly.
      var bigObj = newJObject()
      var idx = 0
      var size = len("{}")  # of pretty(bigObj, 2), added up one entry at a time
      while size < MaxFileBytes - 2048:
        let key = "app_" & $idx
        let entry = %*{"args": [repeat('x', 500)], "env": {"K": repeat('y', 500)}}
        var alone = newJObject()
        alone[key] = entry
        size += len(pretty(alone, 2)) - len("{}")
        bigObj[key] = entry
        inc idx
      let baseText = pretty(bigObj, 2)
      check baseText.len == size
      let exactText = baseText & repeat(' ', MaxFileBytes - baseText.len)
      check exactText.len == MaxFileBytes
      writeFile(path, exactText)
      check loadLaunchOptions(path).len == idx

      # 1 MiB + 1 byte is refused and preserved.
      let tooBig = exactText & " "
      check tooBig.len == MaxFileBytes + 1
      writeFile(path, tooBig)
      expectValueError("The launch options file is too large."):
        discard loadLaunchOptions(path)
      check readFile(path).len == MaxFileBytes + 1

      # Missing args or env defaults cleanly; invalid shapes are refused and preserved.
      writeFile(path, "{\"app\": {}}")
      check loadLaunchOptions(path)["app"] == LaunchOptions()

      let longKey = repeat('k', 257)
      let tooManyArgs = %*{"a": {"args": newSeq[string](33)}}
      let tooManyEnv = newJObject()
      for i in 0 ..< 33:
        tooManyEnv["V_" & $i] = %"1"
      let badShapes = [
        "[]",
        "{\"" & longKey & "\": {}}",
        "{\"a\": {\"args\": null}}",
        "{\"a\": {\"env\": null}}",
        "{\"a\": {\"args\": [\"x\\u0001y\"]}}",
        "{\"a\": {\"args\": [\"" & repeat('a', 1025) & "\"]}}",
        "{\"a\": {\"env\": {\"K\": 1}}}",
        "{\"a\": {\"env\": {\"K\": \"" & repeat('a', 1025) & "\"}}}",
        "{\"a\": {\"env\": {\"K\": \"x\\u007fy\"}}}",
        $tooManyArgs,
        $(%*{"a": {"env": tooManyEnv}}),
      ]
      for bad in badShapes:
        writeFile(path, bad)
        expectValueError("Invalid launch options."):
          discard loadLaunchOptions(path)
        check readFile(path) == bad

      # Directory at path is reported and preserved.
      removeFile(path)
      createDir(path)
      expectValueError("The file was preserved"):
        discard loadLaunchOptions(path)
      check dirExists(path)
