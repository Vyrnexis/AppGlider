"""Dispose test windows safely, including after assertions leave a task unfinished."""

import time
from unittest.mock import patch

from PySide6.QtCore import QCoreApplication, QEvent, QThreadPool
from PySide6.QtTest import QTest
from PySide6.QtWidgets import QApplication, QMessageBox

_set_style_sheet = QApplication.setStyleSheet


def _set_changed_style_sheet(app: QApplication, sheet: str) -> None:
    # Every test window applies the theme, and Qt repolishes every widget even when the
    # sheet is the one already set: half the cost of building a window. Widgets made
    # after the sheet was set are styled when shown, so skipping an unchanged sheet
    # changes nothing a test can see; a different sheet is still applied.
    if sheet != app.styleSheet():
        _set_style_sheet(app, sheet)


QApplication.setStyleSheet = _set_changed_style_sheet  # type: ignore[method-assign]


def search(window, text):
    """Type a search and wait until the list has followed it."""
    window.search.setText(text)
    for _ in range(500):
        if not window.search_timer.isActive():
            return
        QTest.qWait(10)
    raise AssertionError("The search was not applied")


def close_window(window):
    window.quitting = True
    window.close_after_task = True
    window.close_after_release = True
    window.checks.stop()
    for task in (window.task, window.self_task, *window.checks.tasks.values()):
        if task is not None:
            task.cancel.set()
    with (
        patch(
            "appglider.ui.window.MessageBox.question", return_value=QMessageBox.StandardButton.Yes
        ),
        patch("appglider.ui.window.MessageBox.confirm", return_value=(True, False)),
    ):
        if not QThreadPool.globalInstance().waitForDone(5000):
            raise AssertionError("Background worker did not stop during GUI test cleanup")
        QCoreApplication.processEvents()
        # Mocked workers never emit completion signals; real workers have stopped above.
        window.task = None
        window.self_task = None
        window.checks.tasks.clear()
        window.close()
    window.deleteLater()
    QCoreApplication.sendPostedEvents(None, QEvent.Type.DeferredDelete)


def wait_until(predicate, timeout=5.0, message="Timed out waiting for the condition"):
    """Run the event loop until ``predicate()`` is true, failing after ``timeout`` seconds.

    The short sleep between Qt waits lets Python worker threads take the GIL;
    QTest.qWait alone can starve them.
    """
    deadline = time.monotonic() + timeout
    while not predicate():
        if time.monotonic() >= deadline:
            raise AssertionError(message)
        QTest.qWait(10)
        time.sleep(0.002)
