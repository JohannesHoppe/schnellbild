#!/usr/bin/env python3
"""Makes the website's icons and screenshot variants and guides through its link
preview images (docs/).

Icons, from Resources/icon_1024.png with macOS's `sips` (no other tools):

    python3 Scripts/make_site_images.py icons

    docs/favicon.ico            16, 32 and 48 px (PNG images in an ICO container)
    docs/favicon-16.png, -32    the PNG favicons
    docs/apple-touch-icon.png   180 px, the icon's middle 80 % so it has no
                                transparent corners (iOS fills them black)
    docs/icon-192.png, -512     for site.webmanifest (Android, Chrome)
    docs/icon-64.png, .webp     the bar's icon (32 px at 2x)
    docs/icon.webp              256 px for the home page (docs/icon.png the fallback)
    Resources/icon-256.png      256 px for the README

Screenshots. The originals are the PNGs screenshots.yml takes (2144 × 1504
with the window's shadow on transparent ground, two pixels a point as on a
Retina display: SHOT_SCALE). They stay out of the repository: each round of
screenshots is a pre-release screenshots-<date> with one zip per language
(screenshots-<lang>.zip, the artifact's PNGs as taken), named with its SHA-256
in Scripts/screenshots.env, and lies unpacked in build/screenshots/<lang>/:

    python3 Scripts/make_site_images.py publish <folder> …   the artifacts' folders
                                   (screenshots-<lang> or <lang>): the pre-release,
                                   Scripts/screenshots.env and build/screenshots
    Scripts/fetch_screenshots.sh   build/screenshots from the pre-release
                                   Scripts/screenshots.env names

The repository holds what the website and the README show, WebP variants made
from the originals, so a phone loads a small file and a Retina screen the full
width:

    python3 Scripts/make_site_images.py shots

    docs/screenshots/sized/<name>-<width>.<hash>.webp   cwebp, quality 90, lossless alpha,
                                                        sharp RGB→YUV

for the widths in SHOT_WIDTHS below the original's own and the original's own
width, of the pictures the website shows (HERO_SHOT, GLOBE_SHOT, VIEW_SHOTS,
FEATURE_SHOTS) in every language that has them; of every other English one
only the original's own width, which the README shows (`shots` writes its
links; the README draws them 460 to 820 points wide). <hash>
is the start of the original's SHA-256, so a changed original gets new variants
and a browser never keeps an old one. Variants that exist are kept; those of
originals that are gone or changed are deleted. The page offers the variants
through picture, srcset and sizes (Scripts/build_site.py), the widest as the
img's src; the lightbox loads the widest too. The App Store's pictures
(Scripts/appstore_connect.swift), the cover (Scripts/make_cover.swift) and the
moving video (Scripts/make_video_animation.py) are made from the originals.
docs/screenshots/video-motion-*.webm / .mp4 are that video.

Link preview images (Open Graph, 1200 × 630, one per language: docs/og/<lang>.jpg).
A browser draws them from site/og/card.html; the script prints the steps:

    python3 Scripts/make_site_images.py og        # the steps and the URL of every card
    python3 Scripts/make_site_images.py check     # every image there, right size, not too large

The card shows the app icon, the name, the language's tagline (site/i18n) and the
hero screenshot, the language's own light one where it exists.
"""
import hashlib
import re
import shutil
import struct
import subprocess
import sys
import tempfile
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
DOCS = ROOT / "docs"
ICON = ROOT / "Resources" / "icon_1024.png"
LANGUAGES = ["en", "de", "fr", "es", "it", "pt-BR", "nl", "pl", "sv", "da", "nb", "fi",
             "cs", "tr", "ru", "uk", "ja", "ko", "zh-Hans", "zh-Hant"]
HERO_SHOT = "grid"
# The Atlas view's globe close up over the Norway trip: the maps alternatives' picture (site_alternatives.py)
GLOBE_SHOT = "atlas-globe-near"
# The app's four views, side by side under the home page's hero, in this order
VIEW_SHOTS = ["grid", "list", "atlas", "atlas-globe-near"]
# The website's feature pictures, in the order of the features (site/i18n); "raw" is
# drawn by the page (build_site.py raw_formats), a feature whose picture has no
# master in docs/screenshots yet is shown as text alone
FEATURE_SHOTS = ["playlist", "raw", "full", "atlas-globe", "video", "archives", "dualpane", "search", "adjust", "histogram",
                 "inspector", "help", "settings-theme"]
OG_SIZE = (1200, 630)
OG_LIMIT = 300_000
PORT = 8917
SHOTS = DOCS / "screenshots"
SIZED = SHOTS / "sized"
# (none between 1200 and the original's 2144: scaled to 1600 px a picture gets
# larger than at its own size, which keeps its pixels' sharp edges)
SHOT_WIDTHS = (400, 640, 860, 1200)
# Pixels a point in the originals (screenshots.yml's Retina display): pages lay a
# screenshot out at its size in points
SHOT_SCALE = 2
ORIGINALS = ROOT / "build" / "screenshots"
ORIGINALS_ENV = ROOT / "Scripts" / "screenshots.env"
README = ROOT / "README.md"


def sips(*args):
    subprocess.run(["sips", *map(str, args)], check=True, stdout=subprocess.DEVNULL)


def webp(source, out, *args):
    """Lossy WebP at quality 90 with lossless alpha (shadows without banding) and sharp RGB→YUV (text)."""
    cwebp = shutil.which("cwebp") or sys.exit("cwebp is missing (brew install webp)")
    subprocess.run([cwebp, "-quiet", "-q", "90", "-alpha_q", "100", "-sharp_yuv", "-m", "6", "-metadata", "none",
                    *map(str, args), source, "-o", out], check=True)


def png_size(path):
    """Width and height of a PNG, JPEG or WebP."""
    data = path.read_bytes()[:30]
    if data[:8] == b"\x89PNG\r\n\x1a\n":
        return struct.unpack(">II", data[16:24])
    if data[:4] == b"RIFF" and data[8:12] == b"WEBP":
        return webp_size(data)
    return jpeg_size(path)


def webp_size(data):
    """From the first chunk: VP8X (extended), VP8L (lossless) or VP8 (lossy)."""
    chunk = data[12:16]
    if chunk == b"VP8X":
        return (int.from_bytes(data[24:27], "little") + 1, int.from_bytes(data[27:30], "little") + 1)
    if chunk == b"VP8L":
        bits = int.from_bytes(data[21:25], "little")
        return (bits & 0x3FFF) + 1, ((bits >> 14) & 0x3FFF) + 1
    if chunk == b"VP8 ":
        return int.from_bytes(data[26:28], "little") & 0x3FFF, int.from_bytes(data[28:30], "little") & 0x3FFF
    raise ValueError("not a WebP this script reads")


def jpeg_size(path):
    data = path.read_bytes()
    i = 2
    while i < len(data):
        marker, length = data[i + 1], struct.unpack(">H", data[i + 2:i + 4])[0]
        if 0xC0 <= marker <= 0xCF and marker not in (0xC4, 0xC8, 0xCC):
            height, width = struct.unpack(">HH", data[i + 5:i + 9])
            return width, height
        i += 2 + length
    raise ValueError(f"{path}: no JPEG frame header")


def motif(name):
    """The motif of a screenshot named <motif>-<light|dark>[-<lang>]."""
    return re.fullmatch(r"(.+?)-(light|dark)(?:-(.+))?", name).group(1)


def pinned():
    """Scripts/screenshots.env: its RELEASE_TAG and {zip name: SHA-256}."""
    tag, lines = None, {}
    if ORIGINALS_ENV.exists():
        for line in ORIGINALS_ENV.read_text().splitlines():
            if line.startswith("RELEASE_TAG="):
                tag = line.removeprefix("RELEASE_TAG=")
            elif " " in line and not line.startswith("#"):
                name, digest = line.split(" ", 1)
                lines[name] = digest
    return tag, lines


def missing_originals():
    """The languages Scripts/screenshots.env pins that have no PNGs in build/screenshots."""
    codes = [n.removeprefix("screenshots-").removesuffix(".zip") for n in pinned()[1]]
    return [c for c in codes if not any((ORIGINALS / c).glob("*.png"))]


def originals():
    """The originals that get variants (`kept`), from build/screenshots: every language
    Scripts/screenshots.env pins, or the variants of one left out would be deleted."""
    if not any(ORIGINALS.glob("*/*.png")):
        sys.exit("build/screenshots is empty: Scripts/fetch_screenshots.sh")
    if missing := missing_originals():
        sys.exit(f"build/screenshots lacks {', '.join(missing)} (Scripts/screenshots.env pins them): Scripts/fetch_screenshots.sh")
    return sorted((p for p in ORIGINALS.glob("*/*.png") if kept(p.stem)), key=lambda p: p.name)


def kept(name):
    """Whether a screenshot, <motif>-<light|dark>[-<lang>], gets variants: every
    English one (README) and the website's in every language; never the control
    bar's times (bartime-*, which only Scripts/make_video_animation.py reads)."""
    _, _, language = re.fullmatch(r"(.+?)-(light|dark)(?:-(.+))?", name).groups()
    if motif(name).startswith("bartime-"):
        return False
    return not language or on_site(name)


def shot_hash(original):
    return hashlib.sha256(original.read_bytes()).hexdigest()[:10]


def on_site(name):
    return motif(name) in [HERO_SHOT, GLOBE_SHOT, *VIEW_SHOTS, *FEATURE_SHOTS]


def shot_variants(original):
    """[(width, path), …] of an original, narrowest first; the last is the original's own
    width (the only one of a picture only the README shows)."""
    width, _ = png_size(original)
    digest = shot_hash(original)
    widths = [w for w in SHOT_WIDTHS if w < width and on_site(original.stem)] + [width]
    return [(w, SIZED / f"{original.stem}-{w}.{digest}.webp") for w in widths]


def sized(name):
    """[(width, path), …] of the variants of the screenshot `name` in docs/screenshots/sized,
    narrowest first (what the pages show; empty when there are none)."""
    found = []
    for path in SIZED.glob(f"{name}-*.webp"):
        m = re.fullmatch(re.escape(name) + r"-(\d+)\.[0-9a-f]{10}", path.stem)
        if m:
            found.append((int(m.group(1)), path))
    return sorted(found)


def shot_problems():
    """What is missing in docs/screenshots/sized and what lies there without an original
    (with build/screenshots there), and per screenshot one set of variants."""
    problems = []
    names = {}
    for path in SIZED.glob("*.webp"):
        m = re.fullmatch(r"(.+)-\d+\.([0-9a-f]{10})", path.stem)
        if not m:
            problems.append(f"{path.relative_to(ROOT)} is no variant")
            continue
        names.setdefault(m.group(1), set()).add(m.group(2))
    problems += [f"docs/screenshots/sized: {name} has variants of {len(h)} originals" for name, h in sorted(names.items()) if len(h) > 1]
    problems += [f"{path.relative_to(ROOT)}: screenshots only as variants in docs/screenshots/sized"
                 for path in sorted(SHOTS.glob("*")) if path.is_file() and not path.name.startswith("video-motion-")]
    if any(ORIGINALS.glob("*/*.png")) and (missing := missing_originals()):
        problems.append(f"build/screenshots lacks {', '.join(missing)}: Scripts/fetch_screenshots.sh")
    elif any(ORIGINALS.glob("*/*.png")):
        wanted = {path for original in originals() for _, path in shot_variants(original)}
        problems += [f"{path.relative_to(ROOT)} is missing" for path in sorted(wanted) if not path.exists()]
        problems += [f"{path.relative_to(ROOT)} belongs to no original" for path in sorted(SIZED.glob("*")) if path not in wanted]
    return problems


def readme_links():
    """The README's screenshots: each English picture's widest variant (its original's size)."""
    text = README.read_text()
    def variant(m):
        variants = sized(m.group(1))
        if not variants:
            sys.exit(f"README.md: no variants of {m.group(1)}")
        return variants[-1][1].relative_to(ROOT).as_posix()
    new = re.sub(r"docs/screenshots/(?:sized/)?([a-z0-9-]+?-(?:light|dark))(?:-\d+\.[0-9a-f]{10})?\.webp", variant, text)
    if new != text:
        README.write_text(new)
        print("README.md: links to the variants written")


def shots():
    SIZED.mkdir(parents=True, exist_ok=True)
    wanted, todo = set(), []
    for original in originals():
        for width, path in shot_variants(original):
            wanted.add(path)
            if not path.exists():
                todo.append((original, path, width))
    with ThreadPoolExecutor() as pool:
        list(pool.map(lambda job: webp(job[0], job[1], *(("-resize", job[2], 0) if job[2] != png_size(job[0])[0] else ())), todo))
    for path in SIZED.glob("*"):
        if path not in wanted:
            path.unlink()
    print(f"{len(todo)} screenshot variants written, {len(wanted)} in docs/screenshots/sized")
    readme_links()


def publish(folders):
    """The artifacts' PNGs as a new pre-release screenshots-<date> (screenshots-<date>-2 …
    when that one is taken, so the zips an earlier commit pinned stay as they are): a
    zip per language, Scripts/screenshots.env with their SHA-256, and the folders in
    build/screenshots."""
    import datetime, zipfile
    def taken(tag):
        return subprocess.run(["gh", "release", "view", tag], capture_output=True).returncode == 0
    base = "screenshots-" + datetime.date.today().strftime("%Y%m%d")
    tag, number = base, 1
    while taken(tag):
        number += 1
        tag = f"{base}-{number}"
    languages = {}
    for folder in map(Path, folders):
        code = folder.name.removeprefix("screenshots-")
        if code not in LANGUAGES or not any(folder.glob("*.png")):
            sys.exit(f"{folder}: no screenshots of a language (screenshots-<lang> or <lang>)")
        languages[code] = folder
    with tempfile.TemporaryDirectory() as tmp:
        zips = []
        for code, folder in sorted(languages.items()):
            out = Path(tmp) / f"screenshots-{code}.zip"
            # stored, not deflated (PNGs are compressed), names and times fixed: the same
            # pictures give the same zip
            with zipfile.ZipFile(out, "w", zipfile.ZIP_STORED) as z:
                for png in sorted(folder.glob("*.png")):
                    info = zipfile.ZipInfo(png.name, date_time=(1980, 1, 1, 0, 0, 0))
                    info.external_attr = 0o644 << 16
                    z.writestr(info, png.read_bytes())
            zips.append(out)
        # The languages not published in this run stay pinned: their zips are in the release
        # Scripts/screenshots.env names, copied into this one
        old_tag, lines = pinned()
        for name, digest in sorted(lines.items()):
            if any(z.name == name for z in zips):
                continue
            subprocess.run(["gh", "release", "download", old_tag, "-p", name, "-D", tmp], check=True)
            if hashlib.sha256((Path(tmp) / name).read_bytes()).hexdigest() != digest:
                sys.exit(f"{old_tag}/{name} doesn't match its SHA-256 in Scripts/screenshots.env")
            zips.append(Path(tmp) / name)
        subprocess.run(["gh", "release", "create", tag, "--prerelease", "--latest=false",
                        "--title", f"Screenshots {tag.removeprefix('screenshots-')} (originals)",
                        "--notes", "The app's screenshots as screenshots.yml takes them (PNG, two pixels a point), "
                                   "one zip per language. Scripts/fetch_screenshots.sh downloads them, "
                                   "Scripts/make_site_images.py makes the website's variants from them."],
                       check=True)
        subprocess.run(["gh", "release", "upload", tag, *map(str, zips)], check=True)
        for z in zips:
            lines[z.name] = hashlib.sha256(z.read_bytes()).hexdigest()
        header = ("# The screenshots' originals (Scripts/make_site_images.py publish makes the pre-release,\n"
                  "# Scripts/fetch_screenshots.sh downloads it): a zip of PNGs per language and its SHA-256.\n"
                  "# Plain \"name sha256\" lines after RELEASE_TAG.\n")
        ORIGINALS_ENV.write_text(header + f"RELEASE_TAG={tag}\n" + "".join(f"{n} {h}\n" for n, h in sorted(lines.items())))
        for code, folder in languages.items():
            dest = ORIGINALS / code
            shutil.rmtree(dest, ignore_errors=True)
            dest.mkdir(parents=True)
            for png in folder.glob("*.png"):
                shutil.copy2(png, dest / png.name)
    print(f"{len(languages)} languages published, {len(zips)} in the pre-release {tag}, Scripts/screenshots.env written; next: shots, then build_site.py")


def icons():
    with tempfile.TemporaryDirectory() as tmp:
        tmp = Path(tmp)
        for size in (16, 32, 48, 192, 512):
            sips("-z", size, size, ICON, "--out", tmp / f"{size}.png")
        middle = tmp / "middle.png"
        sips("-c", 820, 820, ICON, "--out", middle)
        sips("-z", 180, 180, middle, "--out", DOCS / "apple-touch-icon.png")
        sips("-z", 64, 64, ICON, "--out", DOCS / "icon-64.png")
        webp(DOCS / "icon-64.png", DOCS / "icon-64.webp")
        sips("-z", 256, 256, ICON, "--out", tmp / "256.png")
        webp(tmp / "256.png", DOCS / "icon.webp")
        (ROOT / "Resources" / "icon-256.png").write_bytes((tmp / "256.png").read_bytes())
        for size in (16, 32):
            (DOCS / f"favicon-{size}.png").write_bytes((tmp / f"{size}.png").read_bytes())
        for size in (192, 512):
            (DOCS / f"icon-{size}.png").write_bytes((tmp / f"{size}.png").read_bytes())
        # ICO: a header, one directory entry per image, then the PNGs as they are.
        images = [(size, (tmp / f"{size}.png").read_bytes()) for size in (16, 32, 48)]
        header = struct.pack("<HHH", 0, 1, len(images))
        offset = len(header) + 16 * len(images)
        entries, blobs = b"", b""
        for size, png in images:
            entries += struct.pack("<BBBBHHII", size, size, 0, 0, 1, 32, len(png), offset + len(blobs))
            blobs += png
        (DOCS / "favicon.ico").write_bytes(header + entries + blobs)
    print("icons written to docs/ and Resources/icon-256.png")


def card_shot(code, motif=None):
    """The screenshot on a language's card (its path under docs/): the home page's hero
    (the grid, or `motif`), the language's own where there is one, light; its variant
    1200 px wide (the card draws it 900 px wide)."""
    name = motif or HERO_SHOT
    variants = sized(f"{name}-light-{code}") if code != "en" else []
    variants = variants or sized(f"{name}-light")
    if not variants:
        sys.exit(f"no variants of {name}-light: python3 Scripts/make_site_images.py shots")
    width, path = next(((w, p) for w, p in variants if w >= 1200), variants[-1])
    return path.relative_to(DOCS).as_posix()


CHROME = Path("/Applications/Google Chrome.app/Contents/MacOS/Google Chrome")
# Headless Chrome lays a page out shorter than its window (--window-size=1200,630 gave
# innerHeight 543), so the window is taller and the card is cut from its top left. sips
# centres a crop whose offset is 0, 0, so the card is drawn one pixel to the right (inset=1)
# and cut from x = 1.
CHROME_WINDOW = (OG_SIZE[0] + 1, 1000)


def og_render(codes, motif=None):
    """Each card drawn by Chrome itself (headless, its own screenshot at 1200 × 630) from
    site/og/card.html, served from the repository on this Mac only, then saved as JPEG
    with sips at the highest quality from 80 that stays under OG_LIMIT."""
    import functools, http.server, threading
    if not CHROME.exists():
        sys.exit(f"Google Chrome is missing ({CHROME}); draw the cards by hand: python3 Scripts/make_site_images.py og")
    if not ICON.exists():
        sys.exit("Resources/icon_1024.png is missing: swift Scripts/make_icon.swift Resources/icon_1024.png")
    class Quiet(http.server.SimpleHTTPRequestHandler):
        def log_message(self, *args):
            pass
    handler = functools.partial(Quiet, directory=str(ROOT))
    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    port = server.server_address[1]
    try:
        with tempfile.TemporaryDirectory() as tmp:
            for code in codes:
                png = Path(tmp) / f"{code}.png"
                url = f"http://127.0.0.1:{port}/site/og/card.html?lang={code}&shot={card_shot(code, motif)}&inset=1"
                subprocess.run([str(CHROME), "--headless=new", "--disable-gpu", "--hide-scrollbars",
                                f"--user-data-dir={tmp}/profile", "--force-device-scale-factor=1",
                                "--virtual-time-budget=10000", f"--window-size={CHROME_WINDOW[0]},{CHROME_WINDOW[1]}",
                                f"--screenshot={png}", url], check=True, capture_output=True)
                sips("-c", OG_SIZE[1], OG_SIZE[0], "--cropOffset", 0, 1, png)
                if png_size(png) != OG_SIZE:
                    sys.exit(f"{code}: Chrome drew {png_size(png)}, not {OG_SIZE}")
                out = DOCS / "og" / f"{code}.jpg"
                for quality in (80, 75, 70):
                    sips("-s", "format", "jpeg", "-s", "formatOptions", quality, png, "--out", out)
                    if out.stat().st_size <= OG_LIMIT:
                        break
                print(f"docs/og/{code}.jpg  {card_shot(code, motif)}  {out.stat().st_size // 1000} kB")
    finally:
        server.shutdown()


def og():
    print(f"""Drawn by Chrome: python3 Scripts/make_site_images.py og render [<lang> …]
By hand:
1. Serve the repository on this Mac only:
     python3 -m http.server {PORT} --bind 127.0.0.1 --directory {ROOT}
2. In the Playwright browser set the viewport to {OG_SIZE[0]} × {OG_SIZE[1]}, open each URL below
   and take a JPEG screenshot of the viewport (not the full page); the page sets
   document.title to "ready" once its pictures and fonts are there.
3. Copy each screenshot to its file below (JPEG keeps them under {OG_LIMIT // 1000} kB).
4. python3 Scripts/make_site_images.py check
""")
    for code in LANGUAGES:
        print(f"  http://127.0.0.1:{PORT}/site/og/card.html?lang={code}&shot={card_shot(code)}  ->  docs/og/{code}.jpg")


def check():
    problems = []
    for code in LANGUAGES:
        path = DOCS / "og" / f"{code}.jpg"
        if not path.exists():
            problems.append(f"{path.relative_to(ROOT)} is missing")
            continue
        if jpeg_size(path) != OG_SIZE:
            problems.append(f"{path.relative_to(ROOT)} is {jpeg_size(path)}, not {OG_SIZE}")
        if path.stat().st_size > OG_LIMIT:
            problems.append(f"{path.relative_to(ROOT)} has {path.stat().st_size} bytes, more than {OG_LIMIT}")
    for name, size in [("apple-touch-icon.png", 180), ("favicon-16.png", 16), ("favicon-32.png", 32),
                       ("icon-64.png", 64), ("icon-192.png", 192), ("icon-512.png", 512)]:
        path = DOCS / name
        if not path.exists() or png_size(path) != (size, size):
            problems.append(f"docs/{name} is missing or not {size} px")
    for name in ("favicon.ico", "icon.webp", "icon-64.webp"):
        if not (DOCS / name).exists():
            problems.append(f"docs/{name} is missing")
    problems += shot_problems()
    if problems:
        sys.exit("\n".join(problems))
    print(f"images are complete ({len(LANGUAGES)} link preview images, icons, screenshot variants)")


if __name__ == "__main__":
    if sys.argv[1:2] == ["publish"] and len(sys.argv) > 2:
        publish(sys.argv[2:])
    elif sys.argv[1:3] == ["og", "render"]:
        og_render(sys.argv[3:] or LANGUAGES)
    else:
        {"icons": icons, "shots": shots, "og": og, "check": check}.get(sys.argv[1] if len(sys.argv) > 1 else "", lambda: sys.exit(__doc__))()
