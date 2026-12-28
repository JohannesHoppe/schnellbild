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
PATCHLEVEL="source1"
URL="$RELEASES/build-deps/unrarsrc-$VERSION.tar.gz"
UPSTREAM_URL="https://www.rarlab.com/rar/unrarsrc-$VERSION.tar.gz"
SHA256="01d903a7dcf413cb2925696d7796e48e38d471f79bfe7ef3ad2aebf6c12dbefd"
# tree_sha256 (fetch_verified.sh) of Vendor/unrar, unpacked and patched; a
# vendored copy is used only while it matches (a changed CI cache or local
# copy is fetched again)
TREE_SHA256="4d01c0b7cc06f7133d046c90d9c00a377ed029abd3d987afa6ad5d87358c3d76"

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
 * in global.hpp and reads files through sb_file_* in file.cpp: Scripts/fetch_unrar.sh.)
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
# Files are opened, read, sought and closed through rar_shim.cpp's sb_file_*,
# which passes them on to the system, or, for an archive lying inside another
# one, to the app's bytes of it (UnRAR itself only takes file names).
FILE_CPP="$TMP/unrar/file.cpp"
# patch_file <count> <text> <replacement>: fails when the text isn't there that often
patch_file() {
    [ "$(grep -cF "$2" "$FILE_CPP")" = "$1" ] || { echo "!! UnRAR's file.cpp changed: $2" >&2; exit 1; }
    OLD="$2" NEW="$3" perl -pi -e 's/\Q$ENV{OLD}\E/$ENV{NEW}/' "$FILE_CPP"
}
patch_file 1 'int handle=open(NameA.c_str(),flags);' 'off_t handle=sb_file_open(NameA.c_str(),flags);'
patch_file 1 'ssize_t ReadSize=read(hFile,Data,Size);' 'ssize_t ReadSize=sb_file_read(hFile,Data,Size);'
patch_file 1 'lseek(hFile,(off_t)Offset,Method)' 'sb_file_seek(hFile,(off_t)Offset,Method)'
patch_file 1 'lseek(hFile,0,SEEK_CUR)' 'sb_file_seek(hFile,0,SEEK_CUR)'
patch_file 1 'Success=close(hFile)!=-1;' 'Success=sb_file_close(hFile)!=-1;'
patch_file 1 '#include "rar.hpp"' '#include "rar.hpp"
off_t sb_file_open(const char *name,int flags);
ssize_t sb_file_read(off_t file,void *data,size_t size);
off_t sb_file_seek(off_t file,off_t offset,int method);
int sb_file_close(off_t file);'
# The changed files carry §2 of UnRAR's license (license.txt) in a comment, as
# §2 asks of modified UnRAR source code: this script, rar_shim.cpp and the
# license file shown in the app carry it too.
{ printf '%s\n' "$UNRAR_PARAGRAPH_COMMENT"; cat "$TMP/unrar/global.hpp"; } > "$TMP/global.hpp"
cat "$TMP/global.hpp" > "$TMP/unrar/global.hpp"
{ printf '%s\n' "$UNRAR_PARAGRAPH_COMMENT"; cat "$FILE_CPP"; } > "$TMP/file.cpp"
cat "$TMP/file.cpp" > "$FILE_CPP"
check_tree "UnRAR $VERSION+$PATCHLEVEL" "$TMP/unrar" "$TREE_SHA256"
rm -rf "$DEST"
mkdir -p "$ROOT/Vendor"
mv "$TMP/unrar" "$DEST"
echo "$VERSION+$PATCHLEVEL" > "$DEST/.version"
echo "==> Vendored: $DEST"
finished=1
