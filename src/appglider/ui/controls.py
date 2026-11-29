"""Small reusable controls and layouts: panels, setting rows, switch, segmented choice,
space bars and plain message boxes."""

from collections.abc import Iterable

from PySide6.QtCore import Property, QRectF, QSize, Qt, Signal
from PySide6.QtGui import QBrush, QColor, QFont, QPainter, QPaintEvent, QPalette, QPen
from PySide6.QtGui import Qt as GuiQt
from PySide6.QtWidgets import (
    QAbstractButton,
    QButtonGroup,
    QCheckBox,
    QFrame,
    QHBoxLayout,
    QLabel,
    QMessageBox,
    QPushButton,
    QSizePolicy,
    QVBoxLayout,
    QWidget,
)

# Tooltip of every control that is off only because a task is running.
WAIT_TIP = "Wait for the current task to finish, or cancel it."


def repolish(widget: QWidget) -> None:
    """Re-apply the stylesheet after a dynamic property or object name changed."""
    widget.style().unpolish(widget)
    widget.style().polish(widget)


def set_object_name(widget: QWidget, name: str) -> None:
    if widget.objectName() != name:
        widget.setObjectName(name)
        repolish(widget)


def format_size(size: int) -> str:
    if size >= 1_000_000_000:
        return f"{size / 1_000_000_000:.1f} GB"
    return f"{max(1, round(size / 1_000_000))} MB"


def panel(title: str, name: str = "panel") -> tuple[QFrame, QVBoxLayout, QLabel]:
    frame = QFrame()
    frame.setObjectName(name)
    layout = QVBoxLayout(frame)
    layout.setContentsMargins(14, 14, 14, 14)
    layout.setSpacing(8)
    heading = QLabel(title.upper())
    heading.setObjectName("dangerTitle" if name == "dangerPanel" else "panelTitle")
    font = heading.font()
    font.setLetterSpacing(QFont.SpacingType.AbsoluteSpacing, 0.8)
    heading.setFont(font)
    heading.setAccessibleName(title)
    layout.addWidget(heading)
    return frame, layout, heading


def link_button(text: str) -> QPushButton:
    button = QPushButton(text)
    button.setObjectName("linkButton")
    button.setCursor(Qt.CursorShape.PointingHandCursor)
    button.setFlat(True)
    return button


class VersionValue(QWidget):
    """A version (or a short sentence about one) with its release badge, wrapping when needed."""

    def __init__(self) -> None:
        super().__init__()
        self.row = layout = QHBoxLayout(self)
        layout.setContentsMargins(0, 0, 0, 0)
        layout.setSpacing(8)
        self.text = QLabel()
        self.text.setObjectName("versionValue")
        self.text.setTextFormat(Qt.TextFormat.PlainText)
        self.text.setWordWrap(True)
        self.text.setMinimumWidth(0)
        self.badge = QLabel()
        self.badge.setObjectName("releaseBadge")
        self.badge.setSizePolicy(QSizePolicy.Policy.Fixed, QSizePolicy.Policy.Fixed)
        layout.addWidget(self.text, stretch=1)
        layout.addWidget(self.badge, alignment=Qt.AlignmentFlag.AlignTop)

    def add_link(self, button: QPushButton) -> None:
        """A link at the end of the line, such as Roll back beside the previous copy."""
        self.row.addWidget(button, alignment=Qt.AlignmentFlag.AlignTop)

    def set_version(self, text: str, prerelease: bool = False, is_latest: bool = False) -> None:
        self.text.setText(text)
        label = "Pre-release" if prerelease else "Latest" if is_latest else ""
        self.badge.setText(label)
        self.badge.setVisible(bool(label))
        state = "prerelease" if prerelease else "latest"
        if self.badge.property("release") != state:
            self.badge.setProperty("release", state)
            repolish(self.badge)
        self.badge.setToolTip(
            "A preview version, which may be less reliable."
            if prerelease
            else "GitHub's designated latest stable release."
        )


class SettingRow(QWidget):
    """A bold label, a one-line hint and the control on the right."""

    def __init__(self, label: str, hint: str, control: QWidget, *, below: bool = False) -> None:
        super().__init__()
        layout = QVBoxLayout(self) if below else QHBoxLayout(self)
        layout.setContentsMargins(0, 8, 0, 8)
        layout.setSpacing(8 if below else 12)
        text = QVBoxLayout()
        text.setSpacing(2)
        self.label = QLabel(label)
        self.label.setObjectName("settingLabel")
        self.hint = QLabel(hint)
        self.hint.setObjectName("settingHint")
        self.hint.setWordWrap(True)
        self.hint.setTextFormat(Qt.TextFormat.PlainText)
        text.addWidget(self.label)
        text.addWidget(self.hint)
        layout.addLayout(text, stretch=0 if below else 1)
        self.control = control
        if below:
            layout.addWidget(control)
        else:
            layout.addWidget(control, alignment=Qt.AlignmentFlag.AlignVCenter)


def add_setting_rows(layout: QVBoxLayout, rows: Iterable[QWidget]) -> dict[QWidget, QFrame]:
    """Stack setting rows in a panel with a divider between neighbours.

    Returns each row's divider (the one above it), to hide along with the row.
    """
    dividers: dict[QWidget, QFrame] = {}
    for index, row in enumerate(rows):
        if index:
            divider = QFrame()
            divider.setObjectName("rowDivider")
            divider.setFixedHeight(1)
            layout.addWidget(divider)
            dividers[row] = divider
        layout.addWidget(row)
    return dividers


def plain_tooltip(text: str) -> str:
    """Escape tooltip text that Qt would treat as rich text so markup renders literally."""
    if text and GuiQt.mightBeRichText(text):
        return GuiQt.convertFromPlainText(text, Qt.WhiteSpaceMode.WhiteSpaceNormal)
    return text


class MessageBox(QMessageBox):
    """A message box that shows its text exactly as written.

    Names and errors can come from repositories and catalog files; Qt would otherwise
    read text that looks like markup as rich text, which can load local files.
    """

    def __init__(
        self,
        icon: QMessageBox.Icon,
        title: str,
        text: str,
        buttons: QMessageBox.StandardButton = QMessageBox.StandardButton.NoButton,
        parent: QWidget | None = None,
    ) -> None:
        super().__init__(icon, title, text, buttons, parent)
        self.setTextFormat(Qt.TextFormat.PlainText)

    @classmethod
    def ask(
        cls,
        icon: QMessageBox.Icon,
        parent: QWidget | None,
        title: str,
        text: str,
        buttons: QMessageBox.StandardButton,
        default: QMessageBox.StandardButton,
    ) -> QMessageBox.StandardButton:
        box = cls(icon, title, text, buttons, parent)
        try:
            box.setDefaultButton(default)
            box.exec()
            return box.standardButton(box.clickedButton())
        finally:
            box.deleteLater()

    @classmethod
    def question(
        cls,
        parent: QWidget | None,
        title: str,
        text: str,
        buttons: QMessageBox.StandardButton = (
            QMessageBox.StandardButton.Yes | QMessageBox.StandardButton.No
        ),
        default: QMessageBox.StandardButton = QMessageBox.StandardButton.NoButton,
    ) -> QMessageBox.StandardButton:
        return cls.ask(QMessageBox.Icon.Question, parent, title, text, buttons, default)

    @classmethod
    def inform(cls, parent: QWidget | None, title: str, text: str) -> QMessageBox.StandardButton:
        return cls.ask(
            QMessageBox.Icon.Information,
            parent,
            title,
            text,
            QMessageBox.StandardButton.Ok,
            QMessageBox.StandardButton.Ok,
        )

    @classmethod
    def confirm(
        cls,
        parent: QWidget | None,
        title: str,
        text: str,
        action_label: str,
        checkbox_label: str | None = None,
        *,
        checked: bool = False,
    ) -> tuple[bool, bool]:
        """Ask before something that cannot be undone, with the action named on its button.

        Returns (accepted, ticked). Cancel is the default and the Esc button; the optional
        checkbox starts as `checked`.
        """
        box = cls(QMessageBox.Icon.Warning, title, text, parent=parent)
        try:
            box.setAccessibleName(title)
            box.setAccessibleDescription(text)
            tick: QCheckBox | None = None
            if checkbox_label:
                tick = QCheckBox(checkbox_label)
                tick.setChecked(checked)
                box.setCheckBox(tick)
            action = box.addButton(action_label, QMessageBox.ButtonRole.DestructiveRole)
            cancel = box.addButton(QMessageBox.StandardButton.Cancel)
            box.setDefaultButton(cancel)
            box.setEscapeButton(cancel)
            box.exec()
            return box.clickedButton() is action, bool(tick is not None and tick.isChecked())
        finally:
            box.deleteLater()

    @classmethod
    def warning(
        cls,
        parent: QWidget | None,
        title: str,
        text: str,
        buttons: QMessageBox.StandardButton = QMessageBox.StandardButton.Ok,
        default: QMessageBox.StandardButton = QMessageBox.StandardButton.NoButton,
    ) -> QMessageBox.StandardButton:
        return cls.ask(QMessageBox.Icon.Warning, parent, title, text, buttons, default)


class Switch(QAbstractButton):
    """A yes/no control. Space toggles it; the caller sets the accessible name.

    The colours come from the stylesheet (`qproperty-trackOn` and friends) and fall back to
    the palette, so no colour is written here.
    """

    TRACK = QSize(40, 22)

    def __init__(self, parent: QWidget | None = None) -> None:
        super().__init__(parent)
        self.setCheckable(True)
        self.setFocusPolicy(Qt.FocusPolicy.StrongFocus)
        self.setCursor(Qt.CursorShape.PointingHandCursor)
        self.setObjectName("switch")
        self.setFixedSize(self.TRACK + QSize(6, 6))
        self._track_on = QColor()
        self._track_off = QColor()
        self._knob = QColor()
        self._ring = QColor()

    def sizeHint(self) -> QSize:
        return self.TRACK + QSize(6, 6)

    def get_track_on(self) -> QColor:
        return self._track_on

    def set_track_on(self, colour: QColor) -> None:
        self._track_on = colour
        self.update()

    def get_track_off(self) -> QColor:
        return self._track_off

    def set_track_off(self, colour: QColor) -> None:
        self._track_off = colour
        self.update()

    def get_knob(self) -> QColor:
        return self._knob

    def set_knob(self, colour: QColor) -> None:
        self._knob = colour
        self.update()

    def get_ring(self) -> QColor:
        return self._ring

    def set_ring(self, colour: QColor) -> None:
        self._ring = colour
        self.update()

    trackOn = Property(QColor, get_track_on, set_track_on)  # noqa: N815
    trackOff = Property(QColor, get_track_off, set_track_off)  # noqa: N815
    knob = Property(QColor, get_knob, set_knob)
    ring = Property(QColor, get_ring, set_ring)

    def paintEvent(self, event: QPaintEvent) -> None:
        palette = self.palette()
        on = (
            self._track_on
            if self._track_on.isValid()
            else palette.color(QPalette.ColorRole.Highlight)
        )
        off = (
            self._track_off if self._track_off.isValid() else palette.color(QPalette.ColorRole.Mid)
        )
        knob = self._knob if self._knob.isValid() else palette.color(QPalette.ColorRole.Window)
        ring = self._ring if self._ring.isValid() else palette.color(QPalette.ColorRole.Highlight)
        painter = QPainter(self)
        painter.setRenderHint(QPainter.RenderHint.Antialiasing)
        painter.setPen(Qt.PenStyle.NoPen)
        if not self.isEnabled():
            painter.setOpacity(0.5)
        track = QRectF(3, 3, self.TRACK.width(), self.TRACK.height())
        painter.setBrush(on if self.isChecked() else off)
        radius = track.height() / 2
        painter.drawRoundedRect(track, radius, radius)
        diameter = track.height() - 6
        left = track.right() - diameter - 3 if self.isChecked() else track.left() + 3
        painter.setBrush(
            knob if self.isChecked() else palette.color(QPalette.ColorRole.PlaceholderText)
        )
        painter.drawEllipse(QRectF(left, track.top() + 3, diameter, diameter))
        if self.hasFocus():
            painter.setBrush(Qt.BrushStyle.NoBrush)
            painter.setPen(QPen(ring, 2))
            outline = track.adjusted(-2, -2, 2, 2)
            painter.drawRoundedRect(outline, outline.height() / 2, outline.height() / 2)


def paint_space_segments(
    painter: QPainter,
    rect: QRectF,
    in_use: int,
    kept: int,
    scale: int,
    accent: QColor,
) -> None:
    """Draw in-use (solid accent) and kept (accent stripes with 1px outline) segments."""
    total_bytes = in_use + kept
    if scale <= 0 or total_bytes <= 0:
        return
    width = rect.width()
    height = rect.height()
    if width <= 0 or height <= 0:
        return
    radius = 3.0
    total_w = width * min(1.0, total_bytes / scale)
    if total_w <= 0:
        return

    in_use_rect: QRectF | None = None
    kept_rect: QRectF | None = None

    if in_use > 0 and kept > 0:
        bar_w = max(0.0, total_w - 2.0)
        w_in_use = bar_w * (in_use / total_bytes)
        if bar_w >= 4.0:
            w_in_use = max(2.0, min(bar_w - 2.0, w_in_use))
        w_kept = bar_w - w_in_use
        in_use_rect = QRectF(rect.x(), rect.y(), w_in_use, height)
        kept_rect = QRectF(rect.x() + w_in_use + 2.0, rect.y(), w_kept, height)
    elif in_use > 0:
        in_use_rect = QRectF(rect.x(), rect.y(), total_w, height)
    elif kept > 0:
        kept_rect = QRectF(rect.x(), rect.y(), total_w, height)

    if in_use_rect is not None and in_use_rect.width() > 0:
        painter.setPen(Qt.PenStyle.NoPen)
        painter.setBrush(QBrush(accent))
        r = min(radius, in_use_rect.width() / 2, in_use_rect.height() / 2)
        painter.drawRoundedRect(in_use_rect, r, r)

    if kept_rect is not None and kept_rect.width() > 0:
        adjusted_rect = kept_rect.adjusted(0.5, 0.5, -0.5, -0.5)
        if adjusted_rect.width() > 0 and adjusted_rect.height() > 0:
            outline = QColor(accent)
            outline.setAlphaF(0.4)
            pen = QPen(outline, 1.0)
            pen.setJoinStyle(Qt.PenJoinStyle.RoundJoin)
            brush = QBrush(accent, Qt.BrushStyle.BDiagPattern)
            painter.setPen(pen)
            painter.setBrush(brush)
            r = min(radius, adjusted_rect.width() / 2, adjusted_rect.height() / 2)
            painter.drawRoundedRect(adjusted_rect, r, r)


class SpaceBar(QWidget):
    """A bar split into in-use and roll-back kept bytes, painted without a background track.

    The colours come from the stylesheet (`qproperty-accent`) and fall back to the
    palette highlight colour.
    """

    def __init__(
        self,
        in_use: int = 0,
        kept: int = 0,
        scale: int = 0,
        parent: QWidget | None = None,
    ) -> None:
        super().__init__(parent)
        self.setObjectName("spaceBar")
        self._in_use = max(0, in_use)
        self._kept = max(0, kept)
        self._scale = max(0, scale)
        self._accent = QColor()
        self.setSizePolicy(QSizePolicy.Policy.Expanding, QSizePolicy.Policy.Fixed)

    def sizeHint(self) -> QSize:
        return QSize(100, 8)

    def get_accent(self) -> QColor:
        return self._accent

    def set_accent(self, colour: QColor) -> None:
        self._accent = colour
        self.update()

    accent = Property(QColor, get_accent, set_accent)

    @property
    def in_use(self) -> int:
        return self._in_use

    @property
    def kept(self) -> int:
        return self._kept

    @property
    def scale(self) -> int:
        return self._scale

    def set_values(self, in_use: int, kept: int, scale: int) -> None:
        self._in_use = max(0, in_use)
        self._kept = max(0, kept)
        self._scale = max(0, scale)
        self.update()

    def paintEvent(self, event: QPaintEvent) -> None:
        accent = (
            self._accent
            if self._accent.isValid()
            else self.palette().color(QPalette.ColorRole.Highlight)
        )
        painter = QPainter(self)
        painter.setRenderHint(QPainter.RenderHint.Antialiasing)
        rect = QRectF(0, 0, float(self.width()), float(self.height()))
        paint_space_segments(painter, rect, self._in_use, self._kept, self._scale, accent)


class SpaceSwatch(QWidget):
    """A legend swatch showing one segment style (in-use solid or kept stripes)."""

    def __init__(self, kind: str = "in_use", parent: QWidget | None = None) -> None:
        super().__init__(parent)
        self.setObjectName("spaceSwatch")
        self.kind = kind
        self._accent = QColor()
        self.setFixedSize(12, 12)

    def sizeHint(self) -> QSize:
        return QSize(12, 12)

    def get_accent(self) -> QColor:
        return self._accent

    def set_accent(self, colour: QColor) -> None:
        self._accent = colour
        self.update()

    accent = Property(QColor, get_accent, set_accent)

    def paintEvent(self, event: QPaintEvent) -> None:
        accent = (
            self._accent
            if self._accent.isValid()
            else self.palette().color(QPalette.ColorRole.Highlight)
        )
        painter = QPainter(self)
        painter.setRenderHint(QPainter.RenderHint.Antialiasing)
        rect = QRectF(0, 0, float(self.width()), float(self.height()))
        in_use = 1 if self.kind == "in_use" else 0
        kept = 1 if self.kind == "kept" else 0
        paint_space_segments(painter, rect, in_use, kept, 1, accent)


class Segmented(QFrame):
    """Two to four exclusive choices side by side. Emits `currentIndexChanged` on user choice."""

    currentIndexChanged = Signal(int)  # noqa: N815

    def __init__(self, labels: tuple[str, ...], parent: QWidget | None = None) -> None:
        super().__init__(parent)
        self.setObjectName("segmented")
        layout = QHBoxLayout(self)
        layout.setContentsMargins(2, 2, 2, 2)
        layout.setSpacing(2)
        self.group = QButtonGroup(self)
        self.group.setExclusive(True)
        self.buttons: list[QPushButton] = []
        for index, label in enumerate(labels):
            button = QPushButton(label)
            button.setObjectName("segmentedButton")
            button.setCheckable(True)
            button.setAutoDefault(False)
            button.setCursor(Qt.CursorShape.PointingHandCursor)
            self.group.addButton(button, index)
            layout.addWidget(button)
            self.buttons.append(button)
        self.buttons[0].setChecked(True)
        self.group.idToggled.connect(self.toggled)

    def toggled(self, index: int, checked: bool) -> None:
        if checked:
            self.currentIndexChanged.emit(index)

    def currentIndex(self) -> int:  # noqa: N802
        return max(0, self.group.checkedId() if self.group.checkedId() != -1 else 0)

    def setCurrentIndex(self, index: int, *, notify: bool = False) -> None:  # noqa: N802
        """Choose a segment. Programmatic changes are silent unless `notify` is set."""
        was = self.blockSignals(not notify)
        try:
            self.buttons[index].setChecked(True)
        finally:
            self.blockSignals(was)
