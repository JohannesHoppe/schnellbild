"""Tests of the website build's text checks (Scripts/site_formats.py,
Scripts/site_alternatives.py) and of the screenshots' originals
(Scripts/make_site_images.py), on made-up texts and folders.

    python3 -I -m unittest discover -s Scripts/tests
"""
import hashlib
import importlib.util
import json
import re
import shutil
import subprocess
import sys
import tempfile
import types
import unittest
import zipfile
from pathlib import Path
from unittest import mock

SCRIPTS = Path(__file__).resolve().parent.parent


def load(name):
    spec = importlib.util.spec_from_file_location(name, SCRIPTS / f"{name}.py")
    module = importlib.util.module_from_spec(spec)
    sys.modules[name] = module
    spec.loader.exec_module(module)
    return module


# In the order they import each other
images = load("make_site_images")
site_formats = load("site_formats")
site_alternatives = load("site_alternatives")


class Unwanted(unittest.TestCase):
    def found(self, code, text):
        return bool(re.search(site_formats.unwanted(code), text))

    def test_korean_keeps_its_dot_in_a_list_only(self):
        self.assertFalse(self.found("ko", "이미지·동영상, ZIP·RAR"))
        self.assertTrue(self.found("ko", "형식 · Schnellbild"))
        self.assertTrue(self.found("ko", "형식 ·Schnellbild"))
        self.assertTrue(self.found("ko", "형식 — Schnellbild"))

    def test_every_dash_and_dot_look_alike_is_found(self):
        for character in "‒–—―⸺⸻﹘·‧∙⋅":
            self.assertTrue(self.found("en", f"Formats {character} Schnellbild"), hex(ord(character)))
        self.assertFalse(self.found("en", "Formats | Schnellbild, photo-video"))


class Markup(unittest.TestCase):
    def test_the_texts_markup_passes(self):
        text = ('<p>Press <kbd>Space</kbd>, see <a href="https://github.com/x">GitHub</a>, '
                '<a href="{formats}#video">videos</a>, <a href="{alt:iina}">IINA</a> and <strong>a</strong></p>'
                '<ul><li>one</li></ul> < und > 1 < 2')
        self.assertEqual(site_formats.markup_problems(text), [])

    def test_scripts_handlers_and_script_links_fail(self):
        self.assertTrue(site_formats.markup_problems("<script>alert(1)</script>"))
        self.assertTrue(site_formats.markup_problems('<img src="x" onerror="alert(1)">'))
        self.assertTrue(site_formats.markup_problems('<a href="javascript:alert(1)">x</a>'))
        self.assertTrue(site_formats.markup_problems('<a href="x" onclick="alert(1)">x</a>'))
        self.assertTrue(site_formats.markup_problems("<a href=javascript:alert(1)>x</a>"))
        self.assertTrue(site_formats.markup_problems("<!-- x --><iframe src=x>"))

    def test_a_link_to_another_host_without_a_scheme_fails(self):
        self.assertTrue(site_formats.markup_problems('<a href="//example.org/">x</a>'))
        self.assertTrue(site_formats.markup_problems('<a href="/\\example.org/">x</a>'))
        for gap in "\t\n\r":
            self.assertTrue(site_formats.markup_problems(f'<a href="/{gap}/example.org/">x</a>'))
        self.assertEqual(site_formats.markup_problems('<a href="/de/formate/">x</a>'), [])

    def test_a_link_is_read_as_a_browser_reads_it(self):
        for href in ("/&#47;example.org/", "/&#x2F;example.org/", "/&sol;example.org/", "/&bsol;example.org/",
                     "/&Tab;/example.org/", "/&#10;/example.org/"):
            self.assertTrue(site_formats.markup_problems(f'<a href="{href}">x</a>'), href)
        self.assertEqual(site_formats.markup_problems('<a href="https://example.org/?a=1&amp;b=2">x</a>'), [])


class Build(unittest.TestCase):
    """build_site.py on a copy of the texts, docs/ empty."""

    def test_no_page_is_written_from_markup_or_a_slug_it_refuses(self):
        for key, value in (("seoTitle", "<script>alert(1)</script>"), ("privacySlug", "../../elsewhere")):
            with tempfile.TemporaryDirectory() as temp:
                root = Path(temp).resolve()
                shutil.copytree(SCRIPTS, root / "Scripts", ignore=shutil.ignore_patterns("tests", "__pycache__"))
                shutil.copytree(SCRIPTS.parent / "site", root / "site")
                for name in ("Resources", "AppStore", "Schnellbild", "README.md"):
                    (root / name).symlink_to(SCRIPTS.parent / name)
                (root / "docs").mkdir()
                german = root / "site" / "i18n" / "de.json"
                texts = json.loads(german.read_text(encoding="utf-8"))
                self.assertIn(key, texts)
                texts[key] = value
                german.write_text(json.dumps(texts, ensure_ascii=False), encoding="utf-8")
                result = subprocess.run([sys.executable, str(root / "Scripts" / "build_site.py")], capture_output=True, text=True)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(f"problem: de: {key}", result.stderr)
                self.assertEqual(list((root / "docs").rglob("*")), [])


class FormatLinks(unittest.TestCase):
    def links(self, text):
        fake = types.SimpleNamespace(by_id={"panasonic-raw": {"id": "panasonic-raw"}, "gif": {"id": "gif"}},
                                     ctx={"problems": []}, path=lambda code: "/formats/",
                                     label=lambda code, f: f["id"].upper())
        return site_formats.Formats.links(fake, "en", text), fake.ctx["problems"]

    def test_an_id_with_a_hyphen_is_linked(self):
        text, problems = self.links("RAW files such as {fmt:panasonic-raw} and {fmt:gif}")
        self.assertEqual(text, 'RAW files such as <a href="/formats/#panasonic-raw">PANASONIC-RAW</a> '
                               'and <a href="/formats/#gif">GIF</a>')
        self.assertEqual(problems, [])

    def test_a_reference_that_isnt_an_id_is_a_problem(self):
        _, problems = self.links("{fmt:nothing} and {fmt:not an id}")
        self.assertEqual(len(problems), 2, problems)


class MergeTranslation(unittest.TestCase):
    def test_a_key_missing_in_a_lists_entry_falls_back_and_is_missing(self):
        english = {"features": [{"title": "Grid", "text": "Fast"}, {"title": "Atlas", "text": "Map"}]}
        own = {"features": [{"title": "Raster", "text": "Schnell"}, {"title": "Atlas"}]}
        missing, problems = [], []
        merged = site_alternatives.merge_translation(own, english, missing, problems, "de: ")
        self.assertEqual(merged["features"][1], {"title": "Atlas", "text": "Map"})
        self.assertEqual(missing, ["de: features.1.text"])
        self.assertEqual(problems, [])

    def test_a_list_of_another_length_is_a_problem(self):
        missing, problems = [], []
        site_alternatives.merge_translation({"a": [1]}, {"a": [1, 2]}, missing, problems, "")
        self.assertEqual(problems, ["a has 1 entries, English 2"])


class Originals(unittest.TestCase):
    """make_site_images.py: shots keeps every pinned language's variants, publish
    keeps the languages it doesn't publish."""

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        root = Path(self.temp.name)
        self.env = root / "screenshots.env"
        self.originals = root / "screenshots"
        patches = [mock.patch.object(images, "ORIGINALS_ENV", self.env),
                   mock.patch.object(images, "ORIGINALS", self.originals)]
        for p in patches:
            p.start()
            self.addCleanup(p.stop)
        self.addCleanup(self.temp.cleanup)

    def pin(self, tag, names):
        self.env.write_text("# The screenshots' originals\n# …\n" + f"RELEASE_TAG={tag}\n"
                            + "".join(f"{n} {h}\n" for n, h in names.items()))

    def test_shots_stops_when_a_pinned_language_is_missing(self):
        self.pin("screenshots-20260101", {"screenshots-en.zip": "a" * 64, "screenshots-de.zip": "b" * 64})
        (self.originals / "en").mkdir(parents=True)
        (self.originals / "en" / "grid-light.png").write_bytes(b"png")
        self.assertEqual(images.missing_originals(), ["de"])
        with self.assertRaises(SystemExit):
            images.originals()

    def test_publishing_one_language_keeps_the_others(self):
        # German pinned in an older pre-release; English published now
        german = Path(self.temp.name) / "old" / "screenshots-de.zip"
        german.parent.mkdir()
        with zipfile.ZipFile(german, "w") as z:
            z.writestr("grid-light-de.png", b"de")
        german_hash = hashlib.sha256(german.read_bytes()).hexdigest()
        self.pin("screenshots-20260101", {"screenshots-de.zip": german_hash})
        folder = Path(self.temp.name) / "screenshots-en"
        folder.mkdir()
        (folder / "grid-light.png").write_bytes(b"en")
        uploaded = []

        def run(args, **kwargs):
            if args[:3] == ["gh", "release", "download"]:
                out = Path(args[args.index("-D") + 1]) / args[args.index("-p") + 1]
                out.write_bytes(german.read_bytes())
            elif args[:3] == ["gh", "release", "upload"]:
                uploaded.extend(Path(a).name for a in args[4:] if a.endswith(".zip"))
            return types.SimpleNamespace(returncode=1 if args[:3] == ["gh", "release", "view"] else 0)
        with mock.patch.object(images.subprocess, "run", run), mock.patch("builtins.print"):
            images.publish([str(folder)])
        tag, lines = images.pinned()
        self.assertNotEqual(tag, "screenshots-20260101")
        self.assertEqual(sorted(lines), ["screenshots-de.zip", "screenshots-en.zip"])
        self.assertEqual(lines["screenshots-de.zip"], german_hash)
        self.assertEqual(sorted(uploaded), ["screenshots-de.zip", "screenshots-en.zip"])


if __name__ == "__main__":
    unittest.main()
