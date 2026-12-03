"""Build the x86_64 AppGlider AppImage bundling SDL3 and assets."""

import hashlib
import json
import os
import platform
import re
import shutil
import subprocess
import sys
import tempfile
import urllib.request
from pathlib import Path
from xml.etree import ElementTree

ROOT = Path(__file__).resolve().parents[1]
PACKAGING = ROOT / "packaging"
BUILD = ROOT / "build" / "appimage"
CACHE = ROOT / "build" / "downloads"
METAINFO = "io.github.vyrnexis.AppGlider.appdata.xml"
UPDATE_INFORMATION = "gh-releases-zsync|Vyrnexis|AppGlider|latest|AppGlider-*x86_64.AppImage.zsync"
RUNTIME_VARIABLES = ("APPDIR", "APPIMAGE", "ARGV0", "OWD")

BUNDLED_LIBS = (
    "libSDL3.so.0",
    "libSDL3_ttf.so.0",
    "libSDL3_image.so.0",
)

LIB_SEARCH_DIRS = (
    Path("/usr/local/lib"),
    Path("/usr/lib/x86_64-linux-gnu"),
    Path("/usr/lib64"),
    Path("/usr/lib"),
)


def run(*args: str, cwd: Path = ROOT) -> None:
    subprocess.run(args, cwd=cwd, check=True)


def installed_update_information(image: Path) -> str:
    """Ask the image runtime for the update information embedded in it."""
    environment = {k: v for k, v in os.environ.items() if k not in RUNTIME_VARIABLES}
    result = subprocess.run(
        [str(image), "--appimage-updateinformation"],
        capture_output=True,
        text=True,
        timeout=60,
        env=environment,
    )
    return result.stdout.strip()


def read_version() -> str:
    nimble = (ROOT / "appglider.nimble").read_text()
    match = re.search(r'^version\s*=\s*"([^"]+)"', nimble, re.MULTILINE)
    if not match:
        raise SystemExit("Could not read version from appglider.nimble.")
    version = match.group(1)
    ver_nim = (ROOT / "src/appglider/version.nim").read_text()
    if f'"{version}"' not in ver_nim:
        raise SystemExit(f"src/appglider/version.nim does not match nimble version {version}.")
    return version


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as source:
        for chunk in iter(lambda: source.read(65536), b""):
            h.update(chunk)
    return h.hexdigest()


def download(item: dict[str, str]) -> Path:
    path = CACHE / item["name"]
    if not path.exists():
        temporary = path.with_suffix(path.suffix + ".part")
        request = urllib.request.Request(
            item["url"],
            headers={"Accept": "application/octet-stream", "User-Agent": "AppGlider-build"},
        )
        with urllib.request.urlopen(request, timeout=120) as source:
            with temporary.open("wb") as target:
                shutil.copyfileobj(source, target)
        temporary.replace(path)
    digest = sha256_file(path)
    if digest != item["sha256"]:
        raise ValueError(f"Checksum mismatch: {path}. Remove it and review downloads.json.")
    return path


def find_shared_lib(soname: str) -> Path:
    dirs: list[Path] = []
    custom = os.environ.get("SDL3_LIB_DIR", "").strip()
    if custom:
        dirs.append(Path(custom))
    dirs.extend(LIB_SEARCH_DIRS)
    for directory in dirs:
        candidate = directory / soname
        if candidate.exists():
            return candidate.resolve()
    raise SystemExit(f"Could not find required shared library: {soname}")


def strip_if_available(path: Path) -> None:
    strip_bin = shutil.which("strip")
    if strip_bin:
        subprocess.run([strip_bin, "--strip-unneeded", str(path)], check=False)


def main() -> None:
    if sys.platform != "linux" or platform.machine() != "x86_64":
        raise SystemExit("Build on Linux x86_64 with Python 3.11 or newer.")

    for key in RUNTIME_VARIABLES:
        os.environ.pop(key, None)

    BUILD.mkdir(parents=True, exist_ok=True)
    CACHE.mkdir(parents=True, exist_ok=True)

    version = read_version()
    metainfo = PACKAGING / METAINFO
    newest = ElementTree.parse(metainfo).find("releases/release")
    if newest is None or newest.get("version") != version:
        raise SystemExit(f"Add a {version} release at the top of {metainfo.name}.")

    downloads = json.loads((PACKAGING / "downloads.json").read_text())
    binaries = {key: download(value) for key, value in downloads.items()}
    for binary in binaries.values():
        binary.chmod(0o755)

    with tempfile.TemporaryDirectory(prefix="stage-", dir=BUILD) as staging:
        stage = Path(staging)
        appdir = stage / "AppGlider.AppDir"
        bindir = appdir / "usr/bin"
        libdir = appdir / "usr/lib"
        metadir = appdir / "usr/share/metainfo"
        assets_dst = appdir / "usr/share/appglider/assets"
        for d in (bindir, libdir, metadir):
            d.mkdir(parents=True, exist_ok=True)

        # Build the release GUI binary directly into AppDir.
        gui_bin = bindir / "appglider"
        nim_cmd = ["nim", "c", "-d:release", f"-o:{gui_bin}"]
        nimvcl_path = os.environ.get("NIMVCL_PATH", "").strip()
        if nimvcl_path:
            nim_cmd.append(f"--path:{nimvcl_path}")
        nim_cmd.append("src/appglider.nim")
        run(*nim_cmd, cwd=ROOT)
        strip_if_available(gui_bin)

        # Stage AppRun, desktop entry, icon, AppStream metadata, and runtime assets.
        shutil.copy2(PACKAGING / "AppRun", appdir / "AppRun")
        (appdir / "AppRun").chmod(0o755)
        shutil.copy2(PACKAGING / "appglider.desktop", appdir / "appglider.desktop")
        shutil.copy2(metainfo, metadir / METAINFO)

        icon_src = ROOT / "src/appglider/assets/icons/appglider-taskbar.png"
        shutil.copy2(icon_src, appdir / "appglider.png")
        shutil.copy2(icon_src, appdir / ".DirIcon")

        shutil.copytree(ROOT / "src/appglider/assets", assets_dst)

        # Bundle SDL3 runtime libraries (host provides glibc, OpenSSL 3, D-Bus, Freetype, HarfBuzz).
        # Also create unversioned .so symlinks because nim-lang/sdl3 dlopens "libSDL3*.so".
        for soname in BUNDLED_LIBS:
            src_lib = find_shared_lib(soname)
            dst_lib = libdir / soname
            shutil.copy2(src_lib, dst_lib)
            dst_lib.chmod(0o755)
            strip_if_available(dst_lib)
            unversioned = soname.rsplit(".so.", 1)[0] + ".so"
            link_path = libdir / unversioned
            if link_path.exists() or link_path.is_symlink():
                link_path.unlink()
            link_path.symlink_to(soname)
            print(f"Bundled {soname} ({dst_lib.stat().st_size / 1024:.0f} KB)")

        # Bundle unsquashfs (if present on the build host) plus any non-core compression libs
        # so embedded AppImage icon & metadata extraction works without host squashfs-tools.
        unsquashfs = shutil.which("unsquashfs")
        if unsquashfs:
            dst_unsquash = bindir / "unsquashfs"
            shutil.copy2(Path(unsquashfs).resolve(), dst_unsquash)
            dst_unsquash.chmod(0o755)
            strip_if_available(dst_unsquash)
            print(f"Bundled unsquashfs ({dst_unsquash.stat().st_size / 1024:.0f} KB)")
            ldd_out = subprocess.check_output(["ldd", str(dst_unsquash)], text=True)
            core_prefixes = ("libc.so", "libm.so", "libpthread.so", "libdl.so", "librt.so",
                             "libgcc_s.so", "ld-linux", "libz.so", "liblzma.so", "libzstd.so")
            for line in ldd_out.splitlines():
                if "=>" not in line:
                    continue
                soname = line.split("=>", 1)[0].strip()
                rest = line.split("=>", 1)[1].strip().split()
                if not rest or not rest[0].startswith("/"):
                    continue
                if soname.startswith(core_prefixes):
                    continue
                dst_dep = libdir / soname
                if not dst_dep.exists():
                    shutil.copy2(Path(rest[0]).resolve(), dst_dep)
                    dst_dep.chmod(0o755)
                    strip_if_available(dst_dep)
                    print(f"Bundled {soname} for unsquashfs ({dst_dep.stat().st_size / 1024:.0f} KB)")

        output = ROOT / "dist"
        output.mkdir(exist_ok=True)
        image = output / f"AppGlider-{version}-x86_64.AppImage"
        staged_image = stage / image.name
        zsync = image.with_name(image.name + ".zsync")
        zsync.unlink(missing_ok=True)

        os.environ["ARCH"] = "x86_64"
        os.environ["VERSION"] = version

        update_info = os.environ.get("APPGLIDER_UPDATE_INFORMATION", UPDATE_INFORMATION).strip()
        cmd = [
            str(binaries["tool"]),
            "--appimage-extract-and-run",
            "--runtime-file",
            str(binaries["runtime"]),
            "--comp",
            "zstd",
            "--no-appstream",
        ]
        if update_info:
            cmd.extend(["--updateinformation", update_info])
        cmd.extend([str(appdir), str(staged_image)])
        run(*cmd, cwd=stage)

        made = stage / (staged_image.name + ".zsync")
        if made.is_file():
            made.replace(zsync)
        elif os.environ.get("GITHUB_ACTIONS") == "true":
            raise SystemExit("appimagetool did not write the release .zsync file; install zsync.")
        else:
            print("Skipped the .zsync file: zsyncmake is not installed.")

        staged_image.replace(image)
        if update_info:
            embedded = installed_update_information(image)
            if embedded != update_info:
                raise SystemExit(f"Unexpected update information in {image.name}: {embedded!r}")

        digest = sha256_file(image)
        (output / "SHA256SUMS.txt").write_text(f"{digest}  {image.name}\n")
        size_mb = image.stat().st_size / (1024 * 1024)
        print(f"Built {image} ({size_mb:.2f} MB)")


if __name__ == "__main__":
    main()
