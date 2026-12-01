# Package

version       = "2.0.0-beta.2"
author        = "Vyrnexis"
description   = "A Linux AppImage installer, updater and launcher"
license       = "GPL-3.0-or-later"
srcDir        = "src"
bin           = @["appglider_cli"]

# Dependencies

requires "nim >= 2.2.0"
requires "nimcrypto >= 0.6.0"
requires "https://github.com/nim-lang/sdl3 >= 1.1"

task test, "Run the test suite":
  exec "bash scripts/test.sh"

task cli, "Build the release CLI binary":
  exec "nim c -d:release -o:build/appglider_cli src/appglider_cli.nim"

task gui, "Build the release GUI binary":
  exec "nim c -d:release -o:build/appglider src/appglider.nim"

task appimage, "Build the x86_64 AppImage":
  exec "python3 packaging/build_appimage.py"
