"""Tests of the checks that keep GPL code out of VLCKit
(Scripts/vlckit_licenses.py, Scripts/vlckit_contrib.py), on made-up symbol
tables and sources shaped like the real ones.

    python3 -I -m unittest discover -s Scripts/tests
"""
import importlib.util
import os
import tempfile
import unittest

SCRIPTS = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def load(name):
    spec = importlib.util.spec_from_file_location(name, os.path.join(SCRIPTS, name + ".py"))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


licenses = load("vlckit_licenses")
contrib = load("vlckit_contrib")

GPL2_HEADER = """/*
 *  libzvbi - Teletext packet decoder, packet 8/30
 *
 *  This program is free software; you can redistribute it and/or modify
 *  it under the terms of the GNU General Public License version 2 as
 *  published by the Free Software Foundation.
 */
"""
LGPL_HEADER = """/*
 * This file is part of FFmpeg.
 *
 * FFmpeg is free software; you can redistribute it and/or
 * modify it under the terms of the GNU Lesser General Public
 * License as published by the Free Software Foundation; either
 * version 2.1 of the License, or (at your option) any later version.
 */
"""
DUAL_HEADER = """/*
 * Redistribution and use in source and binary forms, with or without
 * modification, are permitted provided that the following conditions are met:
 * ...
 * ALTERNATIVELY, this product may be distributed under the terms of
 * the GNU General Public License, in which case the provisions of the GPL are
 * required INSTEAD OF the above restrictions.
 */
"""


class GPLSymbols(unittest.TestCase):
    """vlckit_licenses.py --no-gpl: the symbols of GPL code in the binary."""

    def test_zvbi_and_ffmpegs_gpl_files_are_found(self):
        nm = """0000000000099874 T _vbi_decode_vps_pdc
00000000015656c4 T _vbi_decode_teletext_8302_pdc
0000000001378284 t _vlc_entry__codec_libzvbi
0000000000a19aa0 T _ff_ac3_exponent_min_neon
00000000007bfd60 t _ff_crc32_aarch64
0000000000a19aa0 T _ff_h264_idct_add_neon""".splitlines()
        found = licenses.gpl_symbols(nm)
        self.assertEqual(sorted(found["libzvbi"]),
                         ["_vbi_decode_teletext_8302_pdc", "_vbi_decode_vps_pdc", "_vlc_entry__codec_libzvbi"])
        # Whole names count also when the linker made them local
        self.assertEqual(sorted(found["FFmpeg (GPL files)"]), ["_ff_ac3_exponent_min_neon", "_ff_crc32_aarch64"])

    def test_local_names_that_only_look_like_a_gpl_librarys_api_are_not(self):
        nm = """0000000001a5e8d0 s _mpeg2_class
0000000000b6d060 t _dca_parse
0000000000b5b7b8 T _avpriv_dca_convert_bitstream
0000000000000000 U _vbi_decode_vps_pdc""".splitlines()
        self.assertEqual(licenses.gpl_symbols(nm), {})

    def test_vlcs_own_yadif_is_found_even_as_a_local_symbol(self):
        found = licenses.gpl_symbols(["0000 t _yadif_filter_line_c", "0000 t _RenderYadif",
                                      "0000 t _RenderX"])
        self.assertEqual(found, {"Yadif (VLC's deinterlace)": ["_yadif_filter_line_c", "_RenderYadif"]})

    def test_an_external_mpeg2_or_x264_function_is_found(self):
        found = licenses.gpl_symbols(["0000 T _mpeg2_init", "0000 T _x264_encoder_open_164"])
        self.assertEqual(set(found), {"libmpeg2", "x264"})


class ModuleLicences(unittest.TestCase):
    """vlckit_licenses.py --no-gpl: every module states the LGPL."""

    def test_a_module_with_any_other_licence_text_fails(self):
        found = {"codec_a": "GNU Lesser General Public License", "codec_b": "GPLv2",
                 "codec_c": "", "codec_d": "Copyright (C) VideoLAN", "codec_e": "unknown",
                 "codec_f": "GNU General Public License"}
        self.assertEqual(licenses.not_lgpl(found), ["codec_b", "codec_c", "codec_d", "codec_e", "codec_f"])


class Headers(unittest.TestCase):
    """vlckit_contrib.states_gpl: a source file's licence header."""

    def test_gpl_alone(self):
        self.assertTrue(contrib.states_gpl(GPL2_HEADER))
        self.assertTrue(contrib.states_gpl("// SPDX-License-Identifier: GPL-2.0-or-later\n"))
        self.assertTrue(contrib.states_gpl("/* SPDX-License-Identifier: AGPL-3.0-only */\n"))
        self.assertTrue(contrib.states_gpl("under the terms of the GNU Affero General Public License"))

    def test_lgpl_permissive_and_dual(self):
        self.assertFalse(contrib.states_gpl(LGPL_HEADER))
        self.assertFalse(contrib.states_gpl("under the terms of the GNU Library General Public License"))
        self.assertFalse(contrib.states_gpl(DUAL_HEADER))
        self.assertFalse(contrib.states_gpl("// SPDX-License-Identifier: LGPL-2.1-or-later\n"))
        self.assertFalse(contrib.states_gpl("/* SPDX-License-Identifier: BSD-3-Clause OR GPL-2.0 */\n"))
        self.assertFalse(contrib.states_gpl("// SPDX-License-Identifier: MIT\n"))
        self.assertFalse(contrib.states_gpl("/* Copyright (c) 2016, Alliance for Open Media. */\n"))

    def test_gpl_headers_written_otherwise_are_found(self):
        self.assertTrue(contrib.states_gpl("// SPDX-License-Identifier: GPL-2.0-only OR GPL-3.0-only\n"))
        self.assertTrue(contrib.states_gpl("/*\n * under the terms of the GNU General\n * Public License version 2\n */\n"))
        self.assertTrue(contrib.states_gpl("/*\n *  GNU GENERAL PUBLIC LICENSE, version 2\n */\n"))
        self.assertTrue(contrib.states_gpl("/* Licensed under the GPLv2 */\n"))
        self.assertTrue(contrib.states_gpl("/* This code is GPL 2 or 3, at your choice. */\n"))
        self.assertTrue(contrib.states_gpl(GPL2_HEADER + "/* Alternatively, use the table below. */\n"))
        self.assertFalse(contrib.states_gpl("#if CONFIG_GPL\n/* --enable-gpl */\n"))
        self.assertFalse(contrib.states_gpl("/* SPDX-License-Identifier: (GPL-2.0 OR MIT) */\n"))
        self.assertFalse(contrib.states_gpl("/* Dual licensed under the GPL v2 or the MIT license */\n"))

    def test_any_later_version_is_no_choice_of_another_licence(self):
        # "or (at your option) any later version" picks a version of the GPL;
        # the code below a header (an #include <zlib.h>) names no licence
        gpl2_or_later = ("/*\n * it under the terms of the GNU General Public License as published by\n"
                         " * the Free Software Foundation; either version 2 of the License, or\n"
                         " * (at your option) any later version.\n */\n")
        self.assertTrue(contrib.states_gpl(gpl2_or_later))
        self.assertTrue(contrib.states_gpl(gpl2_or_later + "#include <zlib.h>\n"))
        self.assertTrue(contrib.states_gpl(gpl2_or_later + "/* Mostly BSD-style bit twiddling. */\n"))
        # A commercial licence is none Schnellbild holds
        self.assertTrue(contrib.states_gpl(gpl2_or_later + " * This program is also available under a commercial proprietary license.\n"))
        self.assertTrue(contrib.states_gpl("/* Licensed under the GPL v2; alternatively under a commercial licence. */\n"))
        # A choice of another, free licence stays one
        self.assertFalse(contrib.states_gpl("/* Under the GPL v2 or, at your option, the MIT license. */\n"))


class Members(unittest.TestCase):
    def test_archive_members_keep_two_of_one_name_apart(self):
        nm = """
/x/lib/libavutil.a(crc.o):
0000000000000000 T _av_crc
0000000000000000 U _memcpy

/x/lib/libavutil.a(crc.o):
0000000000000000 T _ff_crc32_aarch64
"""
        self.assertEqual(contrib.archive_members(nm), [("crc.o", ["_av_crc"]), ("crc.o", ["_ff_crc32_aarch64"])])

    def test_archive_members_as_xcodes_nm_writes_them(self):
        nm = """
adler32.c.o:
0000000000000330 T _adler32

crc.o:
0000000000000000 T _av_crc
"""
        self.assertEqual(contrib.archive_members(nm), [("adler32.c.o", ["_adler32"]), ("crc.o", ["_av_crc"])])

    def test_the_names_an_object_can_come_from(self):
        self.assertEqual(contrib.member_stems("packet-830.o")[0], "packet-830")
        self.assertIn("packet-830", contrib.member_stems("libzvbi_la-packet-830.o"))
        self.assertEqual(contrib.member_stems("arena.cc.o")[0], "arena")
        self.assertIn("cdef_tmpl", contrib.member_stems("src_cdef_tmpl.c.o"))


class Contrib(unittest.TestCase):
    """vlckit_contrib.check and write_licences on a contrib tree made here."""

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        root = self.temp.name
        self.vlc = os.path.join(root, "vlc")
        self.build = os.path.join(self.vlc, "contrib", "contrib-aarch64")
        self.lib = os.path.join(self.vlc, "contrib", "aarch64-apple-darwin", "lib")
        os.makedirs(self.lib)

        def write(path, text):
            os.makedirs(os.path.dirname(path), exist_ok=True)
            with open(path, "w") as f:
                f.write(text)
        self.write = write
        # FFmpeg: two crc.o, one LGPL C, one GPL assembly
        write(os.path.join(self.vlc, "contrib", "src", "ffmpeg", "rules.mak"), ".ffmpeg: ffmpeg\n")
        ffmpeg = os.path.join(self.build, "ffmpeg")
        write(os.path.join(ffmpeg, "COPYING.LGPLv2.1"), "GNU LESSER GENERAL PUBLIC LICENSE\n")
        write(os.path.join(ffmpeg, "libavutil", "crc.c"), LGPL_HEADER + "uint32_t av_crc(void) {}\n")
        write(os.path.join(ffmpeg, "libavutil", "aarch64", "crc.S"),
              GPL2_HEADER + "function ff_crc32_aarch64, export=1\n")
        # FreeType: its folder named otherwise than its package, its licence in docs
        write(os.path.join(self.vlc, "contrib", "src", "freetype2", "rules.mak"),
              "freetype: freetype-2.14.tar.xz .sum-freetype2\n.freetype2: freetype crossfile.meson\n")
        freetype = os.path.join(self.build, "freetype")
        write(os.path.join(freetype, "LICENSE.TXT"), "FREETYPE LICENSES\n")
        for extra in contrib.EXTRA_LICENCE_FILES["freetype2"]:
            write(os.path.join(freetype, extra), "The FreeType Project LICENSE\n")
        write(os.path.join(freetype, "include", "freetype", "freetype.h"), "/*\n * Copyright (C) 1996-2026 by\n */\n")
        write(os.path.join(freetype, "src", "base", "ftinit.c"), "/* FreeType Project License */\nvoid FT_Init_FreeType(void) {}\n")
        for name in ("libavutil.a", "libfreetype.a"):
            write(os.path.join(self.lib, name), "")
        self.nm = {
            "libavutil.a": "\n/l/libavutil.a(crc.o):\n0 T _av_crc\n\n/l/libavutil.a(crc.o):\n0 T _ff_crc32_aarch64\n",
            "libfreetype.a": "\n/l/libfreetype.a(src_base_ftinit.c.o):\n0 T _FT_Init_FreeType\n",
            "libzvbi.a": "\n/l/libzvbi.a(packet-830.o):\n0 T _vbi_decode_vps_pdc\n",
            "libnew.a": "\n/l/libnew.a(new.o):\n0 T _new_function\n",
        }

    def tearDown(self):
        self.temp.cleanup()

    def run_check(self, binary, names=("libavutil.a", "libfreetype.a")):
        libraries = [os.path.join(self.lib, n) for n in names]
        return contrib.check(self.vlc, set(binary), libraries, self.build,
                             nm_archive=lambda path: self.nm[os.path.basename(path)])

    def test_a_linked_object_from_a_gpl_source_fails(self):
        problems, packages, _ = self.run_check({"_av_crc", "_ff_crc32_aarch64", "_FT_Init_FreeType"})
        self.assertEqual(len(problems), 1, problems)
        self.assertIn("libavutil.a(crc.o)", problems[0])
        self.assertIn("libavutil/aarch64/crc.S states the GPL", problems[0])
        self.assertEqual(dict(packages), {"ffmpeg": ["libavutil.a"], "freetype2": ["libfreetype.a"]})

    def test_a_gpl_object_not_in_the_binary_passes(self):
        problems, _, report = self.run_check({"_av_crc", "_FT_Init_FreeType"})
        self.assertEqual(problems, [])
        self.assertIn("libavutil.a(crc.o) ffmpeg/libavutil/crc.c", report)
        self.assertIn("libfreetype.a(src_base_ftinit.c.o) freetype2/src/base/ftinit.c", report)

    def test_two_sources_of_one_name_built_at_two_depths_are_both_checked(self):
        # An archive names both objects foo.o: the GPL one in libavcodec
        # mustn't be taken for the deeper LGPL one
        ffmpeg = os.path.join(self.build, "ffmpeg")
        self.write(os.path.join(ffmpeg, "libavcodec", "foo.c"), GPL2_HEADER + "void ff_foo(void) {}\n")
        self.write(os.path.join(ffmpeg, "libavcodec", "aarch64", "foo.S"), LGPL_HEADER + "function ff_foo_neon, export=1\n")
        self.write(os.path.join(ffmpeg, "libavcodec", "foo.o"), "")
        self.write(os.path.join(ffmpeg, "libavcodec", "aarch64", "foo.o"), "")
        self.write(os.path.join(self.lib, "libavcodec.a"), "")
        self.nm["libavcodec.a"] = "\n/l/libavcodec.a(foo.o):\n0 T _ff_foo\n\n/l/libavcodec.a(foo.o):\n0 T _ff_foo_neon\n"
        problems, _, report = self.run_check({"_ff_foo", "_ff_foo_neon"}, names=("libavcodec.a",))
        self.assertTrue(any("ffmpeg/libavcodec/foo.c states the GPL" in p for p in problems), problems)
        self.assertIn("libavcodec.a(foo.o) ffmpeg/libavcodec/aarch64/foo.S", report)

    def test_a_gpl_source_that_doesnt_name_its_symbol_is_checked(self):
        # Two foo.o in the archive: the LGPL C file names ff_foo_neon (it
        # points at it), the GPL assembly makes the name through a macro
        ffmpeg = os.path.join(self.build, "ffmpeg")
        self.write(os.path.join(ffmpeg, "libavcodec", "foo.c"), LGPL_HEADER + "void ff_foo_init(void) { f = ff_foo_neon; }\n")
        self.write(os.path.join(ffmpeg, "libavcodec", "foo.S"), GPL2_HEADER + "function ff_\\name\\()_neon\n")
        self.write(os.path.join(ffmpeg, "libavcodec", "foo.o"), "")
        self.write(os.path.join(self.lib, "libavcodec.a"), "")
        self.nm["libavcodec.a"] = "\n/l/libavcodec.a(foo.o):\n0 T _ff_foo_init\n\n/l/libavcodec.a(foo.o):\n0 T _ff_foo_neon\n"
        problems, _, _ = self.run_check({"_ff_foo_init", "_ff_foo_neon"}, names=("libavcodec.a",))
        self.assertTrue(any("ffmpeg/libavcodec/foo.S states the GPL" in p for p in problems), problems)

    def test_lames_fft_which_names_the_gpl_only_for_its_history_passes(self):
        # Its header: "a derivative of a routine I once authored and
        # released under the GPL"; another file saying the same fails
        history = ("/*\n** it is kind of a derivative of a routine I once authored and\n"
                   "**       released under the GPL, so it may fall under the free software\n*/\n")
        self.assertTrue(contrib.states_gpl(history))
        self.write(os.path.join(self.vlc, "contrib", "src", "lame", "rules.mak"), ".lame: lame\n")
        lame = os.path.join(self.build, "lame")
        self.write(os.path.join(lame, "COPYING"), "GNU LIBRARY GENERAL PUBLIC LICENSE\n")
        self.write(os.path.join(lame, "libmp3lame", "fft.c"), history + "void fht(void) {}\n")
        self.write(os.path.join(lame, "libmp3lame", "other.c"), history + "void other(void) {}\n")
        self.write(os.path.join(self.lib, "libmp3lame.a"), "")
        self.nm["libmp3lame.a"] = "\n/l/libmp3lame.a(fft.o):\n0 T _fht\n\n/l/libmp3lame.a(other.o):\n0 T _other\n"
        problems, _, _ = self.run_check({"_fht"}, names=("libmp3lame.a",))
        self.assertEqual(problems, [])
        problems, _, _ = self.run_check({"_fht", "_other"}, names=("libmp3lame.a",))
        self.assertEqual(len(problems), 1, problems)
        self.assertIn("lame/libmp3lame/other.c states the GPL", problems[0])

    def test_a_built_gpl_source_of_the_same_name_not_linked_passes(self):
        # Both crc.o built, only the C one's object in the binary
        ffmpeg = os.path.join(self.build, "ffmpeg")
        self.write(os.path.join(ffmpeg, "libavutil", "crc.o"), "")
        self.write(os.path.join(ffmpeg, "libavutil", "aarch64", "crc.o"), "")
        self.nm["libavutil.a"] = "\n/l/libavutil.a(crc.o):\n0 T _av_crc\n"
        problems, _, report = self.run_check({"_av_crc", "_FT_Init_FreeType"})
        self.assertEqual(problems, [])
        self.assertIn("libavutil.a(crc.o) ffmpeg/libavutil/crc.c", report)

    def test_a_source_whose_object_was_built_elsewhere_isnt_taken(self):
        # tests/checkasm/ac3dsp.c names the library's function too, but only
        # libavcodec/ac3dsp.o was built
        ffmpeg = os.path.join(self.build, "ffmpeg")
        self.write(os.path.join(ffmpeg, "libavcodec", "ac3dsp.c"), LGPL_HEADER + "void ff_ac3dsp_init(void) {}\n")
        self.write(os.path.join(ffmpeg, "tests", "checkasm", "ac3dsp.c"), GPL2_HEADER + "ff_ac3dsp_init();\n")
        self.write(os.path.join(ffmpeg, "libavcodec", "ac3dsp.o"), "")
        self.write(os.path.join(self.lib, "libavcodec.a"), "")
        self.nm["libavcodec.a"] = "\n/l/libavcodec.a(ac3dsp.o):\n0 T _ff_ac3dsp_init\n"
        problems, _, report = self.run_check({"_ff_ac3dsp_init"}, names=("libavcodec.a",))
        self.assertEqual(problems, [])
        self.assertIn("libavcodec.a(ac3dsp.o) ffmpeg/libavcodec/ac3dsp.c", report)

    def test_no_object_found_at_all_fails(self):
        problems, _, _ = self.run_check({"_something_else"})
        self.assertEqual(problems, ["no object of any library found in the binary: the symbols weren't read"])

    def test_zvbi_and_an_unknown_library_fail(self):
        problems, _, _ = self.run_check({"_vbi_decode_vps_pdc", "_new_function"}, names=("libzvbi.a", "libnew.a"))
        self.assertEqual(len(problems), 2, problems)
        self.assertTrue(any(p.startswith("libzvbi.a: never to be linked") for p in problems))
        self.assertTrue(any(p.startswith("libnew.a: not one of LIBRARIES") for p in problems))

    def test_an_object_whose_source_isnt_there_fails(self):
        self.nm["libfreetype.a"] = "\n/l/libfreetype.a(ftgone.o):\n0 T _FT_Gone\n"
        problems, _, _ = self.run_check({"_FT_Gone"}, names=("libfreetype.a",))
        self.assertEqual(len(problems), 1)
        self.assertIn("its source not found", problems[0])

    def test_the_licences_have_a_section_per_library_with_its_texts(self):
        out = os.path.join(self.temp.name, "licences.txt")
        packages = {"ffmpeg": ["libavutil.a"], "freetype2": ["libfreetype.a"]}
        missing = contrib.write_licences(out, self.vlc, self.build, packages, ["libavutil.a", "libfreetype.a"],
                                         ("3.7.5", "3.0.24"))
        self.assertEqual(missing, [])
        with open(out) as f:
            text = f.read()
        self.assertTrue(text.startswith("Third-party libraries in VLCKit 3.7.5 (libVLC 3.0.24), built by"))
        self.assertIn("  libfreetype.a (freetype2)\n", text)
        rule = "=" * 80
        self.assertIn(f"{rule}\nffmpeg\n{rule}\n--- COPYING.LGPLv2.1\nGNU LESSER", text)
        # The credit the FreeType License asks for, with the version's year
        self.assertIn(f"{rule}\nfreetype2\n{rule}\nPortions of this software are copyright © 2026 The FreeType Project"
                      " (https://freetype.org). All rights reserved.\n\n--- LICENSE.TXT\n", text)
        self.assertIn("--- docs/FTL.TXT\nThe FreeType Project LICENSE", text)

    def test_a_library_without_a_licence_file_is_reported(self):
        os.remove(os.path.join(self.build, "freetype", "docs", "FTL.TXT"))
        os.remove(os.path.join(self.build, "ffmpeg", "COPYING.LGPLv2.1"))
        out = os.path.join(self.temp.name, "licences.txt")
        missing = contrib.write_licences(out, self.vlc, self.build,
                                         {"ffmpeg": ["libavutil.a"], "freetype2": ["libfreetype.a"]},
                                         ["libavutil.a", "libfreetype.a"], ("3.7.5", "3.0.24"))
        self.assertEqual(missing, ["ffmpeg", "freetype2"])


YADIF_HEADER = """/*
 * Copyright (C) 2006 Michael Niedermayer <michaelni@gmx.at>
 *
 * This file is part of FFmpeg.
 *
 * FFmpeg is free software; you can redistribute it and/or modify
 * it under the terms of the GNU General Public License as published by
 * the Free Software Foundation; either version 2 of the License, or
 * (at your option) any later version.
 */
"""


class VLCObjects(unittest.TestCase):
    """vlckit_contrib.check_vlc on a VLC build made here: the install folder
    with the plugin archives buildMobileVLCKit.sh links and the build folder
    with the dependency files the compiler wrote."""

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.vlc = os.path.join(self.temp.name, "vlc")
        self.plugins = os.path.join(self.vlc, "install-MacOSXOS", "arm64", "lib", "vlc", "plugins")
        self.build = os.path.join(self.vlc, "build-MacOSXOS", "arm64")
        os.makedirs(self.plugins)

        def write(path, text):
            os.makedirs(os.path.dirname(path), exist_ok=True)
            with open(path, "w") as f:
                f.write(text)
        self.write = write
        deinterlace = os.path.join(self.vlc, "modules", "video_filter", "deinterlace")
        write(os.path.join(deinterlace, "deinterlace.c"), LGPL_HEADER + "vlc_module_begin()\n")
        write(os.path.join(deinterlace, "algo_yadif.c"), LGPL_HEADER + '#include "yadif.h"\n')
        write(os.path.join(deinterlace, "yadif.h"), YADIF_HEADER + "static void yadif_filter_line_c(void) {}\n")
        write(os.path.join(self.vlc, "include", "vlc_common.h"), LGPL_HEADER)
        write(os.path.join(self.vlc, "modules", "codec", "telx.c"), LGPL_HEADER + "vlc_module_begin()\n")
        for name in ("libdeinterlace_plugin.a", "libtelx_plugin.a"):
            write(os.path.join(self.plugins, name), "")
        # The deps as clang writes them with -MD -MP: absolute paths from
        # VLC's configure, the SDK's headers outside the tree
        deps = os.path.join(self.build, "modules", "video_filter", "deinterlace", ".deps")
        common = os.path.join(self.vlc, "include", "vlc_common.h")
        write(os.path.join(deps, "libdeinterlace_plugin_la-deinterlace.Plo"),
              f"video_filter/deinterlace/libdeinterlace_plugin_la-deinterlace.lo: \\\n"
              f"  {deinterlace}/deinterlace.c {common} \\\n  /Applications/Xcode.app/SDK/usr/include/stdio.h\n"
              f"{common}:\n/Applications/Xcode.app/SDK/usr/include/stdio.h:\n")
        write(os.path.join(deps, "libdeinterlace_plugin_la-algo_yadif.Plo"),
              f"video_filter/deinterlace/libdeinterlace_plugin_la-algo_yadif.lo: \\\n"
              f"  {deinterlace}/algo_yadif.c {deinterlace}/yadif.h \\\n  {common}\n"
              f"{deinterlace}/yadif.h:\n{common}:\n")
        # Relative paths, from the folder the compiler ran in (modules/)
        write(os.path.join(self.build, "modules", "codec", ".deps", "libtelx_plugin_la-telx.Plo"),
              "codec/libtelx_plugin_la-telx.lo: ../../../modules/codec/telx.c ../../../include/vlc_common.h\n")
        self.nm = {
            "libdeinterlace_plugin.a": ("\n/p/libdeinterlace_plugin.a(libdeinterlace_plugin_la-deinterlace.o):\n"
                                        "0 T _vlc_entry__video_filter_deinterlace_libdeinterlace\n\n"
                                        "/p/libdeinterlace_plugin.a(libdeinterlace_plugin_la-algo_yadif.o):\n"
                                        "0 T _RenderYadif\n"),
            "libtelx_plugin.a": "\n/p/libtelx_plugin.a(libtelx_plugin_la-telx.o):\n0 T _vlc_entry__codec_telx\n",
        }

    def tearDown(self):
        self.temp.cleanup()

    def run_check(self, binary):
        archives = contrib.vlc_archives(self.vlc)
        return contrib.check_vlc(self.vlc, set(binary), archives, contrib.dependency_files(self.vlc),
                                 nm_archive=lambda path: self.nm[os.path.basename(path)])

    def test_the_archives_are_those_buildmobilevlckit_links(self):
        core = os.path.join(self.vlc, "install-MacOSXOS", "arm64", "lib")
        self.write(os.path.join(core, "libvlccore.a"), "")
        self.write(os.path.join(self.plugins, "video_filter", "librotate_plugin.a"), "")
        names = [os.path.relpath(a, core) for a in contrib.vlc_archives(self.vlc)]
        self.assertEqual(names, ["libvlccore.a", "vlc/plugins/libdeinterlace_plugin.a", "vlc/plugins/libtelx_plugin.a"])

    def test_a_gpl_header_an_lgpl_module_includes_fails(self):
        # The module states the LGPL (its .c files), yadif.h the GPL
        problems, report = self.run_check({"_vlc_entry__video_filter_deinterlace_libdeinterlace",
                                           "_vlc_entry__codec_telx"})
        self.assertEqual(problems, ["libdeinterlace_plugin.a(libdeinterlace_plugin_la-algo_yadif.o): made from "
                                    "vlc/modules/video_filter/deinterlace/yadif.h, which states the GPL"])
        self.assertIn("libdeinterlace_plugin.a: 2 objects, made from 4 files of VLC's tree", report)
        # The SDK's headers are not VLC's
        self.assertFalse(any("stdio.h" in line for line in report), report)

    def test_an_object_is_traced_in_its_own_librarys_folder(self):
        # VLC's own objects of one name: src/misc/stats.c in libvlccore, a
        # GPL module's modules/misc/stats.c elsewhere; libtool's renamed
        # duplicates (lt1-item.o) by their own name; a plugin's dummy.o in its
        # module's folder, not another module's
        core = os.path.join(self.vlc, "install-MacOSXOS", "arm64", "lib")
        self.write(os.path.join(core, "libvlccore.a"), "")
        self.write(os.path.join(self.plugins, "libmux_dummy_plugin.a"), "")
        for path, header in (("src/misc/stats.c", LGPL_HEADER), ("modules/misc/stats.c", YADIF_HEADER),
                             ("src/input/item.c", LGPL_HEADER), ("modules/mux/dummy.c", LGPL_HEADER),
                             ("modules/control/dummy.c", YADIF_HEADER)):
            self.write(os.path.join(self.vlc, path), header)
        for folder, name, source in (("src/misc", "stats", "src/misc/stats.c"),
                                     ("modules/misc", "stats", "modules/misc/stats.c"),
                                     ("src/input", "item", "src/input/item.c"),
                                     ("modules/mux", "dummy", "modules/mux/dummy.c"),
                                     ("modules/control", "dummy", "modules/control/dummy.c")):
            self.write(os.path.join(self.build, folder, ".deps", name + ".Plo"),
                       f"{name}.lo: {os.path.join(self.vlc, source)}\n")
        self.nm["libvlccore.a"] = ("\n/p/libvlccore.a(stats.o):\n0 T _vlc_stats\n\n"
                                   "/p/libvlccore.a(lt1-item.o):\n0 T _input_item_New\n")
        self.nm["libmux_dummy_plugin.a"] = "\n/p/libmux_dummy_plugin.a(dummy.o):\n0 T _vlc_entry__mux_dummy\n"
        problems, report = self.run_check({"_vlc_stats", "_vlc_entry__mux_dummy", "_vlc_entry__codec_telx"})
        self.assertEqual(problems, [])
        self.assertIn("  vlc/src/misc/stats.c", report)
        self.assertIn("  vlc/src/input/item.c", report)
        self.assertIn("  vlc/modules/mux/dummy.c", report)

    def test_bisons_skeleton_exception_is_no_gpl(self):
        header = ("/* A Bison parser, made by GNU Bison 3.8.2.  */\n/* This program is free software: you can "
                  "redistribute it and/or modify it under the terms of the GNU General Public License as published "
                  "by the Free Software Foundation, either version 3 of the License, or (at your option) any later "
                  "version.  */\n/* As a special exception, you may create a larger work that contains part or all "
                  "of the Bison parser skeleton and distribute that work under terms of your choice */\n")
        self.assertFalse(contrib.states_gpl(header))

    def test_relative_paths_are_read_from_where_the_compiler_ran(self):
        problems, report = self.run_check({"_vlc_entry__codec_telx"})
        self.assertEqual(problems, [])
        self.assertIn("libtelx_plugin.a: 1 objects, made from 2 files of VLC's tree", report)
        self.assertIn("  vlc/modules/codec/telx.c", report)

    def test_a_module_built_without_the_gpl_header_passes(self):
        # What Scripts/vlc-patches/0009 makes of it: no Yadif in the module
        self.write(os.path.join(self.build, "modules", "video_filter", "deinterlace", ".deps",
                                "libdeinterlace_plugin_la-algo_yadif.Plo"), "# dummy\n")
        self.nm["libdeinterlace_plugin.a"] = self.nm["libdeinterlace_plugin.a"].split("\n\n/p/")[0] + "\n"
        problems, _ = self.run_check({"_vlc_entry__video_filter_deinterlace_libdeinterlace"})
        self.assertEqual(problems, [])

    def test_an_object_without_its_dependency_file_fails(self):
        os.remove(os.path.join(self.build, "modules", "video_filter", "deinterlace", ".deps",
                               "libdeinterlace_plugin_la-deinterlace.Plo"))
        problems, _ = self.run_check({"_vlc_entry__video_filter_deinterlace_libdeinterlace"})
        self.assertIn("libdeinterlace_plugin.a(libdeinterlace_plugin_la-deinterlace.o): linked, no dependency "
                      "file .deps/libdeinterlace_plugin_la-deinterlace.Plo in VLC's build names what it was made from",
                      problems)

    def test_plain_assembly_without_a_dependency_file_is_checked_by_its_source(self):
        self.write(os.path.join(self.vlc, "modules", "codec", "arm_neon", "copy.s"), GPL2_HEADER + "copy:\n")
        self.nm["libtelx_plugin.a"] += "\n/p/libtelx_plugin.a(copy.o):\n0 T _copy\n"
        problems, _ = self.run_check({"_vlc_entry__codec_telx"})
        self.assertEqual(problems, ["libtelx_plugin.a(copy.o): made from vlc/modules/codec/arm_neon/copy.s, "
                                    "which states the GPL"])

    def test_a_file_a_dependency_file_names_that_isnt_there_fails(self):
        os.remove(os.path.join(self.vlc, "include", "vlc_common.h"))
        problems, _ = self.run_check({"_vlc_entry__codec_telx"})
        self.assertEqual(len(problems), 1, problems)
        self.assertIn("../../../include/vlc_common.h, named by build-MacOSXOS/arm64/modules/codec/.deps/"
                      "libtelx_plugin_la-telx.Plo, isn't there", problems[0])

    def test_a_module_not_in_the_binary_and_no_module_at_all(self):
        problems, report = self.run_check({"_vlc_entry__codec_telx"})
        self.assertFalse(any("deinterlace" in line for line in problems + report))
        problems, _ = self.run_check({"_something_else"})
        self.assertEqual(problems, ["no object of VLC's own libraries found in the binary: the symbols weren't read"])
        problems, _ = contrib.check_vlc(self.vlc, set(), [], {})
        self.assertEqual(problems, ["no library of VLC's own found in its install folders (install-*/*/lib)"])

    def test_the_dependency_files_rules(self):
        path = os.path.join(self.temp.name, "x.Plo")
        self.write(path, "a.lo: a.c dir\\ with\\ space/b.h \\\n c.h\nb.h:\n# dummy\n")
        self.assertEqual(contrib.dependencies(path), ["a.c", "dir with space/b.h", "c.h"])


class Audit(unittest.TestCase):
    def test_no_library_is_both_audited_and_forbidden(self):
        self.assertEqual(set(contrib.LIBRARIES) & set(contrib.FORBIDDEN), set())
        self.assertIn("libzvbi.a", contrib.FORBIDDEN)

    def test_teletext_stays_through_vlcs_own_decoder(self):
        self.assertIn("codec_telx", licenses.REQUIRED)


if __name__ == "__main__":
    unittest.main()
