"""What the user can do with an app: install, update, launch, close, roll back and remove."""

from collections.abc import Callable
from pathlib import Path
from threading import Event
from typing import TYPE_CHECKING

from PySide6.QtCore import Qt, QThreadPool, QTimer
from PySide6.QtWidgets import (
    QDialog,
    QDialogButtonBox,
    QFileDialog,
    QLabel,
    QListWidget,
    QListWidgetItem,
    QMainWindow,
    QMessageBox,
    QPushButton,
    QVBoxLayout,
    QWidget,
)

from appglider.core.catalog import App
from appglider.github.assets import BuildChoiceRequired, Release
from appglider.github.download import Progress, latest_release
from appglider.github.http import RateLimited, Unreachable
from appglider.github.release_info import discover_releases
from appglider.github.versions import Cancelled, check_cancel
from appglider.install.appimage import fuse_explanation, log_tail
from appglider.install.library import AppRunning, Orphan, previous_copy
from appglider.install.place import describe_appimage
from appglider.ui.app_status import WAITING, version_text
from appglider.ui.banner import update_all_message
from appglider.ui.controls import MessageBox
from appglider.ui.errors import describe_error
from appglider.ui.jobs import Lookup, TaskResult

if TYPE_CHECKING:
    from collections.abc import Iterable

    from PySide6.QtWidgets import QStackedWidget

    from appglider.install.library import Installed, Library
    from appglider.ui.jobs import StepSignals
    from appglider.ui.pages.app_page import AppPage
    from appglider.ui.rows import StatusMessage


class OrphansDialog(QDialog):
    """Offer to forget library entries for unknown apps; keeping them changes nothing."""

    def __init__(self, orphans: list[Orphan], parent: QWidget) -> None:
        super().__init__(parent)
        self.setWindowTitle("Unrecognised library entries")
        self.setMinimumWidth(560)
        layout = QVBoxLayout(self)
        intro = QLabel(
            "These entries are in AppGlider's records but match no app in your library, for "
            "example a repository that was removed. They are kept untouched unless you tick "
            "them. Forgetting an entry never deletes files."
        )
        intro.setWordWrap(True)
        layout.addWidget(intro)
        self.entries = QListWidget()
        self.entries.setAccessibleName("Unrecognised entries")
        for orphan in orphans:
            version = f" v{orphan.version}" if orphan.version else ""
            item = QListWidgetItem(f"{orphan.app_id}{version} · {orphan.path}")
            item.setData(Qt.ItemDataRole.UserRole, orphan.app_id)
            item.setFlags(item.flags() | Qt.ItemFlag.ItemIsUserCheckable)
            item.setCheckState(Qt.CheckState.Unchecked)
            self.entries.addItem(item)
        layout.addWidget(self.entries)
        buttons = QDialogButtonBox()
        self.forget_button = buttons.addButton(
            "Forget ticked entries", QDialogButtonBox.ButtonRole.AcceptRole
        )
        buttons.addButton("Keep all", QDialogButtonBox.ButtonRole.RejectRole)
        buttons.accepted.connect(self.accept)
        buttons.rejected.connect(self.reject)
        layout.addWidget(buttons)

    def selected(self) -> set[str]:
        return {
            str(item.data(Qt.ItemDataRole.UserRole))
            for row in range(self.entries.count())
            if (item := self.entries.item(row)).checkState() == Qt.CheckState.Checked
        }


class ActionsMixin(QMainWindow):
    """The app actions of `LauncherWindow`, which supplies the members declared below."""

    if TYPE_CHECKING:
        library: Library
        installed: dict[str, Installed]
        missing: dict[str, Installed]
        orphans: list[Orphan]
        working: dict[str, str]
        menu_app: App | None
        menu_task: Lookup | None
        force_app: App | None
        force_task: Lookup | None
        update_steps: StepSignals
        quitting: bool
        footer: StatusMessage
        pages: QStackedWidget
        app_page: AppPage

        @property
        def apps(self) -> tuple[App, ...]: ...

        def app_by_id(self, app_id: str | None) -> App | None: ...

        def app_running(self, app_id: str) -> bool: ...

        def has_update(self, app_id: str) -> bool: ...

        def sorted_apps(self, apps: Iterable[App]) -> list[App]: ...

        def updatable_apps(self, waiting: Iterable[App]) -> list[App]: ...

        def scan_installed(self) -> None: ...

        def catalog_changed(self) -> None: ...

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

    def review_orphans(self) -> None:
        if self.busy:
            return
        dialog = OrphansDialog(self.orphans, self)
        if dialog.exec() == QDialog.DialogCode.Accepted and dialog.selected():
            try:
                self.library.discard_orphans(dialog.selected())
            except (OSError, ValueError) as error:
                MessageBox.warning(self, "Couldn't update the library", describe_error(error))
            self.scan_installed()
        dialog.deleteLater()

    def launch_app(self, app_id: str) -> None:
        app = self.app_by_id(app_id)
        if app is None:
            return
        installed = self.installed.get(app_id)
        if installed is None:
            self.scan_installed()
            return
        if app_id in self.working:
            self.footer.setText(f"Wait for {app.name} to finish, then launch it.")
            return
        self.library.reap_processes()
        if self.library.processes.get(app_id) is not None:
            self.footer.setText(f"{app.name} is already running.")
            return
        try:
            log = self.library.launch(app, installed)
        except (OSError, ValueError) as error:
            MessageBox.warning(self, f"Couldn't launch {app.name}", describe_error(error))
            return
        process = self.library.processes[app_id]
        self.footer.setText(f"Launched {app.name}.")
        self.footer.setToolTip(f"Log: {log}")
        page, page_app = self.pages.currentWidget(), self.app_page.app_id

        def check_startup() -> None:
            code = process.poll()
            if code is not None and code != 0:
                self.footer.setText(f"{app.name} exited with code {code}. See {log}")
                if self.pages.currentWidget() is not page or self.app_page.app_id != page_app:
                    return  # the user has moved on; the footer says it
                tail = log_tail(log)
                parts = [fuse_explanation(tail), f"The application exited with code {code}."]
                if tail:
                    parts.append(f"The end of its diagnostic log:\n{tail}")
                parts.append(f"The full log is:\n{log}")
                MessageBox.warning(
                    self,
                    f"{app.name} could not start",
                    "\n\n".join(part for part in parts if part),
                )

        QTimer.singleShot(1800, self, check_startup)

    def check_releases(self, app_id: str, page: AppPage | None = None) -> None:
        """A full release check of one app, even an uninstalled one (never downloads the app)."""
        app = self.app_by_id(app_id)
        if app is None or self.busy:
            return

        def operation(cancel: Event, progress: Progress) -> TaskResult:
            info = self.library.following_moves(
                app,
                lambda app: discover_releases(app, cancel, self.library.cache_dir, force=True),
            )
            return TaskResult("Release checked.", release_infos={app.id: info})

        self.start_task(
            f"Checking releases for {app.name}…",
            operation,
            page=page,
            failure=f"Couldn't check releases for {app.name}",
        )

    def create_shortcut(self, app_id: str) -> None:
        """Write the menu entry off the Qt thread: it may start the app's runtime to read it."""
        app = self.app_by_id(app_id)
        if app is None or self.menu_task is not None:
            return
        self.menu_app = app
        self.footer.setText(f"Creating menu shortcut for {app.name}…")
        library = self.library
        task = self.menu_task = Lookup(lambda cancel: library.create_shortcut(app))
        task.signals.finished.connect(self.shortcut_created)
        task.signals.failed.connect(self.shortcut_failed)
        QThreadPool.globalInstance().start(task)

    def shortcut_created(self, result: object) -> None:
        self.menu_task = None
        if not self.quitting and self.menu_app is not None:
            name = result if isinstance(result, str) else self.menu_app.name
            self.footer.setText(f"Created menu shortcut: {name}.")

    def shortcut_failed(self, error: str) -> None:
        self.menu_task = None
        if not self.quitting:
            name = self.menu_app.name if self.menu_app is not None else "the app"
            MessageBox.warning(self, f"Couldn't create the menu shortcut for {name}", error)

    def offer_force_close(self, app_id: str, message: str) -> None:
        """An action stopped because the app is running: say so, and offer to force close it."""
        app = self.app_by_id(app_id)
        if app is None:
            return
        box = MessageBox(
            QMessageBox.Icon.Warning,
            f"{app.name} is running",
            f"{app.name} is running.",
            parent=self,
        )
        box.setInformativeText(message)
        box.addButton(QMessageBox.StandardButton.Ok)
        force = box.addButton("Force close…", QMessageBox.ButtonRole.ActionRole)
        box.exec()
        if box.clickedButton() is force:
            self.force_close_app(app_id)

    def offer_force_close_many(self, app_ids: list[str]) -> None:
        """Update all skipped running apps: list them, with a Force close… button for each."""
        apps = [app for app in self.apps if app.id in app_ids]
        if not apps:
            return
        names = ", ".join(app.name for app in apps)
        box = MessageBox(
            QMessageBox.Icon.Warning,
            "Some apps are running",
            f"Update all skipped {names} because "
            f"{'it is' if len(apps) == 1 else 'they are'} running.",
            parent=self,
        )
        box.setInformativeText(
            "Close them and press Update all again, or force close them here. "
            "Unsaved work in a force closed app is lost."
        )
        box.addButton(QMessageBox.StandardButton.Ok)
        buttons = {
            box.addButton(f"Force close {app.name}…", QMessageBox.ButtonRole.ActionRole): app.id
            for app in apps[:3]
        }
        box.exec()
        clicked = box.clickedButton()
        if isinstance(clicked, QPushButton) and clicked in buttons:
            self.force_close_app(buttons[clicked])

    def force_close_app(self, app_id: str) -> None:
        """Ask, then close every process of the app off the Qt thread (it may wait seconds)."""
        app = self.app_by_id(app_id)
        if app is None or self.force_task is not None:
            return
        box = MessageBox(
            QMessageBox.Icon.Warning,
            f"Force close {app.name}?",
            f"Force close {app.name}?",
            parent=self,
        )
        box.setInformativeText("Any unsaved work in it will be lost.")
        box.addButton(QMessageBox.StandardButton.Cancel)
        force = box.addButton("Force close", QMessageBox.ButtonRole.DestructiveRole)
        box.setDefaultButton(QMessageBox.StandardButton.Cancel)
        box.exec()
        if box.clickedButton() is not force:
            return
        self.footer.setText(f"Closing {app.name}…")
        library = self.library
        task = self.force_task = Lookup(lambda cancel: library.force_close(app))
        self.force_app = app
        task.signals.finished.connect(self.force_closed)
        task.signals.failed.connect(self.force_close_failed)
        QThreadPool.globalInstance().start(task)

    def force_closed(self, closed: object) -> None:
        self.force_task = None
        app = self.force_app
        if self.quitting or app is None:
            return
        self.footer.setText(f"Closed {app.name}." if closed else f"{app.name} is still running.")
        self.app_page.update_running()

    def force_close_failed(self, error: str) -> None:
        self.force_task = None
        if not self.quitting:
            name = self.force_app.name if self.force_app is not None else "the app"
            MessageBox.warning(self, f"Couldn't force close {name}", error)

    def install_app(self, app_id: str) -> None:
        app = self.app_by_id(app_id)
        if app is None or app.manual:
            return
        installed = self.installed.get(app_id)

        def install(app: App, cancel: Event, progress: Progress) -> TaskResult:
            progress(f"Checking {app.name} release…", 0, 0)
            release = latest_release(app, cancel, self.library.cache_dir)
            if installed and not release.newer_than(installed.version):
                return TaskResult(
                    f"{app.name} is already up to date.",
                    {app_id: release},
                    title=f"{app.name} is up to date",
                )
            found: list[str] = []
            self.library.install(
                app,
                release,
                cancel,
                lambda message, done, total: progress(f"{app.name} · {message}", done, total),
                found,
            )
            return TaskResult(
                f"{app.name} {version_text(release.version)} is ready to launch.",
                {app_id: release},
                warnings={app_id: found[0]} if found else {},
                title=f"{app.name} {'updated' if installed else 'installed'}",
            )

        def operation(cancel: Event, progress: Progress) -> TaskResult:
            return self.library.following_moves(app, lambda app: install(app, cancel, progress))

        self.start_task(
            f"Preparing {app.name}…",
            operation,
            working={app_id: "Updating" if installed else "Installing"},
            failure=f"Couldn't {'update' if installed else 'install'} {app.name}",
        )

    def update_all(self) -> None:
        # In the order the list shows, so rows leave it from the top.
        apps = self.updatable_apps(
            app for app in self.sorted_apps(self.apps) if self.has_update(app.id)
        )
        if not apps or self.busy:
            return
        versions = {app.id: self.installed[app.id].version for app in apps}
        # Each app is reported as it finishes, so its row changes without waiting for the rest.
        steps = self.update_steps.step

        def update(app: App, cancel: Event, progress: Progress, found: list[str]) -> Release:
            release = latest_release(app, cancel, self.library.cache_dir)
            if release.newer_than(versions[app.id]):
                self.library.install(
                    app,
                    release,
                    cancel,
                    lambda message, done, total: progress(f"{app.name} · {message}", done, total),
                    found,
                )
            return release

        names = {app.id: app.name for app in self.apps}
        choose_first = [app.id for app in self.apps if self.has_update(app.id) and app not in apps]

        def operation(cancel: Event, progress: Progress) -> TaskResult:
            result = TaskResult("")
            updated: list[str] = []
            skipped: list[str] = []
            cancelled = False
            stopped = ""
            for app in apps:
                if cancel.is_set():
                    cancelled = True
                    break
                progress(f"Checking {app.name}…", 0, 0)
                part = TaskResult("")
                found: list[str] = []
                try:
                    release = self.library.following_moves(
                        app, lambda app: update(app, cancel, progress, found)
                    )
                    part.releases[app.id] = release
                    if release.newer_than(versions[app.id]):
                        updated.append(app.id)
                except Cancelled:
                    cancelled = True
                    steps.emit(app.id, part)
                    break
                except BuildChoiceRequired as error:
                    result.build_choices[app.id] = error
                except AppRunning:
                    skipped.append(app.id)
                except (RateLimited, Unreachable) as error:
                    # The next apps would fail the same way: stop, and say so once.
                    stopped = str(error)
                    steps.emit(app.id, part)
                    break
                except Exception as error:
                    part.errors[app.id] = describe_error(error)
                result.releases.update(part.releases)
                result.errors.update(part.errors)
                if found:
                    result.warnings[app.id] = found[0]
                steps.emit(app.id, part)
            result.skipped_running = skipped
            result.stopped = stopped
            result.updated = len(updated)
            result.choice_apps = list(dict.fromkeys([*choose_first, *result.build_choices]))
            result.message = update_all_message(
                len(updated),
                len(result.errors),
                stopped,
                [names[app_id] for app_id in skipped],
                [names[app_id] for app_id in result.choice_apps],
                cancelled,
            )
            count = len(updated)
            plural = "" if count == 1 else "s"
            result.title = f"Updated {count} app{plural}" if count else "Update all finished"
            return result

        working = {app.id: WAITING for app in apps}
        working[apps[0].id] = "Updating"
        self.start_task(
            "Updating installed apps…",
            operation,
            working=working,
            failure="Some apps couldn't be updated",
        )

    def replace_file(self, app_id: str) -> None:
        """Ask for a newer AppImage and make it the app's file; the old one stays for Roll back."""
        app = self.app_by_id(app_id)
        if app is None or not app.manual or self.busy:
            return
        path, _ = QFileDialog.getOpenFileName(
            self,
            f"Choose a newer file for {app.name}",
            "",
            "AppImage files (*.AppImage *.appimage);;All files (*)",
        )
        if not path:
            return
        source = Path(path)

        def operation(cancel: Event, progress: Progress) -> TaskResult:
            progress(f"Reading {source.name}…", 0, 0)
            details = describe_appimage(source)
            check_cancel(cancel)
            progress(f"Copying {source.name}…", 0, 0)
            found: list[str] = []
            self.library.replace_file(
                app,
                source,
                details.version,
                cancel,
                identify=bool(details.note),
                progress=progress,
                warnings=found,
            )
            return TaskResult(
                f"Replaced {app.name} with {source.name}. The old file is kept.",
                warnings={app.id: found[0]} if found else {},
            )

        self.start_task(
            f"Replacing {app.name}…",
            operation,
            working={app_id: "Replacing"},
            failure=f"Couldn't replace {app.name}",
        )

    def rollback_app(self, app_id: str) -> None:
        app = self.app_by_id(app_id)
        if app is None or self.busy:
            return
        if self.app_running(app_id):
            self.offer_force_close(
                app_id, f"Close {app.name} before rolling it back, or force close it."
            )
            return
        previous = previous_copy(self.installed.get(app_id))
        target = version_text(previous.version) if previous else "the previous version"
        can_hold = not app.manual and not app.hold_updates
        accepted, hold = MessageBox.confirm(
            self,
            f"Roll back {app.name}?",
            f"Go back to {target} of {app.name}? The current version is kept, so you can "
            "switch back to it.",
            "Roll back",
            f"Hold at {target} so the newer version isn't offered again" if can_hold else None,
            checked=True,
        )
        if not accepted:
            return
        hold = hold and can_hold

        def operation(cancel: Event, progress: Progress) -> TaskResult:
            check_cancel(cancel)
            self.library.rollback(app)
            message = f"Restored the previous {app.name} version."
            if hold:
                try:
                    self.library.set_update_hold(app.id, True)
                    message += f" It is held at {target}, so the newer version isn't offered."
                except (OSError, ValueError) as error:
                    message += f" It could not be held: {describe_error(error)}"
            return TaskResult(message, title=f"{app.name} rolled back")

        self.start_task(
            f"Restoring {app.name}…",
            operation,
            failure=f"Couldn't roll back {app.name}",
            cancellable=False,
        )

    def remove_app(self, app_id: str) -> None:
        """Uninstall the app's file. A GitHub app stays in the library unless asked otherwise."""
        app = self.app_by_id(app_id)
        if app is None or self.busy:
            return
        if self.app_running(app_id):
            self.offer_force_close(
                app_id, f"Close {app.name} before uninstalling it, or force close it."
            )
            return
        if app.manual:
            accepted, _ = MessageBox.confirm(
                self,
                f"Uninstall {app.name}?",
                f"{app.name} was added from a file, so it also leaves your library. "
                "The file you added is not touched. Your documents and the app's settings "
                "are kept.",
                "Uninstall",
            )
            also = True
        else:
            accepted, also = MessageBox.confirm(
                self,
                f"Uninstall {app.name}?",
                "This deletes the app file and the kept previous copy, and releases any hold "
                "on updates. Your documents and the app's settings are kept.",
                "Uninstall",
                "Also remove from my library",
            )
        if not accepted:
            return

        def operation(cancel: Event, progress: Progress) -> TaskResult:
            check_cancel(cancel)
            if app.manual:
                kept = self.library.remove_file_app(app)  # nothing is left to install either
            else:
                kept = self.library.remove(app)
                if also:
                    self.library.remove_repository(app.id)
            if also:
                message = f"Uninstalled {app.name} and removed it from your library."
            else:
                message = (
                    f"Uninstalled {app.name}. It stays in your library, "
                    "so you can install it again."
                )
            if kept:
                message = f"{message} {kept}"
            return TaskResult(message, title=f"{app.name} uninstalled")

        self.start_task(
            f"Uninstalling {app.name}…",
            operation,
            failure=f"Couldn't uninstall {app.name}",
            cancellable=False,
        )

    def forget_missing(self, app_id: str) -> None:
        app = self.app_by_id(app_id)
        missing = self.missing.get(app_id)
        if app is None or self.busy or missing is None:
            return
        if app.manual:
            accepted, _ = MessageBox.confirm(
                self,
                f"Forget {app.name}?",
                f"The file AppGlider kept at\n{missing.path}\nis gone. {app.name} is removed "
                "from your library, and its kept previous copy in AppGlider's apps folder is "
                "deleted. The file you added is not touched.",
                "Forget",
            )
            also = True
        else:
            accepted, also = MessageBox.confirm(
                self,
                f"Forget the missing {app.name} copy?",
                f"AppGlider will stop tracking the AppImage it installed at\n{missing.path}\n"
                "No files are deleted. You can install the app again afterwards.",
                "Forget",
                "Also remove from my library",
            )
        if not accepted:
            return
        try:
            self.library.forget_missing(app_id)
            if also:
                self.library.remove_repository(app_id)
        except (OSError, ValueError) as error:
            MessageBox.warning(self, f"Couldn't forget {app.name}", describe_error(error))
            self.scan_installed()
            return
        self.scan_installed()
        if app.manual:
            self.footer.setText(f"Forgot {app.name} and removed it from your library.")
        elif also:
            self.footer.setText(
                f"Forgot the missing {app.name} copy and removed it from your library. "
                "No files were deleted."
            )
        else:
            self.footer.setText(f"Forgot the missing {app.name} copy. No files were deleted.")

    def remove_from_library(self, app_id: str) -> None:
        """Remove a repository whose app is neither installed nor missing, after asking."""
        app = self.app_by_id(app_id)
        if app is None or self.busy or app_id in self.installed or app_id in self.missing:
            return
        accepted, _ = MessageBox.confirm(
            self,
            f"Remove {app.name} from the library?",
            f"{app.name} will no longer be listed. No application files are deleted.",
            "Remove",
        )
        if not accepted:
            return
        try:
            self.library.remove_repository(app_id)
        except (OSError, ValueError) as error:
            MessageBox.warning(self, f"Couldn't remove {app.name}", describe_error(error))
            return
        self.catalog_changed()
        self.footer.setText(
            f"Removed {app.name} from the library. No application files were deleted."
        )
