"""Smoke-test the packaged AppImage in a disposable first-run home without FUSE."""

import json
import os
import re
import subprocess
import sys
import tempfile
import time
from pathlib import Path

SAMPLE_REPOSITORIES = [
    {"repo": "owner/first-app", "name": "First App"},
    {"repo": "owner/second-app", "name": "Second App"},
]


def read_version() -> str:
    nimble = (Path(__file__).resolve().parents[1] / "appglider.nimble").read_text()
    match = re.search(r'^version\s*=\s*"([^"]+)"', nimble, re.MULTILINE)
    if not match:
        raise RuntimeError("Could not read version from appglider.nimble")
    return match.group(1)


def run_smoke(image: Path, home: Path, extra_args: list[str] | None = None) -> tuple[dict[str, object], float]:
    environment = {
        key: value
        for key, value in os.environ.items()
        if (not key.startswith("XDG_") or key == "XDG_RUNTIME_DIR")
        and key not in {"APPDIR", "APPIMAGE", "ARGV0", "OWD", "LD_LIBRARY_PATH"}
    }
    environment.update(
        HOME=str(home),
        XDG_CONFIG_HOME=str(home / ".config"),
        XDG_DATA_HOME=str(home / ".local/share"),
        XDG_CACHE_HOME=str(home / ".cache"),
    )
    if not environment.get("WAYLAND_DISPLAY") and not environment.get("DISPLAY"):
        environment.setdefault("SDL_VIDEODRIVER", "dummy")
    args = [str(image), "--appimage-extract-and-run", "--smoke"]
    if extra_args:
        args.extend(extra_args)

    t0 = time.perf_counter()
    result = subprocess.run(
        args,
        env=environment,
        cwd=home,
        text=True,
        capture_output=True,
        timeout=60,
    )
    elapsed_ms = (time.perf_counter() - t0) * 1000.0
    if result.returncode != 0:
        raise RuntimeError(f"Exit {result.returncode}\nSTDOUT:\n{result.stdout}\nSTDERR:\n{result.stderr}")
    report = next(json.loads(line) for line in result.stdout.splitlines() if line.startswith("{"))
    return report, elapsed_ms


def main() -> None:
    if len(sys.argv) < 2:
        raise SystemExit("Usage: python3 packaging/smoke_test.py <path-to-AppImage>")
    image = Path(sys.argv[1]).resolve()
    version = read_version()

    with tempfile.TemporaryDirectory(prefix="appglider-first-run-") as temporary:
        home = Path(temporary)
        report, first_ms = run_smoke(image, home)
        assert report["app"] == "AppGlider", report
        assert report["version"] == version, report
        assert report["appdir"], report
        assert report["appimage"] == str(image), report
        assert Path(str(report["icon"])).is_relative_to(str(report["appdir"])), report
        assert Path(str(report["update_icon"])).is_relative_to(str(report["appdir"])), report
        assert Path(str(report["data"])).is_relative_to(home), report
        assert report["installed"] == 0 and report["catalog"] == 0, report
        print(json.dumps(report, indent=2))

    with tempfile.TemporaryDirectory(prefix="appglider-catalog-") as temporary:
        home = Path(temporary)
        data = home / ".local/share/appglider"
        data.mkdir(parents=True)
        (data / "repositories.json").write_text(json.dumps(SAMPLE_REPOSITORIES))
        cards, catalog_ms = run_smoke(image, home)
        assert cards["catalog"] == len(SAMPLE_REPOSITORIES), cards
        assert cards["installed"] == 0, cards

    with tempfile.TemporaryDirectory(prefix="appglider-demo-") as temporary:
        home = Path(temporary)
        demo, demo_ms = run_smoke(image, home, ["--demo"])
        assert demo["catalog"] == 7, demo
        assert demo["installed"] == 6, demo

    # Verify bundled headless --cli mode without any display server.
    cli_env = {
        k: v for k, v in os.environ.items()
        if k not in {"WAYLAND_DISPLAY", "DISPLAY", "APPDIR", "APPIMAGE", "ARGV0", "OWD", "LD_LIBRARY_PATH"}
    }
    cli_res = subprocess.run(
        [str(image), "--appimage-extract-and-run", "--cli", "--version"],
        env=cli_env,
        text=True,
        capture_output=True,
        timeout=30,
    )
    assert cli_res.returncode == 0 and f"AppGlider {version}" in cli_res.stdout, (
        cli_res.returncode, cli_res.stdout, cli_res.stderr
    )

    size_mb = image.stat().st_size / (1024 * 1024)
    print(
        f"Smoke test passed: {image.name} ({size_mb:.2f} MB) | "
        f"extract-and-run first={first_ms:.0f} ms, catalog={catalog_ms:.0f} ms, demo={demo_ms:.0f} ms"
    )


if __name__ == "__main__":
    main()
