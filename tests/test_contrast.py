"""Every text/background pair the theme produces keeps WCAG AA contrast (4.5:1)."""

import tempfile
import unittest
from unittest.mock import patch

from PySide6.QtWidgets import QApplication

from appglider.core.preferences import ACCENTS
from appglider.ui.theme import THEMES, accent_roles, blend, contrast, stylesheet

AA = 4.5
NON_TEXT = 3.0


class ThemeContrastTests(unittest.TestCase):
    def check(self, label: str, foreground: str, background: str, minimum: float = AA) -> None:
        ratio = contrast(foreground, background)
        self.assertGreaterEqual(ratio, minimum, f"{label}: {foreground} on {background}")

    def test_token_text_and_chips_pass(self) -> None:
        for theme, tokens in THEMES.items():
            for ground in ("bg", "surface", "surface2"):
                backdrop = tokens[ground]
                for name in ("text", "muted", "faint", "ok", "warn", "danger", "held", "pin"):
                    self.check(f"{theme} {name} on {ground}", tokens[name], backdrop)
                for name in ("muted", "ok", "warn", "danger", "held"):
                    self.check(
                        f"{theme} {name} chip on {ground}",
                        tokens[name],
                        blend(tokens[name], backdrop, 0.14),
                    )
            self.check(f"{theme} muted on raised", tokens["muted"], tokens["raised"])

    def test_accents_pass_in_every_theme(self) -> None:
        for theme, tokens in THEMES.items():
            dark = theme == "Dark"
            on_accent = tokens["bg"] if dark else "#ffffff"
            for name, pair in ACCENTS.items():
                accent = pair[0] if dark else pair[1]
                link, fill = accent_roles(tokens, accent, dark)
                label = f"{theme} {name}"
                for ground in ("bg", "surface", "surface2"):
                    backdrop = tokens[ground]
                    self.check(f"{label} link on {ground}", link, backdrop)
                    self.check(f"{label} chip on {ground}", link, blend(link, backdrop, 0.14))
                    self.check(f"{label} focus ring on {ground}", accent, backdrop, NON_TEXT)
                self.check(f"{label} primary button", on_accent, fill)

    def test_primary_and_danger_focus_rings_are_explicit_and_visible(self) -> None:
        QApplication.instance() or QApplication([])
        with tempfile.TemporaryDirectory() as cache:
            with patch("appglider.ui.theme.QStandardPaths.writableLocation", return_value=cache):
                for theme, tokens in THEMES.items():
                    dark = theme == "Dark"
                    danger_panel = blend(tokens["danger"], tokens["surface"], 0.06)
                    for name, pair in ACCENTS.items():
                        accent = pair[0] if dark else pair[1]
                        label = f"{theme} {name}"
                        for ground in ("bg", "surface", "surface2"):
                            self.check(
                                f"{label} primary focus ring on {ground}",
                                tokens["text"],
                                tokens[ground],
                                NON_TEXT,
                            )
                        self.check(
                            f"{label} danger focus ring on dangerPanel",
                            accent,
                            danger_panel,
                            NON_TEXT,
                        )
                        sheet = stylesheet(tokens, accent, dark)
                        self.assertIn(
                            f"QPushButton#primary:focus {{ border: 2px solid {tokens['text']}; }}",
                            sheet,
                        )
                        self.assertIn(
                            f"QPushButton#danger:focus {{ border: 2px solid {accent}; }}",
                            sheet,
                        )


if __name__ == "__main__":
    unittest.main()
