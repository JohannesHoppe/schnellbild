#!/usr/bin/env python3
"""Checks the third-party libraries VLC's contrib build linked into VLCKit
and VLC's own libraries, and writes the third-party licence texts.

    vlckit_contrib.py <VLC tree> <VLCKit binary> <licences file> [--report <file>]
                      --versions <VLCKit tag> <VLC version>

VideoLAN's build links every static library in the contrib prefix
(contrib/*-apple-darwin*/lib/*.a) into VLCKit. For each of them:

- It must be one of LIBRARIES, whose licences were read from their sources;
  a library not in that list fails the build until someone has read its
  licence and added it.
- Each object file of it the binary holds (one of its symbols is defined in
  the binary) is traced to its source file in the library's unpacked source
  (by name, and among sources of the same name by the symbols it defines),
  and that file's licence header is read: a file under the GPL (and not under
  another licence as well) fails the build, as does an object whose source
  isn't found.
- Its licence files (those at the top of its source, and EXTRA_LICENCE_FILES)
  go into the licences file, one section per library; a library without any
  fails the build.

VLC's own libraries (libvlc, libvlccore, libcompat and the plugin archives
left after the modules to delete; vlc_archives): a module states one licence
for all its files (VLC_MODULE_LICENSE, which vlckit_licenses.py reads), but a
file it compiles in can be under another (VLC 3.0.24's deinterlace module
includes Yadif's GPL-2+ headers; Scripts/vlc-patches/0009 leaves them out). So each object of a linked one is traced through the
dependency file the compiler wrote for it in VLC's build folder (.deps/*.Plo)
to every file of VLC's tree it was made from, headers included, and a file
whose header states the GPL alone fails the build, as does an object whose
dependency file isn't there (check_vlc).

Exits with 1 on any of these, after printing all of them (and writing them to
the report file). Run by Scripts/build_vlckit_lgpl.sh once VLCKit is built.
"""
import collections
import glob
import os
import re
import subprocess
import sys

# Every static library VLC's contrib build may link into VLCKit, by the
# contrib package (contrib/src/<package>/rules.mak) that builds it, with the
# licence its source states (read from the source of the archived contrib
# downloads; files under other licences inside them are checked one by one
# when built).
LIBRARIES = {
    "libavcodec.a": "ffmpeg", "libavformat.a": "ffmpeg", "libavutil.a": "ffmpeg", "libswscale.a": "ffmpeg",  # LGPL-2.1+
    "libBasicUsageEnvironment.a": "live555", "libUsageEnvironment.a": "live555",  # LGPL-2.1+
    "libgroupsock.a": "live555", "libliveMedia.a": "live555",
    "libFLAC.a": "flac",                 # libFLAC: BSD-3-Clause (Xiph); the GPL tools aren't built into it
    "libaom.a": "aom",                   # BSD-2-Clause, AOM patent licence
    "libarchive.a": "libarchive",        # BSD-2-Clause
    "libass.a": "ass",                   # ISC
    "libdav1d.a": "dav1d",               # BSD-2-Clause
    "libdsm.a": "libdsm",                # LGPL-2.1+
    "libdvbpsi.a": "dvbpsi",             # LGPL-2.1+
    "libebml.a": "ebml",                 # LGPL-2.1+
    "libebur128.a": "libebur128",        # MIT
    "libfreetype.a": "freetype2",        # FreeType License (or GPL-2+, at the user's choice; FTL taken)
    "libfribidi.a": "fribidi",           # LGPL-2.1+
    "libgcrypt.a": "gcrypt",             # LGPL-2.1+ (and the BSD / MIT parts its LICENSES lists)
    "libgpg-error.a": "gpg-error",       # LGPL-2.1+
    "libgsm.a": "gsm",                   # its own permissive licence (COPYRIGHT)
    "libharfbuzz.a": "harfbuzz", "libharfbuzz-gpu.a": "harfbuzz", "libharfbuzz-raster.a": "harfbuzz",  # MIT ("Old MIT")
    "libharfbuzz-subset.a": "harfbuzz", "libharfbuzz-vector.a": "harfbuzz",
    "libixml.a": "upnp", "libupnp.a": "upnp",  # BSD-3-Clause
    "libmatroska.a": "matroska",         # LGPL-2.1+
    "libmodplug.a": "modplug",           # public domain
    "libmp3lame.a": "lame",              # LGPL-2+
    "libmpg123.a": "mpg123", "libsyn123.a": "mpg123",  # LGPL-2.1
    "libmysofa.a": "mysofa",             # BSD-3-Clause
    "libnfs.a": "nfs",                   # library LGPL-2.1+, protocol files BSD-2-Clause
    "libogg.a": "ogg",                   # BSD-3-Clause
    "libopenjp2.a": "openjpeg",          # BSD-2-Clause
    "libopus.a": "opus",                 # BSD-3-Clause
    "libplacebo.a": "libplacebo",        # LGPL-2.1+
    "libpng.a": "png", "libpng16.a": "png",  # libpng licence
    "libprotobuf.a": "protobuf", "libprotobuf-lite.a": "protobuf",  # BSD-3-Clause
    "librist.a": "librist",              # BSD-2-Clause
    "libshout.a": "shout",               # LGPL-2+
    "libsmb2.a": "smb2",                 # LGPL-2.1+
    "libsoxr.a": "soxr",                 # LGPL-2.1+
    "libspatialaudio.a": "spatialaudio", # LGPL-2.1+
    "libspeex.a": "speex", "libspeexdsp.a": "speexdsp",  # BSD-3-Clause (Xiph)
    "libssh2.a": "ssh2",                 # BSD-3-Clause
    "libtag.a": "taglib",                # LGPL-2.1 or MPL-1.1
    "libtasn1.a": "libtasn1",            # library LGPL-2.1+ (its GPL tools aren't built into it)
    "libtheora.a": "theora", "libtheoradec.a": "theora", "libtheoraenc.a": "theora",  # BSD-3-Clause
    "libvorbis.a": "vorbis", "libvorbisenc.a": "vorbis", "libvorbisfile.a": "vorbis",  # BSD-3-Clause
    "libvpx.a": "vpx",                   # BSD-3-Clause, WebM patent grant
    "libxml2.a": "libxml2",              # MIT
    "libz.a": "zlib",                    # zlib licence
}
# Libraries that must never be linked: their licence is the GPL, or GPL
# files are part of what VLC's contrib builds of them
FORBIDDEN = {
    "libzvbi.a": "GPL-2 (src/packet-830.*, src/pdc.*), GPL-2+ (src/exp-vtx.c)",
    "libpostproc.a": "GPL (a package of its own, which VLC's contrib builds only with GPL on: contrib/src/postproc/rules.mak, REQUIRE_GPL)",
    "libx264.a": "GPL-2+", "libx262.a": "GPL-2+", "libx265.a": "GPL-2+", "liba52.a": "GPL-2+",
    "libfaad.a": "GPL-2+", "libmpeg2.a": "GPL-2+", "libdca.a": "GPL-2+", "libmad.a": "GPL-2+",
    "libdvdcss.a": "GPL-2+", "libdvdread.a": "GPL-2+", "libdvdnav.a": "GPL-2+",
    "libsamplerate.a": "GPL-2+ (before 0.1.9)", "libvncclient.a": "GPL-2+", "libaribb24.a": "LGPL-3+ / GPL",
}
# Packages compiled into another library without a library of their own
COMPILED_IN = {
    "utfcpp": "taglib",  # header-only; Boost Software License 1.0
}
# Licence files below the top of a package's source that its top-level
# files point to
EXTRA_LICENCE_FILES = {
    "freetype2": ["docs/FTL.TXT", "src/bdf/README", "src/pcf/README"],
}
# Sources whose header names the GPL without putting the file under it, by
# package and path, each with the reason. lame's fft.c tells its history:
# "a derivative of a routine I once authored and released under the GPL";
# lame (COPYING) is the LGPL, and the file states no licence of its own.
NOT_GPL_HEADERS = {
    ("lame", "libmp3lame/fft.c"): "names the GPL only for an earlier routine it derives from; lame is LGPL",
}
# Credits a licence asks for in the documentation, by package: the FreeType
# License's (docs/FTL.TXT), with the year of the version built
def freetype_credit(folder):
    with open(os.path.join(folder, "include", "freetype", "freetype.h"), encoding="utf-8", errors="replace") as f:
        year = re.search(r"Copyright \(C\) \d{4}-(\d{4})", f.read()).group(1)
    return (f"Portions of this software are copyright © {year} The FreeType Project (https://freetype.org). "
            "All rights reserved.")


CREDITS = {
    "freetype2": freetype_credit,
}
LICENCE_NAME = re.compile(r"^(copying|licen[cs]e|copyright|notice|unlicense|lgpl|patents)", re.IGNORECASE)
SOURCE_SUFFIXES = (".c", ".cc", ".cpp", ".cxx", ".m", ".mm", ".S", ".s", ".asm")


# A licence statement of the GPL without its full name: "under the GPL",
# "GPLv2", "GPL 2 or 3" (not CONFIG_GPL or --enable-gpl)
BARE_GPL = re.compile(r"(?<![\w-])A?GPL(?:v\d|\s*v?[23]\b)|\bunder\s+(?:the\s+)?(?:GNU\s+)?A?GPL\b")
# The other licence of a choice ("alternatively", "dual licensed", "at your
# choice"): a free one. A commercial licence is one Schnellbild doesn't hold, so
# "GPL, or a commercial licence" is the GPL.
OTHER_LICENCE = re.compile(r"Redistribution and use in source and binary forms|Permission is hereby granted|\bBSD\b|\bMIT\b|Apache|Mozilla Public|\bMPL\b|\bISC\b|zlib|public domain",
                           re.IGNORECASE)
# The GPL's own "version 2 of the License, or (at your option) any later
# version": a choice between versions of the GPL, not of another licence
GPL_VERSION_CHOICE = re.compile(r"\(?\s*at\s+your\s+option\s*\)?\s*,?\s*any\s+later\s+version", re.IGNORECASE)


def gpl_identifier(ident):
    """Whether one SPDX alternative names the GPL or AGPL (not the LGPL)."""
    return bool(re.search(r"(?<![\w-])A?GPL", ident))


def states_gpl(head):
    """Whether a source file's header puts it under the GPL (or AGPL) alone:
    not the Lesser / Library GPL, and not one licence among others (such as
    BSD "ALTERNATIVELY" GPL). A choice between GPL versions is the GPL."""
    spdx = re.search(r"SPDX-License-Identifier:\s*([^\n]*)", head)
    if spdx:
        ident = re.sub(r"\*/.*", "", spdx.group(1)).strip()
        return all(gpl_identifier(alternative) for alternative in re.split(r"\bOR\b", ident))
    # The words without the comment markers a header wraps them in
    text = " ".join(re.sub(r"/\*+|\*+/|^\s*\*+|^\s*//+|^\s*#+|^\s*;+|^\s*--", " ", line)
                    for line in head.splitlines())
    text = " ".join(text.split())
    if re.search(r"Affero General Public License", text, re.IGNORECASE):
        return True
    # Bison's parser skeleton: the GPL with an exception for the parsers it
    # writes, which may be distributed under terms of one's choice
    if re.search(r"special exception.*Bison parser skeleton|Bison parser skeleton.*special exception", text,
                 re.IGNORECASE):
        return False
    if not re.search(r"General Public License", text, re.IGNORECASE) and not BARE_GPL.search(text):
        return False
    if re.search(r"Lesser General Public|Library General Public|(?<![\w-])LGPL", text, re.IGNORECASE):
        return False
    choice = re.search(r"alternatively|dual[- ]licen[cs]ed|at your (?:choice|option)",
                       GPL_VERSION_CHOICE.sub(" ", text), re.IGNORECASE)
    return not (choice and OTHER_LICENCE.search(text))


def archive_members(nm_output):
    """nm's output for a static library (a line per member, "member.o:" as
    Xcode's nm writes it or "…lib.a(member.o):", then "<address> <type>
    <name>" lines) as [(member, [defined external names])], in the
    archive's order: two members of the same name stay apart."""
    members = []
    for line in nm_output.splitlines():
        header = re.match(r"^(?:.*\(([^()]+)\)|(\S[^()]*?)):$", line)
        if header:
            members.append((header.group(1) or os.path.basename(header.group(2)), []))
            continue
        parts = line.split()
        if members and len(parts) == 3 and parts[1] not in "UuIi" and parts[1].isupper():
            members[-1][1].append(parts[2])
    return members


def member_stems(member):
    """The source file names (without suffix) an object can come from:
    foo.o (make), foo.c.o (CMake, Meson), lib_la-foo.o (libtool), and the
    parts of a Meson path flattened with "_" (src_foo.c.o)."""
    name = member[:-2] if member.endswith(".o") else member
    for suffix in SOURCE_SUFFIXES:
        if name.endswith(suffix):
            name = name[:-len(suffix)]
            break
    stems = [name]
    if "_la-" in name:
        stems.append(name.split("_la-", 1)[1])
    parts = name.split("_")
    stems += ["_".join(parts[i:]) for i in range(1, len(parts))]
    return list(dict.fromkeys(s for s in stems if s))


# Folders of a package's source that hold no part of its library: its
# tests, examples, tools and documentation (a source there of the same name
# as one of the library's is not the library's)
NOT_LIBRARY = {"test", "tests", "testing", "checkasm", "example", "examples", "doc", "docs", "tools", "fftools",
               "utils", "contrib", "bin", "programs", "demo", "demos", "fuzz", "fuzzing", "benchmark", "benchmarks"}


def trailing_match(a, b):
    """How many folder names the two paths share at their end."""
    count = 0
    for x, y in zip(reversed(a), reversed(b)):
        if x != y:
            break
        count += 1
    return count


class SourceIndex:
    """The source files of one package's unpacked folder by name without
    suffix, and its object files by name (the build leaves them there: in
    the source folders, or in a build folder that repeats their paths)."""

    def __init__(self, folder):
        self.folder = folder
        self.by_stem = collections.defaultdict(list)
        self.objects = collections.defaultdict(list)
        for root, dirs, files in os.walk(folder):
            parts = os.path.relpath(root, folder).split(os.sep)
            # CMake puts a folder's objects into CMakeFiles/<target>.dir there
            if "CMakeFiles" in parts:
                at = parts.index("CMakeFiles")
                parts = parts[:at] + [p for p in parts[at + 2:]]
            for name in files:
                if name.endswith(SOURCE_SUFFIXES):
                    self.by_stem[os.path.splitext(name)[0]].append(os.path.join(root, name))
                elif name.endswith(".o"):
                    self.objects[name].append(parts)
        self.texts = {}

    def text(self, path):
        if path not in self.texts:
            with open(path, "rb") as f:
                self.texts[path] = f.read().decode("latin-1")
        return self.texts[path]

    def sources(self, member, symbols, siblings=None):
        """The source files the object `member`, defining `symbols`, was
        compiled from, among those of its name. First the ones an object
        file of that name was built from: for each such object the sources
        whose folders it repeats furthest (libavcodec/ac3dsp.c for
        …/libavcodec/ac3dsp.o, not tests/checkasm/ac3dsp.c), or the one
        Meson named it after; without any object file all of them. An
        archive keeps only the object's name, so two built sources of one
        name (libavutil/crc.c and libavutil/aarch64/crc.S) both stay. Of
        those the ones outside tests and tools (NOT_LIBRARY), then those
        that name one of its symbols; all that remain are returned, and
        each is checked. `siblings`: the symbols of every object of this
        name in the archive, this one's included. When fewer of the sources
        name a sibling's symbols than there are siblings, one of them comes
        from a source that names none (assembly makes a name through a
        macro), so such a source outside tests and tools whose header
        states the GPL is checked too."""
        def plain(names):
            return [s[1:] if s.startswith("_") else s for s in names][:50]
        names = plain(symbols)
        siblings = [plain(s) for s in siblings or [symbols]]
        objects = self.objects.get(member, [])
        for stem in member_stems(member):
            candidates = self.by_stem.get(stem)
            if not candidates:
                continue
            flattened = member[:-2] if member.endswith(".o") else member

            def folders(path):
                return os.path.dirname(os.path.relpath(path, self.folder)).split(os.sep)

            # Meson names an object by its source's path, "/" as "_"
            built = [c for c in candidates if os.path.relpath(c, self.folder).replace(os.sep, "_") == flattened]
            if not built and objects:
                found = set()
                for obj in objects:
                    depths = {c: trailing_match(folders(c), obj) for c in candidates}
                    deepest = max(depths.values())
                    found.update(c for c in candidates if depths[c] == deepest)
                built = [c for c in candidates if c in found]
            if not built:
                built = candidates

            def score(path):
                library = not any(p.lower() in NOT_LIBRARY or p.lower().startswith("test") for p in folders(path))
                naming = any(n in self.text(path) for n in names)
                return (library, naming)
            scores = {c: score(c) for c in built}
            best = max(scores.values())
            chosen = [c for c in built if scores[c] == best]
            claimed = {c for c in built for sibling in siblings if any(n in self.text(c) for n in sibling)}
            if len(claimed) >= len(siblings):
                return chosen
            return chosen + [c for c in built if c not in chosen and c not in claimed and scores[c][0]
                             and states_gpl(self.text(c)[:8000])]
        return []


def package_folder(vlc, build, package):
    """The folder VLC's contrib build unpacked `package` into: the first
    prerequisite of its stamp rule (".<package>: <folder> …") in
    contrib/src/<package>/rules.mak."""
    rules = os.path.join(vlc, "contrib", "src", package, "rules.mak")
    folder = package
    if os.path.exists(rules):
        with open(rules, encoding="utf-8", errors="replace") as f:
            stamp = re.search(rf"^\.{re.escape(package)}:\s*(\S+)", f.read(), re.MULTILINE)
        if stamp and "$" not in stamp.group(1):
            folder = stamp.group(1)
    return os.path.join(build, folder)


def licence_files(folder, package):
    """The licence files of a package's source: those at its top, then
    EXTRA_LICENCE_FILES; None when it has none at its top or an extra one
    is missing."""
    if not os.path.isdir(folder):
        return None
    files = sorted(os.path.join(folder, n) for n in os.listdir(folder)
                   if LICENCE_NAME.match(n) and os.path.isfile(os.path.join(folder, n)))
    extra = [os.path.join(folder, p) for p in EXTRA_LICENCE_FILES.get(package, [])]
    if not files or not all(os.path.isfile(f) for f in extra):
        return None
    return files + extra


def nm(path, *options):
    return subprocess.run(["nm", *options, path], capture_output=True, text=True, errors="replace", check=True).stdout


def check(vlc, binary_symbols, libraries, build, nm_archive=None):
    """Checks the static libraries `libraries` (paths) against the names
    defined in the binary. Returns (problems, linked packages {package:
    [library]}, report lines)."""
    nm_archive = nm_archive or (lambda path: nm(path, "--defined-only", "-g"))
    problems, report = [], []
    packages = collections.defaultdict(list)
    indexes = {}
    total = 0
    for library in sorted(libraries):
        name = os.path.basename(library)
        if name in FORBIDDEN:
            problems.append(f"{name}: never to be linked, {FORBIDDEN[name]}")
            continue
        package = LIBRARIES.get(name)
        if package is None:
            problems.append(f"{name}: not one of LIBRARIES in vlckit_contrib.py; read its licence and add it")
            continue
        packages[package].append(name)
        folder = package_folder(vlc, build, package)
        if not os.path.isdir(folder):
            problems.append(f"{name}: its source {folder} isn't there")
            continue
        if package not in indexes:
            indexes[package] = SourceIndex(folder)
        index = indexes[package]
        linked = 0
        members = archive_members(nm_archive(library))
        siblings = collections.defaultdict(list)
        for member, symbols in members:
            siblings[member].append(symbols)
        for member, symbols in members:
            # The compiler's helpers every C++ object defines (weak) say
            # nothing about which object the linker took
            if not any(s in binary_symbols for s in symbols if not s.startswith("___clang_")):
                continue
            linked += 1
            sources = index.sources(member, symbols, siblings[member])
            if not sources:
                problems.append(f"{name}({member}): linked, its source not found in {folder}")
                continue
            for source in sources:
                relative = os.path.relpath(source, folder)
                problem = f"{name}({member}): linked, its source {package}/{relative} states the GPL"
                if ((package, relative) not in NOT_GPL_HEADERS and states_gpl(index.text(source)[:8000])
                        and problem not in problems):
                    problems.append(problem)
                report.append(f"{name}({member}) {package}/{relative}")
        report.append(f"{name}: {linked} objects linked")
        total += linked
    # A binary that holds none of the libraries' objects, or a symbol table
    # not read right, would pass every library unchecked
    if packages and total == 0:
        problems.append("no object of any library found in the binary: the symbols weren't read")
    return problems, packages, report


# VLC's own libraries VLCKit links besides its plugins (buildMobileVLCKit.sh's
# COREFILES), below lib/ of each install folder
VLC_CORE = ("libvlc.a", "libvlccore.a", os.path.join("vlc", "libcompat.a"))
# VLC's own source folders (what an object of VLC's libraries is compiled from)
VLC_SOURCE_FOLDERS = ("modules", "src", "lib", "compat")
# Files of VLC's tree whose header names the GPL without putting the file
# under it, by path in the tree, each with the reason
VLC_NOT_GPL_HEADERS = {}
# Sources automake tracks no dependencies for: plain assembly, which includes
# nothing, so the source alone is what the object is made from
UNTRACKED_SUFFIXES = (".s", ".asm")


def vlc_archives(vlc):
    """VLC's own static libraries that VLCKit links, in each install folder
    (install-<platform>/<arch>, buildMobileVLCKit.sh's PREFIX): lib/libvlc.a,
    lib/libvlccore.a, lib/vlc/libcompat.a and the plugin archives in
    lib/vlc/plugins (the flat copies its list of modules to delete leaves,
    whose names it links)."""
    found = []
    for prefix in sorted(glob.glob(os.path.join(vlc, "install-*", "*"))):
        lib = os.path.join(prefix, "lib")
        found += [os.path.join(lib, c) for c in VLC_CORE if os.path.isfile(os.path.join(lib, c))]
        found += sorted(glob.glob(os.path.join(lib, "vlc", "plugins", "*.a")))
    return found


def dependency_files(vlc):
    """automake's dependency files in VLC's build folders (build-<platform>/<arch>:
    <folder>/.deps/<object>.Plo or .Po, which the compiler writes with -MD
    while it compiles the object), by the object's name without ".o"."""
    found = collections.defaultdict(list)
    for build in sorted(glob.glob(os.path.join(vlc, "build-*"))):
        for root, dirs, files in os.walk(build):
            dirs.sort()
            if os.path.basename(root) != ".deps":
                continue
            for name in sorted(files):
                stem, suffix = os.path.splitext(name)
                if suffix in (".Plo", ".Po"):
                    found[stem].append(os.path.join(root, name))
    return found


def dependencies(path):
    """The files a dependency file names for its object: the prerequisites of
    its rules ("<object>: <source> <header> \\"), in order. The empty rules
    -MP adds for each header ("<header>:") add none; automake's placeholder
    ("# dummy", the object never compiled) names none."""
    with open(path, encoding="utf-8", errors="replace") as f:
        text = f.read().replace("\\\n", " ")
    files = []
    for line in text.splitlines():
        rule = re.match(r"^((?:[^:\\]|\\.)+):(?:\s+(.*))?$", line)
        if not rule or line.lstrip().startswith("#"):
            continue
        files += [p.replace("\\ ", " ") for p in re.findall(r"(?:[^\s\\]|\\ )+", rule.group(2) or "")]
    return list(dict.fromkeys(files))


def resolve(path, dependency_file, top):
    """A path of a dependency file as the file it names: absolute as it is,
    relative from the folder the compiler ran in (the .deps folder's parent or
    one above it, up to `top`); None when it isn't there."""
    if os.path.isabs(path):
        return path if os.path.isfile(path) else None
    folder = os.path.dirname(os.path.dirname(dependency_file))
    top = os.path.realpath(top)
    while True:
        candidate = os.path.normpath(os.path.join(folder, path))
        if os.path.isfile(candidate):
            return candidate
        if os.path.realpath(folder) == top or os.path.dirname(folder) == folder:
            return None
        folder = os.path.dirname(folder)


def vlc_sources(vlc):
    """VLC's own source files (VLC_SOURCE_FOLDERS) by name without suffix."""
    found = collections.defaultdict(list)
    for part in VLC_SOURCE_FOLDERS:
        for root, dirs, files in os.walk(os.path.join(vlc, part)):
            dirs.sort()
            for name in sorted(files):
                if name.endswith(SOURCE_SUFFIXES):
                    found[os.path.splitext(name)[0]].append(os.path.join(root, name))
    return found


# The folder of VLC's build each of its own libraries is compiled in; a
# plugin archive's objects are in modules/
VLC_LIBRARY_FOLDERS = {"libvlc.a": "lib", "libvlccore.a": "src", "libcompat.a": "compat"}


def dependency_candidates(deps, member, library, entry):
    """The dependency files that can be the archive member's: libtool's
    renamed duplicates (`lt1-item.o`) by their own name (item), those in the
    library's own build folder, and for a plugin (its entry symbol
    `vlc_entry__<path in modules/, "/" as "_">`) those in its module's
    folder. Several left: all of them (one name in one folder)."""
    stem = member[:-2] if member.endswith(".o") else member
    stem = re.sub(r"^lt\d+-", "", stem)
    files = deps.get(stem, [])
    folder = VLC_LIBRARY_FOLDERS.get(library, "modules")

    def within_build(path):
        parts = path.split(os.sep)
        start = next((i for i, part in enumerate(parts) if part.startswith("build-")), None)
        return parts[start + 2:] if start is not None else parts

    inside = [f for f in files if within_build(f)[:1] == [folder]]
    if entry and folder == "modules" and len(inside) > 1:
        module = [f for f in inside if entry.startswith("_vlc_entry__" + "_".join(within_build(f)[1:-2]) + "_")
                  or entry == "_vlc_entry__" + "_".join(within_build(f)[1:-2])]
        inside = module or inside
    return inside


def check_vlc(vlc, binary_symbols, archives, deps, nm_archive=None, sources=None):
    """Checks VLC's own static libraries `archives` (vlc_archives) against
    the names defined in the binary. A module states its licence once
    (VLC_MODULE_LICENSE, which vlckit_licenses.py reads), while every file it
    is compiled from has its own header: so each object of a linked library
    (one of its names is defined in the binary; then every object of it,
    which may be more than the linker took, never less) is traced
    through its dependency file (`deps`, dependency_files) to every file of
    VLC's tree it was made from, its source and each header it includes, and
    a file whose header states the GPL alone fails, as does an object without
    its dependency file. Files outside VLC's tree (the SDK's) are not VLC's.
    Returns (problems, report lines)."""
    nm_archive = nm_archive or (lambda path: nm(path, "--defined-only", "-g"))
    top = os.path.realpath(vlc)
    problems, report = [], []
    verdicts = {}
    linked = 0
    for archive in archives:
        name = os.path.basename(archive)
        members = archive_members(nm_archive(archive))
        if not any(s in binary_symbols for _, symbols in members for s in symbols if not s.startswith("___clang_")):
            continue
        linked += 1
        files = set()
        entry = next((s for _, symbols in members for s in symbols if s.startswith("_vlc_entry__")), None)
        for member, _ in members:
            stem = re.sub(r"^lt\d+-", "", member[:-2] if member.endswith(".o") else member)
            made_from, named = [], False
            for dependency_file in dependency_candidates(deps, member, name, entry):
                for path in dependencies(dependency_file):
                    named = True
                    real = resolve(path, dependency_file, vlc)
                    if real is not None:
                        made_from.append(real)
                    elif not os.path.isabs(path) or os.path.realpath(path).startswith(top + os.sep):
                        problems.append(f"{name}({member}): {path}, named by {os.path.relpath(dependency_file, vlc)}, "
                                        "isn't there")
            if not named:
                if sources is None:
                    sources = vlc_sources(vlc)
                untracked = [s for stem_ in member_stems(member) for s in sources.get(stem_, [])
                             if s.endswith(UNTRACKED_SUFFIXES)]
                if not untracked:
                    problems.append(f"{name}({member}): linked, no dependency file .deps/{stem}.Plo in VLC's build "
                                    "names what it was made from")
                    continue
                made_from = untracked
            for path in made_from:
                real = os.path.realpath(path)
                if not real.startswith(top + os.sep):
                    continue
                relative = os.path.relpath(real, top)
                files.add(relative)
                if real not in verdicts:
                    with open(real, "rb") as f:
                        verdicts[real] = states_gpl(f.read(8000).decode("latin-1"))
                problem = f"{name}({member}): made from vlc/{relative}, which states the GPL"
                if verdicts[real] and relative not in VLC_NOT_GPL_HEADERS and problem not in problems:
                    problems.append(problem)
        report.append(f"{name}: {len(members)} objects, made from {len(files)} files of VLC's tree")
        report += [f"  vlc/{f}" for f in sorted(files)]
    if not archives:
        problems.append("no library of VLC's own found in its install folders (install-*/*/lib)")
    elif linked == 0:
        problems.append("no object of VLC's own libraries found in the binary: the symbols weren't read")
    return problems, report


def write_licences(path, vlc, build, packages, libraries, versions):
    """The licences file: what is linked, then a section per package (a line
    of 80 "=", its name, a line of 80 "="; Schnellbild's About window splits
    it there). `versions`: VLCKit's tag and VLC's version. Returns the
    packages without a licence file."""
    missing = []
    rule = "=" * 80
    vlckit, libvlc = versions
    with open(path, "w", encoding="utf-8") as out:
        out.write(f"Third-party libraries in VLCKit {vlckit} (libVLC {libvlc}), built by Scripts/build_vlckit_lgpl.sh\n"
                  "from VideoLAN's contrib build with --disable-gpl. Each keeps its own licence; their texts follow.\n\n"
                  "Static libraries linked into VLCKit (and the library each comes from):\n")
        for library in sorted(libraries, key=str.lower):
            out.write(f"  {library} ({LIBRARIES[library]})\n")
        for package, into in sorted(COMPILED_IN.items()):
            if into in packages:
                out.write(f"  {package}, compiled into {into}\n")
        out.write("\n")
        sections = sorted(set(packages) | {p for p, into in COMPILED_IN.items() if into in packages})
        for package in sections:
            folder = package_folder(vlc, build, package)
            files = licence_files(folder, package)
            if files is None:
                missing.append(package)
                files = []
            out.write(f"{rule}\n{package}\n{rule}\n")
            if package in CREDITS:
                try:
                    out.write(CREDITS[package](folder) + "\n\n")
                except (OSError, AttributeError):
                    missing.append(package)
            for file in files:
                out.write(f"--- {os.path.relpath(file, folder)}\n")
                with open(file, "rb") as f:
                    out.write(f.read().decode("utf-8", errors="replace").rstrip("\n") + "\n\n")
            out.write("\n")
    return missing


def main():
    args = sys.argv[1:]
    report_path = None
    if "--report" in args:
        i = args.index("--report")
        report_path = args[i + 1]
        del args[i:i + 2]
    versions = None
    if "--versions" in args:
        i = args.index("--versions")
        versions = tuple(args[i + 1:i + 3])
        del args[i:i + 3]
    if len(args) != 3 or versions is None or len(versions) != 2:
        sys.exit(__doc__)
    vlc, binary, licences_path = args
    configs = glob.glob(os.path.join(vlc, "contrib", "*", "config.mak"))
    prefixes = [p for p in glob.glob(os.path.join(vlc, "contrib", "*-apple-darwin*", "lib")) if os.path.isdir(p)]
    if len(configs) != 1 or len(prefixes) != 1:
        sys.exit(f"!! expected one contrib build folder and one prefix: {configs} {prefixes}")
    build = os.path.dirname(configs[0])
    libraries = sorted(glob.glob(os.path.join(prefixes[0], "*.a")))
    if not libraries:
        sys.exit(f"!! no static libraries in {prefixes[0]}")
    symbols = nm(binary, "-arch", "arm64", "--defined-only")
    defined = {line.split()[2] for line in symbols.splitlines() if len(line.split()) == 3}
    # Without the local symbols the binary can't tell which objects are in it
    if sum(1 for line in symbols.splitlines() if " t " in line) < 1000:
        sys.exit("!! the binary has no local symbols: can't tell which objects are linked")
    problems, packages, report = check(vlc, defined, libraries, build)
    vlc_problems, vlc_report = check_vlc(vlc, defined, vlc_archives(vlc), dependency_files(vlc))
    problems += vlc_problems
    report += ["", "VLC's own libraries:"] + vlc_report
    linked_names = [os.path.basename(l) for l in libraries if os.path.basename(l) in LIBRARIES]
    missing = write_licences(licences_path, vlc, build, packages, linked_names, versions)
    problems += [f"{package}: no licence file in its source" for package in missing]
    if report_path:
        with open(report_path, "w") as f:
            f.write("\n".join(report + ["", "Problems:"] + problems) + "\n")
    print(f"==> {len(libraries)} static libraries of {len(packages)} packages; licences: {licences_path}")
    for problem in problems:
        print(f"!! {problem}", file=sys.stderr)
    if problems:
        sys.exit(f"!! {len(problems)} problems with the third-party libraries or VLC's own")


if __name__ == "__main__":
    main()
