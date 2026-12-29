"""The keys the App Store texts name are keys the app has: each letter the
English texts name is a standard key in Shortcuts.swift, and every other
language names the same ones."""
import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
METADATA = ROOT / "AppStore/metadata"

# Words of one letter, by language
WORDS = {
    "en": "AI", "fr": "AY", "es": "AEOUY", "it": "AEIO", "pt": "AEO", "cs": "AIOSUVZ", "pl": "AIOUWZ",
    "da": "I", "no": "I", "sv": "I",
}
# What a letter of a word or a chord looks like beside it (F5, ⌘O)
JOINED = r"A-Za-z0-9\u00c0-\u024f\u0400-\u04ff⌘.+’'\-"


def letters(locale):
    text = "\n".join((METADATA / locale / name).read_text(encoding="utf-8")
                     for name in ("description.txt", "release_notes.txt"))
    return set(re.findall(rf"(?<![{JOINED}])([A-Z])(?![{JOINED.replace('.', '')}])", text))


class StoreTextKeys(unittest.TestCase):
    def test_english_names_keys_the_app_has(self):
        source = (ROOT / "Schnellbild/Shortcuts.swift").read_text(encoding="utf-8")
        keys = set(re.findall(r'"([a-z])"', " ".join(re.findall(r"standard: \[([^\]]*)\]", source))))
        named = letters("en-US") - set(WORDS["en"])
        self.assertIn("L", named)
        self.assertEqual(sorted(k for k in named if k.lower() not in keys), [])

    def test_every_language_names_the_same_keys(self):
        english = letters("en-US") - set(WORDS["en"]) - {"F"}
        for folder in sorted(METADATA.iterdir()):
            if not folder.is_dir():
                continue
            with self.subTest(folder.name):
                # ("F keys" is two words in many languages)
                named = letters(folder.name) - {"F"}
                self.assertEqual(sorted(english - named), [], "missing")
                self.assertEqual(sorted(named - english - set(WORDS.get(folder.name[:2], ""))), [], "not in the English text")


if __name__ == "__main__":
    unittest.main()
