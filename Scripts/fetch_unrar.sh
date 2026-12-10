#!/bin/bash
# Fetches the OFFICIAL UnRAR source by RARLAB (the RAR author) and vendors it
# into Vendor/unrar, where Package.swift and project.yml compile it into the
# app (Native/CArchives/unrar points there). The same file is kept as an asset
# of this repository's pre-release build-deps, downloaded first, so a build
# doesn't depend on rarlab.com being up. RARLAB publishes no checksum, so
# the SHA-256 is the one of the download that was reviewed when the version
# was pinned; any other content aborts. UnRAR's license (Vendor/unrar/
# license.txt) allows extracting RAR archives freely; it may not be used to
# make a RAR-compatible archiver.
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT="$(pwd)"
source "$ROOT/Scripts/fetch_verified.sh"

# A release, not a beta (version.hpp: RARVER_BETA 0); 7.2.7 is RAR 7.23
VERSION="7.2.7"
# Bumped when the patch below changes, so a vendored copy is made again
PATCHLEVEL="tls2"
URL="$RELEASES/build-deps/unrarsrc-$VERSION.tar.gz"
UPSTREAM_URL="https://www.rarlab.com/rar/unrarsrc-$VERSION.tar.gz"
SHA256="01d903a7dcf413cb2925696d7796e48e38d471f79bfe7ef3ad2aebf6c12dbefd"
# tree_sha256 (fetch_verified.sh) of Vendor/unrar, unpacked and patched; a
# vendored copy is used only while it matches (a changed CI cache or local
# copy is fetched again)
TREE_SHA256="230b500823b93d3a7521b8287f18c9334cb63fcccb6174256bd3d3ce3be9c1cc"

# §2 of UnRAR's license (license.txt), word for word:
#   UnRAR source code may be used in any software to handle
#   RAR archives without limitations free of charge, but cannot be
#   used to develop RAR (WinRAR) compatible archiver and to
#   re-create RAR compression algorithm, which is proprietary.
#   Distribution of modified UnRAR source code in separate form
#   or as a part of other software is permitted, provided that
#   full text of this paragraph, starting from "UnRAR source code"
#   words, is included in license, or in documentation if license
#   is not available, and in source code comments of resulting package.
UNRAR_PARAGRAPH_COMMENT='/*
 * UnRAR source code may be used in any software to handle
 * RAR archives without limitations free of charge, but cannot be
 * used to develop RAR (WinRAR) compatible archiver and to
 * re-create RAR compression algorithm, which is proprietary.
 * Distribution of modified UnRAR source code in separate form
 * or as a part of other software is permitted, provided that
 * full text of this paragraph, starting from "UnRAR source code"
 * words, is included in license, or in documentation if license
 * is not available, and in source code comments of resulting package.
 *
 * (Paragraph 2 of the UnRAR license, license.txt. Schnellbild makes ErrHandler thread_local
 * below: Scripts/fetch_unrar.sh.)
 */'

DEST="$ROOT/Vendor/unrar"
if [ -f "$DEST/.version" ] && [ "$(cat "$DEST/.version")" = "$VERSION+$PATCHLEVEL" ] \
    && [ "$(tree_sha256 "$DEST")" = "$TREE_SHA256" ]; then
    exit 0
fi

TMP="$(mktemp -d)"
# bash 3.2 reports an aborted expansion (an unset variable) as success once an
# EXIT trap runs: the trap fails unless the script got to its end.
trap 'rm -rf "$TMP"; [ -n "${finished:-}" ] || exit 1' EXIT
fetch_verified "UnRAR $VERSION source" "$URL" "$SHA256" "$TMP/unrar.tar.gz" "$UPSTREAM_URL"
tar -xzf "$TMP/unrar.tar.gz" -C "$TMP"
[ -f "$TMP/unrar/dll.hpp" ] || { echo "!! unexpected UnRAR archive layout" >&2; exit 1; }
# One error state per thread: UnRAR keeps one for the process (ErrHandler),
# and the app reads several archives at once: another thread's error (a
# wrong password tried elsewhere, a stopped stream) must not fail this read.
grep -q '^EXTVAR ErrorHandler ErrHandler;$' "$TMP/unrar/global.hpp" || { echo "!! UnRAR's ErrHandler declaration changed" >&2; exit 1; }
# Native/CArchives/rar_shim.cpp declares UnRAR's handle (dll.cpp's DataSet)
# the same way to read the current file's header: it must not have changed.
EXPECTED_DATASET='struct DataSet
{
  CommandData Cmd;
  Archive Arc;
  CmdExtract Extract;
  int OpenMode;
  int HeaderSize;

  DataSet():Arc(&Cmd),Extract(&Cmd) {};
};'
[ "$(sed -n '/^struct DataSet$/,/^};$/p' "$TMP/unrar/dll.cpp" | tr -d '\r')" = "$EXPECTED_DATASET" ] \
    || { echo "!! UnRAR's DataSet in dll.cpp changed: update rar_shim.cpp's copy" >&2; exit 1; }
sed -i.orig 's/^EXTVAR ErrorHandler ErrHandler;$/EXTVAR thread_local ErrorHandler ErrHandler;/' "$TMP/unrar/global.hpp"
rm "$TMP/unrar/global.hpp.orig"
# The changed file carries §2 of UnRAR's license (license.txt) in a comment, as
# §2 asks of modified UnRAR source code: this script, rar_shim.cpp and the
# license file shown in the app carry it too.
{ printf '%s\n' "$UNRAR_PARAGRAPH_COMMENT"; cat "$TMP/unrar/global.hpp"; } > "$TMP/global.hpp"
cat "$TMP/global.hpp" > "$TMP/unrar/global.hpp"
check_tree "UnRAR $VERSION+$PATCHLEVEL" "$TMP/unrar" "$TREE_SHA256"
rm -rf "$DEST"
mkdir -p "$ROOT/Vendor"
mv "$TMP/unrar" "$DEST"
echo "$VERSION+$PATCHLEVEL" > "$DEST/.version"
echo "==> Vendored: $DEST"
finished=1
