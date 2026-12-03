## WCAG AA contrast and colour token tests, ported from Python's test_contrast.py.

import std/[options, os, posix, unittest]
import appglider/core/preferences
import appglider/ui/[theme, tokens]
import ./helpers

const
  AA = 4.5
  NonText = 3.0

proc checkContrast(label, foreground, background: string, minimum = AA) =
  let ratio = contrast(foreground, background)
  doAssert ratio >= minimum,
    label & ": " & foreground & " on " & background & " (" & $ratio & " < " & $minimum & ")"

suite "hex and contrast helpers":
  test "parseHexRgb and formatHexRgb round-trip":
    check parseHexRgb("#15181e") == (r: 0x15, g: 0x18, b: 0x1e)
    check parseHexRgb("FFFFFF") == (r: 255, g: 255, b: 255)
    check formatHexRgb(0x15, 0x18, 0x1e) == "#15181e"
    check formatHexRgb(-5, 300, 128) == "#00ff80"
    expect ValueError:
      discard parseHexRgb("#123")

  test "contrast symmetry and extremes":
    check contrast("#ffffff", "#000000") > 20.99
    check contrast("#000000", "#ffffff") == contrast("#ffffff", "#000000")
    check contrast("#1c2028", "#1c2028") == 1.0

  test "blend interpolates alpha over backdrop":
    check blend("#ffffff", "#000000", 0.0) == "#000000"
    check blend("#ffffff", "#000000", 1.0) == "#ffffff"
    check blend("#ffffff", "#000000", 0.5) == "#808080"

  test "themeTokens returns DarkTokens and LightTokens":
    check themeTokens(true) == DarkTokens
    check themeTokens(false) == LightTokens

  test "readable leaves passing colours unchanged and nudges failing ones":
    let unchanged = readable("#e8eaef", proc (_: string): seq[string] = @["#15181e"], true)
    check unchanged == "#e8eaef"
    let lightened = readable("#445566", proc (_: string): seq[string] = @["#15181e"], true)
    check lightened != "#445566"
    check contrast(lightened, "#15181e") >= AA
    let darkened = readable("#88aacc", proc (_: string): seq[string] = @["#ffffff"], false)
    check darkened != "#88aacc"
    check contrast(darkened, "#ffffff") >= AA

suite "theme contrast":
  test "token text and 14% chips pass AA on every surface":
    for (theme, tokens) in [("Dark", DarkTokens), ("Light", LightTokens)]:
      let grounds = [
        ("bg", tokens.bg),
        ("surface", tokens.surface),
        ("surface2", tokens.surface2),
      ]
      let textTokens = [
        ("text", tokens.text),
        ("muted", tokens.muted),
        ("faint", tokens.faint),
        ("ok", tokens.ok),
        ("warn", tokens.warn),
        ("danger", tokens.danger),
        ("held", tokens.held),
        ("pin", tokens.pin),
      ]
      let chipTokens = [
        ("muted", tokens.muted),
        ("ok", tokens.ok),
        ("warn", tokens.warn),
        ("danger", tokens.danger),
        ("held", tokens.held),
      ]
      for (groundName, backdrop) in grounds:
        for (name, colour) in textTokens:
          checkContrast(theme & " " & name & " on " & groundName, colour, backdrop)
        for (name, colour) in chipTokens:
          checkContrast(
            theme & " " & name & " chip on " & groundName,
            colour,
            blend(colour, backdrop, 0.14),
          )
      checkContrast(theme & " muted on raised", tokens.muted, tokens.raised)

  test "all 4 accents pass AA for links, chips, primary buttons and 3:1 focus rings":
    for (theme, dark, tokens) in [("Dark", true, DarkTokens), ("Light", false, LightTokens)]:
      let onAccent = if dark: tokens.bg else: "#ffffff"
      let grounds = [
        ("bg", tokens.bg),
        ("surface", tokens.surface),
        ("surface2", tokens.surface2),
      ]
      for (name, pair) in Accents:
        let accent = if dark: pair.dark else: pair.light
        let (link, fill) = accentRoles(tokens, accent, dark)
        let label = theme & " " & name
        for (groundName, backdrop) in grounds:
          checkContrast(label & " link on " & groundName, link, backdrop)
          checkContrast(label & " chip on " & groundName, link, blend(link, backdrop, 0.14))
          checkContrast(label & " focus ring on " & groundName, accent, backdrop, NonText)
        checkContrast(label & " primary button", onAccent, fill)

  test "primary and danger focus rings pass 3:1 contrast":
    for (theme, dark, tokens) in [("Dark", true, DarkTokens), ("Light", false, LightTokens)]:
      let dangerPanel = blend(tokens.danger, tokens.surface, 0.06)
      let grounds = [
        ("bg", tokens.bg),
        ("surface", tokens.surface),
        ("surface2", tokens.surface2),
      ]
      for (name, pair) in Accents:
        let accent = if dark: pair.dark else: pair.light
        let label = theme & " " & name
        for (groundName, backdrop) in grounds:
          checkContrast(label & " primary focus ring on " & groundName, tokens.text, backdrop, NonText)
        checkContrast(label & " danger focus ring on dangerPanel", accent, dangerPanel, NonText)

suite "system theme detection":
  test "parseBusctlColorScheme parses portal responses":
    check parseBusctlColorScheme("v u 1\n") == some(true)
    check parseBusctlColorScheme("v u 2\n") == some(false)
    check parseBusctlColorScheme("v u 0\n").isNone
    check parseBusctlColorScheme("u 1") == some(true)
    check parseBusctlColorScheme("u 2") == some(false)
    check parseBusctlColorScheme("u 0").isNone
    check parseBusctlColorScheme("").isNone
    check parseBusctlColorScheme("Call failed: Service unknown").isNone

  test "parseGsettingsColorScheme parses GNOME responses":
    check parseGsettingsColorScheme("'prefer-dark'\n") == some(true)
    check parseGsettingsColorScheme("'prefer-light'\n") == some(false)
    check parseGsettingsColorScheme("'default'\n").isNone
    check parseGsettingsColorScheme("prefer-light") == some(false)
    check parseGsettingsColorScheme("").isNone
    check parseGsettingsColorScheme("No such schema").isNone

  test "detectSystemDark queries portal, falls back to gsettings, then defaults to dark":
    withTempRoot root:
      let binDir = root / "bin"
      createDir(binDir)
      let busctlPath = binDir / "busctl"
      let gsettingsPath = binDir / "gsettings"
      let oldPath = getEnv("PATH")
      putEnv("PATH", binDir)
      defer: putEnv("PATH", oldPath)

      proc writeTool(path, body: string) =
        writeFile(path, "#!/bin/sh\n" & body)
        discard posix.chmod(path.cstring, 0o755)

      # Missing tools -> default dark
      check detectSystemDark()
      check buildAppTheme("System", "Blue").dark

      # Portal reports light (u 2) -> light, without needing gsettings
      writeTool(busctlPath, "echo 'v u 2'\n")
      check not detectSystemDark()
      check not buildAppTheme("System", "Blue").dark
      check buildAppTheme("Dark", "Blue").dark

      # Portal reports no preference (u 0), gsettings reports prefer-light -> light
      writeTool(busctlPath, "echo 'v u 0'\n")
      writeTool(gsettingsPath, "echo \"'prefer-light'\"\n")
      check not detectSystemDark()

      # Portal fails, gsettings reports prefer-dark -> dark
      writeTool(busctlPath, "exit 1\n")
      writeTool(gsettingsPath, "echo \"'prefer-dark'\"\n")
      check detectSystemDark()

      # Portal fails, gsettings reports default -> dark
      writeTool(gsettingsPath, "echo \"'default'\"\n")
      check detectSystemDark()

      # Portal reports dark (u 1) -> dark even if gsettings says prefer-light
      writeTool(busctlPath, "echo 'v u 1'\n")
      writeTool(gsettingsPath, "echo \"'prefer-light'\"\n")
      check detectSystemDark()
