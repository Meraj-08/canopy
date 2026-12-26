"""The apps the Brain may ask to open are exactly the ones the Mac will open."""
import re
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "src"))
from canopy_brain.commands import parse_command
from canopy_brain.goal_check import APP_NAMES, normalize_app, requested_app
from canopy_brain.instant import APP_ALIASES

SWIFT = Path(__file__).resolve().parents[2] / "Sources/CanopyBrainClient/OpenGoalReview.swift"


class OpenAppTests(unittest.TestCase):
    def test_brain_and_mac_allow_the_same_apps(self):
        table = SWIFT.read_text(encoding="utf8").split("static let applications = [", 1)[1].split("\n    ]", 1)[0]
        native = dict(re.findall(r'"([^"]+)": "([^"]+)"', table))
        self.assertEqual(native, {name.casefold(): bundle for bundle, name in APP_NAMES.items()})

    def test_browsers_open_by_their_full_name(self):
        for name, bundle in (("Brave Browser", "com.brave.Browser"), ("Microsoft Edge", "com.microsoft.edgemac"),
                             ("Firefox", "org.mozilla.firefox")):
            self.assertEqual(normalize_app(parse_command(f'open "{name}"')), bundle)
            self.assertEqual(requested_app(f"open {name}"), name)
            self.assertEqual(APP_ALIASES[name.casefold()], name)

    def test_ordinary_words_are_not_app_names(self):
        # "brave" and "edge" are everyday words, so only the full names count.
        self.assertFalse({"brave", "edge"} & set(APP_ALIASES))
        for name in ("Brave", "Edge", "Brave Browser Nightly", "/Applications/Firefox.app"):
            self.assertIsNone(normalize_app(parse_command(f'open "{name}"')))
