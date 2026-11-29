"""Update all's rules for going on and stopping, without a window."""

import unittest
from collections.abc import Callable
from pathlib import Path
from threading import Event
from unittest.mock import patch

from test_library import release_for

from appglider.core.catalog import App
from appglider.github.assets import Release
from appglider.github.http import UNREACHABLE, Unreachable
from appglider.install.library import AppRunning
from appglider.install.update_all import UpdateRun, run_update_all

APPS = tuple(App(name, f"example/{name}", name.title(), "") for name in ("one", "two", "three"))


class FakeLibrary:
    cache_dir = Path("unused")

    def __init__(self, failures: dict[str, Exception]) -> None:
        self.failures = failures

    def following_moves(self, app: App, run: Callable[[App], Release]) -> Release:
        return run(app)

    def install(self, app: App, *args: object) -> None:
        if app.id in self.failures:
            raise self.failures[app.id]


class RunTests(unittest.TestCase):
    def run_update(
        self, failures: dict[str, Exception], cancel: Event | None = None
    ) -> tuple[UpdateRun, list[str]]:
        steps: list[str] = []
        release = release_for("2.0.0", b"payload")
        with patch("appglider.install.update_all.latest_release", return_value=release):
            run = run_update_all(
                FakeLibrary(failures),
                APPS,
                {app.id: "1.0.0" for app in APPS},
                cancel or Event(),
                lambda *args: None,
                lambda app_id, releases, errors: steps.append(app_id),
                str,
            )
        return run, steps

    def test_a_running_or_failing_app_does_not_stop_the_others(self) -> None:
        run, steps = self.run_update({"one": AppRunning("one", "Close it."), "two": OSError("No")})
        self.assertEqual(run.skipped_running, ["one"])
        self.assertEqual(run.errors, {"two": "No"})
        self.assertEqual(run.updated, ["three"])
        self.assertEqual(steps, ["one", "two", "three"])

    def test_an_unreachable_github_stops_the_run_once(self) -> None:
        run, steps = self.run_update({"two": Unreachable()})
        self.assertEqual(run.stopped, UNREACHABLE)
        self.assertEqual(run.updated, ["one"])
        self.assertEqual(run.errors, {})
        self.assertEqual(steps, ["one", "two"])

    def test_cancelling_before_a_turn_leaves_the_rest_alone(self) -> None:
        cancel = Event()
        cancel.set()
        run, steps = self.run_update({}, cancel)
        self.assertTrue(run.cancelled)
        self.assertEqual((run.updated, steps), ([], []))
