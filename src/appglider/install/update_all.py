"""Update all's walk through the apps: each one's turn, and what makes it stop early."""

from collections.abc import Callable, Mapping, Sequence
from dataclasses import dataclass, field
from threading import Event

from appglider.core.catalog import App
from appglider.github.assets import BuildChoiceRequired, Release
from appglider.github.download import Progress, latest_release
from appglider.github.http import RateLimited, Unreachable
from appglider.github.versions import Cancelled
from appglider.install.library import AppRunning, Library

# Told as each app's turn ends: its id, the release found for it and why it failed.
Step = Callable[[str, dict[str, Release], dict[str, str]], None]


@dataclass
class UpdateRun:
    """What one Update all found and did; everything is by app id."""

    releases: dict[str, Release] = field(default_factory=dict)
    errors: dict[str, str] = field(default_factory=dict)
    warnings: dict[str, str] = field(default_factory=dict)  # an after-install command failed
    build_choices: dict[str, BuildChoiceRequired] = field(default_factory=dict)
    updated: list[str] = field(default_factory=list)  # brought up to date
    skipped_running: list[str] = field(default_factory=list)
    stopped: str = ""  # why it stopped early (offline, GitHub's allowance)
    cancelled: bool = False


def run_update_all(
    library: Library,
    apps: Sequence[App],
    versions: Mapping[str, str | None],
    cancel: Event,
    progress: Progress,
    step: Step,
    describe: Callable[[BaseException], str],
) -> UpdateRun:
    """Bring `apps` up to date in turn; `versions` holds what each has installed now.

    One app's failure is recorded, worded by `describe`, and the next one goes on.
    """

    def update(app: App, found: list[str]) -> Release:
        release = latest_release(app, cancel, library.cache_dir)
        if release.newer_than(versions[app.id]):
            library.install(
                app,
                release,
                cancel,
                lambda message, done, total: progress(f"{app.name} · {message}", done, total),
                found,
            )
        return release

    run = UpdateRun()
    for app in apps:
        if cancel.is_set():
            run.cancelled = True
            break
        progress(f"Checking {app.name}…", 0, 0)
        releases: dict[str, Release] = {}
        errors: dict[str, str] = {}
        found: list[str] = []
        try:
            release = library.following_moves(app, lambda app: update(app, found))
            releases[app.id] = release
            if release.newer_than(versions[app.id]):
                run.updated.append(app.id)
        except Cancelled:
            run.cancelled = True
            step(app.id, releases, errors)
            break
        except BuildChoiceRequired as error:
            run.build_choices[app.id] = error
        except AppRunning:
            run.skipped_running.append(app.id)
        except (RateLimited, Unreachable) as error:
            # The next apps would fail the same way: stop, and say so once.
            run.stopped = str(error)
            step(app.id, releases, errors)
            break
        except Exception as error:
            errors[app.id] = describe(error)
        run.releases.update(releases)
        run.errors.update(errors)
        if found:
            run.warnings[app.id] = found[0]
        step(app.id, releases, errors)
    return run
