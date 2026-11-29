"""The App page, its controls and the release notes it shows."""

import errno
import io
import os
import tempfile
import time
import unittest
from dataclasses import replace
from pathlib import Path
from threading import Event, get_ident
from unittest.mock import patch

os.environ.setdefault("QT_QPA_PLATFORM", "offscreen")

from catalog_fixture import APPS, stock
from gui_helpers import close_window, search
from PySide6.QtCore import QSettings, Qt, QThreadPool, QUrl
from PySide6.QtGui import QImage
from PySide6.QtTest import QTest
from PySide6.QtWidgets import QApplication, QBoxLayout, QLabel, QMessageBox
from test_builds import BAMBU, bambu_metadata, chosen_bambu
from test_library import APP, appimage_bytes, release_for

from appglider import APP_ICON
from appglider.github import assets, versions
from appglider.github.assets import Release
from appglider.github.http import UNREACHABLE
from appglider.github.icons import IconCandidate, normalise_icon
from appglider.github.release_info import ReleaseInfo, ReleaseOption, info_path
from appglider.install.library import AppRunning, Library
from appglider.ui.controls import MessageBox, Segmented, Switch
from appglider.ui.jobs import TaskResult
from appglider.ui.notes import NotesBrowser
from appglider.ui.pages.app_page import (
    format_date,
    format_size,
    release_page_url,
    version_text,
)
from appglider.ui.window import LauncherWindow

BLUE = (
    b'<svg xmlns="http://www.w3.org/2000/svg" width="32" height="32">'
    b'<path d="M0 0H32V32H0Z" fill="blue"/></svg>'
)
RED = BLUE.replace(b"blue", b"red")


class AppPageTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.qt = QApplication.instance() or QApplication([])
        cls.qt.setStyle("Fusion")

    def setUp(self) -> None:
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        root = Path(self.temp.name)
        self.library = stock(Library(root / "data", root / "apps", root / "desktop"))
        self.settings = QSettings(str(root / "settings.ini"), QSettings.Format.IniFormat)
        self.settings.setValue("appearance/theme", "Light")
        self.window = LauncherWindow(self.settings, self.library)
        self.window.show()
        self.addCleanup(close_window, self.window)
        self.page = self.window.app_page
        self.qt.processEvents()

    def wait_for_task(self) -> None:
        # The window and the page get the result as two separate events; on a slow machine
        # the task can be cleared before the page has seen it, so wait for both.
        deadline = time.monotonic() + 5
        while (self.window.task is not None or self.page.pending) and time.monotonic() < deadline:
            QTest.qWait(10)
            time.sleep(0.001)
        self.assertIsNone(self.window.task, "Background operation did not finish")
        self.assertEqual(self.page.pending, "", "The page did not receive the result")

    def install(self, *versions: str) -> None:
        for version in versions:
            payload = appimage_bytes(version.encode())
            with patch("appglider.github.http.request", return_value=io.BytesIO(payload)):
                self.library.install(
                    APP, release_for(version, payload), Event(), lambda *args: None
                )
        self.window.scan_installed()

    def release_info(self) -> ReleaseInfo:
        payload = appimage_bytes()
        stable = release_for("1.0.0", payload)
        preview = replace(release_for("1.1.0-beta.1", payload), prerelease=True, is_latest=False)
        return ReleaseInfo(
            ReleaseOption(stable.version, stable),
            ReleaseOption(preview.version, preview),
            time.time(),
        )

    def answer(self, *buttons: str):
        """Stand-in for QMessageBox.exec that presses the named buttons, one dialog each."""
        pressed = iter(buttons)

        def exec_(box: QMessageBox) -> int:
            text = next(pressed)
            next(button for button in box.buttons() if button.text() == text).click()
            return 0

        return patch.object(QMessageBox, "exec", new=exec_)

    def wait_for_force_close(self) -> None:
        deadline = time.monotonic() + 5
        while self.window.force_task is not None and time.monotonic() < deadline:
            QTest.qWait(10)
        self.assertIsNone(self.window.force_task, "Force close did not finish")

    # Force close

    def test_force_close_shows_only_while_the_app_runs_and_asks_first(self) -> None:
        window, library = self.window, self.library
        self.install("1.0.0")
        row = window.cards[APP.id]
        with patch.object(library, "app_running", return_value=False):
            row.update_running()
            self.assertFalse(row.force_action.isVisible())
            window.open_app(APP.id)
            self.assertFalse(self.page.force_row.isVisibleTo(self.page))
        with patch.object(library, "app_running", return_value=True):
            row.update_running()
            self.assertTrue(row.force_action.isVisible())
            self.page.update_running()
            self.assertTrue(self.page.force_row.isVisibleTo(self.page))
            self.assertEqual(self.page.force_button.accessibleName(), f"Force close {APP.name}")
            with (
                patch.object(library, "force_close", return_value=True) as force_close,
                self.answer("Cancel", "Force close"),
            ):
                self.page.force_button.click()
                force_close.assert_not_called()
                self.page.force_button.click()
                self.wait_for_force_close()
            force_close.assert_called_once()
        self.assertEqual(window.footer.text(), f"Closed {APP.name}.")
        with patch.object(library, "app_running", return_value=False):
            self.page.update_running()
            self.assertFalse(self.page.force_row.isVisibleTo(self.page))

    def test_an_action_stopped_by_a_running_app_offers_force_close(self) -> None:
        window, library = self.window, self.library
        self.install("1.0.0", "1.1.0")
        blocked = AppRunning(APP.id, f"Close {APP.name} first: its portable data moves.")
        with (
            patch.object(library, "rollback", side_effect=blocked),
            patch.object(library, "force_close", return_value=False) as force_close,
            self.answer("Force close…", "Force close"),
            patch(
                "appglider.ui.window.MessageBox.confirm",
                return_value=(True, False),
            ),
        ):
            window.rollback_app(APP.id)
            self.wait_for_task()
            self.wait_for_force_close()
        force_close.assert_called_once()
        self.assertEqual(window.footer.text(), f"{APP.name} is still running.")
        self.assertEqual(library.scan()[APP.id].version, "1.1.0")

    # Opening, leaving and following the window

    def test_rows_open_the_page_and_back_restores_view_filter_and_search(self) -> None:
        window = self.window
        self.install("1.0.0")
        window.filter_installed.setChecked(True)
        search(window, "photo")
        self.qt.processEvents()
        self.assertEqual([row.app.id for row in window.app_list.rows], [APP.id])
        window.cards[APP.id].details_requested.emit(APP.id)
        self.assertIs(window.pages.currentWidget(), self.page)
        self.assertEqual(self.page.app_id, APP.id)
        self.assertEqual(self.page.back_button.text(), "‹ Library")
        self.assertTrue(window.nav_library.isChecked())
        self.page.back_button.click()
        self.assertEqual(window.pages.currentIndex(), 0)
        self.assertEqual(window.view, "library")
        self.assertTrue(window.filter_installed.isChecked())
        self.assertEqual(window.search.text(), "photo")
        self.assertEqual([row.app.id for row in window.app_list.rows], [APP.id])
        self.assertIsNone(self.page.app_id)

    def test_the_back_link_names_the_updates_view_and_keeps_it_selected(self) -> None:
        window = self.window
        self.install("1.0.0")
        window.releases[APP.id] = release_for("1.1.0", appimage_bytes())
        window.scan_installed()
        window.show_view("updates")
        window.open_app(APP.id)
        self.assertEqual(self.page.back_button.text(), "‹ Updates")
        self.assertTrue(window.nav_updates.isChecked())
        self.assertFalse(window.nav_library.isChecked())
        self.page.back_button.click()
        self.assertEqual(window.view, "updates")
        self.assertEqual(window.page_title.text(), "Updates")
        self.assertEqual([row.app.id for row in window.app_list.rows], [APP.id])

    def test_the_scroll_position_of_the_list_comes_back(self) -> None:
        window = self.window
        window.resize(1000, 400)
        self.qt.processEvents()
        bar = window.scroll_area.verticalScrollBar()
        self.assertGreater(bar.maximum(), 100)
        bar.setValue(120)
        window.open_app(APPS[5].id)
        self.page.back_button.click()
        self.qt.processEvents()
        self.assertEqual(bar.value(), 120)

    def test_choosing_a_sidebar_entry_leaves_the_page(self) -> None:
        for entry, view in (
            (self.window.nav_library, "library"),
            (self.window.nav_updates, "updates"),
        ):
            self.window.open_app(APP.id)
            self.assertIs(self.window.pages.currentWidget(), self.page)
            entry.click()
            self.assertEqual(self.window.pages.currentIndex(), 0)
            self.assertEqual(self.window.view, view)

    def test_the_page_follows_window_state_and_closes_when_its_app_is_removed(self) -> None:
        window = self.window
        window.open_app(APP.id)
        self.assertEqual(self.page.chip.text(), "Not installed")
        self.install("1.0.0")
        self.assertEqual(self.page.chip.text(), "Not checked")
        self.assertTrue(self.page.launch_button.isVisibleTo(self.page))
        window.releases[APP.id] = release_for("1.1.0", appimage_bytes())
        window.refresh()
        self.assertEqual(self.page.chip.text(), "↑ v1.1.0")
        self.assertEqual(self.page.action_button.text(), "Update")
        self.assertIn("v1.1.0", self.page.action_button.toolTip())
        self.assertEqual(self.page.chip.property("state"), "update")
        self.assertFalse(self.page.channel_chip.isVisibleTo(self.page))
        window.pinned.add(APP.id)
        window.refresh()
        self.assertTrue(self.page.pin_switch.isChecked())
        self.library.remove(APP)
        window.scan_installed()
        self.assertIs(window.pages.currentWidget(), self.page)
        self.assertEqual(self.page.chip.text(), "Not installed")
        self.library.remove_repository(APP.id)
        window.scan_installed()
        self.assertEqual(window.pages.currentIndex(), 0)
        self.assertIsNone(self.page.app_id)
        self.assertNotIn(APP.id, window.cards)

    def test_the_primary_action_follows_the_same_rules_as_the_row(self) -> None:
        window = self.window
        window.open_app(APP.id)
        self.assertEqual(self.page.action_button.text(), "Install")
        self.assertFalse(self.page.launch_button.isVisibleTo(self.page))
        with patch.object(window, "install_app") as install:
            self.page.action_button.click()
            install.assert_called_once_with(APP.id)
        self.install("1.0.0")
        self.assertTrue(self.page.action_button.isHidden())
        self.assertEqual(self.page.launch_button.objectName(), "primary")
        with patch.object(window, "launch_app") as launch:
            self.page.launch_button.click()
            launch.assert_called_once_with(APP.id)
        window.releases[APP.id] = release_for("1.1.0", appimage_bytes())
        window.refresh()
        self.assertEqual(self.page.launch_button.objectName(), "")
        window.task = object()  # type: ignore[assignment]
        window.refresh()
        self.assertFalse(self.page.action_button.isEnabled())
        self.assertFalse(self.page.channel.isEnabled())
        window.task = None
        window.refresh()
        self.assertTrue(self.page.action_button.isEnabled())

    # Preferences

    def test_release_channel_saves_clears_old_results_and_updates_the_row(self) -> None:
        window = self.window
        window.open_app(APP.id)
        window.releases[APP.id] = release_for("1.0.0", appimage_bytes())
        window.check_errors[APP.id] = "Old failure"
        with patch.object(window, "check_releases") as check:
            self.page.channel.buttons[1].click()
        check.assert_called_once_with(APP.id, self.page)
        self.assertEqual(self.page.message, "Release preference saved. Checking…")
        self.assertTrue(window.cards[APP.id].app.include_prereleases)
        self.assertTrue(next(a for a in self.library.apps if a.id == APP.id).include_prereleases)
        self.assertNotIn(APP.id, window.releases)
        self.assertNotIn(APP.id, window.check_errors)
        self.assertEqual(self.page.channel.currentIndex(), 1)
        self.assertEqual(self.page.channel_chip.text(), "Previews on")
        self.assertTrue(self.page.channel_chip.isVisibleTo(self.page))
        self.assertIn("Release preference saved", window.footer.text())
        with patch.object(window, "check_releases"):
            self.page.channel.buttons[0].click()
        self.assertFalse(window.cards[APP.id].app.include_prereleases)
        # Stable is the default and needs no chip.
        self.assertFalse(self.page.channel_chip.isVisibleTo(self.page))

    def test_a_failed_channel_save_keeps_the_old_choice(self) -> None:
        self.window.open_app(APP.id)
        with patch.object(self.library, "set_release_preference", side_effect=OSError("Disk full")):
            self.page.channel.buttons[1].click()
        self.assertEqual(self.page.channel.currentIndex(), 0)
        self.assertIn("Disk full", self.window.footer.text())
        self.assertNotIn("Errno", self.window.footer.text())

    def test_hold_and_pin_switches_use_the_window_actions(self) -> None:
        window = self.window
        window.open_app(APP.id)
        self.assertFalse(self.page.hold_row.isVisibleTo(self.page))  # not installed
        self.install("1.0.0")
        self.assertTrue(self.page.hold_row.isVisibleTo(self.page))
        self.assertTrue(self.page.hold_switch.isEnabled())
        self.page.hold_switch.click()
        self.assertTrue(next(a for a in self.library.apps if a.id == APP.id).hold_updates)
        self.assertTrue(self.page.hold_switch.isChecked())
        self.assertEqual(self.page.hold_hint.text(), "Held at v1.0.0")
        self.page.hold_switch.click()
        self.assertFalse(self.page.hold_switch.isChecked())
        self.page.pin_switch.click()
        self.assertIn(APP.id, window.pinned)
        self.assertTrue(window.cards[APP.id].pinned)
        self.page.pin_switch.click()
        self.assertNotIn(APP.id, window.pinned)

    def test_saving_launch_options_leaves_the_desktop_database_to_a_worker(self) -> None:
        self.install("1.0.0")
        self.window.open_app(APP.id)
        self.page.arguments_edit.setText("--x")
        threads: list[int] = []
        with patch.object(
            self.library,
            "update_desktop_database",
            side_effect=lambda: threads.append(get_ident()),
        ):
            self.page.arguments_edit.editingFinished.emit()
            QThreadPool.globalInstance().waitForDone(5000)
        self.assertEqual(self.library.launch_options(APP.id).arguments, ("--x",))
        self.assertEqual(len(threads), 1)
        self.assertNotEqual(threads[0], get_ident())

    def test_a_failed_shortcut_repair_is_reported_after_the_worker_ends(self) -> None:
        self.install("1.0.0")
        with (
            patch.object(self.library, "create_shortcut", side_effect=ValueError("no good")),
            patch("appglider.ui.window.MessageBox.warning") as warning,
        ):
            self.window.create_shortcut(APP.id)
            deadline = time.monotonic() + 5
            while self.window.menu_task is not None and time.monotonic() < deadline:
                QTest.qWait(10)
        warning.assert_called_once()
        self.assertEqual(warning.call_args.args[2], "no good")

    def test_launch_options_save_when_editing_finishes_and_refuse_bad_input(self) -> None:
        self.install("1.0.0")
        self.window.open_app(APP.id)
        page = self.page
        shortcut = self.library.desktop_dir / f"appglider-{APP.id}.desktop"
        self.assertEqual(page.arguments_edit.text(), "")
        self.assertFalse(page.launch_error.isVisible())

        page.arguments_edit.setText('--profile "a b"')
        page.environment_edit.setText("MY_VAR=1")
        page.arguments_edit.editingFinished.emit()
        options = self.library.launch_options(APP.id)
        self.assertEqual(options.arguments, ("--profile", "a b"))
        self.assertEqual(options.environment, (("MY_VAR", "1"),))
        self.assertIn("MY_VAR=1", shortcut.read_text())
        self.assertFalse(page.launch_error.isVisible())

        page.environment_edit.setText("1BAD=x")
        page.environment_edit.editingFinished.emit()
        self.assertTrue(page.launch_error.isVisible())
        self.assertIn("1BAD", page.launch_error.text())
        self.assertEqual(self.library.launch_options(APP.id), options)
        page.refresh()  # a refresh keeps what the user typed while it is refused
        self.assertEqual(page.environment_edit.text(), "1BAD=x")

        page.arguments_edit.setText('--oops "')
        page.arguments_edit.editingFinished.emit()
        self.assertIn("could not be read", page.launch_error.text())
        self.assertEqual(self.library.launch_options(APP.id), options)

        page.arguments_edit.setText("")
        page.environment_edit.setText("")
        page.arguments_edit.editingFinished.emit()
        self.assertFalse(page.launch_error.isVisible())
        self.assertFalse(self.library.launch_options(APP.id))
        self.assertNotIn("MY_VAR", shortcut.read_text())

        self.window.close_app()
        self.window.open_app(APP.id)  # reopening shows the saved state again
        self.assertEqual(page.environment_edit.text(), "")

    def test_the_startup_refresh_of_menu_entries_runs_once_in_the_background(self) -> None:
        with patch.object(self.library, "refresh_shortcuts", return_value=0) as refresh:
            self.window.refresh_shortcuts()
            self.window.refresh_shortcuts()  # already running or done: one worker at most
            deadline = time.monotonic() + 5
            while self.window.shortcut_task is not None and time.monotonic() < deadline:
                QTest.qWait(10)
        self.assertIsNone(self.window.shortcut_task)
        refresh.assert_called_once()

    def test_build_choice_saves_through_the_library_and_keeps_caches_apart(self) -> None:
        self.library.add_repository(replace(chosen_bambu(), include_prereleases=True))
        self.window.scan_installed()
        self.window.open_app(BAMBU.id)
        self.assertIn("Ubuntu 24.04", self.page.build_button.text())
        self.assertEqual(self.page.build_hint.text(), "Which download to use")
        old = next(app for app in self.library.apps if app.id == BAMBU.id)
        entries = [bambu_metadata(), bambu_metadata("02.09.00.12", preview=True)]
        with (
            patch.object(assets, "api_entries", return_value=entries),
            patch("appglider.install.library.download") as download,
            patch(
                "appglider.ui.pages.app_page.QInputDialog.getItem",
                side_effect=lambda parent, title, label, items, current, editable: (
                    next(item for item in items if "22.04" in item),
                    True,
                ),
            ) as picker,
        ):
            self.page.build_button.click()
            self.wait_for_task()
            picker.assert_called_once()
            self.assertIn("Multiple builds", picker.call_args.args[2])
            self.assertEqual(picker.call_args.args[4], 1)  # the saved build is preselected
            self.wait_for_task()
            download.assert_not_called()
        new = next(app for app in self.library.apps if app.id == BAMBU.id)
        self.assertIn("ubuntu22.04", new.build_variant)
        self.assertTrue(new.include_prereleases)
        self.assertIn("Ubuntu 22.04", self.page.build_button.text())
        cache = self.library.data_dir / "release-cache"
        self.assertNotEqual(info_path(old, cache), info_path(new, cache))
        self.assertIn("Build preference saved", self.window.footer.text())
        self.assertEqual(self.library.scan(), {})

    def test_cancelling_the_build_choice_changes_nothing(self) -> None:
        self.library.add_repository(chosen_bambu())
        self.window.scan_installed()
        self.window.open_app(BAMBU.id)
        with (
            patch.object(assets, "api_entries", return_value=[bambu_metadata()]),
            patch("appglider.ui.pages.app_page.QInputDialog.getItem", return_value=("", False)),
            patch.object(self.library, "set_build_variant") as save,
        ):
            self.page.build_button.click()
            self.wait_for_task()
        save.assert_not_called()
        self.assertEqual(next(a for a in self.library.apps if a.id == BAMBU.id), chosen_bambu())

    def test_failed_build_save_keeps_the_old_choice_and_repository(self) -> None:
        selected = chosen_bambu()
        self.library.add_repository(selected)
        self.window.scan_installed()
        self.window.open_app(BAMBU.id)
        with (
            patch.object(assets, "api_entries", return_value=[bambu_metadata()]),
            patch(
                "appglider.ui.pages.app_page.QInputDialog.getItem",
                side_effect=lambda parent, title, label, items, *args: (items[0], True),
            ),
            patch("appglider.ui.pages.app_page.MessageBox.warning") as warning,
            patch.object(self.library, "set_build_variant", side_effect=OSError("disk full")),
        ):
            self.page.choose_build()
            self.wait_for_task()
        warning.assert_called_once()
        self.assertIn("could not be saved", self.window.footer.text())
        self.assertEqual(next(a for a in self.library.apps if a.id == selected.id), selected)

    def test_a_build_choice_raised_by_an_install_opens_the_page_and_asks(self) -> None:
        self.library.add_repository(BAMBU)
        self.window.scan_installed()
        with (
            patch.object(assets, "api_entries", return_value=[bambu_metadata()]),
            patch.object(self.page, "choose_build") as choose,
            patch("appglider.install.library.download") as download,
        ):
            self.window.install_app(BAMBU.id)
            self.wait_for_task()
            choose.assert_called_once_with()
            download.assert_not_called()
        self.assertIs(self.window.pages.currentWidget(), self.page)
        self.assertEqual(self.page.app_id, BAMBU.id)

    def test_leaving_and_returning_keeps_the_result_of_a_page_job(self) -> None:
        window = self.window
        window.open_app(APP.id)
        with (
            patch("appglider.ui.window.QThreadPool.globalInstance"),
            patch.object(self.page, "build_finished") as built,
        ):
            self.page.choose_build()
            window.open_app(APPS[5].id)
            window.open_app(APP.id)
            window.task.signals.finished.emit(TaskResult("Choose a build."))
        built.assert_called_once_with()
        self.assertEqual(self.page.pending, "")

    def test_icon_search_saves_the_found_icon_or_asks_between_several(self) -> None:
        window = self.window
        window.open_app(APP.id)
        red, blue = normalise_icon(RED), normalise_icon(BLUE)
        found = (IconCandidate("assets/red.svg", red), IconCandidate("assets/blue.svg", blue))
        cached = self.library.icon_path(APP)
        self.assertEqual(self.page.icon_hint.text(), "Default icon")
        with (
            patch("appglider.ui.pages.app_page.discover_icons", return_value=found[:1]),
            patch("appglider.ui.pages.app_page.choose_icon_candidate") as picker,
        ):
            self.page.find_icons_action.trigger()
            self.wait_for_task()
            picker.assert_not_called()
        cached = self.library.icon_path(APP)
        self.assertEqual(cached.read_bytes(), red)
        self.assertEqual(self.page.icon_hint.text(), "Saved icon")
        self.assertEqual(
            window.cards[APP.id].icon.pixmap().toImage().pixelColor(0, 0).name(), "#ff0000"
        )
        self.assertEqual(self.page.icon.pixmap().toImage().pixelColor(0, 0).name(), "#ff0000")
        with (
            patch("appglider.ui.pages.app_page.discover_icons", return_value=found),
            patch("appglider.ui.pages.app_page.choose_icon_candidate", return_value=1) as picker,
        ):
            self.page.find_icons_action.trigger()
            self.wait_for_task()
            self.assertEqual(
                picker.call_args.args[1], [("assets/red.svg", red), ("assets/blue.svg", blue)]
            )
        self.assertEqual(cached.read_bytes(), blue)
        self.assertEqual(
            Library(self.library.data_dir, self.library.apps_dir).icon_path(APP), cached
        )
        self.page.default_icon_action.trigger()
        self.assertEqual(cached.read_bytes(), normalise_icon(APP_ICON.read_bytes()))

    def test_icon_search_failures_and_empty_results_leave_the_icon_alone(self) -> None:
        self.window.open_app(APP.id)
        saved = normalise_icon(RED)
        self.library.set_icon(APP, saved)
        cached = self.library.icon_path(APP)
        for outcome, message in (
            (ValueError("GitHub request limit reached"), "request limit"),
            ((), "No icon found"),
        ):
            with (
                self.subTest(outcome=outcome),
                patch("appglider.ui.window.MessageBox.warning"),
                patch(
                    "appglider.ui.pages.app_page.discover_icons",
                    side_effect=outcome if isinstance(outcome, Exception) else None,
                    return_value=outcome,
                ),
            ):
                self.page.find_icons_action.trigger()
                self.wait_for_task()
                self.assertIn(message, self.window.footer.text())
                self.assertEqual(cached.read_bytes(), saved)
                self.assertTrue(self.page.icon_button.isEnabled())

    def test_a_local_icon_is_saved_and_a_broken_one_is_refused(self) -> None:
        self.window.open_app(APP.id)
        image = Path(self.temp.name) / "a local icon.png"
        image.write_bytes(normalise_icon(BLUE))
        with patch(
            "appglider.ui.pages.app_page.QFileDialog.getOpenFileName", return_value=(str(image), "")
        ):
            self.page.choose_icon_action.trigger()
        cached = self.library.icon_path(APP)
        saved = cached.read_bytes()
        self.assertEqual(saved, normalise_icon(BLUE))
        image.write_bytes(b"broken PNG")
        with (
            patch(
                "appglider.ui.pages.app_page.QFileDialog.getOpenFileName",
                return_value=(str(image), ""),
            ),
            patch("appglider.ui.pages.app_page.MessageBox.warning") as warning,
        ):
            self.page.choose_icon_action.trigger()
        warning.assert_called_once()
        self.assertIn("valid PNG or SVG", warning.call_args.args[2])
        self.assertEqual(cached.read_bytes(), saved)

    def test_the_icon_search_can_be_cancelled_without_changing_the_icon(self) -> None:
        self.window.open_app(APP.id)
        started = Event()

        def lookup(app, cancel, progress=None):
            progress("Looking through folders… 7 pages so far")
            started.set()
            cancel.wait(timeout=2)
            versions.check_cancel(cancel)
            return ()

        with patch("appglider.ui.pages.app_page.discover_icons", side_effect=lookup):
            self.page.find_icons_action.trigger()
            deadline = time.monotonic() + 3
            while not started.is_set() and time.monotonic() < deadline:
                QTest.qWait(10)
            QTest.qWait(30)
            self.assertIn("7 pages so far", self.window.footer.text())
            self.assertTrue(self.window.progress_bar.isVisibleTo(self.window))
            self.assertFalse(self.page.icon_button.isEnabled())
            self.window.cancel_task()
            self.wait_for_task()
        self.assertEqual(self.library.icon_path(APP), APP.icon)

    def test_shortcut_rollback_and_uninstall_use_the_window_actions(self) -> None:
        window = self.window
        window.open_app(APP.id)
        self.assertTrue(self.page.shortcut_row.isHidden())
        self.assertTrue(self.page.rollback_row.isHidden())
        self.assertTrue(self.page.uninstall_row.isHidden())
        self.install("1.0.0")
        self.assertFalse(self.page.shortcut_row.isHidden())
        self.assertTrue(self.page.rollback_row.isHidden())  # nothing kept to roll back to
        self.install("1.1.0")
        # Roll back lives on the Previous copy line, not in Manage.
        self.assertTrue(self.page.rollback_row.isHidden())
        self.assertTrue(self.page.rollback_link.isVisibleTo(self.page))
        self.assertEqual(
            self.page.rollback_link.accessibleName(), f"Roll back {APP.name} to v1.0.0"
        )
        for button, handler in (
            (self.page.shortcut_button, "create_shortcut"),
            (self.page.rollback_link, "rollback_app"),
            (self.page.uninstall_button, "remove_app"),
        ):
            with self.subTest(handler=handler), patch.object(window, handler) as called:
                self.assertTrue(button.isEnabled())
                button.click()
                called.assert_called_once_with(APP.id)

    def test_rolling_back_asks_first_and_says_the_current_version_is_kept(self) -> None:
        window = self.window
        self.install("1.0.0", "1.1.0")
        with (
            patch(
                "appglider.ui.window.MessageBox.confirm",
                return_value=(False, False),
            ) as ask,
            patch.object(self.library, "rollback") as rollback,
        ):
            window.rollback_app(APP.id)
            ask.assert_called_once()
            rollback.assert_not_called()
        self.assertIsNone(window.task)
        self.assertIn("v1.0.0", ask.call_args.args[2])
        self.assertIn("current version is kept", ask.call_args.args[2])

    def test_removing_from_the_library_asks_first_and_returns_to_the_list(self) -> None:
        window = self.window
        window.open_app(APP.id)
        self.assertTrue(self.page.remove_button.isEnabled())
        with patch(
            "appglider.ui.window.MessageBox.confirm",
            return_value=(False, False),
        ) as ask:
            self.page.remove_button.click()
        ask.assert_called_once()
        self.assertEqual(ask.call_args.args[1], f"Remove {APP.name} from the library?")
        self.assertIn(APP.id, window.cards)
        self.assertIs(window.pages.currentWidget(), self.page)
        with patch(
            "appglider.ui.window.MessageBox.confirm",
            return_value=(True, False),
        ):
            self.page.remove_button.click()
        self.assertEqual(window.pages.currentIndex(), 0)
        self.assertNotIn(APP.id, window.cards)
        self.assertNotIn(APP.id, [app.id for app in self.library.apps])
        self.assertIn("Removed", window.footer.text())

    def test_an_installed_app_cannot_be_removed_from_the_library(self) -> None:
        self.install("1.0.0")
        self.window.open_app(APP.id)
        self.assertTrue(self.page.remove_row.isHidden())
        with patch("appglider.ui.window.MessageBox.confirm") as ask:
            self.page.remove_from_library()
        ask.assert_not_called()
        self.assertIn(APP.id, [app.id for app in self.library.apps])

    def menu_shown(self) -> list[str]:
        menu = self.window.cards[APP.id].more_button.menu()
        return [a.text() for a in menu.actions() if a.isVisible() and not a.isSeparator()]

    def test_the_row_menu_offers_only_what_fits_the_app_state(self) -> None:
        common = ["Open details", "Open repository", "Pin to top", "Move up", "Move down"]
        self.assertEqual(self.menu_shown(), [*common, "Remove from library…"])
        self.install("1.0.0")
        self.assertEqual(
            self.menu_shown(),
            [
                "Open details",
                "Launch",
                *common[1:],
                "Hold at current version",
                "Create/repair menu shortcut",
                "Uninstall…",
            ],
        )
        self.install("1.1.0")
        self.assertIn("Roll back to previous version", self.menu_shown())
        card = self.window.cards[APP.id]
        with patch.object(self.window, "task", object()):
            self.window.refresh()
        self.assertFalse(card.remove_action.isEnabled())
        self.assertTrue(card.launch_action.isEnabled())

    def test_a_moved_appimage_shows_as_missing_and_can_be_reinstalled_or_forgotten(self) -> None:
        window, page = self.window, self.page
        self.install("1.0.0")
        path = self.library.scan()[APP.id].path
        path.rename(path.with_name("moved.AppImage"))
        window.scan_installed()
        card = window.cards[APP.id]
        self.assertEqual(card.chip.text(), "⚠ File missing")
        self.assertIn(str(path), card.chip.toolTip())
        self.assertEqual(card.action_button.text(), "Reinstall")
        self.assertEqual(window.filter_installed.text(), "Installed (0)")
        self.assertIn("Forget missing copy…", self.menu_shown())
        self.assertNotIn(
            "Remove from library…", self.menu_shown()
        )  # only Forget for a missing file
        self.assertNotIn("Uninstall…", self.menu_shown())
        window.open_app(APP.id)
        self.assertEqual(page.action_button.text(), "Reinstall")
        self.assertEqual(page.versions["installed"].text.text(), "v1.0.0 · file missing")
        self.assertTrue(page.forget_row.isVisibleTo(page))
        self.assertFalse(page.remove_row.isVisibleTo(page))
        self.assertFalse(page.uninstall_row.isVisibleTo(page))
        with patch.object(window, "install_app") as install:
            page.action_button.click()
            card.action_button.click()
        self.assertEqual(install.call_count, 2)
        with patch(
            "appglider.ui.window.MessageBox.confirm",
            return_value=(True, False),
        ) as ask:
            page.forget_button.click()
        self.assertIn(str(path), ask.call_args.args[2])
        self.assertEqual(self.library.missing(), {})
        self.assertEqual(card.chip.text(), "Not installed")
        self.assertEqual(card.action_button.text(), "Install")
        self.assertFalse(page.forget_row.isVisibleTo(page))
        self.assertIn("Forgot", window.footer.text())
        self.assertTrue(path.with_name("moved.AppImage").is_file())

    def test_the_row_menu_removes_an_uninstalled_app_from_the_library(self) -> None:
        card = self.window.cards[APP.id]
        with patch(
            "appglider.ui.window.MessageBox.confirm",
            return_value=(True, False),
        ):
            card.unlist_action.trigger()
        self.assertNotIn(APP.id, [app.id for app in self.library.apps])
        self.assertNotIn(APP.id, self.window.cards)

    def manage_dividers_shown(self) -> int:
        return sum(not d.isHidden() for d in self.page.manage_dividers.values())

    def test_manage_shows_only_the_action_that_applies(self) -> None:
        page = self.page
        self.window.open_app(APP.id)
        self.assertTrue(page.remove_row.isVisibleTo(page))
        self.assertTrue(page.remove_button.isEnabled())
        self.assertFalse(page.uninstall_row.isVisibleTo(page))
        self.assertFalse(page.rollback_row.isVisibleTo(page))
        self.assertFalse(page.forget_row.isVisibleTo(page))
        self.assertEqual(self.manage_dividers_shown(), 0)
        self.assertEqual(page.remove_row.hint.text(), "No files are deleted")
        self.install("1.0.0")
        self.assertTrue(page.uninstall_row.isVisibleTo(page))
        self.assertTrue(page.uninstall_button.isEnabled())
        self.assertFalse(page.remove_row.isVisibleTo(page))
        self.assertFalse(page.rollback_row.isVisibleTo(page))
        self.assertEqual(self.manage_dividers_shown(), 0)
        self.install("1.1.0")
        self.assertFalse(page.rollback_row.isVisibleTo(page))
        self.assertTrue(page.rollback_link.isVisibleTo(page))
        self.assertEqual(self.manage_dividers_shown(), 0)

    def test_manage_busy_state_disables_the_visible_button(self) -> None:
        self.install("1.0.0")
        self.window.open_app(APP.id)
        with patch.object(self.window, "task", object()):
            self.page.refresh()
        self.assertTrue(self.page.uninstall_row.isVisibleTo(self.page))
        self.assertFalse(self.page.uninstall_button.isEnabled())

    def test_busy_buttons_say_why_they_wait(self) -> None:
        self.install("1.0.0")
        self.window.open_app(APP.id)
        self.assertEqual(self.page.uninstall_button.toolTip(), "")
        with patch.object(self.window, "task", object()):
            self.page.refresh()
        self.assertEqual(
            self.page.uninstall_button.toolTip(),
            "Wait for the current task to finish, or cancel it.",
        )
        self.assertEqual(
            self.page.check_button.toolTip(), "Wait for the current task to finish, or cancel it."
        )
        self.page.refresh()
        self.assertEqual(self.page.uninstall_button.toolTip(), "")

    def test_launch_waits_only_while_this_app_is_worked_on(self) -> None:
        self.install("1.0.0")
        self.window.open_app(APP.id)
        self.assertTrue(self.page.launch_button.isEnabled())
        with patch.object(self.window, "working", {"other": "Updating"}):
            self.page.refresh()
        self.assertTrue(self.page.launch_button.isEnabled())
        with patch.object(self.window, "working", {APP.id: "Updating"}):
            self.page.refresh()
        self.assertFalse(self.page.launch_button.isEnabled())

    def test_forget_hint_matches_what_is_deleted(self) -> None:
        self.install("1.0.0")
        self.window.open_app(APP.id)
        self.assertEqual(
            self.page.forget_row.hint.text(),
            "No files are deleted",
        )
        manual = replace(APP, file="App.AppImage")
        with patch.object(self.page, "current_app", return_value=manual):
            self.page.refresh()
        self.assertEqual("Also leaves your library", self.page.forget_row.hint.text())
        self.assertEqual(self.page.forget_row.label.text(), "Forget")

    def test_checking_label_follows_the_running_check_after_switching_apps(self) -> None:
        self.install("1.0.0")
        self.window.open_app(APP.id)
        with patch.object(self.window.checks, "is_checking", return_value=True):
            self.page.show_app(APP.id, "Library")
        self.assertEqual(self.page.check_button.text(), "Checking…")
        self.page.refresh()
        self.assertEqual(self.page.check_button.text(), "Check now")

    def test_focus_moves_to_remove_when_the_focused_uninstall_button_disappears(self) -> None:
        self.install("1.0.0")
        self.window.open_app(APP.id)
        self.window.activateWindow()
        self.page.uninstall_button.setFocus()
        self.qt.processEvents()
        if QApplication.focusWidget() is not self.page.uninstall_button:
            self.skipTest("The platform does not give the test window keyboard focus")
        self.library.remove(APP)
        self.window.scan_installed()
        self.qt.processEvents()
        self.assertIs(QApplication.focusWidget(), self.page.remove_button)

    # Versions and release notes

    def test_versions_show_the_installed_copy_the_previous_copy_and_their_size(self) -> None:
        self.install("1.0.0", "1.1.0")
        self.window.open_app(APP.id)
        previous = self.page.versions["previous"]
        self.assertTrue(previous.isVisibleTo(self.page))
        size = self.library.scan()[APP.id].previous.stat().st_size
        self.assertEqual(
            previous.text.text(),
            f"v1.0.0 · {format_size(size)}",
        )
        self.assertEqual(self.page.versions["installed"].text.text(), "v1.1.0")
        self.assertIn(
            str(self.library.scan()[APP.id].path), self.page.versions["installed"].toolTip()
        )
        self.assertEqual(self.page.checked_value.text(), "Not checked")

    def test_stable_and_preview_versions_and_the_check_time_come_from_the_release_info(
        self,
    ) -> None:
        info = self.release_info()
        self.window.release_infos[APP.id] = info
        self.window.open_app(APP.id)
        self.assertEqual(self.page.versions["stable"].text.text(), "v1.0.0")
        self.assertEqual(self.page.versions["preview"].text.text(), "v1.1.0-beta.1")
        self.assertTrue(self.page.checked_value.text().startswith("Today "))
        self.window.release_infos[APP.id] = replace(info, preview=None)
        self.window.refresh()
        self.assertFalse(self.page.versions["preview"].isVisibleTo(self.page))

    def test_whats_new_shows_the_offered_release_with_its_date_size_and_link(self) -> None:
        payload = appimage_bytes()
        release = replace(
            release_for("1.4.0", payload),
            notes="## Changes\n\n- Faster import\n- Fixed a crash",
            published="2026-10-19",
        )
        self.window.releases[APP.id] = release
        self.window.open_app(APP.id)
        self.assertEqual(self.page.notes_heading.text(), "WHAT'S NEW IN 1.4.0")
        self.assertEqual(
            self.page.release_meta.text(),
            f"Released 19 Oct 2026 · {format_size(release.size)} download · "
            "checked with the published checksum",
        )
        self.assertIn("Faster import", self.page.notes_view.toPlainText())
        self.assertTrue(self.page.notes_view.isVisibleTo(self.page))
        self.assertTrue(self.page.notes_empty.isHidden())
        with patch("appglider.ui.pages.app_page.QDesktopServices.openUrl") as opened:
            self.page.notes_link.click()
        opened.assert_called_once_with(QUrl(f"https://github.com/{APP.repo}/releases/tag/v1.4.0"))

    def test_missing_notes_say_so_and_still_link_to_the_release(self) -> None:
        self.window.releases[APP.id] = release_for("1.4.0", appimage_bytes())
        self.window.open_app(APP.id)
        self.assertTrue(self.page.notes_view.isHidden())
        self.assertEqual(self.page.notes_empty.text(), "No release notes were published.")
        self.assertFalse(self.page.notes_empty.isHidden())
        self.assertTrue(self.page.notes_link.isVisibleTo(self.page))
        self.assertNotIn("Released", self.page.release_meta.text())

    def test_notes_never_show_a_local_image(self) -> None:
        browser = NotesBrowser()
        self.addCleanup(browser.deleteLater)
        browser.resize(600, 400)
        with tempfile.TemporaryDirectory() as directory:
            tall = Path(directory) / "tall.png"
            image = QImage(40, 320, QImage.Format.Format_RGB32)
            image.fill(0xFF000000)
            image.save(str(tall), "PNG")
            browser.set_notes("![x](/missing/image.png)")
            missing = browser.document().size().height()
            for reference in (str(tall), tall.as_uri()):
                with self.subTest(reference=reference):
                    browser.set_notes(f"![x]({reference})")
                    self.assertEqual(browser.document().size().height(), missing)

    def test_html_in_notes_never_hides_the_rest(self) -> None:
        # Issue 17: Qt's Markdown reader hid everything after a raw tag it could not pair up.
        browser = NotesBrowser()
        self.addCleanup(browser.deleteLater)
        cases = {
            "<details>\n<summary>See the full list</summary>\n\n* Fix one\n* Fix two\n</details>": (
                "See the full list\nFix one\nFix two"
            ),
            "* skills in <repo>/.prime by @a\n* two": "skills in <repo>/.prime by @a\ntwo",
            '<p align="center">\n<img src="x.png">\n</p>\n\n# Title': "Title",
            "one <img src=x> two": "one  two",
            "<!-- template -->\nshown": "shown",
            "a<br>b": "a\nb",
            "press <kbd>Ctrl</kbd>+<kbd>C</kbd>": "press Ctrl+C",
            "`<div>` and <https://x.org> and a < b": "<div> and https://x.org and a < b",
            "```\n<span>\n```": "<span>",
        }
        for notes, shown in cases.items():
            with self.subTest(notes=notes):
                browser.set_notes(notes + "\n\nAfter")
                self.assertEqual(browser.document().toPlainText().strip(), shown + "\nAfter")

    def test_a_stray_backtick_does_not_protect_tags_in_later_paragraphs(self) -> None:
        browser = NotesBrowser()
        self.addCleanup(browser.deleteLater)
        notes = (
            "Use the `--flag option.\n\n<details>\n\nHIDDEN AFTER\n\n"
            "and the other ` quote.\n\nLAST LINE"
        )
        for newline in ("\n", "\r\n"):
            with self.subTest(newline=newline):
                browser.set_notes(notes.replace("\n", newline))
                shown = browser.document().toPlainText()
                self.assertIn("HIDDEN AFTER", shown)
                self.assertIn("LAST LINE", shown)

    def test_message_boxes_show_names_as_plain_text(self) -> None:
        # Names come from catalogs and repositories; markup there must stay text.
        box = MessageBox(QMessageBox.Icon.Warning, "t", '<img src="/x.png"><b>X</b> is running.')
        self.addCleanup(box.deleteLater)
        box.setInformativeText("<b>Also plain</b>")
        self.assertEqual(box.textFormat(), Qt.TextFormat.PlainText)
        labels = {label.objectName(): label for label in box.findChildren(QLabel)}
        for name in ("qt_msgbox_label", "qt_msgbox_informativelabel"):
            self.assertEqual(labels[name].textFormat(), Qt.TextFormat.PlainText)

    def test_notes_never_load_resources_and_only_web_links_open(self) -> None:
        browser = NotesBrowser()
        self.addCleanup(browser.deleteLater)
        self.assertTrue(browser.isReadOnly())
        self.assertFalse(browser.openLinks())
        self.assertFalse(browser.openExternalLinks())
        for kind in range(1, 6):
            for url in (
                "https://example.com/image.png",
                "file:///etc/passwd",
                "/relative/image.png",
            ):
                resource = browser.loadResource(kind, QUrl(url))
                self.assertIsInstance(resource, QImage)  # None or bytes let Qt read the file
                self.assertTrue(resource.isNull())
        loaded = []
        original = NotesBrowser.loadResource

        def spy(self, kind, name):
            loaded.append(name)
            return original(self, kind, name)

        with patch.object(NotesBrowser, "loadResource", spy):
            browser.set_notes(
                '![remote](https://example.com/x.png)\n\n<img src="file:///etc/passwd">\n\ntext'
            )
            browser.show()
            self.qt.processEvents()
        self.assertTrue(all(browser.loadResource(2, name).isNull() for name in loaded))
        self.assertFalse(browser.document().resource(2, QUrl("https://example.com/x.png")))
        with patch("appglider.ui.notes.QDesktopServices.openUrl") as opened:
            for url in (
                "file:///etc/passwd",
                "javascript:alert(1)",
                "ftp://example.com/x",
                "mailto:a@example.com",
                "relative/page.html",
                "https:///nohost",
            ):
                browser.anchorClicked.emit(QUrl(url))
            opened.assert_not_called()
            browser.anchorClicked.emit(QUrl("https://example.com/page"))
            browser.anchorClicked.emit(QUrl("http://example.com/page"))
        self.assertEqual(
            [call.args[0].toString() for call in opened.call_args_list],
            ["https://example.com/page", "http://example.com/page"],
        )

    def test_long_notes_start_as_a_preview_and_expand_in_the_page(self) -> None:
        release = replace(
            release_for("1.4.0", appimage_bytes()),
            notes="\n\n".join(f"- change number {n}" for n in range(60)),
        )
        self.window.releases[APP.id] = release
        self.window.open_app(APP.id)
        self.qt.processEvents()
        view, toggle = self.page.notes_view, self.page.notes_toggle
        preview = view.preview_height()
        self.assertEqual(view.height(), preview)
        self.assertTrue(toggle.isVisibleTo(self.page))
        self.assertEqual(toggle.text(), "Show all notes ▾")
        toggle.click()
        self.qt.processEvents()
        self.assertGreater(view.height(), preview * 4)
        self.assertEqual(view.verticalScrollBar().maximum(), 0)  # the page scrolls, not this
        self.assertEqual(toggle.text(), "Show less ▴")
        toggle.click()
        self.assertEqual(view.height(), preview)
        toggle.click()
        self.window.open_app(APP.id)  # opening the page again starts with the preview
        self.qt.processEvents()
        self.assertEqual(view.height(), preview)
        self.assertEqual(toggle.text(), "Show all notes ▾")

    def test_short_notes_need_no_toggle(self) -> None:
        self.window.releases[APP.id] = replace(
            release_for("1.4.0", appimage_bytes()), notes="- one small fix"
        )
        self.window.open_app(APP.id)
        self.qt.processEvents()
        self.assertTrue(self.page.notes_toggle.isHidden())
        self.assertLess(self.page.notes_view.height(), self.page.notes_view.preview_height())

    def test_the_page_needs_no_horizontal_scrolling_at_the_minimum_window_size(self) -> None:
        self.window.releases[APP.id] = replace(
            release_for("1.4.0", appimage_bytes()), notes="Some notes", published="2026-10-19"
        )
        self.install("1.3.0", "1.3.1")
        self.window.resize(860, 560)
        self.window.open_app(APP.id)
        self.qt.processEvents()
        content = self.page.widget()
        self.assertLessEqual(content.minimumSizeHint().width(), self.page.viewport().width())
        self.assertEqual(self.page.horizontalScrollBar().maximum(), 0)

    def test_columns_stack_when_a_wide_font_leaves_too_little_room(self) -> None:
        self.install("1.3.0", "1.3.1")
        self.window.resize(1400, 700)
        self.window.open_app(APP.id)
        for _ in range(3):
            self.qt.processEvents()
        self.assertEqual(self.page.columns.direction(), QBoxLayout.Direction.LeftToRight)
        # Stands in for a wider desktop font, which the stylesheet's pixel sizes rule out here.
        self.page.notes_panel.setMinimumWidth(900)
        for _ in range(3):
            self.qt.processEvents()
        self.assertEqual(self.page.columns.direction(), QBoxLayout.Direction.TopToBottom)
        self.assertLessEqual(
            self.page.widget().minimumSizeHint().width(), self.page.viewport().width()
        )

    def test_up_to_date_apps_show_the_notes_of_their_current_release(self) -> None:
        self.install("1.0.0")
        release = replace(release_for("1.0.0", appimage_bytes()), notes="Current notes")
        self.window.releases[APP.id] = release
        self.window.refresh()
        self.window.open_app(APP.id)
        self.assertEqual(self.page.chip.text(), "✓ Up to date")
        self.assertIn("Current notes", self.page.notes_view.toPlainText())

    # Review fixes

    def installed_page(self, *versions: str) -> None:
        self.install(*versions)
        self.window.open_app(APP.id)

    def test_a_running_app_shows_running_on_the_page_and_launch_says_so(self) -> None:
        self.installed_page("1.0.0")
        self.window.releases[APP.id] = release_for("1.0.0", appimage_bytes())
        with patch.object(self.library, "app_running", return_value=True):
            self.page.update_running()
        self.assertEqual(self.page.chip.text(), "▶ Running")
        self.assertEqual(self.page.launch_button.toolTip(), "Already running")
        self.assertEqual(
            self.page.uninstall_row.hint.text(), f"Close {APP.name} first, or use Force close."
        )
        self.assertTrue(self.page.uninstall_button.isEnabled())
        with patch.object(self.library, "app_running", return_value=False):
            self.page.update_running()
        self.assertNotEqual(self.page.chip.text(), "▶ Running")
        self.assertIn("Launch", self.page.launch_button.toolTip())

    def test_an_available_update_outranks_running_and_keeps_one_button_width(self) -> None:
        self.installed_page("1.0.0")
        self.window.releases[APP.id] = release_for("1.1.0", appimage_bytes())
        with patch.object(self.library, "app_running", return_value=True):
            self.page.update_running()
        self.assertEqual(self.page.chip.text(), "↑ v1.1.0")
        self.assertIn("Running now", self.page.chip.toolTip())
        self.assertEqual(self.page.action_button.text(), "Update")

    def test_changing_the_channel_starts_a_check_of_this_app(self) -> None:
        self.installed_page("1.0.0")
        with patch.object(self.window, "check_releases") as check:
            self.page.channel.buttons[1].click()
        check.assert_called_once_with(APP.id, self.page)
        self.assertEqual(self.page.note.text(), "Release preference saved. Checking…")

    def test_a_build_saved_while_up_to_date_says_the_copy_is_unchanged(self) -> None:
        self.installed_page("1.0.0")
        page = self.page
        page.build_target = replace(APP, build_variant="x")
        page.build_result = {"release": release_for("1.0.0", appimage_bytes())}
        with patch.object(self.library, "set_build_variant"):
            page.build_finished()
        self.assertEqual(
            page.message,
            "Saved. Your current copy is unchanged; the new build is used from the next update.",
        )

    def test_build_save_failures_use_plain_sentences(self) -> None:
        self.installed_page("1.0.0")
        page = self.page
        page.build_target = replace(APP, build_variant="x")
        page.build_result = {"release": release_for("1.0.0", appimage_bytes())}
        failure = OSError(errno.EIO, "Input/output error")
        with (
            patch.object(self.library, "set_build_variant", side_effect=failure),
            patch("appglider.ui.pages.app_page.MessageBox.warning") as warning,
        ):
            page.build_finished()
        self.assertNotIn("Errno", warning.call_args.args[2])
        self.assertIn("Something went wrong", warning.call_args.args[2])

    def test_finding_icons_says_how_many_were_found(self) -> None:
        self.window.open_app(APP.id)
        found = (IconCandidate("a.png", normalise_icon(BLUE)),)
        with patch("appglider.ui.pages.app_page.discover_icons", return_value=found):
            self.page.find_icons_action.trigger()
            self.wait_for_task()
        self.assertEqual(self.window.footer.text()[:13], "Saved icon fo")
        with (
            patch("appglider.ui.pages.app_page.discover_icons", return_value=()),
            patch.object(self.window, "task_finished", wraps=self.window.task_finished),
        ):
            self.page.find_icons_action.trigger()
            self.wait_for_task()
        self.assertEqual(
            self.window.footer.text(),
            "No icon found in the repository. Choose an image file instead.",
        )

    def test_the_repository_is_a_link_and_a_not_installed_page_stays_short(self) -> None:
        self.window.open_app(APP.id)
        page = self.page
        self.assertTrue(page.repo_link.isVisibleTo(page))
        self.assertEqual(page.repo_link.text(), APP.repo)
        with patch("appglider.ui.pages.app_page.QDesktopServices.openUrl") as open_url:
            page.repo_link.click()
        self.assertEqual(open_url.call_args.args[0].toString(), APP.source_url)
        self.assertFalse(page.version_rows["installed"][1].isVisibleTo(page))
        self.assertEqual(page.note.text(), "Press Check now or Install to see the latest release.")
        self.assertFalse(page.channel_chip.isVisibleTo(page))
        self.install("1.0.0")
        self.assertTrue(page.version_rows["installed"][1].isVisibleTo(page))

    def test_preference_texts_are_plain_and_the_build_value_is_in_the_control(self) -> None:
        self.installed_page("1.0.0")
        page = self.page
        self.assertEqual(
            page.hold_hint.text(),
            "New releases are shown, not installed",
        )
        self.assertEqual(page.channel_row.hint.text(), "Previews can be less reliable")
        self.assertEqual(page.build_button.text(), "Automatic…")
        self.assertEqual(page.shortcut_button.text(), "Create or repair")

    def test_a_refused_pin_resets_the_switch(self) -> None:
        self.installed_page("1.0.0")
        page = self.page
        with patch("appglider.ui.window.MAX_PINNED", 0):
            page.pin_switch.click()
        self.assertFalse(page.pin_switch.isChecked())
        self.assertIn("limit", page.pin_hint.text())
        page.refresh()
        self.assertEqual(page.pin_hint.text(), "Show first in the library")

    def test_saved_launch_options_say_so_under_the_field(self) -> None:
        self.installed_page("1.0.0")
        page = self.page
        page.arguments_edit.setText("--fast")
        page.arguments_edit.editingFinished.emit()
        self.assertTrue(page.options_saved.isVisibleTo(page))
        page.arguments_edit.setText("--fast")
        page.arguments_edit.setText("--bad 'quote")
        page.arguments_edit.editingFinished.emit()
        self.assertFalse(page.options_saved.isVisibleTo(page))

    def test_failures_note_is_red_offline_is_muted_and_a_missing_file_shows_its_path(
        self,
    ) -> None:
        self.installed_page("1.0.0")
        page, window = self.page, self.window
        window.check_errors[APP.id] = "GitHub said no"
        page.refresh()
        self.assertEqual(page.note.objectName(), "settingError")
        window.check_errors[APP.id] = UNREACHABLE
        page.refresh()
        self.assertEqual(page.note.objectName(), "muted")
        self.assertTrue(page.note.text().startswith("Offline"))
        window.check_errors.pop(APP.id)
        path = self.library.scan()[APP.id].path
        path.rename(path.with_name("moved.AppImage"))
        window.scan_installed()
        self.assertTrue(page.missing_note.isVisibleTo(page))
        self.assertIn(str(path), page.missing_note.text())
        self.assertTrue(page.forget_row.isVisibleTo(page))
        self.assertFalse(page.remove_row.isVisibleTo(page))
        self.assertFalse(page.uninstall_row.isVisibleTo(page))

    def test_roll_back_is_a_link_on_the_previous_copy_line(self) -> None:
        self.installed_page("1.0.0", "1.1.0")
        page = self.page
        self.assertFalse(page.rollback_row.isVisibleTo(page))
        self.assertTrue(page.rollback_link.isVisibleTo(page))
        with patch.object(self.library, "app_running", return_value=True):
            page.update_running()
        self.assertEqual(
            page.rollback_link.toolTip(), f"Close {APP.name} first, or use Force close."
        )
        self.assertTrue(page.rollback_link.isEnabled())

    def test_a_manual_app_keeps_roll_back_in_manage_with_its_own_hints(self) -> None:
        self.install("1.0.0", "1.1.0")
        manual = replace(APP, file="App.AppImage")
        self.window.open_app(APP.id)
        with patch.object(self.page, "current_app", return_value=manual):
            self.page.refresh()
        page = self.page
        self.assertTrue(page.rollback_row.isVisibleTo(page))
        self.assertFalse(page.rollback_link.isVisibleTo(page))
        self.assertFalse(page.repo_link.isVisibleTo(page))
        self.assertEqual("Also leaves your library", page.uninstall_row.hint.text())

    def test_the_helpers_format_dates_sizes_versions_and_links(self) -> None:
        self.assertEqual(format_date("2026-01-05"), "05 Jan 2026")
        self.assertEqual(format_date("garbage"), "garbage")
        self.assertEqual(format_size(84_400_000), "84 MB")
        self.assertEqual(format_size(10), "1 MB")
        self.assertEqual(format_size(2_500_000_000), "2.5 GB")
        self.assertEqual(version_text("1.2.3"), "v1.2.3")
        self.assertEqual(version_text("nightly"), "nightly")
        release = Release(
            "0.6",
            "App.AppImage",
            "https://github.com/o/r/releases/download/studio-v0.6/App.AppImage",
            1,
            "0" * 64,
        )
        self.assertEqual(
            release_page_url(release), "https://github.com/o/r/releases/tag/studio-v0.6"
        )
        tagged = replace(release, url=release.url.replace("studio-v0.6", "v1%2B2"))
        self.assertEqual(release_page_url(tagged), "https://github.com/o/r/releases/tag/v1%2B2")
        slashed = replace(release, url=release.url.replace("studio-v0.6", "studio/v0.6"))
        self.assertEqual(
            release_page_url(slashed), "https://github.com/o/r/releases/tag/studio/v0.6"
        )

    def test_the_result_of_a_check_arrives_in_the_labels(self) -> None:
        info = self.release_info()
        self.window.open_app(APP.id)
        with patch("appglider.ui.actions.discover_releases", return_value=info):
            self.page.check_button.click()
            self.assertEqual(self.page.check_button.text(), "Checking…")
            self.assertFalse(self.page.check_button.isEnabled())
            self.wait_for_task()
        self.assertEqual(self.page.check_button.text(), "Check now")
        self.assertEqual(self.page.versions["stable"].text.text(), "v1.0.0")
        self.assertTrue(self.page.checked_value.text().startswith("Today "))
        self.assertEqual(self.window.release_infos[APP.id], info)


class ControlTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.qt = QApplication.instance() or QApplication([])

    def test_a_switch_toggles_with_space_and_the_mouse_and_paints_in_both_states(self) -> None:
        switch = Switch()
        self.addCleanup(switch.deleteLater)
        switch.setAccessibleName("Hold")
        switch.show()
        toggles: list[bool] = []
        switch.toggled.connect(toggles.append)
        switch.setFocus()
        QTest.keyClick(switch, Qt.Key.Key_Space)
        self.assertTrue(switch.isChecked())
        QTest.keyClick(switch, Qt.Key.Key_Space)
        QTest.mouseClick(switch, Qt.MouseButton.LeftButton)
        self.assertEqual(toggles, [True, False, True])
        self.assertEqual(switch.accessibleName(), "Hold")
        self.assertTrue(switch.focusPolicy() & Qt.FocusPolicy.TabFocus)
        on = switch.grab().toImage()
        switch.setChecked(False)
        switch.setEnabled(False)
        off = switch.grab().toImage()
        self.assertNotEqual(on, off)

    def test_a_segmented_control_is_exclusive_and_reports_only_user_changes(self) -> None:
        segmented = Segmented(("Stable", "Preview"))
        self.addCleanup(segmented.deleteLater)
        segmented.show()
        changes: list[int] = []
        segmented.currentIndexChanged.connect(changes.append)
        self.assertEqual(segmented.currentIndex(), 0)
        segmented.setCurrentIndex(1)
        self.assertEqual(changes, [])
        self.assertTrue(segmented.buttons[1].isChecked())
        self.assertFalse(segmented.buttons[0].isChecked())
        QTest.mouseClick(segmented.buttons[0], Qt.MouseButton.LeftButton)
        self.assertEqual(changes, [0])
        segmented.setCurrentIndex(1, notify=True)
        self.assertEqual(changes, [0, 1])
