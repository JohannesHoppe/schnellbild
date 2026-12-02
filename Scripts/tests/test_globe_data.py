"""Tests of the globe builder's input handling (Scripts/build_globe_data.py).

    python3 -I -m unittest discover -s Scripts/tests -p 'test_globe_data.py'
"""
import importlib.util
import os
import sys
import tempfile
import unittest

sys.dont_write_bytecode = True
SCRIPTS = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, SCRIPTS)
spec = importlib.util.spec_from_file_location("build_globe_data", os.path.join(SCRIPTS, "build_globe_data.py"))
g = importlib.util.module_from_spec(spec)
spec.loader.exec_module(g)


def picture(width, height):
    return [[(x * 7 + y * 13) % 256 for x in range(width)] for y in range(height)]


class JpegLumaTests(unittest.TestCase):
    def decode(self, data):
        with tempfile.TemporaryDirectory() as folder:
            path = os.path.join(folder, "p.jpg")
            with open(path, "wb") as f:
                f.write(data)
            return g.jpeg_luma(path)

    def test_a_grey_scan_with_larger_sampling_factors_is_in_raster_order(self):
        # One component alone in its scan: its blocks lie in raster order whatever the
        # sampling factors say (T.81 A.2.2), so 2 × 2 decodes as 1 × 1 does
        grey = g.jpeg(40, 24, [picture(40, 24)], 90)
        sof = grey.index(b"\xff\xc0")
        sampling = sof + 2 + 2 + 1 + 2 + 2 + 1 + 1   # marker, length, precision, height, width, count, id
        self.assertEqual(grey[sampling], 0x11)
        sampled = grey[:sampling] + bytes([0x22]) + grey[sampling + 1:]
        self.assertEqual(self.decode(sampled), self.decode(grey))

    def test_a_colour_picture_keeps_its_interleaved_luma(self):
        rows = picture(40, 24)
        flat = [[128] * 40 for _ in range(24)]
        half = [[128] * 20 for _ in range(12)]
        full = self.decode(g.jpeg(40, 24, [rows, flat, flat], 90))
        subsampled = self.decode(g.jpeg(40, 24, [rows, half, half], 90, subsampled=True))
        self.assertEqual(full[:2], (40, 24))
        self.assertEqual(full, subsampled)


class ObtainTests(unittest.TestCase):
    def test_without_a_pin_a_cached_file_is_fetched_again(self):
        calls = []

        def download(url, path, sha=None, pins=None, user_agent=None, timeout=120):
            calls.append(url)
            with open(path, "wb") as f:
                f.write(b"new")
            return True

        saved = (g.CACHE, g.download)
        with tempfile.TemporaryDirectory() as folder:
            g.CACHE, g.download = folder, download
            try:
                for name in ("band.dods", "band.dods.part"):
                    with open(os.path.join(folder, name), "wb") as f:
                        f.write(b"old")
                path = g.obtain({"SOURCE_RELEASE_TAG": "t"}, "band.dods", "", "https://example.invalid/band")
                with open(path, "rb") as f:
                    self.assertEqual(f.read(), b"new")
                self.assertFalse(os.path.exists(path + ".part"))
                self.assertEqual(calls, ["https://example.invalid/band"])
            finally:
                g.CACHE, g.download = saved


if __name__ == "__main__":
    unittest.main()
