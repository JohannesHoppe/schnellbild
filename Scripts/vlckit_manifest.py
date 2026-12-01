#!/usr/bin/env python3
"""Lists the SHA-256 of everything a VLCKit build made, so that two builds
can be compared line by line (Scripts/compare_vlckit_builds.sh).

    vlckit_manifest.py <work dir> <manifest file>

<work dir> is the one Scripts/build_vlckit_lgpl.sh built in. One line per
file, sorted, "<sha256>  <kind> <path>":

- framework: every file of vlckit/build/VLCKit.xcframework (symbolic links as
  "link -> <target>"), what tree_sha256 in fetch_verified.sh hashes
- dist: every file published next to it (dist/)
- library: every static library VLCKit is linked from (VLC's install
  prefix and the contrib prefix), whole
- object: every member of those libraries ("<library>(<member>)", a member
  name that comes twice gets "#<n>"), its contents without the archive's
  header, so a difference shows which object file it is in
"""
import hashlib
import os
import sys


def sha256(data):
    return hashlib.sha256(data).hexdigest()


def file_sha256(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def members(path):
    """(name, contents) of each member of a BSD or GNU ar archive."""
    with open(path, "rb") as f:
        data = f.read()
    if not data.startswith(b"!<arch>\n"):
        return
    pos = 8
    while pos + 60 <= len(data):
        header = data[pos:pos + 60]
        name = header[:16].decode("latin-1").strip()
        size = int(header[48:58].decode("ascii").strip())
        body = data[pos + 60:pos + 60 + size]
        if name.startswith("#1/"):
            length = int(name[3:])
            name = body[:length].rstrip(b"\0").decode("latin-1")
            body = body[length:]
        yield name.rstrip("/"), body
        pos += 60 + size + (size & 1)


def tree(root):
    for folder, dirs, files in os.walk(root):
        dirs.sort()
        for name in sorted(files + [d for d in dirs if os.path.islink(os.path.join(folder, d))]):
            yield os.path.join(folder, name)


def main():
    work, out = sys.argv[1], sys.argv[2]
    lines = []
    framework = os.path.join(work, "vlckit", "build")
    for path in tree(os.path.join(framework, "VLCKit.xcframework")):
        rel = os.path.relpath(path, framework)
        if os.path.islink(path):
            lines.append(f"{sha256(os.readlink(path).encode())}  framework {rel} -> {os.readlink(path)}")
        else:
            lines.append(f"{file_sha256(path)}  framework {rel}")
    dist = os.path.join(work, "dist")
    if os.path.isdir(dist):
        for path in tree(dist):
            lines.append(f"{file_sha256(path)}  dist {os.path.relpath(path, dist)}")
    vlc = os.path.join(work, "vlckit", "libvlc", "vlc")
    roots = [os.path.join(vlc, d) for d in sorted(os.listdir(vlc)) if d.startswith("install-")]
    contrib = os.path.join(vlc, "contrib")
    roots += [os.path.join(contrib, d, "lib") for d in sorted(os.listdir(contrib)) if "-apple-darwin" in d]
    for root in roots:
        for path in tree(root):
            if not path.endswith(".a") or os.path.islink(path):
                continue
            rel = os.path.relpath(path, vlc)
            lines.append(f"{file_sha256(path)}  library {rel}")
            seen = {}
            for name, body in members(path):
                seen[name] = seen.get(name, 0) + 1
                label = name if seen[name] == 1 else f"{name}#{seen[name]}"
                lines.append(f"{sha256(body)}  object {rel}({label})")
    lines.sort(key=lambda line: line[66:])
    with open(out, "w") as f:
        f.write("\n".join(lines) + "\n")


if __name__ == "__main__":
    main()
