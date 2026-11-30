"""Install lifecycle and launch proof using temporary files and controlled downloads."""

import errno
import hashlib
import io
import json
import os
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import unittest
from contextlib import ExitStack
from dataclasses import replace
from pathlib import Path
from threading import Event, Thread
from unittest.mock import MagicMock, patch

from catalog_fixture import APPS, make_test_library, reopen, stock

from appglider import APP_TASKBAR_ICON
from appglider.core.storage import atomic_json
from appglider.github.assets import Release, select_release
from appglider.github.download import download, latest_release
from appglider.github.versions import Cancelled, architecture, version_key
from appglider.install import library as library_module
from appglider.install.appimage import appimagelauncher_folder, check_appimage
from appglider.install.launch_options import LaunchOptions
from appglider.install.library import (
    AppRunning,
    Installed,
    Library,
    Orphan,
    previous_copy,
)
from appglider.install.processes import process_handles_work
from appglider.install.shortcuts import desktop_exec

APP = APPS[0]


def appimage_bytes(extra: bytes = b"test payload") -> bytes:
    header = bytearray(20)
    header[:4] = b"\x7fELF"
    header[4:6] = b"\x02\x01"
    header[8:11] = b"AI\x02"
    header[18:20] = (62 if architecture() == "x86_64" else 183).to_bytes(2, "little")
    return bytes(header) + extra


def release_for(version: str, data: bytes) -> Release:
    name = f"{APP.id}-{version}-linux-{architecture()}.AppImage"
    return Release(
        version,
        name,
        f"https://github.com/{APP.repo}/releases/download/v{version}/{name}",
        len(data),
        hashlib.sha256(data).hexdigest(),
    )


def ignore_progress(message: str, received: int, total: int) -> None:
    pass


class LibraryTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.external = self.root / "external"
        self.external.mkdir()
        self.library = stock(make_test_library(self.root))

    def install(self, version: str):
        data = appimage_bytes(version.encode())
        release = release_for(version, data)
        with patch("appglider.github.http.request", return_value=io.BytesIO(data)):
            return self.library.install(APP, release, Event(), ignore_progress)

    def test_update_hold_round_trip_is_lazy_and_cleared_on_uninstall(self) -> None:
        path = self.library.data_dir / "update-holds.json"
        self.library.set_update_hold(APP.id, False)
        self.assertFalse(path.exists())
        with self.assertRaises(ValueError):
            self.library.set_update_hold(APP.id, True)  # not installed
        self.install("1.0.0")
        self.library.set_update_hold(APP.id, True)
        self.assertEqual(json.loads(path.read_text()), {APP.id: True})
        self.assertTrue(self.library.apps[0].hold_updates)
        self.library.set_update_hold(APP.id, False)
        self.assertFalse(self.library.apps[0].hold_updates)
        self.library.set_update_hold(APP.id, True)
        self.library.remove(APP)
        self.assertFalse(self.library.apps[0].hold_updates)
        self.assertEqual(json.loads(path.read_text()), {})

    def test_unmanaged_installs_cannot_be_held(self) -> None:
        location = self.external / "photocraft.AppImage"
        location.write_bytes(appimage_bytes())
        self.library._save({APP.id: Installed(location, None, False)})
        with self.assertRaisesRegex(ValueError, "installed by AppGlider"):
            self.library.set_update_hold(APP.id, True)
        self.library.set_update_hold(APP.id, False)

    def test_corrupt_update_holds_are_preserved_and_block_changes(self) -> None:
        self.install("1.0.0")
        path = self.library.data_dir / "update-holds.json"
        for text in ("{broken", '{"x": 1}'):
            path.write_text(text)
            with self.assertRaisesRegex(ValueError, "preserved"):
                self.library.set_update_hold(APP.id, True)
            with self.assertRaisesRegex(ValueError, "preserved"):
                self.library.set_release_preference(APP.id, True)
            self.assertEqual(path.read_text(), text)

    def test_unregistered_appimages_are_not_part_of_the_library(self) -> None:
        external = self.external / f"photocraft-1.2.0-linux-{architecture()}.AppImage"
        external.write_bytes(appimage_bytes())
        self.library.apps_dir.mkdir()
        loose = self.library.apps_dir / external.name
        loose.write_bytes(appimage_bytes())
        self.assertEqual(self.library.scan(), {})
        self.assertEqual(external.read_bytes(), appimage_bytes())
        self.assertEqual(loose.read_bytes(), appimage_bytes())
        self.assertFalse((self.library.data_dir / "library.json").exists())

    def test_legacy_external_link_is_ignored_and_does_not_block_own_install(self) -> None:
        location = self.external / "photocraft.AppImage"
        location.write_bytes(appimage_bytes(b"original external copy"))
        self.library._save({APP.id: Installed(location, None, False)})
        self.assertEqual(self.library.scan(), {})
        installed = self.install("1.0.0")
        reopened = reopen(self.library)
        self.assertEqual(reopened.scan()[APP.id].path, installed.path)
        self.assertTrue(reopened.scan()[APP.id].managed)
        self.assertEqual(location.read_bytes(), appimage_bytes(b"original external copy"))
        self.library.remove(APP)
        self.assertTrue(location.is_file())
        self.assertEqual(self.library.scan(), {})

    def test_rejects_invalid_or_wrong_architecture_appimages(self) -> None:
        location = self.root / "bad.AppImage"
        for content in (
            b"not an appimage",
            appimage_bytes()[:18] + b"\xff\xff",
            appimage_bytes()[:4] + b"\x01\x01" + appimage_bytes()[6:],
            appimage_bytes()[:5] + b"\x00" + appimage_bytes()[6:],
        ):
            location.write_bytes(content)
            with self.assertRaises(ValueError):
                check_appimage(location)
        self.assertFalse((self.root / "data" / "library.json").exists())

    def test_unlabelled_appimage_with_wrong_cpu_cannot_replace_installed_version(self) -> None:
        current = self.install("1.0.0")
        records = (self.library.data_dir / "library.json").read_bytes()
        payload = bytearray(appimage_bytes())
        payload[18:20] = (183 if architecture() == "x86_64" else 62).to_bytes(2, "little")
        content = bytes(payload)
        name = "Desktop.AppImage"
        release = select_release(
            APP,
            {
                "tag_name": "v1.1.0",
                "assets": [
                    {
                        "name": name,
                        "browser_download_url": f"{APP.source_url}/releases/download/v1.1.0/{name}",
                        "size": len(content),
                        "digest": "sha256:" + hashlib.sha256(content).hexdigest(),
                    }
                ],
            },
            architecture(),
        )
        with (
            patch("appglider.github.http.request", return_value=io.BytesIO(content)),
            self.assertRaisesRegex(ValueError, "different CPU architecture"),
        ):
            self.library.install(APP, release, Event(), ignore_progress)
        self.assertEqual((self.library.data_dir / "library.json").read_bytes(), records)
        self.assertEqual(self.library.scan()[APP.id], current)
        self.assertFalse((current.path.parent.parent / "1.1.0" / name).exists())

    def test_install_update_rollback_forward_and_remove_keep_user_files(self) -> None:
        first = self.install("1.0.0")
        second = self.install("1.1.0")
        self.assertEqual(second.previous, first.path)
        self.assertTrue(first.path.is_file())
        self.assertTrue(os.access(second.path, os.X_OK))
        self.library.rollback(APP)
        self.assertEqual(self.library.scan()[APP.id].path, first.path)
        # Updating after a rollback should reuse the already verified version, not overwrite it.
        restored = self.install("1.1.0")
        self.assertEqual(restored.path, second.path)
        note = second.path.parent / "user-note.txt"
        note.write_text("keep me")
        document = self.root / "drawing.psd"
        document.write_text("my document")
        self.library.remove(APP)
        self.assertNotIn(APP.id, self.library.scan())
        self.assertFalse(first.path.exists())
        self.assertFalse(second.path.exists())
        self.assertEqual(note.read_text(), "keep me")
        self.assertEqual(document.read_text(), "my document")

    def test_reinstalling_when_active_file_is_missing_keeps_the_previous_copy(self) -> None:
        self.library.set_release_preference(APP.id, True)
        beta = appimage_bytes(b"1.0.0-beta.1")
        beta_release = replace(release_for("1.0.0-beta.1", beta), prerelease=True)
        with patch("appglider.github.http.request", return_value=io.BytesIO(beta)):
            first = self.library.install(APP, beta_release, Event(), ignore_progress)
        second = self.install("1.1.0")
        second.path.unlink()
        same = self.install("1.1.0")
        self.assertTrue(first.path.is_file())
        self.assertEqual((same.previous, same.previous_prerelease), (first.path, True))
        same.path.unlink()
        third = self.install("1.2.0")
        self.assertTrue(first.path.is_file())
        self.assertEqual((third.previous, third.previous_prerelease), (first.path, True))
        kept = previous_copy(self.library.records()[APP.id])
        assert kept is not None
        self.assertEqual(
            (kept.path, kept.version, kept.prerelease), (first.path, "1.0.0-beta.1", True)
        )
        self.library.rollback(APP)
        restored = self.library.scan()[APP.id]
        self.assertEqual(
            (restored.path, restored.version, restored.prerelease),
            (first.path, "1.0.0-beta.1", True),
        )

    def portable(self, path: Path, content: str) -> tuple[Path, Path]:
        """Make an AppImage's portable-mode folders, each holding a settings file."""
        folders = (path.with_name(path.name + ".home"), path.with_name(path.name + ".config"))
        for folder in folders:
            (folder / "app").mkdir(parents=True)
            (folder / "app" / "settings.json").write_text(content)
            (folder / ".hidden").write_text(content)
        return folders

    def test_portable_folders_follow_updates_and_roll_back(self) -> None:
        first = self.install("1.0.0")
        self.portable(first.path, "mine")
        second = self.install("1.1.0")
        for suffix in (".home", ".config"):
            moved = second.path.with_name(second.path.name + suffix)
            self.assertEqual((moved / "app/settings.json").read_text(), "mine")
            self.assertEqual((moved / ".hidden").read_text(), "mine")
            self.assertFalse(first.path.with_name(first.path.name + suffix).exists())
        (second.path.with_name(second.path.name + ".config") / "app/settings.json").write_text(
            "changed"
        )
        self.library.rollback(APP)
        back = first.path.with_name(first.path.name + ".config") / "app/settings.json"
        self.assertEqual(back.read_text(), "changed")  # the latest data, not a stale copy
        self.install("1.1.0")
        forward = second.path.with_name(second.path.name + ".config") / "app/settings.json"
        self.assertEqual(forward.read_text(), "changed")
        # Uninstalling removes the AppImages but never the user's data.
        self.library.remove(APP)
        self.assertFalse(second.path.exists())
        self.assertEqual(forward.read_text(), "changed")

    def test_portable_folders_are_never_overwritten_and_apps_without_them_are_unaffected(
        self,
    ) -> None:
        first = self.install("1.0.0")
        second = self.install("1.1.0")  # nothing portable: a plain update as before
        self.assertEqual(sorted(p.name for p in second.path.parent.iterdir()), [second.path.name])
        self.library.rollback(APP)
        self.portable(first.path, "old")
        self.portable(second.path, "existing")
        self.install("1.1.0")
        for path, content in ((first.path, "old"), (second.path, "existing")):
            settings = path.with_name(path.name + ".home") / "app/settings.json"
            self.assertEqual(settings.read_text(), content)

    def test_a_running_portable_app_is_not_downloaded_for_or_moved(self) -> None:
        first = self.install("1.0.0")
        home, _ = self.portable(first.path, "mine")
        data = appimage_bytes(b"1.1.0")
        with (
            patch("appglider.install.library.running", return_value=True),
            patch("appglider.github.http.request", return_value=io.BytesIO(data)) as request,
            self.assertRaisesRegex(ValueError, "Close .* first: its portable data"),
        ):
            self.library.install(APP, release_for("1.1.0", data), Event(), ignore_progress)
        request.assert_not_called()
        self.assertEqual(self.library.scan()[APP.id].path, first.path)
        self.assertTrue(home.is_dir())
        # Without portable folders, a running app updates as before.
        shutil.rmtree(home)
        shutil.rmtree(first.path.with_name(first.path.name + ".config"))
        with patch("appglider.install.library.running", return_value=True):
            self.assertEqual(self.install("1.1.0").version, "1.1.0")

    def test_running_previous_copy_stays_tracked_until_closed(self) -> None:
        first = self.install("1.0.0")
        second = self.install("1.1.0")
        with patch("appglider.install.library.running", side_effect=lambda p: p == first.path):
            third = self.install("1.2.0")
            self.assertTrue(first.path.is_file())
            self.assertEqual(third.retired, (first.path,))
            self.assertEqual(self.library.records()[APP.id].retired, (first.path,))
            with self.assertRaises(AppRunning):
                self.library.remove(APP)
        fourth = self.install("1.3.0")
        self.assertFalse(first.path.exists())
        self.assertFalse(second.path.exists())
        self.assertEqual(fourth.retired, ())
        self.assertEqual(self.library.records()[APP.id].retired, ())
        # Also verify uninstall cleans up a retired copy once it has exited.
        fifth = self.install("1.4.0")
        with patch("appglider.install.library.running", side_effect=lambda p: p == fourth.path):
            self.install("1.5.0")
        self.assertTrue(fourth.path.is_file())
        self.library.remove(APP)
        self.assertFalse(fourth.path.exists())
        self.assertFalse(fifth.path.exists())
        self.assertFalse((self.library.apps_dir / APP.id).exists())

    def test_uninstall_says_where_portable_data_was_kept(self) -> None:
        installed = self.install("1.0.0")
        home = installed.path.with_name(installed.path.name + ".home")
        home.mkdir()
        with patch("appglider.install.library.running", return_value=False):
            note = self.library.remove(APP)
        self.assertEqual(note, f"Its portable data was kept in {installed.path.parent}.")
        self.assertTrue(home.is_dir())
        home.rmdir()
        self.install("1.0.0")
        with patch("appglider.install.library.running", return_value=False):
            self.assertEqual(self.library.remove(APP), "")

    def test_a_failed_save_puts_the_portable_folders_back(self) -> None:
        first = self.install("1.0.0")
        home, config = self.portable(first.path, "mine")
        data = appimage_bytes(b"1.1.0")
        with (
            patch("appglider.github.http.request", return_value=io.BytesIO(data)),
            patch.object(self.library, "_save", side_effect=OSError("disk full")),
            self.assertRaisesRegex(OSError, "disk full"),
        ):
            self.library.install(APP, release_for("1.1.0", data), Event(), ignore_progress)
        self.assertEqual((home / "app/settings.json").read_text(), "mine")
        self.assertTrue(config.is_dir())
        self.install("1.1.0")
        with (
            patch.object(self.library, "_save", side_effect=OSError("disk full")),
            self.assertRaisesRegex(OSError, "disk full"),
        ):
            self.library.rollback(APP)
        second = self.library.scan()[APP.id].path
        self.assertTrue(second.with_name(second.name + ".home").is_dir())
        self.assertFalse(home.exists())

    def test_bad_checksum_and_cancellation_keep_current_installation(self) -> None:
        first = self.install("1.0.0")
        data = appimage_bytes(b"new release")
        release = release_for("1.1.0", data)
        for cancelled in (False, True):
            event = Event()
            if cancelled:
                event.set()
            with (
                self.subTest(cancelled=cancelled),
                patch(
                    "appglider.github.http.request",
                    return_value=io.BytesIO(b"x" * len(data)),
                ),
            ):
                with self.assertRaises((ValueError, Cancelled)):
                    self.library.install(APP, release, event, ignore_progress)
                self.assertEqual(self.library.scan()[APP.id].path, first.path)
                self.assertTrue(first.path.is_file())
                self.assertFalse(list(first.path.parent.parent.glob(".download-*")))

    def test_state_write_failure_keeps_old_active_version(self) -> None:
        first = self.install("1.0.0")
        data = appimage_bytes(b"new release")
        with (
            patch("appglider.github.http.request", return_value=io.BytesIO(data)),
            patch.object(self.library, "_save", side_effect=OSError("disk full")),
        ):
            with self.assertRaisesRegex(OSError, "disk full"):
                self.library.install(APP, release_for("1.1.0", data), Event(), ignore_progress)
        self.assertEqual(self.library.scan()[APP.id].path, first.path)
        self.assertTrue(first.path.is_file())

    def test_corrupt_state_is_preserved_and_blocks_mutation(self) -> None:
        self.library.data_dir.mkdir(exist_ok=True)
        state = self.library.data_dir / "library.json"
        state.write_text("broken JSON")
        with self.assertRaisesRegex(ValueError, "preserved"):
            self.install("1.0.0")
        self.assertEqual(state.read_text(), "broken JSON")

    def test_failed_uninstall_restores_both_versions_and_shortcut(self) -> None:
        first = self.install("1.0.0")
        second = self.install("1.1.0")
        state = self.library.data_dir / "library.json"
        shortcut = self.library.desktop_dir / f"appglider-{APP.id}.desktop"
        originals = {path: path.read_bytes() for path in (first.path, second.path, state, shortcut)}
        rename = Path.rename

        def fail_second_stage(path, target):
            if path == first.path:
                raise OSError("cannot stage previous version")
            return rename(path, target)

        for failure in (
            patch.object(self.library, "_save", side_effect=OSError("disk full")),
            patch.object(Path, "rename", autospec=True, side_effect=fail_second_stage),
        ):
            with failure, self.assertRaises(OSError):
                self.library.remove(APP)
            for path, contents in originals.items():
                self.assertEqual(path.read_bytes(), contents)
            self.assertEqual(self.library.scan()[APP.id], second)
            self.assertFalse(list(second.path.parent.parent.glob("*/.uninstall-*")))

    def test_uninstall_preserves_recovery_files_if_restoration_or_cleanup_fails(self) -> None:
        installed = self.install("1.0.0")
        contents = installed.path.read_bytes()
        state = self.library.data_dir / "library.json"
        original_state = state.read_bytes()
        rename = Path.rename

        def fail_restore(path, target):
            if path.name.startswith(".uninstall-"):
                raise OSError("cannot restore")
            return rename(path, target)

        with (
            patch.object(self.library, "_save", side_effect=OSError("disk full")),
            patch.object(Path, "rename", autospec=True, side_effect=fail_restore),
            self.assertRaisesRegex(
                OSError, "Restore these preserved AppImages manually"
            ) as failure,
        ):
            self.library.remove(APP)
        (recovery,) = installed.path.parent.glob(".uninstall-*")
        self.assertIn(str(recovery), str(failure.exception))
        self.assertEqual(recovery.read_bytes(), contents)
        self.assertEqual(state.read_bytes(), original_state)
        recovery.rename(installed.path)
        unlink = Path.unlink

        def fail_cleanup(path, *args, **kwargs):
            if path.name.startswith(".uninstall-"):
                raise OSError("cannot delete")
            return unlink(path, *args, **kwargs)

        with (
            patch.object(Path, "unlink", autospec=True, side_effect=fail_cleanup),
            self.assertRaisesRegex(OSError, "was uninstalled, but cleanup failed") as failure,
        ):
            self.library.remove(APP)
        (recovery,) = installed.path.parent.glob(".uninstall-*")
        self.assertIn(str(recovery), str(failure.exception))
        self.assertEqual(recovery.read_bytes(), contents)
        self.assertNotIn(APP.id, self.library.records())
        self.assertFalse((self.library.desktop_dir / f"appglider-{APP.id}.desktop").exists())

    def start_process(self, appimage: Path, *, stubborn: bool = False) -> subprocess.Popen[bytes]:
        """A real process that looks started from ``appimage``; a stubborn one ignores SIGTERM."""
        code = (
            "import signal, sys, time\n"
            "if sys.argv[1] == 'stubborn': signal.signal(signal.SIGTERM, signal.SIG_IGN)\n"
            "print('ready', flush=True)\n"
            "time.sleep(60)\n"
        )
        process = subprocess.Popen(
            [sys.executable, "-c", code, "stubborn" if stubborn else "polite"],
            env={**os.environ, "APPIMAGE": str(appimage)},
            stdout=subprocess.PIPE,
        )
        self.addCleanup(process.wait)
        self.addCleanup(process.kill)
        assert process.stdout is not None
        self.assertEqual(process.stdout.readline(), b"ready\n")
        process.stdout.close()
        return process

    def test_force_close_stops_every_process_of_the_app_and_nothing_else(self) -> None:
        installed = self.install("1.0.0")
        # As in the AppImage, whose Python lacks os.pidfd_open, and on kernels before 5.3.
        no_pidfd = OSError(errno.ENOSYS, "Function not implemented")
        for case, patched in (
            ("this Python", {}),
            ("system calls", {"PYTHON_PIDFD": False}),
            ("process numbers", {"pidfd_open": MagicMock(side_effect=no_pidfd)}),
        ):
            with self.subTest(case), ExitStack() as stack:
                for name, value in patched.items():
                    stack.enter_context(patch(f"appglider.install.processes.{name}", value))
                self.check_force_close(installed.path)

    def check_force_close(self, path: Path) -> None:
        polite = self.start_process(path)
        stubborn = self.start_process(path, stubborn=True)
        # A copy from an earlier version that was still open when the app was updated.
        earlier = self.start_process(path.parent.parent / "0.9.0" / "old.AppImage")
        bystander = self.start_process(self.external / "other.AppImage", stubborn=True)
        self.assertTrue(self.library.app_running(APP))
        started = time.monotonic()
        self.assertTrue(self.library.force_close(APP, grace=0.3))
        self.assertLess(time.monotonic() - started, 3)
        self.assertEqual(polite.wait(timeout=5), -signal.SIGTERM)
        self.assertEqual(earlier.wait(timeout=5), -signal.SIGTERM)
        self.assertEqual(stubborn.wait(timeout=5), -signal.SIGKILL)
        self.assertIsNone(bystander.poll())
        self.assertFalse(self.library.app_running(APP))
        self.assertTrue(self.library.force_close(APP, grace=0.3))  # nothing left is fine

    def test_this_system_can_hold_processes(self) -> None:
        self.assertTrue(process_handles_work())
        with patch("appglider.install.processes.PYTHON_PIDFD", False):
            self.assertTrue(process_handles_work())

    def test_force_close_needs_an_app_folder_appglider_made(self) -> None:
        installed = self.install("1.0.0")
        process = self.start_process(installed.path)
        (installed.path.parent.parent / ".appglider").write_text("not ours")
        self.assertFalse(self.library.app_running(APP))
        with self.assertRaisesRegex(ValueError, "Only apps installed by AppGlider"):
            self.library.force_close(APP, grace=0.1)
        self.assertIsNone(process.poll())

    def test_actions_blocked_by_a_running_app_name_it(self) -> None:
        self.install("1.0.0")
        with (
            patch("appglider.install.library.running", return_value=True),
            self.assertRaises(AppRunning) as raised,
        ):
            self.library.remove(APP)
        self.assertEqual(raised.exception.app_id, APP.id)

    def test_ownership_and_running_checks_protect_installed_files(self) -> None:
        installed = self.install("1.0.0")
        with patch("appglider.install.library.running", return_value=True):
            with self.assertRaisesRegex(ValueError, "Close"):
                self.library.remove(APP)
        self.assertTrue(installed.path.exists())
        marker = installed.path.parent.parent / ".appglider"
        marker.write_text("not ours")
        with self.assertRaisesRegex(ValueError, "not owned"):
            self.library.remove(APP)
        self.assertTrue(installed.path.exists())

    def test_install_refuses_unowned_folder_and_directory_symlink(self) -> None:
        app_dir = self.library.apps_dir / APP.id
        app_dir.mkdir(parents=True)
        sentinel = app_dir / "user-file"
        sentinel.write_text("keep")
        with self.assertRaises((ValueError, OSError)):
            self.install("1.0.0")
        self.assertEqual(sentinel.read_text(), "keep")
        sentinel.unlink()
        app_dir.rmdir()
        elsewhere = self.root / "elsewhere"
        elsewhere.mkdir()
        (elsewhere / ".appglider").write_text(self.library._marker(APP))
        app_dir.symlink_to(elsewhere, target_is_directory=True)
        with self.assertRaisesRegex(ValueError, "symbolic"):
            self.install("1.0.0")
        self.assertFalse((elsewhere / "1.0.0").exists())

    def test_install_refuses_a_name_the_library_could_not_manage_later(self) -> None:
        data = appimage_bytes()
        release = replace(release_for("1.0.0", data), name=".AppImage")
        with (
            patch("appglider.github.http.request", return_value=io.BytesIO(data)) as request,
            self.assertRaisesRegex(ValueError, "unsafe filename"),
        ):
            self.library.install(APP, release, Event(), ignore_progress)
        request.assert_not_called()
        self.assertEqual(self.library.records(), {})

    def test_failed_download_does_not_trust_an_incomplete_file(self) -> None:
        data = appimage_bytes()
        release = release_for("1.0.0", data)
        with patch("appglider.github.http.request", return_value=io.BytesIO(data[:20])):
            with self.assertRaisesRegex(ValueError, "incomplete"):
                download(release, self.root / "download", Event(), ignore_progress)

    def test_launch_uses_exact_argv_and_clears_bundled_environment(self) -> None:
        installed = self.install("1.0.0")
        with (
            patch.dict(
                os.environ,
                {
                    "APPIMAGE": "/launcher.AppImage",
                    "QT_PLUGIN_PATH": "/launcher/qt",
                    "APPDIR": "/launcher",
                    "SSL_CERT_FILE": "/launcher/certifi/cacert.pem",
                    "SSL_CERT_DIR": "/etc/ssl/certs",
                },
            ),
            patch("appglider.install.library.subprocess.Popen") as spawn,
        ):
            spawn.return_value.poll.return_value = None
            self.library.launch(APP, installed)
            self.assertEqual(spawn.call_args.args[0], [str(installed.path)])
            self.assertNotIn("APPIMAGE", spawn.call_args.kwargs["env"])
            self.assertNotIn("QT_PLUGIN_PATH", spawn.call_args.kwargs["env"])
            self.assertNotIn("SSL_CERT_FILE", spawn.call_args.kwargs["env"])
            self.assertEqual(spawn.call_args.kwargs["env"]["SSL_CERT_DIR"], "/etc/ssl/certs")
            self.assertTrue(spawn.call_args.kwargs["start_new_session"])
            self.assertNotIn("shell", spawn.call_args.kwargs)

    def test_missing_ownership_marker_gives_a_clear_error_and_removes_nothing(self) -> None:
        self.install("1.0.0")
        installed = self.install("1.1.0")
        (installed.path.parent.parent / ".appglider").unlink()
        data = appimage_bytes(b"new release")
        for action in (
            lambda: self.library.launch(APP, installed),
            lambda: self.library.rollback(APP),
            lambda: self.library.install(APP, release_for("1.1.0", data), Event(), ignore_progress),
        ):
            with self.assertRaisesRegex(ValueError, "not owned|another application"):
                action()
        self.assertTrue(installed.path.is_file())

    def test_cancelled_install_leaves_no_empty_version_folder(self) -> None:
        first = self.install("1.0.0")
        data = appimage_bytes(b"new release")
        cancel = Event()
        cancel.set()
        with (
            patch("appglider.github.http.request", return_value=io.BytesIO(data)),
            self.assertRaises(Cancelled),
        ):
            self.library.install(APP, release_for("1.1.0", data), cancel, ignore_progress)
        self.assertFalse((first.path.parent.parent / "1.1.0").exists())
        self.assertTrue(first.path.is_file())

    def test_stale_download_files_are_cleaned_but_recent_ones_and_others_stay(self) -> None:
        first = self.install("1.0.0")
        root = first.path.parent.parent
        stale, recent, other = root / ".download-old", root / ".download-new", root / "notes.txt"
        for path in (stale, recent, other):
            path.write_text("x")
        old = time.time() - 48 * 60 * 60
        os.utime(stale, (old, old))
        self.install("1.1.0")
        self.assertFalse(stale.exists())
        self.assertTrue(recent.exists())
        self.assertTrue(other.exists())

    def test_cleanup_stale_sweeps_crash_leftovers_and_restores_interrupted_uninstall(self) -> None:
        first = self.install("1.0.0")
        second = self.install("1.1.0")
        root = second.path.parent.parent
        old = time.time() - 48 * 60 * 60

        def age(path: Path) -> Path:
            os.utime(path, (old, old))
            return path

        # 1. Stale vs recent .download-* and .appglider-*.part inside an owned root.
        stale_dl = root / ".download-stale"
        stale_dl.write_text("x")
        age(stale_dl)
        recent_dl = root / ".download-recent"
        recent_dl.write_text("x")
        part_dir = root / "1.2.0"
        part_dir.mkdir()
        stale_part = part_dir / ".appglider-abc.part"
        stale_part.write_text("partial")
        age(stale_part)
        age(part_dir)

        # 2. Interrupted uninstall: record still points at missing paths -> rename back.
        active_bytes = second.path.read_bytes()
        prev_bytes = first.path.read_bytes()
        active_stage = second.path.parent / ".uninstall-active"
        prev_stage = first.path.parent / ".uninstall-prev"
        second.path.rename(active_stage)
        first.path.rename(prev_stage)
        age(active_stage)
        age(prev_stage)
        # An extra stale .uninstall-* when a version is no longer referenced is deleted.
        orphan_dir = root / "0.9.0"
        orphan_dir.mkdir()
        orphan_uninstall = orphan_dir / ".uninstall-gone"
        orphan_uninstall.write_text("leftover")
        age(orphan_uninstall)
        age(orphan_dir)

        # 3. Half-copied manual file-* root vs one with a real file vs a recent copy.
        abandoned = self.library.apps_dir / "file-0123456789ab"
        (abandoned / "1.0.0").mkdir(parents=True)
        (abandoned / ".appglider").write_text("AppGlider\nfile-0123456789ab\n\n")
        (abandoned / "1.0.0" / ".appglider-half.part").write_bytes(b"half")
        age(abandoned / "1.0.0" / ".appglider-half.part")
        age(abandoned / "1.0.0")
        age(abandoned / ".appglider")

        has_binary = self.library.apps_dir / "file-abcdef012345"
        (has_binary / "1.0.0").mkdir(parents=True)
        (has_binary / ".appglider").write_text("AppGlider\nfile-abcdef012345\n\n")
        (has_binary / "1.0.0" / "Kept.AppImage").write_bytes(appimage_bytes())
        age(has_binary / "1.0.0" / "Kept.AppImage")
        age(has_binary / "1.0.0")
        age(has_binary / ".appglider")

        in_flight = self.library.apps_dir / "file-fedcba987654"
        (in_flight / "1.0.0").mkdir(parents=True)
        (in_flight / ".appglider").write_text("AppGlider\nfile-fedcba987654\n\n")
        (in_flight / "1.0.0" / ".appglider-live.part").write_bytes(b"copying")

        # 4. .AppGlider-update-* next to the running AppImage.
        launcher_dir = self.root / "launcher"
        launcher_dir.mkdir()
        running_app = launcher_dir / "AppGlider-1.0.2-x86_64.AppImage"
        running_app.write_bytes(appimage_bytes())
        stale_self = launcher_dir / ".AppGlider-update-old"
        stale_self.write_bytes(b"partial")
        age(stale_self)
        recent_self = launcher_dir / ".AppGlider-update-new"
        recent_self.write_bytes(b"partial")

        with patch("appglider.install.self_update.running_image", return_value=running_app):
            cleaned = self.library.cleanup_stale()

        self.assertGreaterEqual(cleaned, 7)
        self.assertFalse(stale_dl.exists())
        self.assertTrue(recent_dl.exists())
        self.assertFalse(stale_part.exists())
        self.assertFalse(part_dir.exists())
        self.assertEqual(second.path.read_bytes(), active_bytes)
        self.assertEqual(first.path.read_bytes(), prev_bytes)
        self.assertFalse(active_stage.exists())
        self.assertFalse(prev_stage.exists())
        self.assertFalse(orphan_uninstall.exists())
        self.assertFalse(orphan_dir.exists())
        self.assertFalse(abandoned.exists())
        self.assertTrue((has_binary / "1.0.0" / "Kept.AppImage").is_file())
        self.assertTrue((in_flight / "1.0.0" / ".appglider-live.part").is_file())
        self.assertFalse(stale_self.exists())
        self.assertTrue(recent_self.exists())
        self.assertTrue(running_app.is_file())

    def test_uninstall_removes_empty_app_folder_but_keeps_unexpected_files(self) -> None:
        installed = self.install("1.0.0")
        root = installed.path.parent.parent
        self.library.remove(APP)
        self.assertFalse(root.exists())
        installed = self.install("1.0.0")
        (root / "user-data.txt").write_text("keep me")
        self.library.remove(APP)
        self.assertEqual((root / "user-data.txt").read_text(), "keep me")
        self.assertTrue((root / ".appglider").is_file())

    def test_appimagelauncher_folder_comes_from_its_settings_once_it_is_found(self) -> None:
        binfmt, config = self.root / "binfmt_misc", self.root / "config"
        binfmt.mkdir()
        config.mkdir()
        (binfmt / "status").write_text("enabled\n")
        home = {"HOME": str(self.root), "XDG_CONFIG_HOME": str(config)}
        with (
            patch("appglider.install.appimage.BINFMT_DIR", binfmt),
            patch("appglider.install.appimage.shutil.which", return_value=None) as which,
            patch.dict(os.environ, home),
        ):
            self.assertIsNone(appimagelauncher_folder())
            (binfmt / "appimage").write_text(
                "enabled\ninterpreter /usr/lib/appimagelauncher/binfmt-bypass\n"
            )
            self.assertEqual(appimagelauncher_folder(), self.root / "Applications")
            (binfmt / "appimage").unlink()
            which.side_effect = lambda name: "/usr/bin/x" if name == "AppImageLauncher" else None
            (config / "appimagelauncher.cfg").write_text(
                "[AppImageLauncher]\ndestination = ~/AppImages\n"
            )
            self.assertEqual(appimagelauncher_folder(), self.root / "AppImages")

    def test_nixos_without_appimage_support_explains_the_setting_instead_of_failing(
        self,
    ) -> None:
        installed = self.install("1.0.0")
        root = self.root / "nixos"
        marker, binfmt = root / "NIXOS", root / "binfmt_misc"
        binfmt.mkdir(parents=True)
        marker.write_text("")
        (binfmt / "status").write_text("enabled\n")
        (binfmt / "register").write_text("")
        (binfmt / "DOSWin").write_text("enabled\ninterpreter /usr/bin/wine\nmagic 4d5a\n")
        environment = {key: value for key, value in os.environ.items() if key != "NIX_LD"}

        def launch() -> MagicMock:
            with (
                patch("appglider.install.appimage.NIXOS_MARKER", marker),
                patch("appglider.install.appimage.BINFMT_DIR", binfmt),
                patch.dict(os.environ, environment, clear=True),
                patch("appglider.install.library.subprocess.Popen") as spawn,
            ):
                spawn.return_value.poll.return_value = None
                self.library.processes.clear()
                self.library.launch(APP, installed)
                return spawn

        with self.assertRaisesRegex(ValueError, r"programs\.appimage\.binfmt = true") as raised:
            launch()
        self.assertIn("nixos-rebuild switch", str(raised.exception))

        environment["NIX_LD"] = "/run/current-system/sw/share/nix-ld/lib/ld.so"
        launch().assert_called_once()
        del environment["NIX_LD"]

        (binfmt / "appimage-type2").write_text(
            "enabled\ninterpreter /nix/store/x-appimage-run\nflags: \noffset 0\n"
            "magic 7f454c46000000000000414902\n"
        )
        launch().assert_called_once()

        (binfmt / "appimage-type2").write_text("disabled\nmagic 7f454c46000000000000414902\n")
        with self.assertRaises(ValueError):
            launch()

        (binfmt / "status").unlink()  # binfmt_misc not mounted: unknown, so do not block
        launch().assert_called_once()

        marker.unlink()
        (binfmt / "status").write_text("enabled\n")
        launch().assert_called_once()

    def test_oversized_launch_log_is_rotated(self) -> None:
        installed = self.install("1.0.0")
        log = self.library.data_dir / "logs" / f"{APP.id}.log"
        log.parent.mkdir(parents=True)
        log.write_bytes(b"x" * (6 * 1024 * 1024))
        with patch("appglider.install.library.subprocess.Popen") as spawn:
            spawn.return_value.poll.return_value = None
            self.library.launch(APP, installed)
        self.assertEqual(log.stat().st_size, 0)
        self.assertEqual(log.with_name(log.name + ".1").stat().st_size, 6 * 1024 * 1024)

    def test_launching_a_running_app_leaves_its_oversized_log_alone(self) -> None:
        installed = self.install("1.0.0")
        log = self.library.data_dir / "logs" / f"{APP.id}.log"
        with patch("appglider.install.library.subprocess.Popen") as spawn:
            spawn.return_value.poll.return_value = None
            self.library.launch(APP, installed)
            log.write_bytes(b"x" * (6 * 1024 * 1024))
            with self.assertRaisesRegex(ValueError, "already running"):
                self.library.launch(APP, installed)
        self.assertEqual(log.stat().st_size, 6 * 1024 * 1024)
        self.assertFalse(log.with_name(log.name + ".1").exists())

    def test_terminal_apps_launch_through_the_desktop(self) -> None:
        installed = self.install("1.0.0")
        self.library.set_launch_options(APP.id, LaunchOptions(("--flag",), (("THEME", "dark"),)))

        def launch(desktop: str) -> MagicMock:
            with (
                patch.dict(os.environ, {"XDG_CURRENT_DESKTOP": desktop}),
                patch("appglider.install.shortcuts.shutil.which", lambda tool: f"/usr/bin/{tool}"),
                patch("appglider.install.library.subprocess.Popen") as spawn,
            ):
                spawn.return_value.poll.return_value = None
                self.library.processes.clear()
                self.library.launch(APP, installed)
                return spawn

        self.assertEqual(launch("KDE").call_args.args[0][0], str(installed.path))  # no metadata
        stamp = self.library._stamp(installed.path)
        groups = {"Desktop Entry": {"Exec": "ms %F", "Terminal": "true"}}
        self.library.save_desktop_metadata(APP, (stamp, groups))

        entry = self.library.data_dir / "launch" / f"{APP.id}.desktop"
        self.assertEqual(
            launch("KDE").call_args.args[0], ["/usr/bin/kioclient", "exec", str(entry)]
        )
        self.assertEqual(launch("GNOME").call_args.args[0], ["/usr/bin/gio", "launch", str(entry)])
        text = entry.read_text()
        self.assertIn("Terminal=true", text)
        self.assertIn('"THEME=dark"', text)
        self.assertIn(f'"{installed.path}" "--flag"', text)
        self.assertEqual(entry.stat().st_mode & 0o777, 0o700)

        self.library.processes.clear()
        with patch("appglider.install.shortcuts.shutil.which", return_value=None):
            with self.assertRaisesRegex(ValueError, "runs in a terminal"):
                self.library.launch(APP, installed)
        self.library.remove(APP)
        self.assertFalse(entry.exists())

    def test_other_changes_succeed_while_a_download_is_in_progress(self) -> None:
        data = appimage_bytes(b"slow")
        release = release_for("1.0.0", data)
        started, finish = Event(), Event()

        class Slow(io.BytesIO):
            def read(self, size=-1):
                started.set()
                finish.wait(5)
                return super().read(size)

        outcome = []

        def run() -> None:
            try:
                outcome.append(self.library.install(APP, release, Event(), ignore_progress))
            except Exception as error:  # pragma: no cover - reported by the assertion below
                outcome.append(error)

        with patch("appglider.github.http.request", return_value=Slow(data)):
            worker = Thread(target=run)
            worker.start()
            try:
                self.assertTrue(started.wait(5))
                self.library.set_release_preference(APP.id, True)
                self.library.set_build_variant(APP.id, "")
            finally:
                finish.set()
                worker.join(10)
        self.assertEqual(len(outcome), 1)
        self.assertIsInstance(outcome[0], Installed)
        self.assertEqual(self.library.scan()[APP.id].version, "1.0.0")

    def test_install_aborts_if_the_library_changed_during_the_download(self) -> None:
        first = self.install("1.0.0")
        data = appimage_bytes(b"new release")
        release = release_for("1.1.0", data)
        other = release_for("1.0.5", appimage_bytes(b"other"))

        class Interfering(io.BytesIO):
            def read(inner, size=-1):  # noqa: N805
                if not inner.tell():
                    # Another launcher activates a different version mid-download.
                    with patch(
                        "appglider.github.http.request",
                        return_value=io.BytesIO(appimage_bytes(b"other")),
                    ):
                        self.library.install(APP, other, Event(), ignore_progress)
                return super().read(size)

        with (
            patch("appglider.github.http.request", return_value=Interfering(data)),
            self.assertRaisesRegex(ValueError, "library changed"),
        ):
            self.library.install(APP, release, Event(), ignore_progress)
        record = self.library.scan()[APP.id]
        self.assertEqual(record.version, "1.0.5")
        self.assertTrue(first.path.parent.exists())
        self.assertFalse((first.path.parent.parent / "1.1.0").exists())
        self.assertFalse(list(first.path.parent.parent.glob(".download-*")))

    def test_catalog_is_cached_but_picks_up_edits_and_keeps_reporting_corruption(self) -> None:
        self.assertEqual(self.library.apps, self.library.apps)
        repositories = self.library.data_dir / "repositories.json"
        atomic_json(repositories, [{"repo": "owner/example-app", "name": "Example"}])
        self.assertEqual(self.library.apps[-1].repo, "owner/example-app")
        repositories.write_text("{broken")
        for _ in range(2):
            with self.assertRaisesRegex(ValueError, "Cannot read"):
                self.library.apps
        atomic_json(repositories, [])
        self.assertEqual(self.library.apps, ())
        atomic_json(repositories, [{"repo": APP.repo, "name": APP.name}])
        self.assertEqual(self.library.apps[0].repo, APP.repo)
        self.library.set_release_preference(APP.id, True)
        self.assertTrue(self.library.apps[0].include_prereleases)

    def test_install_needs_free_space_for_the_download(self) -> None:
        data = appimage_bytes()
        release = release_for("1.0.0", data)
        usage = shutil._ntuple_diskusage(10**12, 10**12 - 1024, 1024)
        with (
            patch("appglider.install.library.shutil.disk_usage", return_value=usage),
            patch("appglider.install.library.download") as fetch,
        ):
            with self.assertRaisesRegex(ValueError, "not enough free disk space"):
                self.library.install(APP, release, Event(), ignore_progress)
            fetch.assert_not_called()
        self.assertNotIn(APP.id, self.library.records())

    def test_existing_files_are_hashed_outside_the_lock_and_rechecked_cheaply(self) -> None:
        self.install("1.0.0")
        second = self.install("1.1.0")
        self.library.rollback(APP)
        real = hashlib.file_digest
        held: list[bool] = []

        def digest(handle, name):
            other = reopen(self.library)
            try:
                with other._lock(timeout=0):
                    held.append(False)
            except ValueError:
                held.append(True)
            return real(handle, name)

        with patch("appglider.install.records.hashlib.file_digest", side_effect=digest):
            again = self.install("1.1.0")  # the kept copy is hashed, then reused
        self.assertEqual(again.path, second.path)
        self.assertEqual(held, [False])

    def test_an_existing_file_with_another_checksum_is_kept(self) -> None:
        self.install("1.0.0")
        second = self.install("1.1.0")
        self.library.rollback(APP)
        second.path.write_bytes(appimage_bytes(b"tampered"))
        with self.assertRaisesRegex(ValueError, "different checksum; it was kept"):
            self.install("1.1.0")
        self.assertEqual(second.path.read_bytes(), appimage_bytes(b"tampered"))

    def test_an_existing_file_changed_after_hashing_is_not_activated(self) -> None:
        first = self.install("1.0.0")
        second = self.install("1.1.0")
        self.library.rollback(APP)
        real = Library._verify_existing

        def verify(library, release, destination):
            stamp = real(library, release, destination)
            os.utime(destination, ns=(1, 1))  # changed between the hash and activation
            return stamp

        with (
            patch.object(Library, "_verify_existing", verify),
            self.assertRaisesRegex(ValueError, "existing version changed"),
        ):
            self.install("1.1.0")
        self.assertEqual(self.library.scan()[APP.id].path, first.path)
        self.assertTrue(second.path.is_file())

    def test_lock_waits_briefly_then_reports_another_launcher(self) -> None:
        other = reopen(self.library)
        with self.library._lock():
            outcome: list[Exception] = []

            def attempt() -> None:
                try:
                    with other._lock(timeout=0.1):
                        pass
                except ValueError as error:
                    outcome.append(error)

            worker = Thread(target=attempt)
            worker.start()
            worker.join(5)
            self.assertRegex(str(outcome[0]), "Another launcher")
        holder = Event()

        def hold() -> None:
            with self.library._lock():
                holder.set()
                time.sleep(0.05)

        worker = Thread(target=hold)
        worker.start()
        self.assertTrue(holder.wait(5))
        with self.library._lock(timeout=3):
            pass
        worker.join(5)

    def test_taking_the_lock_again_in_one_thread_fails_at_once(self) -> None:
        other = reopen(self.library)
        with self.library._lock():
            started = time.monotonic()
            with self.assertRaisesRegex(RuntimeError, "already held"):
                with other._lock():
                    pass
            self.assertLess(time.monotonic() - started, 1)
        with self.library._lock():  # released normally afterwards
            pass

    def test_launch_smoke_with_harmless_native_executable(self) -> None:
        data = bytearray(Path(shutil.which("true")).read_bytes())
        data[8:11] = b"AI\x02"
        payload = bytes(data)
        with patch("appglider.github.http.request", return_value=io.BytesIO(payload)):
            installed = self.library.install(
                APP, release_for("1.0.0", payload), Event(), ignore_progress
            )
        self.library.launch(APP, installed)
        self.assertEqual(self.library.processes[APP.id].wait(timeout=5), 0)

    def test_launch_refuses_legacy_external_link(self) -> None:
        path = self.external / "photocraft.AppImage"
        path.write_bytes(appimage_bytes())
        with self.assertRaisesRegex(ValueError, "Only apps installed"):
            self.library.launch(APP, Installed(path, None, False))

    def foreign_entry(self, folder: Path, name: str, text: str) -> Path:
        folder.mkdir(parents=True, exist_ok=True)
        path = folder / name
        path.write_text(text)
        return path

    def shortcut_main_name(self) -> str:
        shortcut = self.library.desktop_dir / f"appglider-{APP.id}.desktop"
        return next(line for line in shortcut.read_text().splitlines() if line.startswith("Name="))

    def test_menu_name_is_plain_without_a_clash(self) -> None:
        self.install("1.0.0")
        self.assertEqual(self.shortcut_main_name(), "Name=PhotoCraft")

    def test_menu_name_gets_suffix_for_user_and_system_clashes(self) -> None:
        system = self.root / "share" / "applications"
        self.library.system_data_dirs = (system,)
        self.foreign_entry(
            self.library.desktop_dir, "other.desktop", "[Desktop Entry]\nName=photocraft\n"
        )
        self.install("1.0.0")
        self.assertEqual(self.shortcut_main_name(), "Name=PhotoCraft (AppGlider)")
        (self.library.desktop_dir / "other.desktop").unlink()
        self.assertEqual(self.library.refresh_shortcut_names(), 1)
        self.assertEqual(self.shortcut_main_name(), "Name=PhotoCraft")
        self.foreign_entry(system, "sys.desktop", "[Desktop Entry]\nName=PHOTOCRAFT\n")
        self.assertEqual(self.library.refresh_shortcut_names(), 1)
        self.assertEqual(self.shortcut_main_name(), "Name=PhotoCraft (AppGlider)")
        self.assertEqual(self.library.refresh_shortcut_names(), 0)

    def test_menu_name_ignores_hidden_and_appglider_entries(self) -> None:
        system = self.root / "share" / "applications"
        self.library.system_data_dirs = (system,)
        for name, extra in (("a", "NoDisplay=true\n"), ("b", "Hidden=true\n")):
            self.foreign_entry(
                system, f"{name}.desktop", f"[Desktop Entry]\nName=PhotoCraft\n{extra}"
            )
        self.foreign_entry(
            self.library.desktop_dir,
            "appglider.desktop",
            "[Desktop Entry]\nName=PhotoCraft\nX-AppGlider=true\n",
        )
        self.install("1.0.0")
        self.assertEqual(self.shortcut_main_name(), "Name=PhotoCraft")

    def test_menu_name_ignores_system_entry_hidden_by_user_copy(self) -> None:
        system = self.root / "share" / "applications"
        self.library.system_data_dirs = (system,)
        self.foreign_entry(system, "photo.desktop", "[Desktop Entry]\nName=PhotoCraft\n")
        self.foreign_entry(
            self.library.desktop_dir,
            "photo.desktop",
            "[Desktop Entry]\nName=PhotoCraft\nNoDisplay=true\n",
        )
        self.install("1.0.0")
        self.assertEqual(self.shortcut_main_name(), "Name=PhotoCraft")

    def test_name_refresh_keeps_foreign_files_and_actions(self) -> None:
        self.install("1.0.0")
        shortcut = self.library.desktop_dir / f"appglider-{APP.id}.desktop"
        shortcut.write_text(
            shortcut.read_text() + "\n[Desktop Action new]\nName=PhotoCraft\nExec=x\n"
        )
        other = self.foreign_entry(
            self.library.desktop_dir, "other.desktop", "[Desktop Entry]\nName=PhotoCraft\n"
        )
        before = other.read_bytes()
        self.assertEqual(self.library.refresh_shortcut_names(), 1)
        self.assertEqual(self.shortcut_main_name(), "Name=PhotoCraft (AppGlider)")
        self.assertIn("[Desktop Action new]\nName=PhotoCraft\nExec=x", shortcut.read_text())
        self.assertEqual(other.read_bytes(), before)

    def test_menu_shortcut_tracks_active_version_without_duplicates(self) -> None:
        first = self.install("1.0.0")
        shortcut = self.library.desktop_dir / f"appglider-{APP.id}.desktop"
        self.assertIn("Name=PhotoCraft\n", shortcut.read_text())
        self.assertIn(str(first.path), shortcut.read_text())
        second = self.install("1.1.0")
        self.assertEqual(list(self.library.desktop_dir.glob("*.desktop")), [shortcut])
        self.assertIn(str(second.path), shortcut.read_text())
        self.assertNotIn(str(first.path), shortcut.read_text())
        self.library.rollback(APP)
        self.assertIn(str(first.path), shortcut.read_text())
        shortcut.unlink()
        self.library.create_shortcut(APP)
        self.assertIn(str(first.path), shortcut.read_text())
        self.assertEqual(list(self.library.desktop_dir.glob("*.desktop")), [shortcut])

    def test_launcher_shortcut_is_stable_and_preserves_foreign_entries(
        self,
    ) -> None:
        shortcut = self.library.create_launcher_shortcut([sys.executable, "-O", "-m", "appglider"])
        self.assertIn("Name=AppGlider\n", shortcut.read_text())
        self.assertIn(desktop_exec([sys.executable, "-O", "-m", "appglider"]), shortcut.read_text())
        self.assertTrue((self.library.data_dir / "icons" / "appglider.png").is_file())
        self.assertEqual(
            self.library.create_launcher_shortcut([sys.executable, "-O", "-m", "appglider"]),
            shortcut,
        )
        self.assertEqual(list(self.library.desktop_dir.glob("*.desktop")), [shortcut])
        shortcut.write_text("[Desktop Entry]\nName=Someone else's shortcut\n")
        with self.assertRaisesRegex(OSError, "another application"):
            self.library.create_launcher_shortcut([sys.executable, "-O", "-m", "appglider"])
        self.assertIn("Someone else's shortcut", shortcut.read_text())

    def test_unrecognised_entries_are_preserved_until_explicitly_discarded(self) -> None:
        self.install("1.0.0")
        state = self.library.data_dir / "library.json"
        entries = json.loads(state.read_text())
        orphan = {"path": "/gone/Old.AppImage", "version": "2.0", "managed": True}
        entries["old-app"] = orphan
        atomic_json(state, entries)
        self.assertEqual(set(self.library.records()), {APP.id})
        self.assertEqual(self.library.orphans(), [Orphan("old-app", "/gone/Old.AppImage", "2.0")])
        self.install("1.1.0")
        self.assertEqual(json.loads(state.read_text())["old-app"], orphan)
        self.library.discard_orphans({"unrelated"})
        self.assertEqual(len(self.library.orphans()), 1)
        self.library.discard_orphans({"old-app"})
        self.assertEqual(self.library.orphans(), [])
        self.assertEqual(set(json.loads(state.read_text())), {APP.id})
        self.assertEqual(self.library.records()[APP.id].version, "1.1.0")

    def test_malformed_entries_still_fail_without_rewriting_the_file(self) -> None:
        state = self.library.data_dir / "library.json"
        state.parent.mkdir(parents=True, exist_ok=True)
        state.write_text('{"old-app": "not an object"}')
        with self.assertRaisesRegex(ValueError, "preserved"):
            self.library.records()
        self.assertEqual(state.read_text(), '{"old-app": "not an object"}')

    def test_finished_processes_are_reaped(self) -> None:
        done = subprocess.Popen([sys.executable, "-c", "pass"])
        done.wait()
        running = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(30)"])
        self.addCleanup(lambda: (running.kill(), running.wait()))
        self.library.processes = {"done": done, "running": running}
        self.library.reap_processes()
        self.assertEqual(list(self.library.processes), ["running"])

    def test_refresh_keeps_a_working_shortcut_unless_a_newer_image_takes_over(self) -> None:
        old, new = Path(self.temp.name) / "old.AppImage", Path(self.temp.name) / "new.AppImage"
        old.write_bytes(b"old")
        new.write_bytes(b"new")
        os.utime(old, (1_000, 1_000))
        os.utime(new, (2_000, 2_000))
        shortcut = self.library.refresh_launcher_shortcut([str(old)], packaged=True)
        self.assertIn(desktop_exec([str(old)]), shortcut.read_text())
        development = ["/project/.venv/bin/python", "-O", "-m", "appglider"]
        self.library.refresh_launcher_shortcut(development, packaged=False)
        self.assertIn(desktop_exec([str(old)]), shortcut.read_text())
        self.library.refresh_launcher_shortcut([str(new)], packaged=True)
        self.assertIn(desktop_exec([str(new)]), shortcut.read_text())
        self.library.refresh_launcher_shortcut([str(old)], packaged=True)
        self.assertIn(desktop_exec([str(new)]), shortcut.read_text())
        new.unlink()
        self.library.refresh_launcher_shortcut(development, packaged=False)
        self.assertIn(desktop_exec(development), shortcut.read_text())

    def test_entries_from_older_versions_gain_the_appimagelauncher_bypass(self) -> None:
        image = Path(self.temp.name) / "AppGlider.AppImage"
        image.write_bytes(b"image")
        bypass = f'Exec="env" "APPIMAGELAUNCHER_DISABLE=1" "{image}"'
        for path, write, refresh in (
            (
                self.library.desktop_dir / "appglider.desktop",
                self.library.create_launcher_shortcut,
                self.library.refresh_launcher_shortcut,
            ),
            (
                self.library.autostart_file,
                self.library.enable_autostart,
                self.library.refresh_autostart,
            ),
        ):
            with self.subTest(path=path.name):
                write([str(image)])
                old = path.read_text().replace('"env" "APPIMAGELAUNCHER_DISABLE=1" ', "")
                path.write_text(old)
                refresh([str(image)], packaged=True)
                self.assertIn(bypass, path.read_text())

    def test_refresh_replaces_a_stale_icon_copy_without_rewriting_the_shortcut(self) -> None:
        image = Path(self.temp.name) / "glider.AppImage"
        image.write_bytes(b"image")
        shortcut = self.library.refresh_launcher_shortcut([str(image)], packaged=True)
        icon = self.library.data_dir / "icons" / "appglider.png"
        icon.write_bytes(b"icon from an older release")
        before = shortcut.read_text()
        self.library.refresh_launcher_shortcut([str(image)], packaged=True)
        self.assertEqual(icon.read_bytes(), APP_TASKBAR_ICON.read_bytes())
        self.assertEqual(shortcut.read_text(), before)

    def test_autostart_enable_writes_a_marked_tray_entry_and_disable_removes_it(self) -> None:
        self.assertFalse(self.library.autostart_enabled())
        path = self.library.enable_autostart(["/home/a b/AppGlider.AppImage"])
        self.assertEqual(path, self.root / "autostart" / "appglider.desktop")
        lines = path.read_text().splitlines()
        self.assertIn(
            'Exec="env" "APPIMAGELAUNCHER_DISABLE=1" "/home/a b/AppGlider.AppImage" "--tray"', lines
        )
        for line in ("Type=Application", "Terminal=false", "X-AppGlider=true"):
            self.assertIn(line, lines)
        self.assertIn("X-GNOME-Autostart-enabled=true", lines)
        self.assertTrue((self.root / "data" / "icons" / "appglider.png").is_file())
        self.assertTrue(self.library.autostart_enabled())
        self.library.disable_autostart()
        self.assertFalse(path.exists())
        self.library.disable_autostart()  # already off

    def test_autostart_leaves_foreign_files_and_symlinks_alone(self) -> None:
        directory = self.root / "autostart"
        directory.mkdir()
        path = directory / "appglider.desktop"
        path.write_text("[Desktop Entry]\nExec=/bin/true\n")
        self.assertFalse(self.library.autostart_enabled())
        with self.assertRaisesRegex(OSError, "another application"):
            self.library.enable_autostart(["/x"])
        with self.assertRaisesRegex(OSError, "another application"):
            self.library.disable_autostart()
        self.library.refresh_autostart(["/x"], packaged=True)
        self.assertEqual(path.read_text(), "[Desktop Entry]\nExec=/bin/true\n")
        path.unlink()
        target = self.root / "target.desktop"
        target.write_text("[Desktop Entry]\nX-AppGlider=true\n")
        path.symlink_to(target)
        self.assertFalse(self.library.autostart_enabled())
        with self.assertRaises(OSError):
            self.library.enable_autostart(["/x"])
        with self.assertRaises(OSError):
            self.library.disable_autostart()
        self.assertTrue(path.is_symlink())
        self.assertEqual(target.read_text(), "[Desktop Entry]\nX-AppGlider=true\n")

    def test_autostart_refresh_repairs_a_moved_command_but_never_creates_the_entry(self) -> None:
        old, new = self.root / "old.AppImage", self.root / "new.AppImage"
        self.library.refresh_autostart([str(old)], packaged=True)
        self.assertFalse(self.library.autostart_file.exists())
        self.library.enable_autostart([str(old)])
        # The old image is gone, so any start repairs the entry.
        self.library.refresh_autostart([str(new)], packaged=False)
        self.assertIn(f'"{new}" "--tray"', self.library.autostart_file.read_text())
        before = self.library.autostart_file.stat().st_mtime_ns
        self.library.refresh_autostart([str(new)], packaged=True)
        self.assertEqual(self.library.autostart_file.stat().st_mtime_ns, before)

    def test_autostart_refresh_keeps_a_working_entry_for_dev_runs_and_older_images(self) -> None:
        current, other = self.root / "current.AppImage", self.root / "other.AppImage"
        current.write_bytes(b"current")
        other.write_bytes(b"other")
        os.utime(other, ns=(1, 1))  # older than the entry's target
        self.library.enable_autostart([str(current)])
        entry = self.library.autostart_file.read_text()
        self.library.refresh_autostart([sys.executable, "-O", "-m", "appglider"], packaged=False)
        self.library.refresh_autostart([str(other)], packaged=True)
        self.assertEqual(self.library.autostart_file.read_text(), entry)
        # Now newer: a newer packaged image takes over. Set the time outright, since two
        # files written in quick succession can share a coarse file timestamp.
        later = current.stat().st_mtime_ns + 1_000_000_000
        os.utime(other, ns=(later, later))
        self.library.refresh_autostart([str(other)], packaged=True)
        self.assertIn(f'"{other}" "--tray"', self.library.autostart_file.read_text())

    def test_refresh_still_refuses_foreign_shortcuts(self) -> None:
        shortcut = self.library.desktop_dir / "appglider.desktop"
        shortcut.parent.mkdir(parents=True)
        shortcut.write_text("[Desktop Entry]\nExec=/bin/true\n")
        with self.assertRaisesRegex(OSError, "another application"):
            self.library.refresh_launcher_shortcut(["/x.AppImage"], packaged=True)

    def test_packaged_shortcut_accepts_image_path_with_spaces(self) -> None:
        shortcut = self.library.create_launcher_shortcut(["/home/a b/AppGlider.AppImage"])
        self.assertIn(
            'Exec="env" "APPIMAGELAUNCHER_DISABLE=1" "/home/a b/AppGlider.AppImage"\n',
            shortcut.read_text(),
        )

    def test_failed_shortcut_write_preserves_the_previous_entry(self) -> None:
        self.install("1.0.0")
        self.library.create_launcher_shortcut(["/first/AppGlider.AppImage"])
        replace = os.replace
        for name, repair in (
            (f"appglider-{APP.id}.desktop", lambda: self.library.create_shortcut(APP)),
            ("appglider.desktop", lambda: self.library.create_launcher_shortcut(["/second"])),
        ):
            shortcut = self.library.desktop_dir / name
            original = shortcut.read_bytes()

            def fail_shortcut(source, destination):
                if destination == shortcut:
                    raise OSError("disk full")
                return replace(source, destination)

            with (
                patch("appglider.core.storage.os.replace", side_effect=fail_shortcut),
                self.assertRaisesRegex(OSError, "disk full"),
            ):
                repair()
            self.assertEqual(shortcut.read_bytes(), original)
            self.assertEqual(list(self.library.desktop_dir.glob(f".{name}-*")), [])

    def test_shortcut_commands_quote_special_characters_and_reject_control_characters(self) -> None:
        self.assertEqual(desktop_exec(["/a path/100%/app", "-m"]), '"/a path/100%%/app" "-m"')
        self.assertEqual(desktop_exec(['a"$`\\b']), '"a\\\\"\\\\$\\\\`\\\\\\\\b"')
        with self.assertRaisesRegex(ValueError, "control characters"):
            desktop_exec(["/bad\npath"])

    def test_reopen_preserves_library_and_shortcut_ownership(self) -> None:
        installed = self.install("1.0.0")
        marker = installed.path.parent.parent / ".appglider"
        self.assertEqual(marker.read_text(), f"AppGlider\n{APP.id}\n{APP.repo}\n")
        state = (self.library.data_dir / "library.json").read_bytes()
        shortcut = self.library.desktop_dir / f"appglider-{APP.id}.desktop"
        shortcut.write_text(
            shortcut.read_text().replace("Name=PhotoCraft", "Name=Outdated application label")
        )
        reopened = reopen(self.library)
        self.assertEqual(reopened.scan()[APP.id], installed)
        reopened.create_shortcut(APP)
        self.assertIn("Name=PhotoCraft\n", shortcut.read_text())
        self.assertEqual((self.library.data_dir / "library.json").read_bytes(), state)
        self.assertEqual(list(self.library.desktop_dir.glob("*.desktop")), [shortcut])

    def test_shortcut_repair_and_uninstall_preserve_other_shortcuts(self) -> None:
        self.install("1.0.0")
        own = self.library.desktop_dir / f"appglider-{APP.id}.desktop"
        own.write_text("[Desktop Entry]\nName=Someone else's shortcut\n")
        contents = own.read_text()
        with self.assertRaisesRegex(OSError, "not owned"):
            self.library.create_shortcut(APP)
        original = self.library.desktop_dir / "ai.storyteller.photocraft.desktop"
        original.write_text("[Desktop Entry]\nName=PhotoCraft from another installer\n")
        self.library.remove(APP)
        self.assertEqual(own.read_text(), contents)
        self.assertIn("another installer", original.read_text())

    def test_uninstall_removes_only_own_menu_entries_that_launch_the_removed_appimage(
        self,
    ) -> None:
        first = self.install("1.0.0")
        second = self.install("1.1.0")
        directory = self.library.desktop_dir

        def entry(name: str, exec_line: str, own: bool = True) -> Path:
            path = directory / name
            marker = "X-AppGlider=true\n" if own else ""
            path.write_text(f"[Desktop Entry]\nName={name}\n{exec_line}\n{marker}")
            return path

        old_version = entry("old-version.desktop", f"Exec={first.path} %U")
        with_env = entry("with-env.desktop", f'Exec=env A=1 "{second.path}" %F')
        foreign = entry("ai.storyteller.photocraft.desktop", f'Exec="{second.path}" %F', False)
        other_app = entry("other.desktop", 'Exec="/usr/bin/other" %F')
        other_env = entry("other-env.desktop", "Exec=env A=1 /usr/bin/other %F")
        no_command = entry("none.desktop", "Terminal=false")
        broken = entry("broken.desktop", 'Exec="unterminated')
        self.library.remove(APP)
        self.assertFalse(old_version.exists())
        self.assertFalse(with_env.exists())
        for kept in (foreign, other_app, other_env, no_command, broken):
            self.assertTrue(kept.exists())

    def test_shortcut_repair_preserves_existing_and_dangling_symlink_targets(self) -> None:
        self.install("1.0.0")
        shortcut = self.library.desktop_dir / f"appglider-{APP.id}.desktop"
        target = self.external / "foreign.desktop"
        contents = "[Desktop Entry]\nName=Foreign\nX-AppGlider=true\n"
        for existing in (True, False):
            with self.subTest(existing=existing):
                if existing:
                    target.write_text(contents)
                else:
                    target.unlink()
                shortcut.unlink()
                shortcut.symlink_to(target)
                with self.assertRaisesRegex(OSError, "not owned"):
                    self.library.create_shortcut(APP)
                self.assertTrue(shortcut.is_symlink())
                self.assertEqual(target.exists(), existing)
                if existing:
                    self.assertEqual(target.read_text(), contents)


class PreviousCopyTests(unittest.TestCase):
    def test_the_kept_copy_is_described_by_version_and_size_or_not_at_all(self) -> None:
        with tempfile.TemporaryDirectory() as name:
            folder = Path(name) / "1.0.0"
            folder.mkdir()
            kept = folder / "app.AppImage"
            kept.write_bytes(b"x" * 1234)
            current = Installed(
                Path(name) / "1.1.0" / "app.AppImage", "1.1.0", True, kept, False, True
            )
            described = previous_copy(current)
            assert described is not None
            self.assertEqual(
                (described.path, described.version, described.size, described.prerelease),
                (kept, "1.0.0", 1234, True),
            )
            self.assertIsNone(previous_copy(None))
            self.assertIsNone(previous_copy(Installed(current.path, "1.1.0", True)))
            self.assertIsNone(previous_copy(Installed(current.path, "1.1.0", True, folder)))
            kept.unlink()
            self.assertIsNone(previous_copy(current))


class ReleaseTests(unittest.TestCase):
    def metadata(self) -> dict:
        data = appimage_bytes()
        release = release_for("1.2.3", data)
        return {
            "tag_name": "v1.2.3",
            "draft": False,
            "prerelease": False,
            "assets": [
                {
                    "name": release.name,
                    "browser_download_url": release.url,
                    "size": len(data),
                    "digest": "sha256:" + release.sha256,
                },
            ],
        }

    def test_selects_only_correct_architecture_and_repository(self) -> None:
        metadata = self.metadata()
        selected = select_release(APP, metadata, architecture())
        self.assertEqual(selected.version, "1.2.3")
        with self.assertRaisesRegex(ValueError, "No supported wrong-arch AppImage filename"):
            select_release(APP, metadata, "wrong-arch")
        metadata["assets"][0]["browser_download_url"] = "https://evil.example/payload.AppImage"
        with self.assertRaisesRegex(ValueError, "repository"):
            select_release(APP, metadata, architecture())

    def test_checksum_fallback_matches_filename_not_another_asset(self) -> None:
        metadata = self.metadata()
        expected = metadata["assets"][0].pop("digest").removeprefix("sha256:")
        filename = metadata["assets"][0]["name"]
        with patch(
            "appglider.github.http.read_metadata",
            side_effect=[json.dumps(metadata).encode(), f"{expected}  {filename}\n".encode()],
        ):
            self.assertEqual(latest_release(APP, Event()).sha256, expected)
        with patch(
            "appglider.github.http.read_metadata",
            side_effect=[
                json.dumps(metadata).encode(),
                f"{expected}  other-file.AppImage\n".encode(),
            ],
        ):
            with self.assertRaisesRegex(ValueError, "checksum"):
                latest_release(APP, Event())

    def test_rejects_prereleases_unsafe_tags_and_bad_size(self) -> None:
        for key, value in (("draft", True), ("prerelease", True), ("tag_name", "../evil")):
            metadata = self.metadata()
            metadata[key] = value
            with self.subTest(key=key), self.assertRaises(ValueError):
                select_release(APP, metadata, architecture())
        metadata = self.metadata()
        metadata["assets"][0]["size"] = -1
        with self.assertRaises(ValueError):
            select_release(APP, metadata, architecture())

    def test_a_bare_appimage_extension_is_not_a_filename(self) -> None:
        # pathlib sees no suffix in ".AppImage", so the library could never manage it later.
        metadata = self.metadata()
        bare = {**metadata["assets"][0], "name": ".AppImage"}
        bare["browser_download_url"] = bare["browser_download_url"].rsplit("/", 1)[0] + "/.AppImage"
        with self.assertRaisesRegex(ValueError, "AppImage"):
            select_release(APP, {**metadata, "assets": [bare]}, architecture())
        both = {**metadata, "assets": [bare, *metadata["assets"]]}
        chosen = select_release(APP, both, architecture())
        self.assertEqual(chosen.name, metadata["assets"][0]["name"])

    def test_release_notes_and_date_come_from_the_api_and_are_bounded_and_validated(self) -> None:
        metadata = {
            **self.metadata(),
            "body": "## New\n\n- one",
            "published_at": "2026-10-19T14:02:11Z",
        }
        release = select_release(APP, metadata, architecture())
        self.assertEqual((release.notes, release.published), ("## New\n\n- one", "2026-10-19"))
        long = select_release(APP, {**metadata, "body": "x" * 50_000}, architecture())
        self.assertEqual(len(long.notes), 20_000)
        for bad in (None, 5, ["x"], {"a": 1}):
            self.assertEqual(
                select_release(APP, {**metadata, "body": bad}, architecture()).notes, ""
            )
        for bad in (None, 20261019, "yesterday", "2026-13-45", "2026-10-19" + "T" * 200, ""):
            self.assertEqual(
                select_release(APP, {**metadata, "published_at": bad}, architecture()).published, ""
            )
        plain = select_release(APP, self.metadata(), architecture())
        self.assertEqual((plain.notes, plain.published), ("", ""))

    def test_versions_compare_numerically_and_do_not_guess_unknown_versions(self) -> None:
        self.assertGreater(version_key("1.10.0"), version_key("1.9.0"))
        self.assertGreater(version_key("1.0.0"), version_key("1.0.0-rc.1"))
        self.assertFalse(release_for("1.0.0", appimage_bytes()).newer_than(None))


class RunningTests(unittest.TestCase):
    """`running` finds a process by its executable or by the APPIMAGE it was started from."""

    def setUp(self) -> None:
        self.root = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.root, ignore_errors=True)
        self.image = self.root / "App.AppImage"
        shutil.copy2(shutil.which("sleep") or "/bin/sleep", self.image)

    def start(self, argv: list[str], env: dict[str, str] | None = None) -> None:
        process = subprocess.Popen(argv, env={**os.environ, **(env or {})})
        self.addCleanup(process.wait)
        self.addCleanup(process.kill)

    def seen(self, path: Path) -> bool:
        # The new process shows its own executable only once exec has finished.
        deadline = time.monotonic() + 5
        while not library_module.running(path) and time.monotonic() < deadline:
            time.sleep(0.02)
        return library_module.running(path)

    def test_finds_the_executable_and_the_appimage_variable_and_nothing_else(self) -> None:
        self.assertFalse(library_module.running(self.image))
        self.start([str(self.image), "30"])
        self.assertTrue(self.seen(self.image))
        other = self.root / "Other.AppImage"
        other.touch()
        self.assertFalse(library_module.running(other))
        self.start([shutil.which("sleep") or "/bin/sleep", "30"], {"APPIMAGE": str(other)})
        self.assertTrue(self.seen(other))


if __name__ == "__main__":
    unittest.main()
