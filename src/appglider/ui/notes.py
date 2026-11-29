"""Release notes: network text made safe for Qt's Markdown reader, and the view of it."""

import re
from typing import Any

from PySide6.QtCore import Qt, QUrl, Signal
from PySide6.QtGui import (
    QColor,
    QDesktopServices,
    QImage,
    QLinearGradient,
    QPainter,
    QPaintEvent,
    QPalette,
    QResizeEvent,
    QShowEvent,
    QWheelEvent,
)
from PySide6.QtWidgets import QApplication, QFrame, QTextBrowser

NOTES_PREVIEW_LINES = 5
WEB_SCHEMES = ("http", "https")

# Tags GitHub renders in release notes. Qt's Markdown reader hides everything after any raw
# tag it cannot pair up, so these are taken out and anything else that looks like a tag is
# shown as the text it most likely is, such as <repo> in a path.
HTML_TAGS = frozenset(
    "a abbr address article aside b bdi bdo big blockquote br caption center cite code col"
    " colgroup dd del details dfn div dl dt em figcaption figure font footer h1 h2 h3 h4 h5 h6"
    " header hr i img ins kbd li main mark nav ol p picture pre q rp rt ruby s samp section"
    " small source span strike strong sub summary sup table tbody td tfoot th thead time tr"
    " tt u ul var video wbr".split()
)
BLOCK_TAGS = frozenset(
    "address article aside blockquote center details div dl figure footer h1 h2 h3 h4 h5 h6"
    " header hr main nav ol p picture section table ul".split()
)
# A fenced block, or an inline span. Like Markdown, a span never crosses a blank line, so a
# stray backtick cannot protect the tags in later paragraphs.
CODE = re.compile(
    r"^ {0,3}(`{3,}|~{3,})[^\n]*\n.*?(?:^ {0,3}\1[ \t]*$|\Z)"
    r"|(`+)(?!`)(?:(?!\n[ \t\r]*\n).)+?\2",
    re.M | re.S,
)
TAG = re.compile(r"<!--.*?-->|<(/?)([A-Za-z][A-Za-z0-9-]*)((?:\s[^<>]*)?)(/?)>", re.S)


def readable_notes(text: str) -> str:
    """Make release notes safe for Qt's Markdown reader, keeping code exactly as written.

    Known HTML tags are dropped (a summary becomes a bold line, a line break stays one),
    comments vanish, and unknown tags are escaped so they show as text.
    """
    parts: list[str] = []
    position = 0
    for code in CODE.finditer(text):
        parts.append(TAG.sub(readable_tag, text[position : code.start()]))
        parts.append(code.group())
        position = code.end()
    parts.append(TAG.sub(readable_tag, text[position:]))
    return "".join(parts)


def readable_tag(match: re.Match[str]) -> str:
    if match.group(2) is None:
        return ""  # a comment
    closing, name = match.group(1), match.group(2).lower()
    if name not in HTML_TAGS:
        return "&lt;" + match.group()[1:]
    if name == "summary":
        return "**\n\n" if closing else "\n\n**"
    if name == "br":
        return "  \n"
    if name in BLOCK_TAGS:
        return "\n\n"
    return ""


class NotesBrowser(QTextBrowser):
    """Release notes as Markdown: read-only, never loading anything and opening web links only."""

    fitted = Signal()  # the height, and whether the preview hides anything, may have changed

    def __init__(self) -> None:
        super().__init__()
        self.setObjectName("notes")
        self.setAccessibleName("Release notes")
        self.setFrameShape(QFrame.Shape.NoFrame)
        self.setHorizontalScrollBarPolicy(Qt.ScrollBarPolicy.ScrollBarAlwaysOff)
        self.setOpenLinks(False)
        self.setOpenExternalLinks(False)
        self.setSearchPaths([])
        self.anchorClicked.connect(self.open_link)
        self.fitting = False
        self.expanded = False
        self.overflows = False
        self.setVerticalScrollBarPolicy(Qt.ScrollBarPolicy.ScrollBarAlwaysOff)

    def loadResource(self, type: int, name: QUrl | str) -> Any:  # noqa: A002, N802
        """Notes come from the network: never fetch images or read local files for them.

        Only an image stops Qt from opening the path itself; None or bytes do not.
        """
        return QImage()

    def open_link(self, url: QUrl) -> None:
        if url.scheme().lower() in WEB_SCHEMES and url.host():
            QDesktopServices.openUrl(url)

    def set_notes(self, text: str) -> None:
        self.setMarkdown(readable_notes(text))
        self.fit()

    def preview_height(self) -> int:
        return self.fontMetrics().lineSpacing() * NOTES_PREVIEW_LINES + 6

    def fit(self) -> None:
        """Show the first lines, or all of them once expanded; the page scrolls, never this."""
        if self.fitting:
            return
        self.fitting = True
        try:
            document = self.document()
            document.setTextWidth(max(1, self.width()))
            full = int(document.size().height()) + 6
            # Hiding less than a line behind a button would only be in the way.
            self.overflows = full > self.preview_height() + self.fontMetrics().lineSpacing()
            height = max(24, full if self.expanded or not self.overflows else self.preview_height())
            if self.height() != height:
                self.setFixedHeight(height)
            self.verticalScrollBar().setValue(0)
        finally:
            self.fitting = False
        self.fitted.emit()

    def set_expanded(self, expanded: bool) -> None:
        self.expanded = expanded
        self.fit()
        self.viewport().update()

    def wheelEvent(self, event: QWheelEvent) -> None:  # noqa: N802
        event.ignore()  # the page scrolls; the notes never hold the wheel

    def paintEvent(self, event: QPaintEvent) -> None:  # noqa: N802
        super().paintEvent(event)
        if self.expanded or not self.overflows:
            return
        # Fade the last lines into the panel, a hint that there is more.
        viewport = self.viewport()
        fade = min(viewport.height(), self.fontMetrics().lineSpacing() * 2)
        surface = QApplication.palette().color(QPalette.ColorRole.Base)
        clear = QColor(surface)
        clear.setAlpha(0)
        gradient = QLinearGradient(0, viewport.height() - fade, 0, viewport.height())
        gradient.setColorAt(0, clear)
        gradient.setColorAt(1, surface)
        painter = QPainter(viewport)
        painter.fillRect(0, viewport.height() - fade, viewport.width(), fade, gradient)
        painter.end()

    def resizeEvent(self, event: QResizeEvent) -> None:
        super().resizeEvent(event)
        self.fit()

    def showEvent(self, event: QShowEvent) -> None:
        super().showEvent(event)
        self.fit()
