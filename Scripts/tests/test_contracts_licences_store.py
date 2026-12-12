"""The rows of docs/mapping/B9-licences-store.md about the scripts and the
files they read (VLCKit's licence checks, the App Store's texts and files),
each checked through the scripts' own code or the file itself (see
contracts.py). The rows about the app's Swift code are in
Tests/SchnellbildTests/B9LicencesStoreContracts.swift.

    python3 -I -m unittest discover -s Scripts/tests
"""
import hashlib
import importlib.util
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import unittest

TESTS = os.path.dirname(os.path.abspath(__file__))
SCRIPTS = os.path.dirname(TESTS)
ROOT = os.path.dirname(SCRIPTS)
sys.path.insert(0, TESTS)
import contracts  # noqa: E402


def load(name):
    spec = importlib.util.spec_from_file_location(name, os.path.join(SCRIPTS, name + ".py"))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


licenses = load("vlckit_licenses")
contrib = load("vlckit_contrib")


def read(path):
    with open(os.path.join(ROOT, path), encoding="utf-8") as f:
        return f.read()


def expect(actual, expected, what=""):
    if actual != expected:
        raise AssertionError(f"{what}: the source says {expected!r}, the code gives {actual!r}")


def shell_list(script, name):
    """A space-separated list a shell script assigns (NAME="a b\\nc")."""
    return re.search(rf'^{name}="([^"]*)"', read(script), re.MULTILINE).group(1).split()


# VLC 3.0.24 include/vlc_plugin.h: VLC_LICENSE_LGPL_2_1_PLUS and VLC_LICENSE_GPL_2_PLUS
LGPL_TEXT = "Licensed under the terms of the GNU Lesser General Public License, version 2.1 or later."
GPL_TEXT = "Licensed under the terms of the GNU General Public License, version 2 or later."
GPL3_HEADER = """/*
 * This program is free software: you can redistribute it and/or modify
 * it under the terms of the GNU General Public License as published by
 * the Free Software Foundation, either version 3 of the License, or
 * (at your option) any later version.
 */
"""
YADIF_HEADER = """/*
 * This file is part of FFmpeg.
 *
 * FFmpeg is free software; you can redistribute it and/or modify
 * it under the terms of the GNU General Public License as published by
 * the Free Software Foundation; either version 2 of the License, or
 * (at your option) any later version.
 */
"""
LGPL_HEADER = """/*
 * This program is free software; you can redistribute it and/or modify it
 * under the terms of the GNU Lesser General Public License as published by
 * the Free Software Foundation; either version 2.1 of the License, or
 * (at your option) any later version.
 */
"""


def check_vlc_modules_licence(_):
    expect(licenses.kind(LGPL_TEXT), "LGPL", "a module under VLC_LICENSE_LGPL_2_1_PLUS")
    expect(licenses.kind(GPL_TEXT), "GPL", "a module under VLC_LICENSE_GPL_2_PLUS")
    expect(licenses.not_lgpl({"a": LGPL_TEXT, "b": GPL_TEXT, "c": "Copyright"}), ["b", "c"], "modules not LGPL")


def check_gpl_modules_deleted(_):
    # VLC 3.0.24's modules that set VLC_MODULE_LICENSE to the GPL and macOS builds
    expect(set(shell_list("Scripts/build_vlckit_lgpl.sh", "GPL_MODULES")),
           {"libdolby_surround_decoder_plugin", "libmono_plugin", "libdummy_plugin", "libsyslog_plugin",
            "libvod_rtsp_plugin", "libstream_out_cycle_plugin", "libstream_out_rtp_plugin", "librotate_plugin"},
           "GPL_MODULES")


def check_unlisted_gpl_module_fails(_):
    # dbus, avahi, mtp, lirc (not checked on the CI host): a module of them
    # would state the GPL, which the build-time check fails
    expect(licenses.not_lgpl({"control_dbus": GPL_TEXT, "codec_telx": LGPL_TEXT}), ["control_dbus"], "dbus")


def check_build_time_licence_check(_):
    command = 'vlckit_licenses.py" "$BINARY" --no-gpl --local-only'
    expect(command in read("Scripts/build_vlckit_lgpl.sh"), True, "build_vlckit_lgpl.sh runs the check")
    expect('vlckit_licenses.py" "$BINARY" --no-gpl --local-only' in read("Scripts/check_vlckit.sh"), True,
           "check_vlckit.sh runs it on every build")


def check_yadif(_):
    found = licenses.gpl_symbols(["0000 t _yadif_filter_line_c", "0000 t _yadif_filter_line_c_16bit",
                                  "0000 t _RenderYadif"])
    expect(found, {"Yadif (VLC's deinterlace)": ["_yadif_filter_line_c", "_yadif_filter_line_c_16bit", "_RenderYadif"]},
           "the GPL symbols")
    patch = read("Scripts/vlc-patches/0009-deinterlace-without-yadif.patch")
    removed = {line[1:].strip() for line in patch.splitlines() if line.startswith("-") and not line.startswith("---")}
    expect(any("video_filter/deinterlace/yadif.h video_filter/deinterlace/yadif_template.h" in r for r in removed), True,
           "patch 0009 takes yadif.h and yadif_template.h out of the deinterlace module's sources")


def check_vlc_module_headers(_):
    # A GPL-only file of VLC's own (hqdn3d.h, motionlib.h, yadif.h …) in a
    # module that is linked fails the build, whatever the module states
    with tempfile.TemporaryDirectory() as temp:
        vlc = os.path.join(temp, "vlc")
        plugins = os.path.join(vlc, "install-MacOSXOS", "arm64", "lib", "vlc", "plugins")
        deps = os.path.join(vlc, "build-MacOSXOS", "arm64", "modules", "video_filter", ".deps")
        source = os.path.join(vlc, "modules", "video_filter")
        for folder in (plugins, deps, source):
            os.makedirs(folder)
        for path, text in ((os.path.join(plugins, "libhqdn3d_plugin.a"), ""),
                           (os.path.join(source, "hqdn3d.c"), LGPL_HEADER),
                           (os.path.join(source, "hqdn3d.h"), YADIF_HEADER),
                           (os.path.join(deps, "libhqdn3d_plugin_la-hqdn3d.Plo"),
                            f"x.lo: {source}/hqdn3d.c {source}/hqdn3d.h\n")):
            with open(path, "w") as f:
                f.write(text)
        problems, _ = contrib.check_vlc(vlc, {"_vlc_entry__video_filter_hqdn3d"}, contrib.vlc_archives(vlc),
                                        contrib.dependency_files(vlc),
                                        nm_archive=lambda p: "\nx.a(libhqdn3d_plugin_la-hqdn3d.o):\n"
                                                             "0 T _vlc_entry__video_filter_hqdn3d\n")
        expect(problems, ["libhqdn3d_plugin.a(libhqdn3d_plugin_la-hqdn3d.o): made from "
                          "vlc/modules/video_filter/hqdn3d.h, which states the GPL"], "a linked module's GPL header")


def check_zvbi(_):
    text = read("Scripts/build_vlckit_lgpl.sh")
    expect('--disable-zvbi --enable-telx' in text and '"        --disable-zvbi \\\\\\n"' in text, True,
           "libzvbi out of the contrib build and VLC's configure, telx in")
    expect(list(licenses.gpl_symbols(["0 T _vbi_decode_vps_pdc"])), ["libzvbi"], "libzvbi's symbols")
    expect("codec_telx" in licenses.REQUIRED, True, "VLC's own Teletext decoder required")
    expect("libzvbi.a" in contrib.FORBIDDEN, True, "libzvbi.a never linked")


# The packages of the contrib downloads (VLCKit-contrib-sources.tar of
# vlckit-3.7.5-lgpl-12, 47 tarballs), by contrib package name
CONTRIB_PACKAGES = {
    "nfs", "libtasn1", "fribidi", "ebml", "libebur128", "modplug", "speexdsp", "matroska", "dav1d", "speex", "zlib",
    "zvbi", "gsm", "vpx", "ass", "theora", "openjpeg", "aom", "shout", "spatialaudio", "ogg", "gcrypt", "lame", "opus",
    "freetype2", "taglib", "png", "upnp", "ssh2", "utfcpp", "libplacebo", "smb2", "libdsm", "live555", "mpg123",
    "librist", "harfbuzz", "vorbis", "gpg-error", "soxr", "protobuf", "mysofa", "libxml2", "flac", "dvbpsi",
    "libarchive", "ffmpeg",
}


def check_contrib_packages(_):
    expect(len(CONTRIB_PACKAGES), 47, "the tarballs")
    known = set(contrib.LIBRARIES.values()) | set(contrib.COMPILED_IN) | {"zvbi"}
    expect(known, CONTRIB_PACKAGES, "every package audited, forbidden or compiled in")


def check_permissive_licences(_):
    for library, package in (("libdav1d.a", "dav1d"), ("librist.a", "librist"), ("libopenjp2.a", "openjpeg"),
                             ("libaom.a", "aom"), ("libvpx.a", "vpx"), ("libass.a", "ass"), ("libz.a", "zlib"),
                             ("libpng16.a", "png"), ("libgsm.a", "gsm"), ("libmodplug.a", "modplug")):
        expect(contrib.LIBRARIES[library], package, library)
    comments = read("Scripts/vlckit_contrib.py")
    for library, licence in (("libdav1d.a", "BSD-2-Clause"), ("libass.a", "ISC"), ("libxml2.a", "MIT"),
                             ("libz.a", "zlib licence"), ("libmodplug.a", "public domain"), ("libopus.a", "BSD-3-Clause")):
        expect(bool(re.search(rf'"{re.escape(library)}".*#\s*{re.escape(licence)}', comments)), True, library)


def check_lgpl_family_objects(_):
    # libtasn1's COPYING is the GPL 3, its library LGPL-2.1+: each object's
    # header decides
    expect(contrib.states_gpl(GPL3_HEADER), True, "a GPL-3 tool's header")
    expect(contrib.states_gpl(LGPL_HEADER), False, "an LGPL library file's header")
    expect(contrib.LIBRARIES["libtasn1.a"], "libtasn1", "libtasn1 audited")


def check_lame_and_shout(_):
    expect((contrib.LIBRARIES["libmp3lame.a"], contrib.LIBRARIES["libshout.a"]), ("lame", "shout"), "lame and libshout")
    comments = read("Scripts/vlckit_contrib.py")
    expect(len(re.findall(r'"lib(?:mp3lame|shout)\.a".*# LGPL-2\+', comments)), 2, "both as LGPL-2+")


def check_freetype_credit(_):
    with tempfile.TemporaryDirectory() as folder:
        os.makedirs(os.path.join(folder, "include", "freetype"))
        with open(os.path.join(folder, "include", "freetype", "freetype.h"), "w") as f:
            f.write("/*\n * Copyright (C) 1996-2026 by\n */\n")
        expect(contrib.freetype_credit(folder), "Portions of this software are copyright © 2026 The FreeType Project "
               "(https://freetype.org). All rights reserved.", "FTL's credit")
    expect(contrib.EXTRA_LICENCE_FILES["freetype2"][0], "docs/FTL.TXT", "FTL.TXT shipped")
    expect("© 2026 The FreeType Project" in read("Resources/Licenses/VLCKit-third-party-licenses.txt"), True,
           "the shipped credit")


def check_gcrypt_licenses_file(_):
    expect(bool(contrib.LICENCE_NAME.match("LICENSES")), True, "libgcrypt's LICENSES is a licence file")


def check_utfcpp(_):
    expect(contrib.COMPILED_IN, {"utfcpp": "taglib"}, "utfcpp inside TagLib")


def check_lame_fft(_):
    expect(("lame", "libmp3lame/fft.c") in contrib.NOT_GPL_HEADERS, True, "lame's fft.c names the GPL only for its history")


def check_libpostproc(_):
    reason = contrib.FORBIDDEN["libpostproc.a"]
    expect("REQUIRE_GPL" in reason and "LICENSE.md" not in reason, True, f"libpostproc's reason: {reason}")
    expect(list(licenses.gpl_symbols(["0 T _pp_postprocess"])), ["FFmpeg (GPL files)"], "libpostproc's symbols")


def check_contrib_source_pin(_):
    text = read("Scripts/build_vlckit_lgpl.sh")
    expect(re.search(r'^SOURCE_RELEASE="([^"]+)"', text, re.MULTILINE).group(1), "vlckit-3.7.5-lgpl-12", "SOURCE_RELEASE")
    expect(re.search(r'^CONTRIB_SOURCES_SHA256="([^"]+)"', text, re.MULTILINE).group(1),
           "d37d40482f176d8c615effe8ab70be280721159e1e7563059d8603bb233bdd45", "the contrib downloads")


def check_third_party_file(_):
    with open(os.path.join(ROOT, "Resources/Licenses/VLCKit-third-party-licenses.txt"), "rb") as f:
        digest = hashlib.sha256(f.read()).hexdigest()
    # The asset VLCKit-third-party-licenses.txt of vlckit-3.7.5-lgpl-35 (the same bytes as -lgpl-28's and -lgpl-34's)
    expect(digest, "e9e3b406fe2ec10bf50cd5d4e387cea5f69c136aa4652a19d66c580328fcd322", "the shipped third-party file")


def check_eula_cddl(_):
    # CDDL §3.5: terms that differ from the licence are the distributor's alone
    eula = read("AppStore/EULA.md")
    expect("take precedence over this agreement where they give you more rights" in eula, True, "§3's precedence")
    expect("Any terms of this agreement that differ from such a license are offered by the developer alone" in eula,
           True, "the differing terms are the developer's alone")


def check_content_rights(_):
    app = json.loads(read("AppStore/metadata/app.json"))
    # The app carries OpenStreetMap's data and NOAA's and NASA's globe data
    expect(app["contentRights"], "USES_THIRD_PARTY_CONTENT", "the content rights answer")


def check_eula_scope(_):
    third = re.search(r"^## 3\..*?(?=^## 4\.)", read("AppStore/EULA.md"), re.MULTILINE | re.DOTALL).group(0)
    named = [n for n in ("VLCKit", "UnRAR", "LibRaw", "DNG SDK", "OpenStreetMap", "Open Database License",
                         "ESA WorldCover", "CC BY 4.0", "NOAA", "NASA", "Natural Earth") if n in third]
    expect(named, ["VLCKit", "UnRAR", "LibRaw", "DNG SDK", "OpenStreetMap", "Open Database License", "ESA WorldCover",
                   "CC BY 4.0", "NOAA", "NASA", "Natural Earth"], "the EULA's §3 names every component and data licence")


def check_notices_name_both(_):
    first = read("THIRD-PARTY-NOTICES.md").splitlines()[2]
    expect("the DMG and the Mac App Store version" in first, True, f"THIRD-PARTY-NOTICES.md names both: {first[:120]}")


METADATA = os.path.join(ROOT, "AppStore", "metadata")
LOCALES = sorted(n for n in os.listdir(METADATA) if os.path.isfile(os.path.join(METADATA, n, "name.txt")))


def field(locale, name):
    path = os.path.join(METADATA, locale, name + ".txt")
    if not os.path.isfile(path):
        return None
    with open(path, encoding="utf-8") as f:
        return f.read().strip()


def check_name_and_subtitle(_):
    for locale in LOCALES:
        expect(2 <= len(field(locale, "name")) <= 30, True, f"{locale}: name 2 to 30 characters")
        expect(len(field(locale, "subtitle") or "") <= 30, True, f"{locale}: subtitle at most 30 characters")


def check_long_texts(_):
    for locale in LOCALES:
        for name, most in (("promotional_text", 170), ("description", 4000), ("release_notes", 4000)):
            expect(len(field(locale, name) or "") <= most, True, f"{locale}: {name} at most {most} characters")


def check_keyword_bytes(locale):
    keywords = field(locale, "keywords")
    expect(len(keywords.encode("utf-8")) <= 100, True, f"{locale}: {len(keywords.encode('utf-8'))} bytes of 100")


def check_keyword_length(locale):
    short = [k for k in field(locale, "keywords").split(",") if len(k.strip()) <= 2]
    expect(short, [], f"{locale}: keywords of two characters or fewer")


def check_screenshots(_):
    source = read("Scripts/make_store_screenshots.swift")
    expect("let width = 2880, height = 1800" in source, True, "2880 × 1800 (16:10)")
    expect("noneSkipLast" in source, True, "no alpha channel")
    expect(len(json.loads(read("AppStore/metadata/app.json"))["screenshots"]["shots"]) <= 10, True, "at most 10")


def demo_store_command():
    source = read("Scripts/make_demo_video.py")
    return source[source.index("store = tmp /"):source.index('out / f"appstore-preview{theme}.mp4"')]


def check_preview_format(_):
    store = demo_store_command()
    for part in ('if not 15 <= length <= 30', '(1920, 1080)', '"-profile:v", "high", "-level:v", "4.0"',
                 '"-r", str(FPS)', '"libx264"'):
        expect(part in store, True, f"make_demo_video.py's preview: {part}")
    expect(load("make_demo_video").FPS, 30, "30 frames per second")


def check_preview_bitrate(_):
    # Constant 10 Mbps (x264's filler data), so a calm picture reaches it too
    store = demo_store_command()
    expect('"-b:v", "10M", "-minrate", "10M", "-maxrate", "10M"' in store and '"nal-hrd=cbr"' in store, True,
           "a constant 10 Mbps asked")


def check_preview_audio(_):
    # AudioToolbox's AAC in CBR mode holds 256 kbps also for the silent track
    store = demo_store_command()
    expect("anullsrc=channel_layout=stereo:sample_rate=48000" in store
           and '"-c:a", "aac_at", "-aac_at_mode", "cbr", "-b:a", "256k"' in store, True,
           "silent stereo 48 kHz AAC at a constant 256 kbps asked")


def check_preview_landscape(_):
    expect("(1920, 1080)" in demo_store_command(), True, "landscape 1920 × 1080")


CONTRACTS = {
    "B9-01": (["all"], check_vlc_modules_licence),
    "B9-02": (["all"], check_gpl_modules_deleted),
    "B9-03": (["all"], check_unlisted_gpl_module_fails),
    "B9-04": (["all"], check_build_time_licence_check),
    "B9-05": (["all"], check_yadif),
    "B9-06": (["all"], check_vlc_module_headers),
    "B9-07": (["all"], check_zvbi),
    "B9-09": (["all"], check_contrib_packages),
    "B9-10": (["all"], check_permissive_licences),
    "B9-11": (["all"], check_lgpl_family_objects),
    "B9-12": (["all"], check_lame_and_shout),
    "B9-13": (["all"], check_freetype_credit),
    "B9-14": (["all"], check_gcrypt_licenses_file),
    "B9-15": (["all"], check_utfcpp),
    "B9-16": (["all"], check_lame_fft),
    "B9-17": (["all"], check_libpostproc),
    "B9-18": (["all"], check_contrib_source_pin),
    "B9-19": (["all"], check_third_party_file),
    "B9-24": (["MAS"], check_eula_cddl),
    "B9-30": (["MAS"], check_content_rights),
    "B9-31": (["MAS"], check_eula_scope),
    "B9-32": (["all"], check_notices_name_both),
    "B9-33": (["MAS"], check_name_and_subtitle),
    "B9-34": (["MAS"], check_long_texts),
    "B9-35": (["cs", "da", "de-DE", "en-AU", "en-CA", "en-GB", "en-US", "es-ES", "es-MX", "fi", "fr-CA", "fr-FR", "it", "ja", "ko", "nl-NL", "no", "pl", "pt-BR", "pt-PT", "ru", "sv", "tr", "uk", "zh-Hans", "zh-Hant"], check_keyword_bytes),
    "B9-36": (["cs", "da", "de-DE", "en-AU", "en-CA", "en-GB", "en-US", "es-ES", "es-MX", "fi", "fr-CA", "fr-FR", "it", "ja", "ko", "nl-NL", "no", "pl", "pt-BR", "pt-PT", "ru", "sv", "tr", "uk", "zh-Hans", "zh-Hant"], check_keyword_length),
    "B9-37": (["MAS"], check_screenshots),
    "B9-38": (["MAS"], check_preview_format),
    "B9-39": (["MAS"], check_preview_bitrate),
    "B9-40": (["MAS"], check_preview_audio),
    "B9-41": (["MAS"], check_preview_landscape),
}


class B9LicencesStoreContracts(unittest.TestCase):
    def test_every_row_holds(self):
        contracts.hold(self, CONTRACTS)

    def test_every_store_locale_is_a_variant_of_the_keyword_rows(self):
        self.assertEqual(CONTRACTS["B9-35"][0], LOCALES)
        self.assertEqual(CONTRACTS["B9-36"][0], LOCALES)


@unittest.skipUnless(sys.platform == "darwin" and shutil.which("swift"), "the upload script runs on macOS")
class UploadScriptLimits(unittest.TestCase):
    """appstore_connect.swift refuses texts beyond Apple's limits
    (its `check`, which `metadata` runs before it sends anything)."""

    def run_check(self, folder):
        return subprocess.run(["swift", os.path.join(SCRIPTS, "appstore_connect.swift"), "check", folder],
                              capture_output=True, text=True, cwd=ROOT, timeout=600)

    def test_keywords_over_100_bytes_or_of_two_characters_are_refused(self):
        with tempfile.TemporaryDirectory() as folder:
            for locale, keywords in (("ja", "写真,スライドショー"), ("ru", ",".join(["просмотр"] * 7)),
                                     ("en-US", "photo,viewer")):
                os.makedirs(os.path.join(folder, locale))
                for name, text in (("name", "Schnellbild"), ("keywords", keywords)):
                    with open(os.path.join(folder, locale, name + ".txt"), "w", encoding="utf-8") as f:
                        f.write(text + "\n")
            result = self.run_check(folder)
            self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
            self.assertIn('ja/keywords.txt: the keyword "写真" has fewer than 3 characters', result.stderr)
            self.assertIn("ru/keywords.txt: 118 bytes, Apple takes 100", result.stderr)
            self.assertNotIn("en-US", result.stderr)

    def test_the_stores_texts_pass(self):
        result = self.run_check(METADATA)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)


if __name__ == "__main__":
    unittest.main()
