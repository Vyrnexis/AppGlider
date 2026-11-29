"""A second launch wakes the running instance instead of opening another window."""

import os
import select
import stat
import tempfile
import threading
import unittest
from pathlib import Path
from unittest.mock import patch

from PySide6.QtTest import QTest
from PySide6.QtWidgets import QApplication

from appglider import instance
from appglider.instance import SingleInstance


class SingleInstanceTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        # A QApplication, not a QCoreApplication: later tests in the same process need widgets.
        cls.qt = QApplication.instance() or QApplication([])

    def launch_second(self, second: SingleInstance) -> list[bool]:
        """Run the second launch on another thread while this one runs the event loop."""
        result: list[bool] = []
        thread = threading.Thread(target=lambda: result.append(second.acquire()))
        thread.start()
        for _ in range(100):
            if not thread.is_alive():
                break
            QTest.qWait(20)
        thread.join()
        return result

    def test_second_launch_is_refused_and_wakes_the_first(self) -> None:
        with tempfile.TemporaryDirectory() as temp:
            first, second = SingleInstance(Path(temp)), SingleInstance(Path(temp))
            woken: list[bool] = []
            first.activated.connect(lambda: woken.append(True))
            self.assertTrue(first.acquire())
            self.addCleanup(first.release)
            self.assertEqual(self.launch_second(second), [False])
            self.assertFalse(second.wake_failed)  # the running window answered
            self.assertEqual(woken, [True])

    def test_a_running_instance_that_does_not_answer_is_reported(self) -> None:
        with tempfile.TemporaryDirectory() as temp:
            first, second = SingleInstance(Path(temp)), SingleInstance(Path(temp))
            self.assertTrue(first.acquire())
            self.addCleanup(first.release)
            with patch.object(instance, "CONNECT_TIMEOUT", 0.2):
                self.assertFalse(second.acquire())  # this thread's event loop is not running
            self.assertTrue(second.wake_failed)

    def test_quiet_second_launch_does_not_wake_the_first(self) -> None:
        with tempfile.TemporaryDirectory() as temp:
            first, second = SingleInstance(Path(temp)), SingleInstance(Path(temp))
            woken: list[bool] = []
            first.activated.connect(lambda: woken.append(True))
            self.assertTrue(first.acquire())
            self.addCleanup(first.release)
            self.assertFalse(second.acquire(wake=False))
            # A wake-up would have connected before acquire returned: nothing is queued.
            server = first._server
            assert server is not None
            self.assertEqual(select.select([server], [], [], 0)[0], [])
            self.qt.processEvents()
            self.assertEqual(woken, [])

    def test_without_a_runtime_folder_the_socket_is_in_a_private_folder(self) -> None:
        with tempfile.TemporaryDirectory() as data, tempfile.TemporaryDirectory() as shared:
            with (
                patch.dict(os.environ, {"XDG_RUNTIME_DIR": ""}),
                patch.object(instance.tempfile, "gettempdir", return_value=shared),
            ):
                first = SingleInstance(Path(data))
            folder = Path(shared) / f"appglider-{os.getuid()}"
            self.assertEqual(first.socket_path.parent, folder)
            self.assertTrue(first.acquire())
            self.addCleanup(first.release)
            self.assertEqual(stat.S_IMODE(folder.stat().st_mode), 0o700)
            self.assertEqual(stat.S_IMODE(first.socket_path.stat().st_mode), 0o600)
            first.release()
            # A folder others can use (or a link someone planted) is never trusted.
            folder.chmod(0o777)
            again = SingleInstance(Path(data))
            again.socket_path = first.socket_path
            again._private_dir = folder
            self.assertTrue(again.acquire())
            self.addCleanup(again.release)
            self.assertFalse(again.socket_path.exists())
            folder.chmod(0o700)
            folder.rmdir()
            folder.symlink_to(data)
            self.assertFalse(again._folder_is_private())

    def test_lock_is_released_and_directories_are_independent(self) -> None:
        with tempfile.TemporaryDirectory() as one, tempfile.TemporaryDirectory() as two:
            first = SingleInstance(Path(one))
            self.assertTrue(first.acquire())
            other = SingleInstance(Path(two))
            self.assertTrue(other.acquire())
            other.release()
            first.release()
            again = SingleInstance(Path(one))
            self.assertTrue(again.acquire())
            again.release()


if __name__ == "__main__":
    unittest.main()
