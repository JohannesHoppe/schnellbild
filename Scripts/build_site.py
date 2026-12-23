#!/usr/bin/env python3
"""Builds the website in docs/ (GitHub Pages) from site/i18n/<language>.json.

The page structure is here, once; the words are in one JSON file per language
(the app's languages, Resources/Localization). English is the master: a key
missing in another language falls back to it and is reported. The menu names
in the privacy policy and the accessibility page come from the app's own
translations, so they read as the app shows them.

    python3 Scripts/build_site.py           # write docs/**/index.html and the files below
    python3 Scripts/build_site.py --check   # fail if docs/ isn't what the build gives

Besides the pages it writes docs/404.html, the sitemaps, robots.txt and
site.webmanifest. sitemap.xml is an index of one sitemap per language,
sitemap-<lang>.xml: every page the build makes that may be indexed, sorted by
the language of its <html lang>, with the other languages its hreflang links
name; a page's lastmod changes when its HTML does. Each page carries what
search engines and link previews read: title and description (seoTitle,
seoDescription), canonical and hreflang, Open Graph and Twitter tags with the
language's preview image docs/og/<lang>.jpg, and schema.org data (the app on
the home page, breadcrumbs on the privacy policy and the accessibility
page). The icons, preview images
and the screenshots' WebP variants come from Scripts/make_site_images.py;
--check fails when a screenshot the pages show has no variants in
docs/screenshots/sized.
"""
import html
import datetime
import json
import plistlib
import re
import sys
from pathlib import Path

sys.dont_write_bytecode = True  # no __pycache__ in Scripts/ from the imports below
from site_alternatives import Alternatives, breadcrumb_list, merge_translation, strings  # noqa: E402
from site_formats import Formats, differences, markup_problems, readme_missing, unwanted  # noqa: E402
from make_site_images import FEATURE_SHOTS, HERO_SHOT, SHOT_SCALE, VIEW_SHOTS, png_size, sized  # noqa: E402

ROOT = Path(__file__).resolve().parent.parent
I18N = ROOT / "site" / "i18n"
DOCS = ROOT / "docs"
SITE = "https://schnellbild.haushoppe-its.de"
REPO = "https://github.com/JohannesHoppe/schnellbild"
DMG = REPO + "/releases/latest/download/Schnellbild.dmg"
# The app's page in the Mac App Store; Apple sends each visitor to the storefront of their country
STORE = "https://apps.apple.com/app/id" + json.loads((ROOT / "AppStore" / "metadata" / "app.json").read_text(encoding="utf-8"))["appleId"]
IMPRINT = "https://haushoppe-its.de/impressum/"
VERSION = plistlib.loads((ROOT / "Resources" / "Info.plist").read_bytes())["CFBundleShortVersionString"]

# The app's languages, in the order the README lists them.
LANGUAGES = ["en", "de", "fr", "es", "it", "pt-BR", "nl", "pl", "sv", "da", "nb", "fi",
             "cs", "tr", "ru", "uk", "ja", "ko", "zh-Hans", "zh-Hant"]
# How wide a screenshot is drawn (site.css), so the browser picks the variant it needs:
# the hero fills .wrap.wide up to its own width; a feature's picture is the wider
# column of .feature (one column up to 820 px, there at most 540 px high).
HERO_SIZES = "(max-width: 1112px) calc(100vw - 40px), 1072px"
# The video's window in front of the hero's grid (site.css .duo .front)
HERO_FRONT_SIZES = "(max-width: 1112px) 62vw, 640px"
FEATURE_SIZES = "(max-width: 820px) min(calc(100vw - 40px), 770px), (max-width: 1080px) calc(58.4vw - 56px), 574px"
# An alternatives page's hero: the screenshot in the right one of two columns (1fr and
# 1.15fr, 48 px apart) of .wrap, the whole width up to 820 px (site.css .alt-hero).
ALT_HERO_SIZES = "(max-width: 820px) calc(100vw - 40px), (max-width: 1080px) calc(53.5vw - 47px), 531px"
# The four views in their section: four in a row of .wrap (16 px apart), two on phones (12 px apart).
VIEW_SIZES = "(max-width: 700px) calc(50vw - 26px), (max-width: 1080px) calc(25vw - 22px), 248px"

WHY_ICONS = [
    '<path d="M3 3l18 18"/><path d="M10.6 5.1A10.4 10.4 0 0 1 12 5c5 0 9 4.5 10 7a13 13 0 0 1-3.1 4.2M6.6 6.6A13 13 0 0 0 2 12c1 2.5 5 7 10 7a9.9 9.9 0 0 0 5.4-1.6"/><path d="M9.9 9.9a3 3 0 0 0 4.2 4.2"/>',
    '<path d="M20.6 13.4l-7.2 7.2a2 2 0 0 1-2.8 0L3 13V3h10l7.6 7.6a2 2 0 0 1 0 2.8z"/><circle cx="7.5" cy="7.5" r="1.5"/>',
    '<path d="M12 3l1.9 5.1L19 10l-5.1 1.9L12 17l-1.9-5.1L5 10l5.1-1.9z"/><path d="M19 15l.8 2.2L22 18l-2.2.8L19 21l-.8-2.2L16 18l2.2-.8z"/>',
    '<path d="M13 2L4 14h7l-1 8 9-12h-7z"/>',
    '<path d="M12 3l8 3v6c0 5-3.5 8-8 9-4.5-1-8-4-8-9V6z"/><path d="M8.5 12l2.5 2.5 4.5-5"/>',
    '<circle cx="12" cy="12" r="9"/><circle cx="12" cy="12" r="4"/><path d="M5.6 5.6l3.6 3.6M14.8 14.8l3.6 3.6M18.4 5.6l-3.6 3.6M9.2 14.8l-3.6 3.6"/>',
]
# GitHub's mark (Octicons "mark-github"), drawn in the link's colour
OCTOCAT = ('<svg class="mark" viewBox="0 0 16 16" aria-hidden="true"><path d="M8 0c4.42 0 8 3.58 8 8a8.013 8.013 0 0 1-5.45 7.59c-.4.08-.55-.17-.55-.38 0-.27.01-1.13.01-2.2 0-.75-.25-1.23-.54-1.48 1.78-.2 3.65-.88 3.65-3.95 0-.88-.31-1.59-.82-2.15.08-.2.36-1.02-.08-2.12 0 0-.67-.22-2.2.82-.64-.18-1.32-.27-2-.27-.68 0-1.36.09-2 .27-1.53-1.03-2.2-.82-2.2-.82-.44 1.1-.16 1.92-.08 2.12-.51.56-.82 1.28-.82 2.15 0 3.06 1.86 3.75 3.64 3.95-.23.2-.44.55-.51 1.07-.46.21-1.61.55-2.33-.66-.15-.24-.6-.83-1.23-.82-.67.01-.27.38.01.53.34.19.73.9.82 1.13.16.45.68 1.31 2.69.94 0 .67.01 1.3.01 1.49 0 .21-.15.45-.55.38A7.995 7.995 0 0 1 0 8c0-4.42 3.58-8 8-8Z"/></svg>')
# The star in the link to the repository under the download buttons (site.css: .star)
STAR = ('<svg class="star-i" viewBox="0 0 24 24" aria-hidden="true">'
        '<path d="M12 3L14.41 9.28L21.13 9.63L15.9 13.87L17.64 20.37L12 16.7L6.36 20.37L8.1 13.87L2.87 9.63L9.59 9.28Z"/></svg>')
# Wi-Fi struck through, in the badge on the first "why" card (site.css: .offline)
OFFLINE = ('<svg viewBox="0 0 24 24" aria-hidden="true"><path d="M1.5 9a15 15 0 0 1 21 0"/>'
           '<path d="M5 12.5a10 10 0 0 1 14 0"/><path d="M8.5 16a5 5 0 0 1 7 0"/><path d="M12 19.5h.01"/>'
           '<path d="M3 3l18 18"/></svg>')
# The light / dark switch: a moon where the page is light, a sun where it is dark (site.css).
THEME_ICONS = ('<svg class="i moon" viewBox="0 0 24 24" aria-hidden="true"><path d="M20 14.5A8 8 0 0 1 9.5 4a8 8 0 1 0 10.5 10.5Z"/></svg>'
               '<svg class="i sun" viewBox="0 0 24 24" aria-hidden="true"><circle cx="12" cy="12" r="4"/>'
               '<path d="M12 2v2M12 20v2M4.9 4.9l1.4 1.4M17.7 17.7l1.4 1.4M2 12h2M20 12h2M4.9 19.1l1.4-1.4M17.7 6.3l1.4-1.4"/></svg>')
GLOBE = '<svg class="i" viewBox="0 0 24 24" aria-hidden="true"><circle cx="12" cy="12" r="9"/><path d="M3 12h18M12 3a14 14 0 0 1 0 18M12 3a14 14 0 0 0 0 18"/></svg>'

# What the build found: translations missing (the page shows English there) and
# everything else that is wrong (files missing, data that disagrees); each line
# names its item, and either fails --check
missing = []
problems = []


def esc(text):
    return html.escape(text, quote=True)


def exists(path):
    """Whether a file is there under exactly this name: GitHub Pages tells
    case apart, a Mac's disk doesn't (docs/og/pt-br.jpg for /og/pt-BR.jpg)."""
    path = Path(path)
    if not path.exists():
        return False
    relative = path.resolve().relative_to(ROOT)
    folder = ROOT
    for part in relative.parts:
        if part not in {child.name for child in folder.iterdir()}:
            return False
        folder = folder / part
    return True


def head_text(text):
    """The title and the meta tags' texts with as few character references
    as HTML allows: a link preview (Slack's) shows "&amp;" as it stands, so
    "&" stays a plain "&" unless it could start a reference (also one of the
    legacy ones a browser reads without ";", such as "&copy"), and "'" stays
    as it is (the attributes are in double quotes)."""
    text = re.sub(r"&(?=[A-Za-z0-9#])", "&amp;", text)
    return text.replace('"', "&quot;").replace("<", "&lt;").replace(">", "&gt;")


def load(code, english):
    path = I18N / f"{code}.json"
    if not path.exists():
        missing.append(f"{code}: no {path.name}")
        return english
    data = json.loads(path.read_text(encoding="utf-8"))
    return merge_translation(data, english, missing, problems, f"{code}: ") if code != "en" else data


def app_string(code, key):
    """The app's own translation of a UI string (Resources/Localization)."""
    path = ROOT / "Resources" / "Localization" / f"{code}.lproj" / "Localizable.strings"
    for line in path.read_text(encoding="utf-8").splitlines():
        match = re.match(r'^"((?:[^"\\]|\\.)*)" = "((?:[^"\\]|\\.)*)";$', line)
        if match and match.group(1) == key:
            return match.group(2).rstrip("…").rstrip()
    sys.exit(f"{code}.lproj has no {key!r}")


def folder(code):
    return "" if code == "en" else code.lower() + "/"


def home_path(code):
    return "/" + folder(code)


def privacy_path(code, t):
    return "/" + folder(code) + t["privacySlug"] + "/"


def accessibility_path(code, t):
    return "/" + folder(code) + t["accessibilitySlug"] + "/"


def srcset(name):
    """The WebP variants of a screenshot as a srcset value (make_site_images.py shots)."""
    return ", ".join(f"/{path.relative_to(DOCS)} {width}w" for width, path in sized(name))


def widest(name):
    """A screenshot's widest variant (its original's size) and its size in points."""
    variants = sized(name)
    if not variants:
        problems.append(f"docs/screenshots/sized has no {name} (python3 Scripts/make_site_images.py shots)")
        return None, (0, 0)
    path = variants[-1][1]
    return path, tuple(n // SHOT_SCALE for n in png_size(path))


def own(name, code):
    """The tag of the language's own screenshot of that name, else English's ("")."""
    return f"-{code}" if code != "en" and sized(f"{name}-light-{code}") else ""


def shot(name, code, alt, extra="", first=False, sizes=None, still=False):
    """A screenshot, light or dark as the page is (the media query of its dark
    source; site.js sets it when the visitor picked one): the language's own
    where there is one, else English. WebP variants as wide as the place needs
    (sizes: the hero's or a feature's unless given), the widest as the img's src,
    laid out at its size in points. The hero (or the picture a page shows `first`) loads first, the
    others (also a picture given its own sizes) when they come near. The video's
    picture plays (motion) unless it is to stay `still`."""
    tag = own(name, code)
    light, dark = f"{name}-light{tag}", f"{name}-dark{tag}"
    path, (width, height) = widest(light)
    hero = first or (name == HERO_SHOT and not sizes)
    sizes = sizes or (HERO_SIZES if hero else FEATURE_SIZES)
    size = f' width="{width}" height="{height}"' + (' fetchpriority="high"' if hero else ' loading="lazy" decoding="async"')
    img = f'<img src="/{path.relative_to(DOCS) if path else ""}"{size} alt="{esc(alt)}"{extra}>'
    sources = []
    if sized(dark):
        sources.append(f'<source type="image/webp" media="(prefers-color-scheme: dark)" srcset="{srcset(dark)}" sizes="{sizes}">')
    sources.append(f'<source type="image/webp" srcset="{srcset(light)}" sizes="{sizes}">')
    picture = "<picture>" + "".join(sources) + img + "</picture>"
    moving = "" if still else motion(name)
    return f'<span class="playing">{picture}{moving}</span>' if moving else picture


def icon(name, size, alt="", attributes=""):
    """The app icon as WebP, the PNG for browsers without it (make_site_images.py icons)."""
    return (f'<picture><source type="image/webp" srcset="/{name}.webp">'
            f'<img src="/{name}.png" alt="{esc(alt)}" width="{size}" height="{size}"{attributes}></picture>')


MOTION = ROOT / "site" / "video-motion.json"
# The moving video's codecs (Scripts/make_video_animation.py: 1920 x 1080 at 30 fps,
# AV1 Main 8 bit at level 4.0, H.264 High at level 4.0)
MOTION_TYPES = {"webm": "video/webm; codecs=av01.0.08M.08", "mp4": "video/mp4; codecs=avc1.640028"}


def motion(name):
    """The video playing over the video's still, with the badge and the control
    bar as the app shows them moving along: one video per theme, the same for
    every language (Scripts/make_video_animation.py), placed in percent of the
    still. site.js gives it the theme's sources and plays it while it is on
    screen (not with "reduce motion"); until it plays, and without script, the
    still shows."""
    if name != "video" or not exists(MOTION):
        return ""
    m = json.loads(MOTION.read_text())
    (shot_w, shot_h), (x, y, w, h) = m["shot"], m["area"]
    def pct(value, of):
        return f"{100 * value / of:.3f}".rstrip("0").rstrip(".") + "%"
    for theme in ("light", "dark"):
        for file in m["files"][theme].values():
            if not exists(DOCS / "screenshots" / file):
                problems.append(f"docs/screenshots/{file} is missing (Scripts/make_video_animation.py)")
    data = " ".join(f'data-{theme}="{esc(",".join(f"/screenshots/{file}|{MOTION_TYPES[kind]}" for kind, file in m["files"][theme].items()))}"'
                    for theme in ("light", "dark"))
    style = f"left:{pct(x, shot_w)};top:{pct(y, shot_h)};width:{pct(w, shot_w)};height:{pct(h, shot_h)}"
    if m["still"]:
        # What differs between the languages shows from the still, through
        # rectangles on the badge's and the bar's flat ground (even-odd)
        ring = ["0 0", "100% 0", "100% 100%", "0 100%", "0 0"]
        for x0, y0, x1, y1 in m["still"]:
            a, b, c, d = pct(x0, w), pct(y0, h), pct(x1, w), pct(y1, h)
            ring += [f"{a} {b}", f"{c} {b}", f"{c} {d}", f"{a} {d}", f"{a} {b}", "0 0"]
        style += f";clip-path:polygon(evenodd,{','.join(ring)})"
    return (f'<video class="motion" width="{w}" height="{h}" muted loop playsinline disablepictureinpicture '
            f'preload="none" aria-hidden="true" tabindex="-1" {data} style="{style}"></video>')



THEME_LOOP = "settings-theme"


def theme_loop(name, code, alt):
    """Settings with Light chosen and with Dark chosen, shown in turn (site.css
    .themeloop): the window seen switching between light and dark. The picture of
    the page's theme stands as any screenshot does (the lightbox opens it); over it
    the light and the dark one, loaded and cross-faded only once site.js starts
    them (not with "reduce motion", not without script)."""
    tag = own(name, code)
    def twin(mode):
        path, (width, height) = widest(f"{name}-{mode}{tag}")
        return (f'<picture class="{mode}"><source type="image/webp" srcset="{srcset(f"{name}-{mode}{tag}")}" sizes="{FEATURE_SIZES}">'
                f'<img class="twin" src="/{path.relative_to(DOCS) if path else ""}" width="{width}" height="{height}" alt="" '
                f'loading="lazy" decoding="async"></picture>')
    return f'<span class="themeloop">{shot(name, code, alt)}{twin("light")}{twin("dark")}</span>'


DEMO = DOCS / "demo"
# The Atlas feature shows the demo's short cut (Scripts/make_demo_video.py), the
# same for every language, recorded in light and in dark: 960 px wide on phones,
# 1280 elsewhere.
DEMO_FEATURE = "atlas-globe"
DEMO_PHONE = "(max-width: 640px)"
DEMO_DARK = "(prefers-color-scheme: dark)"


def demo(label):
    """The short demo video in the place of a feature's screenshot: AV1 in WebM,
    H.264 in MP4 for browsers without AV1, its first frame as the poster. The dark
    recording's sources come first with the system's dark mode in their media, the
    light ones after them for everything else; site.js follows a theme picked on
    the page (the sources' media, the poster, the video loaded anew). Muted,
    looping, nothing loaded before it comes near; site.js plays it while it is on
    screen and hands it the controls instead with "reduce motion" or without
    script."""
    for theme in ("", "-dark"):
        for name in (f"demo-short{theme}-960.webm", f"demo-short{theme}-960.mp4", f"demo-short{theme}-1280.webm",
                     f"demo-short{theme}-1280.mp4", f"demo-poster{theme}-1280.webp"):
            if not exists(DEMO / name):
                problems.append(f"docs/demo/{name} is missing")
    # AV1 Main, 8 bit, at the files' levels (3.0 and 3.1), so a browser that has
    # WebM but no AV1 decoder takes the MP4
    def media(*queries):
        return f' media="{" and ".join(queries)}"' if queries else ""
    sources = "".join(
        f'<source src="/demo/demo-short{theme}-{width}.{ext}" type="video/{ext}{codec}"{media(*themed, *phone)}>'
        for theme, themed in (("-dark", (DEMO_DARK,)), ("", ()))
        for width, level, phone in (("960", "04", (DEMO_PHONE,)), ("1280", "05", ()))
        for ext, codec in (("webm", f'; codecs=av01.0.{level}M.08'), ("mp4", "; codecs=avc1.64001f")))
    return (f'<video class="demo" width="1280" height="720" poster="/demo/demo-poster-1280.webp" '
            f'data-poster-light="/demo/demo-poster-1280.webp" data-poster-dark="/demo/demo-poster-dark-1280.webp" '
            f'muted loop playsinline controls preload="none" aria-label="{esc(label)}">{sources}</video>')


# The RAW feature's picture: the camera formats of site/formats.json as tiles, each
# linked to its row on the formats page
RAW_FEATURE = "raw"


def raw_formats(code):
    tiles = "".join(f'<li><a href="{formats.path(code)}#{f["id"]}">{esc(f["abbr"])}</a></li>'
                    for f in formats.formats if f["group"] == "raw")
    return f'<ul class="raw-formats" lang="en">{tiles}</ul>'


# Open Graph wants a territory: the one each language is most at home in.
OG_LOCALES = {"en": "en_US", "de": "de_DE", "fr": "fr_FR", "es": "es_ES", "it": "it_IT", "pt-BR": "pt_BR",
              "nl": "nl_NL", "pl": "pl_PL", "sv": "sv_SE", "da": "da_DK", "nb": "nb_NO", "fi": "fi_FI",
              "cs": "cs_CZ", "tr": "tr_TR", "ru": "ru_RU", "uk": "uk_UA", "ja": "ja_JP", "ko": "ko_KR",
              "zh-Hans": "zh_CN", "zh-Hant": "zh_TW"}
THEME = {"light": "#fbfbfd", "dark": "#121212"}  # the page background of site.css
ORGANIZATION = {"@type": "Organization", "@id": SITE + "/#organization", "name": "HAUS HOPPE - ITS",
                "url": "https://haushoppe-its.de"}


def hero_shot_url(code):
    path, _ = widest(f"{HERO_SHOT}-light{own(HERO_SHOT, code)}")
    return f"{SITE}/{path.relative_to(DOCS).as_posix() if path else ''}"


def json_ld(data):
    text = json.dumps({"@context": "https://schema.org", **data}, ensure_ascii=False, indent=1)
    # "<" only inside JSON's strings, there as \u003c: no "</script" or "<!--" can end
    # or change the script element
    return '<script type="application/ld+json">\n' + text.replace("<", "\\u003c") + "\n</script>"


def actions(t):
    """The two ways to get the app: the free DMG as the quiet button on the left, the Mac App
    Store as the call to action on the right (the right button is the one to go on with;
    buying in the Store supports the project)."""
    return f"""<div class="actions">
    <a class="button" href="{DMG}">{esc(t['download'])}<small>Schnellbild.dmg</small></a>
    <a class="button primary" href="{STORE}">{esc(t['store'])}<small>{esc(t['storeNote'])}</small></a>
  </div>"""


def app_data(code, t):
    """schema.org data of the home page: the app, the website, who makes it."""
    url = SITE + home_path(code)
    app = {
        "@type": "SoftwareApplication", "@id": url + "#app", "name": "Schnellbild",
        "description": t["seoDescription"], "inLanguage": code, "url": url,
        "operatingSystem": "macOS 15 or later", "processorRequirements": "Apple silicon (arm64)",
        "applicationCategory": "MultimediaApplication", "applicationSubCategory": "Photography",
        "softwareVersion": VERSION, "downloadUrl": DMG,
        "image": SITE + "/icon-512.png", "screenshot": hero_shot_url(code),
        "featureList": [f["title"] for f in t["features"]],
        "offers": {"@type": "Offer", "price": "0", "priceCurrency": "EUR", "url": DMG},
        "isAccessibleForFree": True, "license": "https://opensource.org/license/mit",
        "author": {"@id": ORGANIZATION["@id"]}, "publisher": {"@id": ORGANIZATION["@id"]},
        "sameAs": REPO,
    }
    website = {"@type": "WebSite", "@id": SITE + "/#website", "name": "Schnellbild", "url": SITE + "/",
               "inLanguage": LANGUAGES, "publisher": {"@id": ORGANIZATION["@id"]}}
    return json_ld({"@graph": [app, website, ORGANIZATION]})


def breadcrumbs(code, title, path):
    """The way to a page under the home page (privacy policy, accessibility)."""
    items = [("Schnellbild", SITE + home_path(code)), (title, SITE + path)]
    return json_ld(breadcrumb_list(items))


def head(code, t, title, description, path_of=None, share_title=None, keywords=None, data="",
         robots="index, follow, max-image-preview:large", canonical=None):
    """The head of a page; path_of gives a language's version of it (canonical, hreflang)."""
    url = SITE + path_of(code) if path_of else (SITE + canonical if canonical else None)
    links = f'<link rel="canonical" href="{url}">\n' if url else ""
    if path_of:
        links = f'<link rel="canonical" href="{url}">\n' + "".join(
            f'<link rel="alternate" hreflang="{lang}" href="{SITE}{path_of(c)}">\n'
            for lang, c in [(c, c) for c in LANGUAGES] + [("x-default", "en")])
    share_title = share_title or title
    image_alt = f"Schnellbild: {t['tagline']}"
    alternates = "".join(f'\n<meta property="og:locale:alternate" content="{OG_LOCALES[c]}">' for c in LANGUAGES if c != code)
    og_url = f'\n<meta property="og:url" content="{url}">' if url else ""
    keywords = f'\n<meta name="keywords" content="{esc(keywords)}">' if keywords else ""
    return f"""<!doctype html>
<html lang="{code}">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>{head_text(title)}</title>
<meta name="description" content="{head_text(description)}">{keywords}
<meta name="robots" content="{robots}">
{links}<link rel="icon" href="/favicon.ico" sizes="16x16 32x32 48x48">
<link rel="icon" type="image/png" sizes="32x32" href="/favicon-32.png">
<link rel="icon" type="image/png" sizes="16x16" href="/favicon-16.png">
<link rel="icon" type="image/png" sizes="192x192" href="/icon-192.png">
<link rel="apple-touch-icon" href="/apple-touch-icon.png">
<link rel="manifest" href="/site.webmanifest">
<meta name="theme-color" media="(prefers-color-scheme: light)" content="{THEME['light']}">
<meta name="theme-color" media="(prefers-color-scheme: dark)" content="{THEME['dark']}">
<meta name="color-scheme" content="light dark">
<meta property="og:type" content="website">
<meta property="og:site_name" content="Schnellbild">
<meta property="og:title" content="{head_text(share_title)}">
<meta property="og:description" content="{head_text(description)}">{og_url}
<meta property="og:locale" content="{OG_LOCALES[code]}">{alternates}
<meta property="og:image" content="{SITE}/og/{code}.jpg">
<meta property="og:image:type" content="image/jpeg">
<meta property="og:image:width" content="1200">
<meta property="og:image:height" content="630">
<meta property="og:image:alt" content="{head_text(image_alt)}">
<meta name="twitter:card" content="summary_large_image">
<meta name="twitter:title" content="{head_text(share_title)}">
<meta name="twitter:description" content="{head_text(description)}">
<meta name="twitter:image" content="{SITE}/og/{code}.jpg">
<meta name="twitter:image:alt" content="{head_text(image_alt)}">
{data + chr(10) if data else ""}<script>try{{var theme=localStorage.getItem("theme");if(theme==="light"||theme==="dark")document.documentElement.dataset.theme=theme}}catch(e){{}}</script>
<link rel="stylesheet" href="/site.css">
<script src="/site.js" defer></script>
</head>
<body data-close="{esc(t['close'])}" data-enlarge="{esc(t['enlarge'])}">"""


def topbar(code, t, path_of, sections=True):
    current = ' aria-current="page"'
    links = "".join(
        f'<a href="{path_of(c)}" hreflang="{c}" lang="{c}"{current if c == code else ""}>{esc(tr[c]["name"])}</a>'
        for c in LANGUAGES)
    nav = (f'<a class="section-link" href="#features">{esc(t["navFeatures"])}</a>'
           f'<a class="section-link" href="#safe">{esc(t["navSafety"])}</a>') if sections else ""
    return f"""<header class="bar">
  <div class="wrap top">
    <a class="brand" href="{home_path(code)}">{icon("icon-64", 32)}Schnellbild</a>
    <nav>
      {nav}<a class="github" href="{REPO}">{OCTOCAT}GitHub</a>
      <button class="theme" type="button" data-dark="{esc(t['themeToDark'])}" data-light="{esc(t['themeToLight'])}" aria-label="{esc(t['themeToDark'])}" title="{esc(t['themeToDark'])}">{THEME_ICONS}</button>
      <details class="lang">
        <summary aria-label="{esc(t['language'])}: {esc(t['name'])}">{GLOBE}<span>{esc(t['name'])}</span></summary>
        <div class="lang-list">{links}</div>
      </details>
    </nav>
  </div>
</header>"""


def footer(code, t, globe=False):
    """The links at the bottom of every page; the home page's end in the globe (globe_band)."""
    return f"""<footer{' class="globe"' if globe else ''}>
  <div class="wrap">
    <span>© 2026 <a href="https://haushoppe-its.de/">HAUS HOPPE - ITS</a> (Johannes Hoppe)</span>
    <nav aria-label="{esc(t['footerPrivacy'])}, {esc(t['footerImprint'])}">
      <a href="{formats.path(code)}">{esc(t['footerFormats'])}</a>
      <a href="{alternatives.path(code)}">{esc(t['footerAlternatives'])}</a>
      <a href="{privacy_path(code, t)}">{esc(t['footerPrivacy'])}</a>
      <a href="{accessibility_path(code, t)}">{esc(t['footerAccessibility'])}</a>
      <a href="/eula/">{esc(t['footerEula'])}</a>
      <a href="{IMPRINT}">{esc(t['footerImprint'])}</a>
      <a class="github" href="{REPO}">{OCTOCAT}GitHub</a>
    </nav>
  </div>
{globe_band() if globe else ""}
</footer>
</body>
</html>
"""


def fineprint(text):
    """The line under the buttons, broken after its first clause (the semicolon, or the first sentence)."""
    match = re.search(r"[;；]|。|\. ", text)
    if not match:
        return esc(text)
    return esc(text[:match.end()].rstrip()) + "<br>" + esc(text[match.end():].lstrip())


def alternative_links(code, text):
    """{alt:<slug>} in a text becomes the address of that alternative's page in the language."""
    return re.sub(r"\{alt:([a-z0-9-]+)\}", lambda m: alternatives.link(code, m.group(1)), text)


HERO = DOCS / "hero"


def globe_band():
    """The home page's footer ends in the Earth's horizon, from edge to edge: drawn by
    the app's globe without a window and without sky (docs/hero: WebP with alpha,
    transparent around the Earth and its atmosphere, so the footer's own background is
    the space behind it; the day side for the light theme, the night side for the dark
    one; 3200 × 1000 for wide screens, 1200 × 900 for phones). Decoration only, so no
    alt text; it loads when it comes near."""
    for theme in ("light", "dark"):
        for name in ("1600", "3200", "phone"):
            if not exists(HERO / f"globe-{theme}-{name}.webp"):
                problems.append(f"docs/hero/globe-{theme}-{name}.webp is missing")
    phone = "(max-width: 640px)"
    def wide(theme):
        return f"/hero/globe-{theme}-1600.webp 1600w, /hero/globe-{theme}-3200.webp 3200w"
    return (f'<div class="globe-band"><picture>'
            f'<source type="image/webp" media="(prefers-color-scheme: dark) and {phone}" srcset="/hero/globe-dark-phone.webp 1200w" sizes="100vw" width="1200" height="900">'
            f'<source type="image/webp" media="{phone}" srcset="/hero/globe-light-phone.webp 1200w" sizes="100vw" width="1200" height="900">'
            f'<source type="image/webp" media="(prefers-color-scheme: dark)" srcset="{wide("dark")}" sizes="100vw" width="3200" height="1000">'
            f'<source type="image/webp" srcset="{wide("light")}" sizes="100vw" width="3200" height="1000">'
            f'<img src="/hero/globe-light-3200.webp" alt="" width="3200" height="1000" loading="lazy" decoding="async">'
            f'</picture></div>')


def views(code, t):
    """The app's four views side by side in their own section (VIEW_SHOTS), two by two
    on phones, each named below its picture as the app names it: the captions in
    site/i18n are checked against the app's own translations (Grid, the list of
    "Next view (grid, list, Atlas)", the Atlas's Map and Globe)."""
    assert len(t["views"]) == len(VIEW_SHOTS), f"{code}: {len(t['views'])} views, {len(VIEW_SHOTS)} pictures"
    captions = [v["caption"] for v in t["views"]]
    for caption, key in zip(captions, ["Grid", None, "Map", "Globe"]):
        if key and caption != app_string(code, key):
            problems.append(f"{code}: views caption {caption!r} isn't the app's {key!r}, {app_string(code, key)!r}")
    if captions[1].casefold() not in app_string(code, "Next view (grid, list, Atlas)").casefold():
        problems.append(f"{code}: views caption {captions[1]!r} isn't in the app's 'Next view (grid, list, Atlas)'")
    items = "".join(
        f'<li data-reveal style="--i:{i}"><figure>{shot(name, code, v["alt"], sizes=VIEW_SIZES)}'
        f'<figcaption>{esc(v["caption"])}</figcaption></figure></li>'
        for i, (name, v) in enumerate(zip(VIEW_SHOTS, t["views"])))
    return f'<ul class="views">{items}</ul>'


def hero_windows(code, t):
    """What the app is for, at first glance: the grid of a folder's photos, in front of
    it a window playing a video (the video feature's words describe it)."""
    video = t["features"][FEATURE_SHOTS.index("video")]["alt"]
    return (shot(HERO_SHOT, code, t["shotAlt"])
            + f'<div class="front">{shot("video", code, video, sizes=HERO_FRONT_SIZES, still=True)}</div>')


def home(code, t):
    path_of = home_path
    stats = "".join(
        f'<div class="stat" data-reveal style="--i:{i}"><b>{esc(value)}</b><span>{esc(label)}</span></div>'
        for i, (value, label) in enumerate(t["stats"]))
    # The first card ("no ads, no tracking, no account") carries the badge: neither the
    # app's App Sandbox nor its extensions' has the network entitlement; only the DMG
    # build's update service has it, used when the user chooses Check for Updates.
    offline = f'<span class="offline">{OFFLINE}{esc(t["offlineBadge"])}</span>'
    why = "".join(
        f'<div class="card" data-reveal style="--i:{i % 3}"><svg class="i" viewBox="0 0 24 24" aria-hidden="true">{WHY_ICONS[i]}</svg>'
        f'<h3>{esc(title)}</h3>{offline if i == 0 else ""}<p>{esc(text)}</p></div>'
        for i, (title, text) in enumerate(t["why"]))
    def feature(name, f):
        raw = sum(1 for g in formats.formats if g["group"] == "raw")
        text = f"""<div class="text" data-reveal><h3>{esc(f['title'])}</h3>{formats.links(code, f['text'].replace("{raw}", str(raw)))}</div>"""
        if name == RAW_FEATURE:
            return f"""
    <div class="feature">
      {text}
      <div class="media" data-reveal>{raw_formats(code)}</div>
    </div>"""
        if not sized(f"{name}-light"):
            return f"""
    <div class="feature text-only">
      {text}
    </div>"""
        picture = (demo(t["demoLabel"]) if name == DEMO_FEATURE
                   else theme_loop(name, code, f['alt']) if name == THEME_LOOP else shot(name, code, f['alt']))
        return f"""
    <div class="feature">
      {text}
      <div class="media" data-reveal><div data-parallax>{picture}</div></div>
    </div>"""
    assert len(t["features"]) == len(FEATURE_SHOTS), f"{code}: {len(t['features'])} features, {len(FEATURE_SHOTS)} pictures"
    features = "".join(feature(name, f) for name, f in zip(FEATURE_SHOTS, t["features"]))
    safe = "".join(f'<li data-reveal style="--i:{i}"><strong>{esc(a)}</strong> {esc(b)}</li>' for i, (a, b) in enumerate(t["safe"]))
    languages = ", ".join(
        f'<a href="{home_path(c)}" hreflang="{c}" lang="{c}">{esc(tr[c]["name"])}</a>' for c in LANGUAGES)
    buttons = actions(t) + f"""
    <p class="star-row"><a class="star" href="{REPO}">{STAR}<span>{esc(t['starText'])} <b>{esc(t['starLink'])}</b></span>{OCTOCAT}</a></p>"""
    return head(code, t, t["seoTitle"], t["seoDescription"], path_of, share_title=t["title"],
                keywords=t["keywords"], data=app_data(code, t)) + topbar(code, t, path_of) + f"""
<main>
<div class="hero">
  <div class="wrap">
    {icon("icon", 128, t['iconAlt'], ' class="icon" fetchpriority="high"')}
    <h1>Schnellbild</h1>
    <p class="tagline">{esc(t['tagline'])}</p>
    <p class="lead">{esc(t['lead'])}</p>
    {buttons}
    <p class="fineprint">{fineprint(t['fineprint'])}</p>
  </div>
  <div class="wrap wide"><div class="shot duo">{hero_windows(code, t)}</div></div>
</div>

<div class="wrap stats">{stats}</div>

<section>
  <div class="wrap">
    <h2 data-reveal>{esc(t['whyTitle'])}</h2>
    <div class="cards">{why}</div>
  </div>
</section>

<section id="views">
  <div class="wrap">
    <h2 data-reveal>{esc(t['viewsLabel'])}</h2>
    <p class="intro" data-reveal>{t['viewsIntro']}</p>
    {views(code, t)}
  </div>
</section>

<section id="features">
  <div class="wrap">
    <h2 data-reveal>{esc(t['featuresTitle'])}</h2>{features}
    <p class="more-features" data-reveal><a href="{REPO}#features">{esc(t['featuresMore'])} →</a></p>
  </div>
</section>

<section id="safe" class="safe">
  <div class="wrap narrow">
    <svg class="i big" viewBox="0 0 24 24" aria-hidden="true" data-reveal>{WHY_ICONS[4]}</svg>
    <h2 data-reveal>{esc(t['safeTitle'])}</h2>
    <p class="intro" data-reveal>{esc(t['safeIntro'])}</p>
    <ul class="checks">{safe}</ul>
    <p class="more" data-reveal>{t['safeMore']}</p>
  </div>
</section>

<section>
  <div class="wrap narrow">
    <h2 data-reveal>{esc(t['modelsTitle'])}</h2>
    <p class="intro" data-reveal>{alternative_links(code, t['modelsText'])}</p>
    <h2 data-reveal>{esc(t['altTitle'])}</h2>
    <p class="intro" data-reveal>{esc(t['altText'])}</p>
    <div data-reveal>{alternatives.page_links(code, alternatives.top(code), "alt-links pills")}
    <p class="more-alternatives"><a href="{alternatives.path(code)}">{esc(t['altAll'])} →</a></p></div>
    <h2 data-reveal>{esc(t['ossTitle'])}</h2>
    <p class="intro" data-reveal>{t['ossText']}</p>
    <p class="languages" data-reveal>{esc(t['languagesText'])} {languages}.</p>
  </div>
</section>

<section class="cta">
  <div class="wrap" data-reveal>
    {icon("icon", 96, attributes=' class="icon" loading="lazy"')}
    <h2>{esc(t['ctaTitle'])}</h2>
    <p class="intro">{esc(t['ctaText'])}</p>
    {buttons}
  </div>
</section>
</main>
""" + footer(code, t, globe=True)


def privacy(code, t):
    p = t["privacy"]
    names = {"{folderAccess}": esc(app_string(code, "Forget Folder Access…")),
             "{forgetPasswords}": esc(app_string(code, "Forget Saved Passwords…"))}

    def fill(item):
        for placeholder, name in names.items():
            item = item.replace(placeholder, name)
        return item
    stays = "".join(f"<li>{fill(item)}</li>" for item in p["stays"])
    path_of = lambda c: privacy_path(c, tr[c])
    return head(code, t, f"{p['title']} | Schnellbild", p["description"], path_of,
                data=breadcrumbs(code, p["title"], privacy_path(code, t))) + topbar(code, t, path_of, sections=False) + f"""
<main class="wrap narrow page">
  <h1>{esc(p['title'])}</h1>
  <p>{p['intro']}</p>
  <h2>{esc(p['appTitle'])}</h2>
  {p['appText']}
  <ul>{stays}</ul>
  <p>{esc(p['appOutro'])}</p>
  <h2>{esc(p['siteTitle'])}</h2>
  <p>{p['siteText']}</p>
  <h2>{esc(p['rightsTitle'])}</h2>
  <p>{p['rightsText']}</p>
  <h2>{esc(p['contactTitle'])}</h2>
  <p>{p['contactText']}</p>
</main>
""" + footer(code, t)


def accessibility(code, t):
    """What the app does for accessibility (the App Store's accessibility URL), with
    the settings and windows it names in the app's own words."""
    a = t["accessibility"]
    names = {"{help}": "Schnellbild Help", "{miniKeyboard}": "Mini Keyboard", "{keyboard}": "Keyboard",
             "{general}": "General", "{phiewer}": "As in Phiewer", "{sameAsSystem}": "Same as System",
             "{light}": "Light", "{dark}": "Dark", "{open}": "Open"}

    def fill(text):
        for placeholder, key in names.items():
            text = text.replace(placeholder, esc(app_string(code, key)))
        return text

    def items(key):
        return "".join(f"<li>{fill(item)}</li>" for item in a[key])
    path_of = lambda c: accessibility_path(c, tr[c])
    return head(code, t, f"{a['title']} | Schnellbild", a["description"], path_of,
                data=breadcrumbs(code, a["title"], accessibility_path(code, t))) + \
        topbar(code, t, path_of, sections=False) + f"""
<main class="wrap narrow page">
  <h1>{esc(a['title'])}</h1>
  <p>{fill(a['intro'])}</p>
  <h2>{esc(a['keysTitle'])}</h2>
  <ul>{items('keys')}</ul>
  <h2>{esc(a['voiceOverTitle'])}</h2>
  <p>{fill(a['voiceOverText'])}</p>
  <ul>{items('voiceOver')}</ul>
  <h2>{esc(a['motionTitle'])}</h2>
  <p>{fill(a['motionText'])}</p>
  <h2>{esc(a['contrastTitle'])}</h2>
  <p>{fill(a['contrastText'])}</p>
  <h2>{esc(a['themeTitle'])}</h2>
  <p>{fill(a['themeText'])}</p>
  <h2>{esc(a['contactTitle'])}</h2>
  <p>{fill(a['contactText'])}</p>
</main>
""" + footer(code, t)


def not_found(t):
    """docs/404.html, which GitHub Pages serves for every address it doesn't have: English, not indexed."""
    homes = "".join(f'<li><a href="{home_path(c)}" hreflang="{c}" lang="{c}">{esc(tr[c]["name"])}</a></li>' for c in LANGUAGES)
    return head("en", t, "Page not found | Schnellbild", "This page doesn't exist. Schnellbild, the image and video viewer for macOS, is on its home page.",
                robots="noindex") + topbar("en", t, home_path, sections=False) + f"""
<main class="wrap narrow page">
  <h1>Page not found</h1>
  <p>There is nothing at this address. Schnellbild's home page, in every language:</p>
  <ul class="homes">{homes}</ul>
</main>
""" + footer("en", t)


def markdown(text):
    """The little Markdown AppStore/EULA.md uses: # and ## headings, paragraphs (their line breaks kept), <https://…> links."""
    blocks = []
    for block in re.split(r"\n\s*\n", text.strip()):
        # A line break inside a paragraph stays one (the address)
        line = "<br>".join(esc(part) for part in block.splitlines())
        line = re.sub(r"&lt;(https://[^&\s]+)&gt;", r'<a href="\1">\1</a>', line)
        if line.startswith("## "):
            blocks.append(f"<h2>{line[3:]}</h2>")
        elif line.startswith("# "):
            blocks.append(f"<h1>{line[2:]}</h1>")
        else:
            blocks.append(f"<p>{line}</p>")
    return "\n  ".join(blocks)


def eula(t):
    """/eula/: the license agreement of the Mac App Store version (AppStore/EULA.md), in English as Apple gets it."""
    text = (ROOT / "AppStore" / "EULA.md").read_text(encoding="utf-8")
    return head("en", t, "License Agreement | Schnellbild",
                "The license agreement (EULA) of Schnellbild in the Mac App Store.", canonical="/eula/") + \
        topbar("en", t, home_path, sections=False) + f"""
<main class="wrap narrow page">
  {markdown(text)}
</main>
""" + footer("en", t)


def sitemaps(pages):
    """sitemap.xml, an index of one sitemap per language (sitemap-<lang>.xml): every page
    of the build that may be indexed (a canonical, no noindex), in the language of its
    <html lang>, with the alternates of its hreflang links. A page's lastmod stays until
    its HTML changes; a sitemap's is its newest page's."""
    before = {}
    for path in DOCS.glob("sitemap*.xml"):
        before.update(re.findall(r"<loc>([^<]+)</loc>\s*<lastmod>([^<]+)</lastmod>", path.read_text(encoding="utf-8")))
    today = datetime.date.today().isoformat()
    by_language = {}
    for file, text in pages.items():
        if file.suffix != ".html" or 'name="robots" content="noindex' in text:
            continue
        canonical = re.search(r'<link rel="canonical" href="([^"]+)">', text)
        if not canonical:
            continue
        loc = canonical.group(1)
        language = re.search(r'<html lang="([^"]+)">', text).group(1)
        unchanged = file.exists() and file.read_bytes() == text.encode("utf-8")
        lastmod = before[loc] if unchanged and loc in before else today
        alternates = "".join(f'\n    <xhtml:link rel="alternate" hreflang="{lang}" href="{href}"/>'
                             for lang, href in re.findall(r'<link rel="alternate" hreflang="([^"]+)" href="([^"]+)">', text))
        by_language.setdefault(language, []).append(
            (lastmod, f"  <url>\n    <loc>{loc}</loc>\n    <lastmod>{lastmod}</lastmod>{alternates}\n  </url>"))
    files, index = {}, []
    for language, entries in by_language.items():
        name = f"sitemap-{language.lower()}.xml"
        files[DOCS / name] = ('<?xml version="1.0" encoding="UTF-8"?>\n'
                              '<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9" xmlns:xhtml="http://www.w3.org/1999/xhtml">\n'
                              + "\n".join(entry for _, entry in entries) + "\n</urlset>\n")
        newest = max(lastmod for lastmod, _ in entries)
        index.append(f"  <sitemap>\n    <loc>{SITE}/{name}</loc>\n    <lastmod>{newest}</lastmod>\n  </sitemap>")
    files[DOCS / "sitemap.xml"] = ('<?xml version="1.0" encoding="UTF-8"?>\n'
                                   '<sitemapindex xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">\n'
                                   + "\n".join(index) + "\n</sitemapindex>\n")
    return files


def manifest(t):
    return json.dumps({
        "name": "Schnellbild", "short_name": "Schnellbild", "description": t["seoDescription"], "lang": "en",
        "start_url": "/", "display": "browser", "theme_color": THEME["light"], "background_color": THEME["light"],
        "icons": [{"src": f"/icon-{size}.png", "sizes": f"{size}x{size}", "type": "image/png"} for size in (192, 512)],
    }, ensure_ascii=False, indent=2) + "\n"


english = json.loads((I18N / "en.json").read_text(encoding="utf-8"))
tr = {code: load(code, english) for code in LANGUAGES}
# Texts no page may carry: nothing is written while there are any
refused = []
# (the formats' dashes and dots: Formats checks them)
for code in LANGUAGES:
    for where, text in strings({k: v for k, v in tr[code].items() if k != "formats"}):
        if re.search(unwanted(code), text):
            problems.append(f"{code}: {where} has a dash or a middle dot (see Working conventions)")
    # Some texts go into the pages as HTML: only the markup the texts use
    for where, text in strings(tr[code]):
        refused.extend(f"{code}: {where} has {p}" for p in markup_problems(text))
    # The slugs are folders of the site
    for key in ("privacySlug", "accessibilitySlug", "formatsSlug", "alternativesSlug"):
        if not re.fullmatch(r"[a-z0-9]+(?:-[a-z0-9]+)*", tr[code][key]):
            refused.append(f"{code}: {key} {tr[code][key]!r} isn't a slug (lower case letters, digits, hyphens)")
if refused:
    for line in refused:
        print("problem:", line, file=sys.stderr)
    sys.exit("no page is made from these texts (site/i18n, listed above)")
if re.search(unwanted("en"), (ROOT / "AppStore" / "EULA.md").read_text(encoding="utf-8")):
    problems.append("AppStore/EULA.md has a dash or a middle dot (see Working conventions)")
alternatives = Alternatives({
    "esc": esc, "head": head, "topbar": topbar, "footer": footer, "shot": shot, "icon": icon, "home_path": home_path,
    "ALT_HERO_SIZES": ALT_HERO_SIZES, "folder": folder, "json_ld": json_ld, "tr": tr, "LANGUAGES": LANGUAGES, "SITE": SITE, "DMG": DMG, "actions": actions,
    "missing": missing, "problems": problems})
formats = Formats({
    "esc": esc, "head": head, "topbar": topbar, "footer": footer, "home_path": home_path, "folder": folder,
    "json_ld": json_ld, "breadcrumb_list": breadcrumb_list, "tr": tr, "LANGUAGES": LANGUAGES, "SITE": SITE,
    "DMG": DMG, "actions": actions, "DOCS": DOCS, "problems": problems})
alternative_pages = alternatives.pages()
# The list of formats is what the app shows, and the README's tables name every one
problems.extend(differences(formats.formats))
problems.extend(f"README.md's format tables lack `.{ext}` (python3 Scripts/site_formats.py readme)"
                for ext in readme_missing(formats.formats, (ROOT / "README.md").read_text(encoding="utf-8")))

pages = {}
for code in LANGUAGES:
    pages[DOCS / folder(code) / "index.html"] = home(code, tr[code])
    pages[DOCS / folder(code) / tr[code]["privacySlug"] / "index.html"] = privacy(code, tr[code])
    pages[DOCS / folder(code) / tr[code]["accessibilitySlug"] / "index.html"] = accessibility(code, tr[code])
    if not exists(DOCS / "og" / f"{code}.jpg"):
        problems.append(f"{code}: docs/og/{code}.jpg is missing (python3 Scripts/make_site_images.py og)")

pages.update(alternative_pages)
pages.update(formats.pages())
pages[DOCS / "eula" / "index.html"] = eula(tr["en"])
pages[DOCS / "404.html"] = not_found(tr["en"])
pages[DOCS / "site.webmanifest"] = manifest(tr["en"])
pages[DOCS / "robots.txt"] = f"User-agent: *\nAllow: /\n\nSitemap: {SITE}/sitemap.xml\n"
pages.update(sitemaps(pages))

for line in missing:
    print("missing, English used:", line, file=sys.stderr)
for line in problems:
    print("problem:", line, file=sys.stderr)

# Pages the build doesn't make (a language's old privacy slug, a sitemap of a
# language that is gone) would stay online.
orphans = sorted(str(p.relative_to(ROOT)) for p in [*DOCS.rglob("index.html"), *DOCS.glob("sitemap*.xml")] if p not in pages)

if "--check" in sys.argv:
    stale = [str(p.relative_to(ROOT)) for p, text in pages.items()
             if not exists(p) or p.read_bytes() != text.encode("utf-8")]
    if stale:
        sys.exit("docs/ is out of date, run python3 Scripts/build_site.py: " + ", ".join(stale))
    if orphans or missing or problems:
        sys.exit("docs/ has pages the build doesn't make: " + ", ".join(orphans) if orphans
                 else "the site has problems (listed above)" if problems else "translations are missing (listed above)")
    print(f"docs/ is up to date ({len(pages)} pages)")
else:
    for path, text in pages.items():
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text, encoding="utf-8")
    print(f"{len(pages)} pages written")
    for orphan in orphans:
        print("not made by the build, delete it:", orphan, file=sys.stderr)
    if missing or orphans or problems:
        sys.exit(1)
