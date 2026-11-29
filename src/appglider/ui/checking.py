"""Release checks of installed apps: scheduled, startup and manual runs, and offline retry."""

from __future__ import annotations

from collections.abc import Callable
from datetime import datetime
from threading import Event
from typing import TYPE_CHECKING

from PySide6.QtWidgets import QMainWindow

from appglider.core.catalog import App
from appglider.core.preferences import check_interval_hours
from appglider.github import status as github_status
from appglider.github.download import Progress
from appglider.github.http import UNREACHABLE
from appglider.github.release_info import discover_releases
from appglider.ui.banner import shortened, when_text
from appglider.ui.jobs import TaskResult

if TYPE_CHECKING:
    from PySide6.QtCore import QSettings, QTimer

    from appglider.github.release_info import ReleaseInfo
    from appglider.install.library import Installed, Library
    from appglider.ui.jobs import Lookup, Task
    from appglider.ui.release_checks import ReleaseChecks
    from appglider.ui.rows import StatusMessage

# Waits before automatic checks retry when GitHub was unreachable, e.g. at login.
OFFLINE_RETRY_SECONDS = (15, 30, 60, 120, 300)


class ChecksMixin(QMainWindow):
    """Release checking of `LauncherWindow`, which supplies the members declared below."""

    if TYPE_CHECKING:
        settings: QSettings
        library: Library
        installed: dict[str, Installed]
        release_infos: dict[str, ReleaseInfo]
        release_errors: dict[str, str]
        move_notice: str
        checks: ReleaseChecks
        task: Task | None
        footer: StatusMessage
        update_timer: QTimer
        offline_timer: QTimer
        offline_attempts: int
        background_enabled: bool
        close_after_release: bool
        quitting: bool
        notify_pending: bool
        tray_check_pending: bool
        self_task: Lookup | None
        self_notify: bool
        self_retry: bool

        @property
        def apps(self) -> tuple[App, ...]: ...

        def app_by_id(self, app_id: str | None) -> App | None: ...

        def scan_installed(self) -> None: ...

        def refresh(self) -> None: ...

        def refresh_menu_names(self) -> None: ...

        def has_update(self, app_id: str) -> bool: ...

        def apply_release_info(self, app: App) -> None: ...

        def show_moves(self) -> None: ...

        def with_move_notice(self, message: str) -> str: ...

        def tray_message(self, title: str, text: str) -> None: ...

        def notify_updates(self) -> None: ...

        def start_self_check(self, *, explicit: bool = False, notify: bool = False) -> None: ...

        def automatic_self_check(self, *, notify: bool = False) -> None: ...

        @property
        def busy(self) -> bool: ...

    def schedule_update_checks(self) -> None:
        hours = check_interval_hours(self.settings)
        if hours:
            self.update_timer.start(hours * 60 * 60 * 1000)
        else:
            self.update_timer.stop()

    def scheduled_check(self) -> None:
        """Check installed apps on the chosen schedule, without disturbing a running task."""
        self.offline_attempts = 0
        self.refresh_menu_names()
        self.automatic_self_check(notify=True)
        if (
            not self.busy
            and not self.checks.busy
            and not self.close_after_release
            and not self.quitting
            and self.installed
            and not github_status.quota_low()
        ):
            self.notify_pending = True
            self.refresh_releases()
            self.notify_pending = self.notify_pending and self.checks.busy

    def retry_message(self) -> str:
        """The footer line while automatic checks wait to try GitHub again."""
        seconds = self.offline_timer.remainingTime() // 1000 + 1
        wait = f"in {seconds} seconds" if seconds > 1 else "shortly"
        return f"Couldn't reach GitHub. Trying again {wait}…"

    def update_retry_countdown(self) -> None:
        """Count the wait down live while that message is the one showing."""
        if (
            self.offline_timer.isActive()
            and self.task is None
            and self.footer.text().startswith("Couldn't reach GitHub. Trying again")
        ):
            text = self.retry_message()
            if text != self.footer.text():
                self.footer.setText(text)

    def check_summary(self) -> str:
        """Describe the last release check and, when scheduled, the next one."""
        last = max((info.checked_at for info in self.release_infos.values()), default=0)
        scheduled = self.update_timer.isActive()
        if not last:
            return "Not checked yet" if scheduled else "Automatic checks off"
        text = f"Checked {when_text(last)}"
        if scheduled:
            upcoming = datetime.now().timestamp() + self.update_timer.remainingTime() / 1000
            text += f" · next {datetime.fromtimestamp(upcoming):%H:%M}"
        return text

    def startup_check(self) -> None:
        """The first check after the window opens; both parts follow the update schedule choice."""
        self.refresh_menu_names()
        self.refresh_releases()
        self.automatic_self_check()

    def check_for_updates(self) -> None:
        """The toolbar and tray command: a full check of the apps and of AppGlider itself."""
        self.offline_attempts = 0
        self.refresh_menu_names()
        self.start_self_check(explicit=True)
        self.refresh_releases(force=True)

    def tray_check_for_updates(self) -> None:
        """The tray command: as the toolbar's, and a hidden window gets the result as a message."""
        self.tray_check_pending = True
        self.check_for_updates()
        if not self.checks.busy:
            self.tray_check_pending = False

    def tray_check_result(self) -> None:
        """Tell a user who started a check from the tray, with the window hidden, how it went."""
        count = sum(self.has_update(app.id) for app in self.apps)
        if any(app_id in self.installed for app_id in self.release_errors):
            text = "Couldn't check for updates. Try again later."
        elif count:
            text = f"{count} update{'s' if count != 1 else ''} available."
        else:
            text = "Everything is up to date."
        self.tray_message("Update check", text)

    def notify_when_idle(self) -> None:
        """Announce waiting updates once the checks a scheduled run started have all finished."""
        if self.offline_timer.isActive():
            return
        if (self.notify_pending or self.self_notify) and self.self_task is None:
            if not self.checks.busy and not self.busy:
                self.notify_pending = self.self_notify = False
                self.notify_updates()

    def refresh_releases(self, *, force: bool = False) -> None:
        if self.checks.busy or self.close_after_release:
            return
        self.background_enabled = True
        self.scan_installed()
        if not self.installed:
            if force and self.apps:
                self.footer.setText(
                    "No apps are installed yet, so only AppGlider itself is being checked."
                )
            return
        self.checks.force = force
        self.checks.add([app.id for app in self.apps if app.id in self.installed])

    def release_operation(self, app: App, force: bool) -> Callable[[Event, Progress], TaskResult]:
        def operation(cancel: Event, progress: Progress) -> TaskResult:
            info = self.library.following_moves(
                app,
                lambda app: discover_releases(
                    app, cancel, self.library.cache_dir, force=force, cheap=True
                ),
            )
            return TaskResult("Release checked.", release_infos={app.id: info})

        return operation

    def checkable_app(self, app_id: str) -> App | None:
        if app_id not in self.installed:
            return None
        app = self.app_by_id(app_id)
        # An app added from a file has no repository: it is never checked.
        return None if app is None or app.manual else app

    def release_check_started(self, app_id: str) -> None:
        app = self.app_by_id(app_id)
        if self.task is None and app is not None:
            self.footer.setText(f"Checking releases for {app.name}…")
        self.refresh()

    def release_check_done(
        self, app_id: str, variant: str, result: TaskResult | None, error: str
    ) -> None:
        self.show_moves()
        if result is None:
            app = self.app_by_id(app_id)
            if app and app.build_variant == variant:
                self.release_errors[app.id] = error
        else:
            for app in self.apps:
                info = result.release_infos.get(app.id)
                if info is not None:
                    if info.build_variant != app.build_variant:
                        self.checks.add([app.id])
                        continue
                    self.release_infos[app.id] = info
                    self.release_errors.pop(app.id, None)
                    self.apply_release_info(app)
        # Other checks may still be running, so this app's result is shown now.
        self.refresh()

    def release_checks_drained(self) -> None:
        if self.close_after_release:
            self.close()
            return
        self.retry_when_offline()
        self.refresh()
        self.notify_when_idle()
        if self.tray_check_pending:
            self.tray_check_pending = False
            self.tray_check_result()
        offline = bool(self.offline_apps())
        if self.task is None and self.offline_timer.isActive():
            self.footer.setText(self.retry_message())
        elif self.task is None and offline:
            self.footer.setText("Couldn't reach GitHub. Rows show what was known before.")
        elif self.task is None:
            self.footer.setText(self.with_move_notice(self.check_outcome()))

    def check_outcome(self) -> str:
        """The footer line after a check: it names the app and the reason when checks failed."""
        names = {app.id: app.name for app in self.apps}
        failed = [
            (names.get(app_id, app_id), reason)
            for app_id, reason in self.release_errors.items()
            if app_id in self.installed and reason != UNREACHABLE
        ]
        if not failed:
            return "Update check finished."
        if len(failed) == 1:
            name, reason = failed[0]
            return f"Check failed for {name}: {shortened(reason, 120)}"
        listed = ", ".join(f"{name} ({shortened(reason, 40)})" for name, reason in failed[:2])
        more = f", and {len(failed) - 2} more" if len(failed) > 2 else ""
        return f"{len(failed)} checks failed: {listed}{more}. Rows keep what was known before."

    def offline_apps(self) -> list[str]:
        errors = self.release_errors
        return [
            app_id
            for app_id in self.installed
            if errors.get(app_id) == UNREACHABLE and not self.checks.is_checking(app_id)
        ]

    def retry_when_offline(self) -> None:
        """Try again shortly when only the network was missing, a few times with longer waits."""
        if self.offline_timer.isActive() or self.quitting or self.close_after_release:
            return
        if not self.self_retry and not self.offline_apps():
            if not self.checks.busy and self.self_task is None:
                self.offline_attempts = 0
            return
        if self.offline_attempts < len(OFFLINE_RETRY_SECONDS):
            self.offline_timer.start(OFFLINE_RETRY_SECONDS[self.offline_attempts] * 1000)
            self.offline_attempts += 1

    def offline_retry(self) -> None:
        if self.quitting or self.close_after_release:
            return
        if self.self_retry:
            self.self_retry = False
            self.start_self_check()
        offline = self.offline_apps()
        if offline:
            self.checks.add(offline)
        else:
            self.notify_when_idle()
