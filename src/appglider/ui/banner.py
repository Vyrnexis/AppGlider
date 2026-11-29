"""The wording of banners and footer lines, kept free of Qt."""

import html
from collections.abc import Iterable, Mapping
from datetime import date, datetime, timedelta

from appglider.core.catalog import App
from appglider.github.assets import Release


def banner_text(ready: list[App], choose: list[App], releases: Mapping[str, Release]) -> str:
    """The updates banner in rich text: those ready to install, then those needing a build."""

    def named(apps: list[App]) -> str:
        names = []
        for app in apps:
            release = releases.get(app.id)
            version = (
                f" {'v' if release.version[:1].isdigit() else ''}{release.version}"
                if release and app in ready
                else ""
            )
            names.append(html.escape(f"{app.name}{version}"))
        if len(names) > 3:
            return f"{', '.join(names[:3])}, and {len(names) - 3} more"
        if len(names) > 1:
            return f"{', '.join(names[:-1])} and {names[-1]}"
        return names[0] if names else ""

    if not ready:
        count = len(choose)
        lead = f"<b>{count} update{' needs' if count == 1 else 's need'} a choice.</b>"
        return f"{lead} {named(choose)}: choose which build to install."
    count = len(ready)
    text = f"<b>{count} update{'s' if count != 1 else ''} ready.</b> {named(ready)}."
    if choose:
        text += (
            f" {len(choose)} more {'needs' if len(choose) == 1 else 'need'} a build choice: "
            f"{named(choose)}."
        )
    return text


def update_all_message(
    updated: int,
    failed: int,
    stopped: str = "",
    skipped: Iterable[str] = (),
    choices: Iterable[str] = (),
    cancelled: bool = False,
) -> str:
    """The footer line after Update all: what was updated, what was left, and why."""
    if updated:
        text = f"Updated {updated} app{'' if updated == 1 else 's'}."
    else:
        text = "No apps were updated."
    if cancelled:
        text = f"Cancelled. {text}"
    if failed:
        text += f" {failed} could not be updated."
    skipped = list(skipped)
    if skipped:
        text += (
            f" Skipped because running: {', '.join(skipped)}. "
            f"Close {'it' if len(skipped) == 1 else 'them'} and press Update all again."
        )
    choices = list(choices)
    if choices:
        text += f" Needs a build choice: {', '.join(choices)}."
    if stopped:
        text = f"{stopped} {text}"
    return text


def when_text(stamp: float) -> str:
    """A time of day, with "yesterday" or the date when it was not today."""
    when = datetime.fromtimestamp(stamp)
    today = date.today()
    if when.date() == today:
        return f"{when:%H:%M}"
    if when.date() == today - timedelta(days=1):
        return f"yesterday {when:%H:%M}"
    return f"{when:%d %b} {when:%H:%M}"


def shortened(text: str, limit: int = 70) -> str:
    text = " ".join(text.split())
    return text if len(text) <= limit else text[: limit - 1].rstrip() + "…"


def lower_first(text: str) -> str:
    """ "Preparing X" as "preparing X", but leave names like "AppGlider" alone."""
    return text[:1].lower() + text[1:] if text[1:2].islower() else text
