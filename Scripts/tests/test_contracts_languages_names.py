"""The rows of docs/mapping/B7-languages-names.md about the App Store metadata
(AppStore/metadata/app.json) and the map builder's name keys
(Scripts/build_map_data.py), each checked through the files and code the
scripts read (see contracts.py).

    python3 -I -m unittest discover -s Scripts/tests -p 'test_contracts_languages_names.py'
"""
import importlib.util
import json
import os
import sys
import unittest

sys.dont_write_bytecode = True
SCRIPTS = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
ROOT = os.path.dirname(SCRIPTS)
sys.path.insert(0, SCRIPTS)
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from contracts import hold  # noqa: E402

spec = importlib.util.spec_from_file_location("build_map_data", os.path.join(SCRIPTS, "build_map_data.py"))
build_map_data = importlib.util.module_from_spec(spec)
spec.loader.exec_module(build_map_data)

METADATA = os.path.join(ROOT, "AppStore", "metadata")
LOCALIZATION = os.path.join(ROOT, "Resources", "Localization")

# Apple, "Managing metadata in your app by using locale shortcodes" (App Store
# Connect API documentation, read 2026-12-08): every locale shortcode.
STORE_SHORTCODES = [
    "ar-SA", "bn-BD", "ca", "zh-Hans", "zh-Hant", "hr", "cs", "da", "nl-NL", "en-AU", "en-CA", "en-GB", "en-US", "fi",
    "fr-FR", "fr-CA", "de-DE", "el", "gu-IN", "he", "hi", "hu", "id", "it", "ja", "kn-IN", "ko", "ms", "ml-IN", "mr-IN",
    "no", "or-IN", "pl", "pt-BR", "pt-PT", "pa-IN", "ro", "ru", "sk", "sl-SI", "es-MX", "es-ES", "sv", "ta-IN", "te-IN",
    "th", "tr", "uk", "ur-PK", "vi",
]

# The language macOS shows the app in for a Store locale (Bundle.preferredLocalizations
# over the app's 20 languages, observed on macOS 27.2)
SHOWN = {"pt-PT": "pt-BR", "no": "nb", "es-MX": "es", "es-ES": "es", "fr-CA": "fr", "fr-FR": "fr", "en-AU": "en",
         "en-CA": "en", "en-GB": "en", "en-US": "en", "de-DE": "de", "nl-NL": "nl"}


def app_languages():
    with open(os.path.join(METADATA, "app.json"), encoding="utf-8") as f:
        return json.load(f)["screenshots"]["languages"]


def store_locales():
    """The locales appstore_connect.swift sends: the folders with a name.txt."""
    return sorted(name for name in os.listdir(METADATA) if os.path.isfile(os.path.join(METADATA, name, "name.txt")))


def app_localizations():
    return sorted(name[:-len(".lproj")] for name in os.listdir(LOCALIZATION) if name.endswith(".lproj"))


def check_locales_are_store_shortcodes(_variant):
    languages = app_languages()
    assert sorted(languages) == store_locales(), (sorted(languages), store_locales())
    unknown = [locale for locale in languages if locale not in STORE_SHORTCODES]
    assert not unknown, unknown


def check_each_locale_shows_the_language_macos_shows(_variant):
    localizations = app_localizations()
    for locale, language in app_languages().items():
        assert language in localizations, (locale, language)
        assert language == SHOWN.get(locale, locale), (locale, language)
    assert sorted(set(app_languages().values())) == localizations, "every language has its screenshots"


def check_other_store_locales_have_no_metadata(_variant):
    others = [code for code in STORE_SHORTCODES if code not in app_languages()]
    assert len(others) == 24, others
    for code in others:
        assert not os.path.exists(os.path.join(METADATA, code)), code
        assert code.split("-")[0] not in [name.split("-")[0] for name in app_localizations()], code


# Protomaps, "Localization" (docs.protomaps.com/basemaps/localization):
# names under name:{language_code}, with name:pt and name:no (no name:nb)
PROTOMAPS_KEYS = {"pt-BR": "name:pt", "nb": "name:no", "zh-Hans": "name:zh-Hans", "zh-Hant": "name:zh-Hant"}


def check_name_keys(variant):
    keys = dict(zip(build_map_data.LANGUAGES, build_map_data.NAME_KEYS))
    if variant == "16 others":
        languages = [l for l in build_map_data.LANGUAGES if l not in PROTOMAPS_KEYS]
        assert len(languages) == 16, languages
        for language in languages:
            assert keys[language] == "name:" + language, (language, keys[language])
    else:
        assert keys[variant] == PROTOMAPS_KEYS[variant], (variant, keys[variant])


CONTRACTS = {
    "B7-36": (["all"], check_locales_are_store_shortcodes),
    "B7-37": (["all"], check_each_locale_shows_the_language_macos_shows),
    "B7-38": (["all"], check_other_store_locales_have_no_metadata),
    "B7-40": (["16 others", "pt-BR", "nb", "zh-Hans", "zh-Hant"], check_name_keys),
}


class LanguagesNamesContracts(unittest.TestCase):
    def test_every_row_holds(self):
        hold(self, CONTRACTS)


if __name__ == "__main__":
    unittest.main()
