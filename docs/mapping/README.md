# Source mappings

Schnellbild follows sources it doesn't set itself: specifications (Matroska, MPEG-TS, ISO BMFF, QOI, PCX, PMTiles, MVT, gzip, GPX, XMP, ISO 6709, ITU-T H.273, ITU-R BT.709 and BT.2100 …), the source code of the libraries it ships or imitates (VLC 3.0.24, VLCKit 3.7.5, libass, UnRAR, LibRaw, FFmpeg), other apps' documented behaviour (Phiewer's and IINA's keys), Apple's platform facts (key codes, App Store limits) and licences. Each document here maps what such a source says to what the app's code does, row by row.

**These mappings are binding.** The code follows them. A change to the code in an area, or to a row, needs Johannes' explicit yes; before changing code in an area, read its mapping.

| Area | Document | Code table |
|---|---|---|
| B1 Keyboard | [B1-keyboard.md](B1-keyboard.md) | `Tests/SchnellbildTests/B1KeyboardContracts.swift` |
| B2 VLC | [B2-vlc.md](B2-vlc.md) | `B2VLCContracts.swift` |
| B3 Subtitles | [B3-subtitles.md](B3-subtitles.md) | `B3SubtitlesContracts.swift` |
| B4 Video containers | [B4-containers.md](B4-containers.md) | `B4ContainersContracts.swift` |
| B5 Picture formats | [B5-pictures.md](B5-pictures.md) | `B5PicturesContracts.swift` |
| B6 Capture metadata | [B6-metadata.md](B6-metadata.md) | `B6MetadataContracts.swift` |
| B7 Languages and names | [B7-languages-names.md](B7-languages-names.md) | `B7LanguagesNamesContracts.swift` |
| B8 Map and globe | [B8-map-globe.md](B8-map-globe.md) | `B8MapGlobeContracts.swift` |
| B9 Licences and App Store | [B9-licences-store.md](B9-licences-store.md) | `B9LicencesStoreContracts.swift` |
| B10 Video levels | [B10-video-levels.md](B10-video-levels.md) | `B10VideoLevelsContracts.swift` |

Python scripts' rows are checked in `Scripts/tests/test_contracts_<area>.py` (`CONTRACTS`, see `Scripts/tests/contracts.py`).

## How a document is laid out

Each document names its sources first (exact file, version, URL and the date it was read), then one table:

| ID | Source says | Evidence | Code | Variants | Status |
|---|---|---|---|---|---|

- **ID**: `B<area>-<number>`, never reused; a row that goes away is marked, not renumbered.
- **Source says**: the rule, in a sentence.
- **Evidence**: where the source says it: a file and line of the source as shipped, or a URL with the section and the words quoted.
- **Code**: the file and symbol that implement it (`Schnellbild/SubtitleLines.swift` `ASSStyles.parse`), not a line number, which moves.
- **Variants**: the ways the rule is met that can differ (a format's variants, a platform, a preset, a language), comma-separated, or `all`. The check runs once per variant.
- **Status**: `matches` (the code does what the source says), `fixed` (it does since the mapping found it didn't), `kept: <reason>` (the code deliberately differs; the reason is Johannes' decision), `unverified` (no source could be found or opened: the check pins what the code does, nothing is guessed), `owner: <question>` (a question only Johannes can answer, such as a legal one; the check pins what the code does until he has).

## How it is held

Every row has a check in a code table, run through the app's own code (not a copy of its logic), for every variant the row names. `MappingTests.testEveryRowHasItsCheckAndEveryCheckItsRow` fails when a row has no check, a check has no row, or their variants differ. A check that fails is a deviation: CI fails until the code or, with Johannes' yes, the row is changed.

A new or changed row is checked against its source by someone other than whoever wrote it, from the source itself, before Johannes accepts it.
