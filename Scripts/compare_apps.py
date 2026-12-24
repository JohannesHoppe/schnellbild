#!/usr/bin/env python3
"""Compares two builds of Schnellbild.app file by file, for example the
downloaded app with one built from the same commit (Scripts/reproducible_build.sh).

    python3 -I Scripts/compare_apps.py <one.app> <other.app>

Left out is only what no one else can make or what names the build machine:
the signatures (the _CodeSignature folders, the signature inside each binary),
the provisioning profiles and the build machine's macOS version in the
Info.plists. Everything else, the names and the executable bits included, must
be the same. Ends 0 when it is, 1 when anything differs (each file is named).
"""
import hashlib
import os
import plistlib
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

MACH_O = (b"\xcf\xfa\xed\xfe", b"\xca\xfe\xba\xbe")
MACHINE_KEYS = ("BuildMachineOSBuild",)


def unsigned(path, work):
    """The binary's bytes with the same ad hoc signature on both sides: what
    is left of a removed signature (its room in the file) is then the same."""
    copy = Path(work) / "binary"
    shutil.copyfile(path, copy)
    copy.chmod(0o755)
    for step in (["--remove-signature"], ["--force", "--sign", "-", "--identifier", "compared"]):
        subprocess.run(["codesign", *step, str(copy)], check=True, capture_output=True)
    data = copy.read_bytes()
    copy.unlink()
    return data


def contents(app, work):
    """Each file of the bundle: its path → what must be the same."""
    found = {}
    for folder, folders, files in os.walk(app):
        folders[:] = [f for f in folders if f != "_CodeSignature"]
        for name in files + [f for f in folders if (Path(folder) / f).is_symlink()]:
            path = Path(folder) / name
            inside = str(path.relative_to(app))
            if name == "embedded.provisionprofile":
                continue
            if path.is_symlink():
                found[inside] = "-> " + os.readlink(path)
                continue
            data = path.read_bytes()
            if data[:4] in MACH_O:
                data = unsigned(path, work)
            elif name == "Info.plist":
                plist = plistlib.loads(data)
                for key in MACHINE_KEYS:
                    plist.pop(key, None)
                data = plistlib.dumps(plist, sort_keys=True)
            executable = "x " if path.stat().st_mode & 0o111 else ""
            found[inside] = executable + hashlib.sha256(data).hexdigest()
    return found


def main(arguments):
    if len(arguments) != 2 or not all(Path(a, "Contents").is_dir() for a in arguments):
        sys.exit("usage: compare_apps.py <one.app> <other.app>")
    with tempfile.TemporaryDirectory() as work:
        one, other = (contents(Path(a), work) for a in arguments)
    different = sorted(p for p in one.keys() | other.keys() if one.get(p) != other.get(p))
    for path in different:
        what = "only in the second" if path not in one else "only in the first" if path not in other else "different"
        print(f"{what}: {path}")
    if different:
        print(f"{len(different)} of {len(one.keys() | other.keys())} files differ")
        return 1
    print(f"Same: all {len(one)} files")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
