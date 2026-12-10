"""Tests of the map builder's pieces that decide its bytes (Scripts/build_map_data.py).

    python3 -I -m unittest discover -s Scripts/tests -p 'test_map_data.py'
"""
import importlib.util
import math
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
        # No time, deflate at level 9 (XFL 2), operating system 255 "unknown" (RFC 1952 2.3.1)
        self.assertEqual(b.gzip_bytes(b"tile")[:10], bytes.fromhex("1f8b08000000000002ff"))
        self.assertEqual(b.gzip_bytes(b"")[:10], bytes.fromhex("1f8b08000000000002ff"))

    def test_it_still_unpacks(self):
        import gzip
        data = bytes(range(256)) * 50
        self.assertEqual(gzip.decompress(b.gzip_bytes(data)), data)


class ExtentTests(unittest.TestCase):
    def test_borders_are_judged_with_the_extent_written_after_the_features(self):
        seen = []
        saved = (b.split_border, b._countries, list(b._added_borders))
        b.split_border = lambda parts, tile, extent: (seen.append(extent), parts)[1]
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


def area_layer(name, features, extent=4096):
    """A layer of polygons over the whole tile, each with the attributes given as (key, value)."""
    keys, values, out = [], [], b""
    square = b.encode_lines([[(0, 0), (extent, 0), (extent, extent), (0, extent)]])
    for attrs in features:
        tags = []
        for key, value in attrs:
            if key not in keys:
                keys.append(key)
            if value not in values:
                values.append(value)
            tags += [keys.index(key), values.index(value)]
        feature = (b.field_bytes(2, b"".join(b.varint_bytes(t) for t in tags))
                   + b.varint_bytes((3 << 3) | 0) + b.varint_bytes(3) + b.field_bytes(4, square))
        out += b.field_bytes(2, feature)
    body = b.varint_bytes((15 << 3) | 0) + b.varint_bytes(2) + b.field_bytes(1, name.encode()) + out
    body += b"".join(b.field_bytes(3, k.encode()) for k in keys) + b"".join(b.field_bytes(4, v) for v in values)
    return body + b.varint_bytes((5 << 3) | 0) + b.varint_bytes(extent)


def layers_of(tile):
    """{layer name: [the features' attributes as {key: value}]} of a thinned tile."""
    out = {}
    for _, _, layer, _ in b.fields(tile):
        parts = list(b.fields(layer))
        name = next(bytes(v).decode() for f, _, v, _ in parts if f == 1)
        keys = [bytes(v).decode() for f, _, v, _ in parts if f == 3]
        values = [b.value_of(bytes(v)) for f, _, v, _ in parts if f == 4]
        features = []
        for f, _, v, _ in parts:
            if f == 2:
                tags = next((b.packed(x) for ff, _, x, _ in b.fields(v) if ff == 2), [])
                features.append({keys[tags[i]]: values[tags[i + 1]] for i in range(0, len(tags), 2)})
        out[name] = features
    return out


class GlacierTests(unittest.TestCase):
    def tile(self):
        glacier, sort_rank = ("kind", b.string_value("glacier")), ("sort_rank", b.varint_bytes((4 << 3) | 0) + b.varint_bytes(5))
        return (b.field_bytes(3, area_layer("landcover", [[glacier], [("kind", b.string_value("forest"))], [("kind", b.string_value("barren"))]]))
                + b.field_bytes(3, area_layer("landuse", [[glacier, sort_rank], [("kind", b.string_value("park")), sort_rank]])))

    def test_both_layers_keep_their_glaciers_and_nothing_else(self):
        self.assertEqual(layers_of(b.thin_tile(self.tile(), (0, 0, 0))),
                         {"landcover": [{"kind": "glacier"}], "landuse": [{"kind": "glacier"}]})

    def test_a_layer_without_glaciers_is_left_out(self):
        tile = b.field_bytes(3, area_layer("landcover", [[("kind", b.string_value("forest"))]]))
        self.assertEqual(b.thin_tile(tile, (1, 0, 0)), b"")

    def test_landcover_comes_after_water_and_before_landuse(self):
        self.assertEqual(b.LAYER_ORDER, ["earth", "water", "landcover", "landuse", "boundaries", "roads"])


def boundary_layer(kind, kind_detail, parts, extent=4096):
    """A boundaries layer of one line feature with these attributes."""
    keys, values, tags = [], [], []
    for i, (key, value) in enumerate([("kind", b.string_value(kind)),
                                      ("kind_detail", b.varint_bytes((4 << 3) | 0) + b.varint_bytes(kind_detail))]):
        keys.append(key)
        values.append(value)
        tags += [i, i]
    feature = (b.field_bytes(2, b"".join(b.varint_bytes(t) for t in tags))
               + b.varint_bytes((3 << 3) | 0) + b.varint_bytes(2)
               + b.field_bytes(4, b.encode_lines(parts)))
    body = b.varint_bytes((15 << 3) | 0) + b.varint_bytes(2) + b.field_bytes(1, b"boundaries") + b.field_bytes(2, feature)
    body += b"".join(b.field_bytes(3, k.encode()) for k in keys) + b"".join(b.field_bytes(4, v) for v in values)
    return body + b.varint_bytes((5 << 3) | 0) + b.varint_bytes(extent)


class Politics:
    """Stand-ins for Natural Earth's countries and the overrides' regions, set for one test."""

    class Area:
        def __init__(self, code_at):
            self.code_at = code_at

    def __init__(self, countries, regions, boxes):
        self.state = (countries, regions, boxes)

    def __enter__(self):
        self.saved = (b._countries, b._regions, b._region_boxes, list(b._added_borders))
        countries, regions, boxes = self.state
        b._countries, b._regions, b._region_boxes = self.Area(countries), self.Area(regions), boxes
        b._added_borders.clear()

    def __exit__(self, *exc):
        b._countries, b._regions, b._region_boxes = self.saved[:3]
        b._added_borders[:] = self.saved[3]


def tile_point(tile, lat, lon, extent=4096):
    """A point in a tile's coordinates (whole units, as the tiles store them)."""
    z, x0, y0 = tile
    n, l = 1 << z, math.radians(lat)
    x = (lon + 180) / 360 * n - x0
    y = (1 - math.log(math.tan(l) + 1 / math.cos(l)) / math.pi) / 2 * n - y0
    return round(x * extent), round(y * extent)


def tile_at(z, lat, lon):
    n, l = 1 << z, math.radians(lat)
    return z, int((lon + 180) / 360 * n), int((1 - math.log(math.tan(l) + 1 / math.cos(l)) / math.pi) / 2 * n)


class StateBorderTests(unittest.TestCase):
    def test_every_line_the_app_draws_as_a_state_border_is_judged(self):
        # MapRenderer draws kind "country" or kind_detail 2 as a country border, so a de facto line
        # of another kind (Northern Cyprus' around Kokkina is "unrecognized_country") is judged too
        self.assertTrue(b.draws_as_state_border("country", 4))
        self.assertTrue(b.draws_as_state_border("unrecognized_country", 2))
        self.assertTrue(b.draws_as_state_border("disputed", 2.0))
        self.assertFalse(b.draws_as_state_border("region", 4))
        self.assertFalse(b.draws_as_state_border("unrecognized_country", "2"))
        self.assertFalse(b.draws_as_state_border("unrecognized_country", True))
        seen = []
        saved = b.split_border
        b.split_border = lambda parts, tile, extent: (seen.append(tile), [])[1]
        try:
            with Politics(lambda lat, lon: "", lambda lat, lon: "", []):
                dropped = b.thin_layer("boundaries", boundary_layer("unrecognized_country", 2, [[(0, 0), (100, 100)]]), (5, 18, 12))
                region = b.thin_layer("boundaries", boundary_layer("region", 4, [[(0, 0), (100, 100)]]), (5, 18, 12))
        finally:
            b.split_border = saved
        self.assertEqual(seen, [(5, 18, 12)])
        self.assertIsNone(dropped)
        self.assertIsNotNone(region)

    def golan(self):
        # A region two tile units wide at zoom 0 (the Golan Heights: Syria, held by Israel) between
        # Israel to the west and the rest of Syria to the east
        west, east = 35.60, 35.78
        countries = lambda lat, lon: "IL" if lon < west else "SY"
        regions = lambda lat, lon: "SY" if west <= lon < east and 32.6 <= lat <= 33.4 else ""
        return Politics(countries, regions, [(west, 32.6, east, 33.4)]), west, east

    def line(self, tile, lon):
        return [[tile_point(tile, 33.3, lon), tile_point(tile, 32.7, lon)]]

    def test_the_golan_ceasefire_line_is_left_out_at_every_zoom(self):
        politics, west, east = self.golan()
        with politics:
            for z in range(0, 8):
                tile = tile_at(z, 33.0, 35.7)
                self.assertEqual(b.split_border(self.line(tile, east), tile, 4096), [], f"zoom {z}")
                # Syria's border with Israel west of the Golan stays
                border = self.line(tile, west)
                self.assertEqual(b.split_border(border, tile, 4096), border, f"zoom {z}")

    def test_a_border_of_the_region_with_another_country_stays(self):
        # At zoom 0 a line on the region's edge with a third country beyond it stays
        countries = lambda lat, lon: "JO" if lon >= 35.78 else "IL"
        regions = lambda lat, lon: "SY" if 35.60 <= lon < 35.78 and 32.6 <= lat <= 33.4 else ""
        with Politics(countries, regions, [(35.60, 32.6, 35.78, 33.4)]):
            tile = (0, 0, 0)
            line = self.line(tile, 35.78)
            self.assertEqual(b.split_border(line, tile, 4096), line)


class WaterNameTests(unittest.TestCase):
    def test_every_entry_names_every_language(self):
        for rule in b.WATER_NAMES:
            self.assertEqual(set(rule["names"]), set(b.LANGUAGES), sorted(rule["match"]))

    def test_lake_ontario_keeps_its_name_in_norwegian(self):
        attrs = [("name", b.string_value("Lake America")), ("name:en", b.string_value("Lake America")),
                 ("name:no", b.string_value("Lake America"))]
        names = {k: b.value_of(v) for k, v in b.water_override(attrs)}
        self.assertEqual(names["name:no"], "Ontariosjøen")
        self.assertEqual(names["name:en"], "Lake Ontario")
        self.assertEqual(names["name"], "Lake Ontario")
        self.assertFalse(any("America" in text for text in names.values()), names)


def place_row(lat, lon, name, z, wikidata=None, kind="locality", min_zoom=9):
    return (lat, lon, kind, "village", min_zoom, 1, None, wikidata, name, [None] * len(b.LANGUAGES), z)


class PlaceTests(unittest.TestCase):
    def test_copies_on_either_side_of_a_rounding_edge_are_one_place(self):
        rows = [place_row(50.00049, 8.00049, "Neudorf", 10), place_row(50.00051, 8.00051, "Neudorf", 10)]
        self.assertEqual(len(b.unique_places(rows, 11)), 1)

    def test_copies_on_either_side_of_a_degree_are_one_place(self):
        rows = [place_row(49.99995, 7.99995, "Neudorf", 10), place_row(50.00005, 8.00005, "Neudorf", 9)]
        kept = b.unique_places(rows, 11)
        self.assertEqual(len(kept), 1)
        self.assertEqual(kept[0][10], 9)   # the lowest zoom's copy

    def test_a_coarser_zoom_matches_within_its_tile_unit(self):
        # One unit at zoom 7 is 360 / (4096 * 128) degrees, about 0.0007
        rows = [place_row(50.0, 8.0, "Neudorf", 10), place_row(50.0006, 8.0006, "Neudorf", 7)]
        self.assertEqual(len(b.unique_places(rows, 11)), 1)
        rows = [place_row(50.0, 8.0, "Neudorf", 10), place_row(50.0006, 8.0006, "Neudorf", 10)]
        self.assertEqual(len(b.unique_places(rows, 11)), 1)
        rows = [place_row(50.0, 8.0, "Neudorf", 10), place_row(50.003, 8.0, "Neudorf", 10)]
        self.assertEqual(len(b.unique_places(rows, 11)), 2)

    def test_other_places_stay_apart(self):
        rows = [place_row(50.0, 8.0, "Neudorf", 10), place_row(50.0, 8.0, "Altdorf", 10),
                place_row(50.0, 8.0, "Neudorf", 10, kind="region"), place_row(50.0, 8.0, "Neudorf", 10, wikidata="Q1"),
                place_row(51.0, 9.0, "Elsewhere", 10, wikidata="Q1"), place_row(50.0, 8.0, "Too minor", 10, min_zoom=12)]
        kept = b.unique_places(rows, 11)
        self.assertEqual([r[8] for r in kept], ["Neudorf", "Altdorf", "Neudorf", "Neudorf"])
        self.assertEqual(kept[3][0], 50.0)   # Q1: the first of the copies from one zoom


class NearestCountryTests(unittest.TestCase):
    def run_quietly(self, places):
        import contextlib
        import io
        with contextlib.redirect_stderr(io.StringIO()):
            b.nearest_country(places)

    def test_far_north_a_closer_place_three_cells_away_wins(self):
        # At 76° N five degrees of longitude are about 1.2 degrees: closer than a place 1.5 degrees south
        places = [{"lat": 76.5, "lon": -70.0, "country": ""},
                  {"lat": 76.5, "lon": -65.0, "country": "GL"},
                  {"lat": 75.0, "lon": -70.0, "country": "CA"}]
        self.run_quietly(places)
        self.assertEqual(places[0]["country"], "GL")

    def test_across_the_antimeridian(self):
        places = [{"lat": 71.0, "lon": -179.6, "country": ""}, {"lat": 71.2, "lon": 179.5, "country": "RU"}]
        self.run_quietly(places)
        self.assertEqual(places[0]["country"], "RU")

    def test_nothing_within_two_degrees(self):
        places = [{"lat": 0.0, "lon": 0.0, "country": ""}, {"lat": 0.0, "lon": 2.1, "country": "XX"}]
        self.run_quietly(places)
        self.assertEqual(places[0]["country"], "")


if __name__ == "__main__":
    unittest.main()
