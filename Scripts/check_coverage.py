#!/usr/bin/env python3
"""Holds the code coverage of each package to its minimum (a ratchet).

Reads the Swift and C coverage of the unit tests (`llvm-cov export
-summary-only`, written by `COVERAGE=1 Scripts/test.sh` to
build/coverage/swift.json) and the Python coverage of Scripts/tests
(`coverage json`, coverage.py run with `--branch`), sums them per package
and compares every measure with Scripts/coverage-minimums.json:

    statements  Swift and C: llvm-cov's regions; Python: statements
    branches    C and Python (Swift's coverage has none: null)
    functions   functions with at least one line run
    lines       lines run

The check fails when a measure falls below its minimum, when a package is
measured that has no minimums, or when one with minimums isn't measured
(its coverage file missing). `--raise` sets every minimum to today's value
less `SLACK` (one percent), rounded down to a whole percent, where that is
higher, never lower: run it on CI's coverage files (the artifacts `coverage`
and `scripts-coverage`) after adding tests and commit the file. The slack,
since code that depends on timing (a wait, a race the tests provoke) runs a
little more or less from one run to the next. Values are percentages rounded down to one decimal. A
package CI's coverage can't measure is listed under "unmeasured" with the
reason, and isn't held.

Packages: the top folder of a source file (Schnellbild, VLCFrames,
OfflineMap, FormatReader, ThumbnailExtension), the shims of the C modules
(Native/CArchives, Native/CRaw: our own .cpp files, not the vendored UnRAR
and LibRaw), and Scripts for the Python scripts. Files left out of a
package on purpose are listed in the minimums file under "excluded", each
with its reason.

`--kind swift` reads only the Swift and C file and holds only those packages
(ci.yml, where the unit tests run), `--kind python` only the Python file and
the Scripts package (scripts-tests.yml, which runs whenever a script or its
tests change; ci.yml doesn't start for the site's and data's scripts).

Usage: check_coverage.py [--kind swift|python] [--swift FILE] [--python FILE]
                         [--minimums FILE] [--raise]
"""

import argparse
import json
import math
import os
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
MEASURES = ("statements", "branches", "functions", "lines")
# How far below a run's value `--raise` sets the minimum: two CI runs of one
# commit measured VLCFrames' statements at 84.0 and 83.8 % (code that depends
# on timing runs a little more or less)
SLACK = 1.0


def floor1(value):
    """A percentage rounded down to one decimal (never above what was measured)."""
    return math.floor(value * 10 + 1e-9) / 10


def kind_of(package):
    """Which coverage file a package's numbers come from."""
    return "python" if package == "Scripts" else "swift"


def package_of(path):
    """The package a source file belongs to, or None for files not measured."""
    parts = path.split("/")
    if parts[0] == "Native" and len(parts) >= 3:
        return "/".join(parts[:2])
    if parts[0] == "Scripts" and len(parts) == 2 and path.endswith(".py"):
        return "Scripts"
    if len(parts) >= 2 and parts[0] in ("Schnellbild", "VLCFrames", "OfflineMap", "FormatReader",
                                         "ThumbnailExtension", "UpdateCheck"):
        return parts[0]
    return None


def relative(path):
    """A source's path in the repository: under this checkout, or, for a
    file measured in another checkout (CI's `/Users/runner/work/…`), the
    shortest end of its path that names a file of this one."""
    if not os.path.isabs(path):
        return path
    root = os.path.realpath(ROOT) + "/"
    real = os.path.realpath(path)
    if real.startswith(root):
        return real[len(root):]
    parts = path.strip("/").split("/")
    for start in range(len(parts)):
        candidate = "/".join(parts[start:])
        if os.path.exists(os.path.join(ROOT, candidate)):
            return candidate
    return path


def empty():
    return {measure: [0, 0] for measure in MEASURES}


def add(totals, measure, covered, count):
    totals[measure][0] += covered
    totals[measure][1] += count


def swift_totals(report, excluded):
    """Per package, [covered, count] of each measure from llvm-cov's summary."""
    packages = {}
    for data in report["data"]:
        for entry in data["files"]:
            path = relative(entry["filename"])
            package = package_of(path)
            if package is None or path in excluded:
                continue
            summary = entry["summary"]
            totals = packages.setdefault(package, empty())
            add(totals, "statements", summary["regions"]["covered"], summary["regions"]["count"])
            add(totals, "branches", summary["branches"]["covered"], summary["branches"]["count"])
            add(totals, "functions", summary["functions"]["covered"], summary["functions"]["count"])
            add(totals, "lines", summary["lines"]["covered"], summary["lines"]["count"])
    return packages


def python_totals(report, excluded):
    """Per package, [covered, count] of each measure from coverage.py's JSON."""
    packages = {}
    for path, entry in report["files"].items():
        path = relative(path)
        package = package_of(path)
        if package is None or path in excluded:
            continue
        summary = entry["summary"]
        totals = packages.setdefault(package, empty())
        add(totals, "statements", summary["covered_lines"], summary["num_statements"])
        add(totals, "branches", summary["covered_branches"], summary["num_branches"])
        add(totals, "lines", summary["covered_lines"], summary["num_statements"])
        functions = [f for name, f in entry.get("functions", {}).items() if name]
        add(totals, "functions", sum(1 for f in functions if f["summary"]["covered_lines"] > 0),
            len(functions))
    return packages


def percentages(totals):
    """Each measure as a percentage, None where there is nothing to count."""
    return {measure: (floor1(100.0 * covered / count) if count else None)
            for measure, (covered, count) in totals.items()}


def compare(measured, minimums):
    """The problems: measures below their minimum, packages without minimums or not measured."""
    problems = []
    for package in sorted(set(measured) | set(minimums)):
        if package not in minimums:
            problems.append(f"{package}: measured but has no minimums in coverage-minimums.json")
            continue
        if package not in measured:
            problems.append(f"{package}: has minimums but wasn't measured")
            continue
        for measure in MEASURES:
            least = minimums[package].get(measure)
            value = measured[package][measure]
            if least is None:
                continue
            if value is None:
                problems.append(f"{package}: {measure} has a minimum of {least} % but nothing to measure")
            elif value < least:
                problems.append(f"{package}: {measure} {value} % is below its minimum {least} %")
    return problems


def raised(measured, minimums):
    """The minimums set to today's values where those are higher."""
    result = {}
    for package in sorted(set(measured) | set(minimums)):
        old = minimums.get(package, {})
        new = {}
        for measure in MEASURES:
            value = measured.get(package, {}).get(measure)
            least = old.get(measure)
            if value is None:
                new[measure] = least
            else:
                held = float(math.floor(value - SLACK))
                new[measure] = held if least is None else max(least, held)
        result[package] = new
    return result


def table(measured, minimums):
    lines = [f"{'package':20} " + " ".join(f"{m:>18}" for m in MEASURES)]
    for package in sorted(measured):
        cells = []
        for measure in MEASURES:
            value = measured[package][measure]
            least = minimums.get(package, {}).get(measure)
            cell = "-" if value is None else f"{value:.1f}"
            if least is not None:
                cell += f" (min {least:.1f})"
            cells.append(f"{cell:>18}")
        lines.append(f"{package:20} " + " ".join(cells))
    return "\n".join(lines)


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("--kind", choices=("swift", "python"),
                        help="only this kind's file and packages (default: both)")
    parser.add_argument("--swift", default=os.path.join(ROOT, "build/coverage/swift.json"))
    parser.add_argument("--python", default=os.path.join(ROOT, "build/coverage/python.json"))
    parser.add_argument("--minimums", default=os.path.join(ROOT, "Scripts/coverage-minimums.json"))
    parser.add_argument("--raise", dest="raise_", action="store_true",
                        help="set the minimums to today's values where higher")
    args = parser.parse_args(argv)

    with open(args.minimums, encoding="utf-8") as handle:
        config = json.load(handle)
    minimums = config["packages"]
    excluded = config.get("excluded", {})
    unmeasured = config.get("unmeasured", {})
    for path, reason in list(excluded.items()) + list(unmeasured.items()):
        if not reason.strip():
            print(f"!! {path} is left out without a reason", file=sys.stderr)
            return 1
    for package, reason in unmeasured.items():
        print(f"(not held: {package}, {reason})")

    kinds = (args.kind,) if args.kind else ("swift", "python")
    minimums = {p: m for p, m in minimums.items() if kind_of(p) in kinds}
    measured = {}
    sources = {"swift": (args.swift, swift_totals), "python": (args.python, python_totals)}
    for name, reader in (sources[kind] for kind in kinds):
        if not os.path.exists(name):
            print(f"!! no coverage file {name}", file=sys.stderr)
            return 1
        with open(name, encoding="utf-8") as handle:
            for package, totals in reader(json.load(handle), excluded).items():
                if kind_of(package) in kinds and package not in unmeasured:
                    measured[package] = percentages(totals)

    print(table(measured, minimums))
    if args.raise_:
        config["packages"].update(raised(measured, minimums))
        config["packages"] = dict(sorted(config["packages"].items()))
        with open(args.minimums, "w", encoding="utf-8") as handle:
            json.dump(config, handle, indent=2, ensure_ascii=False)
            handle.write("\n")
        print(f"minimums written to {args.minimums}")
        return 0
    problems = compare(measured, minimums)
    for problem in problems:
        print(f"!! {problem}", file=sys.stderr)
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main())
