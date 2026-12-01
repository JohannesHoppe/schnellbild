#!/usr/bin/env python3
"""Packs a folder into a zip or tar that holds nothing but its contents, so
the same files give the same bytes wherever and whenever it runs
(Scripts/build_vlckit_lgpl.sh: the framework's zip, the contrib downloads' tar).

    pack_tree.py zip|tar <folder> <archive> <date as seconds since 1970>

The folder is stored under its own name (as `ditto -c -k --keepParent` and
`tar -C <parent> <name>` do), its entries in the order of their paths, each
with the given date, its permissions (files 644 or 755, folders 755) and
symbolic links as links; no owner (root in the tar), no access time, no
extended attributes. `ditto -x -k` and `unzip` unpack the zip, `tar` the tar.
"""
import os
import stat
import sys
import tarfile
import time
import zipfile


def entries(folder):
    base = os.path.dirname(folder)
    paths = [folder]
    for parent, dirs, files in os.walk(folder):
        paths += [os.path.join(parent, name) for name in dirs + files]
    paths.sort(key=lambda path: os.path.relpath(path, base).encode())
    for path in paths:
        name = os.path.relpath(path, base)
        if os.path.islink(path):
            yield name, path, "link"
        elif os.path.isdir(path):
            yield name, path, "dir"
        else:
            yield name, path, "file"


def mode(path, kind):
    if kind == "file":
        return 0o755 if os.stat(path).st_mode & 0o111 else 0o644
    return 0o755


def pack_zip(folder, out, date):
    def info(name, bits):
        entry = zipfile.ZipInfo(name, date_time=time.gmtime(date)[:6])
        entry.create_system = 3  # Unix: the mode below is read
        entry.external_attr = bits << 16
        return entry

    with zipfile.ZipFile(out, "w", zipfile.ZIP_DEFLATED, compresslevel=9) as archive:
        for name, path, kind in entries(folder):
            if kind == "link":
                archive.writestr(info(name, stat.S_IFLNK | 0o755), os.readlink(path), zipfile.ZIP_STORED)
            elif kind == "dir":
                archive.writestr(info(name + "/", stat.S_IFDIR | 0o755), b"", zipfile.ZIP_STORED)
            else:
                with open(path, "rb") as f:
                    archive.writestr(info(name, stat.S_IFREG | mode(path, kind)), f.read(), zipfile.ZIP_DEFLATED)


def pack_tar(folder, out, date):
    with tarfile.open(out, "w", format=tarfile.USTAR_FORMAT) as archive:
        for name, path, kind in entries(folder):
            entry = tarfile.TarInfo(name)
            entry.mtime = date
            entry.uid = entry.gid = 0
            entry.uname = "root"
            entry.gname = "wheel"
            entry.mode = mode(path, kind)
            if kind == "link":
                entry.type = tarfile.SYMTYPE
                entry.linkname = os.readlink(path)
                archive.addfile(entry)
            elif kind == "dir":
                entry.type = tarfile.DIRTYPE
                archive.addfile(entry)
            else:
                entry.size = os.path.getsize(path)
                with open(path, "rb") as f:
                    archive.addfile(entry, f)


def main():
    how, folder, out, date = sys.argv[1], os.path.abspath(sys.argv[2]), sys.argv[3], int(sys.argv[4])
    {"zip": pack_zip, "tar": pack_tar}[how](folder, out, date)


if __name__ == "__main__":
    main()
