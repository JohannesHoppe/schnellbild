"""Tests of the comparison of two builds (Scripts/compare_apps.py) with small
app bundles made here. Off macOS a file that looks like a binary and a codesign
that does nothing stand in for the real ones.

    python3 -I -m unittest discover -s Scripts/tests -p 'test_compare_apps.py'
"""
import contextlib
import importlib.util
import io
import os
import plistlib
import shutil
import subprocess
import sys
import tempfile
import unittest
import unittest.mock
from pathlib import Path

MACOS = sys.platform == "darwin"
SCRIPT = Path(__file__).resolve().parent.parent / "compare_apps.py"
sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location("compare_apps", SCRIPT)
compare_apps = importlib.util.module_from_spec(spec)
spec.loader.exec_module(compare_apps)


class CompareApps(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.folder = Path(temp.name)
        self.path = os.environ["PATH"]
        if not MACOS:
            (self.folder / "codesign").write_text("#!/bin/sh\n")
            (self.folder / "codesign").chmod(0o755)
            self.path = f"{self.folder}:{self.path}"
        self.one = self.app("one", "24A1")
        self.other = self.app("other", "25B2")

    def app(self, name, machine):
        app = self.folder / name / "Test.app"
        (app / "Contents/MacOS").mkdir(parents=True)
        (app / "Contents/Resources").mkdir()
        # A program of the system's, for this Mac's processor alone
        binary = app / "Contents/MacOS/Test"
        if MACOS:
            subprocess.run(["lipo", "/usr/bin/true", "-thin", "arm64e", "-output", binary], check=True)
        else:
            binary.write_bytes(b"\xcf\xfa\xed\xfe" + bytes(28) + b"\x1b\0\0\0\x18\0\0\0" + bytes(16))
        binary.chmod(0o755)
        (app / "Contents/Resources/text").write_text("text")
        (app / "Contents/Resources/link").symlink_to("text")
        with open(app / "Contents/Info.plist", "wb") as f:
            plistlib.dump({"CFBundleExecutable": "Test", "CFBundleIdentifier": "test", "BuildMachineOSBuild": machine}, f)
        if MACOS:
            self.sign(app)
        return app

    def sign(self, app, *options):
        subprocess.run(["codesign", "--force", "--sign", "-", *options, app], check=True, capture_output=True)

    def compare(self):
        out = io.StringIO()
        with unittest.mock.patch.dict(os.environ, PATH=self.path), contextlib.redirect_stdout(out):
            status = compare_apps.main([str(self.one), str(self.other)])
        self.log = out.getvalue()
        return status

    def test_builds_of_two_machines_are_the_same(self):
        self.assertEqual(self.compare(), 0, self.log)
        self.assertIn("Same: all 4 files", self.log)

    @unittest.skipUnless(MACOS, "codesign is macOS's")
    def test_a_release_signature_makes_no_difference(self):
        # As large as a certificate's, or larger: many entitlements
        entitlements = self.folder / "entitlements.plist"
        with open(entitlements, "wb") as f:
            plistlib.dump({f"test.entitlement.{n}": "x" * 100 for n in range(400)}, f)
        self.sign(self.other, "--options", "runtime", "--entitlements", entitlements)
        (self.other / "Contents/embedded.provisionprofile").write_text("profile")
        self.assertEqual(self.compare(), 0, self.log)

    def test_every_other_difference_is_named(self):
        binary = self.other / "Contents/MacOS/Test"
        cases = {
            "different: Contents/Resources/text": lambda: (self.other / "Contents/Resources/text").write_text("other"),
            "only in the second: Contents/Resources/new": lambda: (self.other / "Contents/Resources/new").write_text(""),
            "only in the first: Contents/Resources/link": lambda: (self.other / "Contents/Resources/link").unlink(),
            "different: Contents/MacOS/Test": lambda: self.change(binary),
            "different: Contents/Info.plist": lambda: self.set_version(self.other / "Contents/Info.plist"),
        }
        for line, change in cases.items():
            shutil.rmtree(self.other.parent)
            self.app("other", "25B2")
            change()
            self.assertEqual(self.compare(), 1, line)
            self.assertIn(line + "\n", self.log)
            self.assertIn("1 of ", self.log)
        (self.one / "Contents/Resources/text").chmod(0o755)
        self.assertEqual(self.compare(), 1, "an executable bit")

    @staticmethod
    def change(binary):
        """One byte of the binary's UUID (load command 0x1b)."""
        data = bytearray(binary.read_bytes())
        at = 32
        while int.from_bytes(data[at:at + 4], "little") != 0x1B:
            at += int.from_bytes(data[at + 4:at + 8], "little")
        data[at + 8] ^= 1
        binary.write_bytes(data)

    @staticmethod
    def set_version(path):
        plist = plistlib.loads(path.read_bytes())
        plist["CFBundleVersion"] = "2"
        path.write_bytes(plistlib.dumps(plist))


if __name__ == "__main__":
    unittest.main()
