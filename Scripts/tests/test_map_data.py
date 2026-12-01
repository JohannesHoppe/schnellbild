"""Tests of the map builder's pieces that decide its bytes (Scripts/build_map_data.py).

    python3 -I -m unittest discover -s Scripts/tests -p 'test_map_data.py'
"""
import importlib.util
import os
import sys
import unittest

sys.dont_write_bytecode = True
SCRIPTS = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, SCRIPTS)
spec = importlib.util.spec_from_file_location("build_map_data", os.path.join(SCRIPTS, "build_map_data.py"))
b = importlib.util.module_from_spec(spec)
spec.loader.exec_module(b)


class GzipTests(unittest.TestCase):
    def test_the_header_is_the_same_on_every_python(self):
        # No time, deflate at level 9 (XFL 2), operating system 0x13 as in the published map
        self.assertEqual(b.gzip_bytes(b"tile")[:10], bytes.fromhex("1f8b0800000000000213"))
        self.assertEqual(b.gzip_bytes(b"")[:10], bytes.fromhex("1f8b0800000000000213"))

    def test_it_still_unpacks(self):
        import gzip
        data = bytes(range(256)) * 50
        self.assertEqual(gzip.decompress(b.gzip_bytes(data)), data)


class ExtentTests(unittest.TestCase):
    def test_borders_are_judged_with_the_extent_written_after_the_features(self):
        seen = []
        saved = (b.split_border, b._countries, list(b._added_borders))
        b.split_border = lambda parts, kind, tile, extent: (seen.append(extent), parts)[1]
        b._countries = object()
        b._added_borders.clear()
        try:
            line = b.encode_lines([[(0, 0), (100, 100)]])
            feature = (b.field_bytes(2, b.varint_bytes(0) + b.varint_bytes(0))
                       + b.varint_bytes((3 << 3) | 0) + b.varint_bytes(2)
                       + b.field_bytes(4, line))
            body = (b.varint_bytes((15 << 3) | 0) + b.varint_bytes(2)
                    + b.field_bytes(1, b"boundaries")
                    + b.field_bytes(2, feature)
                    + b.field_bytes(3, b"kind")
                    + b.field_bytes(4, b.string_value("country"))
                    + b.varint_bytes((5 << 3) | 0) + b.varint_bytes(8192))
            out = b.thin_layer("boundaries", body, (3, 1, 2))
        finally:
            b.split_border, b._countries = saved[0], saved[1]
            b._added_borders[:] = saved[2]
        self.assertEqual(seen, [8192])
        self.assertTrue(out.endswith(b.varint_bytes((5 << 3) | 0) + b.varint_bytes(8192)))


if __name__ == "__main__":
    unittest.main()
