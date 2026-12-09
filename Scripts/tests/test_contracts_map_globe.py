"""The rows of docs/mapping/B8-map-globe.md only about the map builder
(Scripts/build_map_data.py), each checked through the builder's own code (see
contracts.py). The rows the app's reader shares with the builder are in
Tests/SchnellbildTests/B8MapGlobeContracts.swift, which runs the builder for
their `writer` variant.

    python3 -I -m unittest discover -s Scripts/tests
"""
import gzip
import importlib.util
import os
import random
import struct
import sys
import tempfile
import unittest

TESTS = os.path.dirname(os.path.abspath(__file__))
SCRIPTS = os.path.dirname(TESTS)
sys.path.insert(0, TESTS)
sys.path.insert(0, SCRIPTS)
sys.dont_write_bytecode = True
import contracts  # noqa: E402

spec = importlib.util.spec_from_file_location("build_map_data", os.path.join(SCRIPTS, "build_map_data.py"))
b = importlib.util.module_from_spec(spec)
spec.loader.exec_module(b)


def expect(actual, expected, what=""):
    if actual != expected:
        raise AssertionError(f"{what}: the source says {expected!r}, the code gives {actual!r}")


def written(tiles, min_zoom=0, max_zoom=7):
    """The bytes write_pmtiles writes for these tiles."""
    fd, path = tempfile.mkstemp(suffix=".pmtiles")
    os.close(fd)
    try:
        b.write_pmtiles(path, tiles, {"name": "t"}, min_zoom, max_zoom)
        with open(path, "rb") as f:
            return f.read()
    finally:
        os.remove(path)


def check_bounds(_):
    # PMTiles §3.4: min / max position as longitude, latitude × 10^7 (little-endian i32),
    # then the center zoom and position (MAY be used)
    h = written([(0, b"x")])
    expect(struct.unpack("<4i", h[102:118]), (-1800000000, -850511287, 1800000000, 850511287), "bounds")
    expect((h[118], struct.unpack("<2i", h[119:127])), (0, (0, 0)), "center zoom and position")


def check_root_within_16_kib(_):
    # PMTiles §4: header and root directory within the first 16 384 bytes; beyond, leaf directories
    r = random.Random(4)
    tiles = sorted((i, bytes(r.getrandbits(8) for _ in range(r.randint(1, 40))))
                   for i in r.sample(range(1, 2000000), 20000))
    h = written(tiles, 0, 10)
    root_offset, root_length = struct.unpack("<2Q", h[8:24])
    leaf_length = struct.unpack("<Q", h[48:56])[0]
    expect(root_offset + root_length <= 16384, True, "header and root within 16 KiB")
    expect(leaf_length > 0, True, "the rest in leaf directories")
    small = written([(0, b"x")])
    expect(struct.unpack("<Q", small[48:56])[0], 0, "a small archive needs no leaves")


def check_os_byte(_):
    # RFC 1952: OS 0-13 and 255 (unknown). kept: the builder writes 0x13 (19) for bytes the
    # same on every Python; changing it changes the pinned map's bytes (for the next map build)
    expect(b.gzip_bytes(b"tile")[9], 0x13, "OS byte")
    expect(gzip.decompress(b.gzip_bytes(b"tile")), b"tile", "Python's gzip reads it")


def check_places(_):
    # Protomaps' places: kinds country, region, locality; attributes kind_detail, min_zoom,
    # population_rank, capital, wikidata
    def layer(features, keys, values):
        body = b.varint_bytes((15 << 3) | 0) + b.varint_bytes(2) + b.field_bytes(1, b"places")
        for f in features:
            body += b.field_bytes(2, f)
        for k in keys:
            body += b.field_bytes(3, k.encode())
        for v in values:
            body += b.field_bytes(4, v)
        return body + b.varint_bytes((5 << 3) | 0) + b.varint_bytes(4096)

    def point(tags):
        return (b.field_bytes(2, b"".join(b.varint_bytes(t) for t in tags))
                + b.varint_bytes((3 << 3) | 0) + b.varint_bytes(1) + b.field_bytes(4, bytes([9, 2, 2])))

    keys = ["name", "kind", "kind_detail", "min_zoom", "population_rank", "capital", "wikidata"]
    values = [b.string_value("A"), b.string_value("country"), b.string_value("region"), b.string_value("locality"),
              b.string_value("town"), b.varint_bytes(4 << 3) + b.varint_bytes(8), b.varint_bytes(4 << 3) + b.varint_bytes(9),
              b.string_value("yes"), b.string_value("Q1"), b.string_value("neighbourhood")]
    features = [point([0, 0, 1, k, 2, 4, 3, 5, 4, 6, 5, 7, 6, 8]) for k in (1, 2, 3, 9)]
    tile = b.field_bytes(3, layer(features, keys, values))

    class Reader:
        def read(self, offset, length):
            return tile

    saved = b._reader
    b._reader = Reader()
    try:
        rows = b.places_work([(0, 0, len(tile))])
    finally:
        b._reader = saved
    expect([r[2] for r in rows], ["country", "region", "locality"], "the kinds kept")
    expect(rows[0][3:8], ("town", 8, 9, "yes", "Q1"), "kind_detail, min_zoom, population_rank, capital, wikidata")


CONTRACTS = {
    "B8-04": (["writer"], check_bounds),
    "B8-11": (["writer"], check_root_within_16_kib),
    "B8-28": (["writer"], check_os_byte),
    "B8-46": (["writer"], check_places),
}


class MapGlobeContracts(unittest.TestCase):
    def test_every_row_holds(self):
        contracts.hold(self, CONTRACTS)


if __name__ == "__main__":
    unittest.main()
