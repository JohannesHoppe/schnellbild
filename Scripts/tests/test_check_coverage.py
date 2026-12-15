"""Tests of Scripts/check_coverage.py: packages, sums, the minimums' ratchet."""

import json
import os
import sys
import tempfile
import unittest

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
import check_coverage  # noqa: E402

ROOT = check_coverage.ROOT


def swift_file(path, regions, functions, lines, branches=(0, 0)):
    def part(covered, count):
        return {"covered": covered, "count": count}
    return {"filename": os.path.join(ROOT, path),
            "summary": {"regions": part(*regions), "functions": part(*functions),
                        "lines": part(*lines), "branches": part(*branches)}}


def python_file(lines, branches, functions):
    def summary(covered, count, br=(0, 0)):
        return {"covered_lines": covered, "num_statements": count,
                "covered_branches": br[0], "num_branches": br[1]}
    entry = {"summary": summary(*lines, br=branches), "functions": {}}
    for index, covered in enumerate(functions):
        entry["functions"][f"f{index}"] = {"summary": summary(covered, 1)}
    entry["functions"][""] = {"summary": summary(1, 1)}   # the module's own lines
    return entry


class PackageTests(unittest.TestCase):
    def test_each_source_belongs_to_its_package(self):
        self.assertEqual(check_coverage.package_of("Schnellbild/BrowserModel.swift"), "Schnellbild")
        self.assertEqual(check_coverage.package_of("OfflineMap/PMTiles.swift"), "OfflineMap")
        self.assertEqual(check_coverage.package_of("UpdateCheck/UpdateCheck.swift"), "UpdateCheck")
        self.assertEqual(check_coverage.package_of("Native/CRaw/raw_shim.cpp"), "Native/CRaw")
        self.assertEqual(check_coverage.package_of("Scripts/build_site.py"), "Scripts")

    def test_tests_and_vendored_sources_are_no_package(self):
        self.assertIsNone(check_coverage.package_of("Tests/SchnellbildTests/X.swift"))
        self.assertIsNone(check_coverage.package_of("Scripts/tests/test_x.py"))
        self.assertIsNone(check_coverage.package_of("Vendor/unrar/rar.cpp"))


class SumTests(unittest.TestCase):
    def test_swift_files_are_summed_per_package(self):
        report = {"data": [{"files": [
            swift_file("Schnellbild/A.swift", (3, 4), (1, 2), (5, 10)),
            swift_file("Schnellbild/B.swift", (1, 4), (1, 2), (5, 10)),
            swift_file("Native/CRaw/raw_shim.cpp", (1, 2), (1, 1), (1, 1), (1, 4)),
            swift_file("Tests/SchnellbildTests/T.swift", (0, 9), (0, 9), (0, 9)),
        ]}]}
        measured = {p: check_coverage.percentages(t)
                    for p, t in check_coverage.swift_totals(report, {}).items()}
        self.assertEqual(measured["Schnellbild"],
                         {"statements": 50.0, "branches": None, "functions": 50.0, "lines": 50.0})
        self.assertEqual(measured["Native/CRaw"]["branches"], 25.0)
        self.assertNotIn("Tests", measured)

    def test_an_excluded_file_counts_nowhere(self):
        report = {"data": [{"files": [
            swift_file("Schnellbild/A.swift", (3, 4), (1, 1), (1, 1)),
            swift_file("Schnellbild/Untestable.swift", (0, 100), (0, 9), (0, 100)),
        ]}]}
        totals = check_coverage.swift_totals(report, {"Schnellbild/Untestable.swift": "reason"})
        self.assertEqual(check_coverage.percentages(totals["Schnellbild"])["statements"], 75.0)

    def test_python_functions_count_when_one_line_ran(self):
        report = {"files": {"Scripts/x.py": python_file((3, 4), (1, 2), [1, 0, 0, 1])}}
        measured = check_coverage.percentages(check_coverage.python_totals(report, {})["Scripts"])
        self.assertEqual(measured, {"statements": 75.0, "branches": 50.0, "functions": 50.0,
                                    "lines": 75.0})

    def test_percentages_round_down(self):
        self.assertEqual(check_coverage.floor1(62.59), 62.5)
        self.assertEqual(check_coverage.floor1(100.0), 100.0)


class RatchetTests(unittest.TestCase):
    measured = {"Schnellbild": {"statements": 62.5, "branches": None, "functions": 60.0, "lines": 58.0}}

    def test_a_measure_below_its_minimum_fails(self):
        minimums = {"Schnellbild": {"statements": 62.6, "branches": None, "functions": 60.0,
                                    "lines": 58.0}}
        problems = check_coverage.compare(self.measured, minimums)
        self.assertEqual(problems, ["Schnellbild: statements 62.5 % is below its minimum 62.6 %"])

    def test_equal_or_above_passes(self):
        minimums = {"Schnellbild": {"statements": 62.5, "branches": None, "functions": 59.0,
                                    "lines": 58.0}}
        self.assertEqual(check_coverage.compare(self.measured, minimums), [])

    def test_a_package_without_minimums_or_not_measured_fails(self):
        self.assertEqual(check_coverage.compare(self.measured, {}),
                         ["Schnellbild: measured but has no minimums in coverage-minimums.json"])
        problems = check_coverage.compare({}, {"OfflineMap": {"lines": 1.0}})
        self.assertEqual(problems, ["OfflineMap: has minimums but wasn't measured"])

    def test_raise_holds_a_percent_below_rounded_down(self):
        new = check_coverage.raised({"Scripts": {"statements": 36.5, "branches": 35.2, "functions": 28.6, "lines": 36.5}}, {})
        self.assertEqual(new["Scripts"], {"statements": 35.0, "branches": 34.0, "functions": 27.0, "lines": 35.0})

    def test_raise_never_lowers(self):
        minimums = {"Schnellbild": {"statements": 70.0, "branches": None, "functions": 50.0,
                                    "lines": None}}
        new = check_coverage.raised(self.measured, minimums)["Schnellbild"]
        self.assertEqual(new, {"statements": 70.0, "branches": None, "functions": 59.0, "lines": 57.0})


class CommandTests(unittest.TestCase):
    def run_main(self, minimums, excluded=None):
        with tempfile.TemporaryDirectory() as folder:
            swift = os.path.join(folder, "swift.json")
            python = os.path.join(folder, "python.json")
            limits = os.path.join(folder, "minimums.json")
            with open(swift, "w") as handle:
                json.dump({"data": [{"files": [
                    swift_file("Schnellbild/A.swift", (1, 2), (1, 2), (1, 2))]}]}, handle)
            with open(python, "w") as handle:
                json.dump({"files": {}}, handle)
            with open(limits, "w") as handle:
                json.dump({"packages": minimums, "excluded": excluded or {}}, handle)
            return check_coverage.main(["--swift", swift, "--python", python, "--minimums", limits])

    def test_the_command_fails_below_and_passes_at_the_minimum(self):
        at = {"Schnellbild": {"statements": 50.0, "branches": None, "functions": 50.0, "lines": 50.0}}
        above = {"Schnellbild": {"statements": 50.1, "branches": None, "functions": 50.0, "lines": 50.0}}
        self.assertEqual(self.run_main(at), 0)
        self.assertEqual(self.run_main(above), 1)

    def test_one_kind_holds_only_its_own_packages(self):
        with tempfile.TemporaryDirectory() as folder:
            swift = os.path.join(folder, "swift.json")
            limits = os.path.join(folder, "minimums.json")
            with open(swift, "w") as handle:
                json.dump({"data": [{"files": [
                    swift_file("Schnellbild/A.swift", (1, 2), (1, 2), (1, 2))]}]}, handle)
            with open(limits, "w") as handle:
                json.dump({"packages": {
                    "Schnellbild": {"statements": 50.0, "branches": None, "functions": 50.0, "lines": 50.0},
                    "Scripts": {"statements": 99.0, "branches": 99.0, "functions": 99.0, "lines": 99.0},
                }}, handle)
            missing = os.path.join(folder, "none.json")
            self.assertEqual(check_coverage.main(["--kind", "swift", "--swift", swift, "--python", missing,
                                                  "--minimums", limits]), 0)
            self.assertEqual(check_coverage.main(["--kind", "python", "--swift", swift, "--python", missing,
                                                  "--minimums", limits]), 1)

    def test_an_exclusion_needs_a_reason(self):
        at = {"Schnellbild": {"statements": 50.0, "branches": None, "functions": 50.0, "lines": 50.0}}
        self.assertEqual(self.run_main(at, {"Schnellbild/B.swift": " "}), 1)


if __name__ == "__main__":
    unittest.main()
