"""AppGlider's own updates: the check, its banner, installing, moving and restarting."""

from __future__ import annotations

import html
import json
import os
import subprocess
import time
from dataclasses import replace
from pathlib import Path
from threading import Event
from typing import TYPE_CHECKING

from PySide6.QtCore import QThreadPool, QUrl
from PySide6.QtGui import QDesktopServices
from PySide6.QtWidgets import QMainWindow

from appglider.core.preferences import check_interval_hours, dismissed_versions
from appglider.github.download import Progress
from appglider.install import self_update
from appglider.install.appimage import check_appimage, clean_environment
from appglider.install.library import running
from appglider.install.place import place_appimage, replaceable
from appglider.ui.controls import WAIT_TIP, MessageBox
from appglider.ui.errors import describe_error
from appglider.ui.jobs import Lookup, TaskResult

if TYPE_CHECKING:
    from collections.abc import Callable

    from PySide6.QtCore import QSettings
    from PySide6.QtWidgets import QFrame, QLabel, QLineEdit, QPushButton

    from appglider.install.library import Installed, Library
    from appglider.ui.jobs import Task
    from appglider.ui.pages.app_page import AppPage
    from appglider.ui.pages.settings_page import SettingsPage
    from appglider.ui.release_checks import ReleaseChecks
    from appglider.ui.rows import StatusMessage

WAIT_FOR_CHECK = "Wait for the update check to finish, then try again."


class SelfUpdateMixin(QMainWindow):
    """AppGlider's self-update of `LauncherWindow`, which supplies the members declared below."""

    if TYPE_CHECKING:
        settings: QSettings
        library: Library
        installed: dict[str, Installed]
        checks: ReleaseChecks
        task: Task | None
        quitting: bool
        close_after_release: bool
        self_state: self_update.SelfUpdate
        self_ready: self_update.Ready | None
        self_task: Lookup | None
        self_explicit: bool
        self_notify: bool
        self_retry: bool
        settings_page: SettingsPage
        search: QLineEdit
        footer: StatusMessage
        self_banner: QFrame
        self_banner_label: QLabel
        self_notes_button: QPushButton
        self_update_button: QPushButton

        def refresh(self) -> None: ...

        def retry_when_offline(self) -> None: ...

        def notify_when_idle(self) -> None: ...

        def quit_launcher(self) -> None: ...

        def start_task(
            self,
            message: str,
            operation: Callable[[Event, Progress], TaskResult],
            *,
            page: AppPage | None = None,
            working: dict[str, str] | None = None,
            failure: str = "",
            cancellable: bool = True,
        ) -> None: ...

        @property
        def busy(self) -> bool: ...

    def dismiss_self_banner(self) -> None:
        version = self.self_banner_version()
        if version:
            dismissed = dismissed_versions(self.settings)
            dismissed[self_update.NOTIFY_KEY] = version
            self.settings.setValue("banners/dismissed", json.dumps(dismissed))
        self.refresh()
        self.search.setFocus()

    def automatic_self_check(self, *, notify: bool = False) -> None:
        """Startup and scheduled checks of AppGlider itself; none when updates are manual."""
        if check_interval_hours(self.settings):
            self.start_self_check(notify=notify)

    def start_self_check(self, *, explicit: bool = False, notify: bool = False) -> None:
        """Ask GitHub's release page about AppGlider, apart from the window's task slot.

        The answer needs no API allowance, so it also runs with no apps installed. A check
        that is already running is not repeated, but a request for one stays on record.
        """
        if self.quitting or self.close_after_release:
            return
        self.self_explicit = self.self_explicit or explicit
        if explicit:
            dismissed = dismissed_versions(self.settings)
            if dismissed.pop(self_update.NOTIFY_KEY, None) is not None:
                self.settings.setValue("banners/dismissed", json.dumps(dismissed))
        self.self_notify = self.self_notify or notify
        if self.self_task is None:
            task = self.self_task = Lookup(self_update.check)
            task.signals.finished.connect(self.self_check_done)
            task.signals.failed.connect(self.self_check_failed)
            QThreadPool.globalInstance().start(task)
        self.settings_page.update_self_update()

    def self_check_done(self, tag: object) -> None:
        self.self_task = None
        if self.quitting:
            return
        explicit, self.self_explicit = self.self_explicit, False
        self.self_retry = False
        self.self_state = self_update.SelfUpdate(time.time(), tag if isinstance(tag, str) else "")
        if explicit and not self.installed and self.task is None and not self.checks.busy:
            version = self.self_state.version
            self.footer.setText(
                f"AppGlider {version} is available." if version else "AppGlider is up to date."
            )
        self.finish_self_check()

    def self_check_failed(self, error: str) -> None:
        self.self_task = None
        if self.quitting:
            return
        explicit, self.self_explicit = self.self_explicit, False
        # Offline, this reads "did not name a latest release", so any background failure retries.
        self.self_retry = not explicit
        if explicit:
            # Background checks stay silent; only a check the user asked for reports failure.
            self.self_state = replace(self.self_state, checked_at=time.time(), failed=True)
            if self.task is None and not self.checks.busy:
                self.footer.setText("Couldn't check for a new AppGlider version.")
        self.finish_self_check()

    def finish_self_check(self) -> None:
        self.retry_when_offline()
        self.refresh()
        self.settings_page.update_self_update()
        self.notify_when_idle()

    def self_banner_version(self) -> str:
        ready = self.self_ready
        return ready.version if ready else self.self_state.version

    def show_self_banner(self) -> None:
        ready = self.self_ready
        version = self.self_banner_version()
        closed = dismissed_versions(self.settings).get(self_update.NOTIFY_KEY) == version
        self.self_banner.setVisible(bool(version) and not closed)
        if not version or closed:
            return
        shown = html.escape(version)
        if ready:
            self.self_banner_label.setText(
                f"<b>AppGlider {shown}</b> is ready. It starts the next time you open AppGlider."
            )
            self.self_notes_button.hide()
            self.self_update_button.setText("Restart now")
            self.self_update_button.setAccessibleName(f"Restart now to use AppGlider {version}")
            self.self_update_button.setEnabled(not self.busy and not self.checks.busy)
            self.self_update_button.setToolTip(
                WAIT_TIP
                if self.busy
                else "Waits for the update check to finish."
                if self.checks.busy
                else ""
            )
            return
        image = self_update.running_image()
        replaceable = image is not None and self_update.can_replace(image)
        self.self_banner_label.setText(f"<b>AppGlider {shown}</b> is available")
        self.self_notes_button.show()
        self.self_notes_button.setAccessibleName(f"What's new in AppGlider {version}")
        self.self_update_button.setText(
            "Update AppGlider" if replaceable else "Releases on GitHub ↗"
        )
        self.self_update_button.setAccessibleName(
            "Update AppGlider" if replaceable else "AppGlider releases on GitHub"
        )
        self.self_update_button.setToolTip(WAIT_TIP if self.busy and replaceable else "")
        self.self_update_button.setEnabled(not self.busy or not replaceable)

    def open_self_release(self) -> None:
        QDesktopServices.openUrl(QUrl(self.self_state.url))

    def self_button_clicked(self) -> None:
        if self.self_ready:
            self.restart_self()
        else:
            self.update_self()

    def update_self(self) -> None:
        """Download the new AppImage next to the running one; else open the release page."""
        image = self_update.running_image()
        if image is None or not self_update.can_replace(image):
            self.open_self_release()
            return
        tag, version = self.self_state.tag, self.self_state.version
        if self.busy or not version:
            return
        cache_dir = self.library.cache_dir

        def operation(cancel: Event, progress: Progress) -> TaskResult:
            done = self_update.download_update(image, tag, cache_dir, cancel, progress)
            return TaskResult(f"AppGlider {done.version} is ready.", downloaded=done)

        self.start_task(
            f"Downloading AppGlider {version}…", operation, failure="Couldn't update AppGlider"
        )

    def self_update_downloaded(self, done: self_update.Downloaded) -> None:
        """Point the menu and login entries at the new file and offer the restart."""
        self_update.record(self.settings, done)
        self.self_ready = self_update.Ready(done.new, done.version)
        self.footer.setText(" ".join([self.footer.text(), *self.point_entries_at(done.new)]))
        self.refresh()
        self.settings_page.update_self_update()

    def point_entries_at(self, image: Path) -> list[str]:
        """Repoint the menu and login entries; returns what could not be updated."""
        problems = []
        try:
            self.library.create_launcher_shortcut([str(image)])
        except (OSError, ValueError) as error:
            problems.append(f"The menu shortcut was not updated: {describe_error(error)}")
        try:
            if self.library.autostart_enabled():
                self.library.enable_autostart([str(image)])
        except (OSError, ValueError) as error:
            problems.append(f"The login entry was not updated: {describe_error(error)}")
        return problems

    def move_self(self, folder: Path) -> None:
        """Copy the running AppImage into `folder`, then start the copy, which removes this one."""
        image = self_update.running_image()
        if image is None or self.busy:
            return
        if self.checks.busy:
            self.footer.setText(WAIT_FOR_CHECK)
            return

        def operation(cancel: Event, progress: Progress) -> TaskResult:
            target = folder / image.name
            older = target.exists() and not self_update.same_file(target, image)
            if older and replaceable(target) and running(target):
                raise ValueError(f"The copy of AppGlider in {folder} is running. Close it first.")
            # A copy of the same name already there is an older AppGlider: the new one replaces it.
            placed = place_appimage(image, folder, cancel, replace=True)
            return TaskResult(f"AppGlider is now in {folder}.", placed=placed)

        self.start_task("Moving AppGlider…", operation, failure="Couldn't move AppGlider")

    def self_moved(self, placed: Path) -> None:
        """Remember the old file for removal, repoint the entries and start the copy."""
        image = self_update.running_image()
        if image is None:
            return
        self_update.record_move(self.settings, image, placed)
        problems = self.point_entries_at(placed)
        self.footer.setText(" ".join([self.footer.text(), *problems]))
        self.start_image(placed, "AppGlider in its new folder")

    def restart_self(self) -> None:
        """Start the downloaded AppGlider, which waits for this one to quit, then quit."""
        ready = self.self_ready
        if ready is None or self.busy:
            return
        if self.checks.busy:
            self.footer.setText(WAIT_FOR_CHECK)
            return
        self.start_image(ready.path, f"AppGlider {ready.version}")

    def start_image(self, path: Path, name: str) -> None:
        """Start another AppGlider file, which waits for this one to quit, then quit."""
        try:
            check_appimage(path)
            if not os.access(path, os.X_OK):
                raise ValueError("The new file is not executable.")
        except (OSError, ValueError) as error:
            self.start_failed(name, error)
            return
        try:
            # Like app launches: a new session with no inherited descriptors. An inherited
            # handle on this image's mount would keep the old file busy, so it could not be
            # removed once the new version runs.
            subprocess.Popen(
                [str(path), self_update.AFTER_UPDATE_FLAG],
                cwd=path.parent,
                env=clean_environment(),
                stdin=subprocess.DEVNULL,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                start_new_session=True,
            )
        except OSError as error:
            self.start_failed(name, error)
            return
        self.quit_launcher()

    def start_failed(self, name: str, error: Exception) -> None:
        """AppGlider's new file did not start: a dialog, since the user must act on it."""
        text = describe_error(error)
        self.footer.setText(f"Couldn't start {name}: {text}")
        MessageBox.warning(self, f"Couldn't start {name}", text)
