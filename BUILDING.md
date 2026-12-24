# Building Schnellbild

> **Requirement:** a full **Xcode** install (not just the Command Line Tools: they have no macOS platform metadata and can't build SwiftUI).

```bash
# Activate Xcode (one-time):
sudo xcode-select -s /Applications/Xcode.app/Contents/Developer
sudo xcodebuild -license accept

# In the project folder:
./Scripts/fetch_vlckit.sh   # vendors our VLCKit build once (~70 MB download)
swift build                 # compiles (checks the code)
./Scripts/build_app.sh      # → build/Schnellbild.app
open build/Schnellbild.app  # starts the app
```

`swift run` can't start the app: the executable looks for VLCKit in `../Frameworks` next to it (VLCKit's install name), where only the app bundle has it. `build_app.sh` embeds it there.

Video formats macOS can't play natively (AVI, MKV, WebM …) are handled by a vendored **VLCKit**: our build of VideoLAN's source without VLC's GPL modules and without its network modules (`Scripts/build_vlckit_lgpl.sh`, published as a pre-release of this repository), fetched and SHA-256-verified by `Scripts/fetch_vlckit.sh` (gitignored). Native formats stay on AVKit.

The VLCKit build is reproducible: run in a work folder of the same path with the same Xcode, it gives the same bytes every time (fixed build date, no archive dates, fixed compiler user and host names, source paths relative to VLCKit's tree; the zip and tar packed by `Scripts/pack_tree.py`). To check it, start `vlckit-lgpl.yml` with the input `twice` (`gh workflow run vlckit-lgpl.yml -f twice=true -f publish=false`): it builds VLCKit on two runners and its job `compare` (`Scripts/compare_vlckit_builds.sh`) compares the framework, its zip, the published sources and every static library and object file, and fails on any difference. A build of the same commit can be compared with a published release by the tree SHA-256 in the release's notes (`tree_sha256` in `Scripts/fetch_verified.sh`).

## App bundle and DMG

```bash
./Scripts/build_app.sh      # → build/Schnellbild.app (icon, Info.plist, VLCKit embedded, ad-hoc signed)
./Scripts/package_dmg.sh dmg   # → dist/Schnellbild.dmg (needs dmgbuild, see Installer/requirements.txt)
MACOS_SIGN_IDENTITY=- ./Scripts/package_dmg.sh sign   # → dist/signed/Schnellbild.dmg: the release's signing, tried ad hoc on that DMG
```

The app is reproducible: `./Scripts/reproducible_build.sh` builds the checked-out commit in a fixed folder, and the same commit with the same Xcode gives the same bytes on every Mac, but for the signatures, the provisioning profiles and the build machine's macOS version. `python3 -I Scripts/compare_apps.py <one.app> <other.app>` compares two builds file by file; the workflow `reproducible.yml` does so for a build on macOS 15 and one on macOS 26, and with `-f tag=v<x.y.z>` also with the app in that release's DMG.

The icon comes from `Scripts/make_icon.swift`, the DMG window's background from `Scripts/make_dmg_background.swift` (both CoreGraphics, no external tools).

## Downloads

Everything the app's build, its tests and CI fetch comes from this repository's own releases, each file checked against its pinned SHA-256: VLCKit (`fetch_vlckit.sh`), the UnRAR source (`fetch_unrar.sh`), the LibRaw source (`fetch_libraw.sh`), the map and globe data (`fetch_map.sh`, `fetch_globe.sh`), XcodeGen (`fetch_xcodegen.sh`) and the Python wheels `dmgbuild` needs (release workflow, `Installer/requirements.txt`) from the pre-release `build-deps`. Only when our copy can't be reached does a script ask the original source, with the same pin: rarlab.com for UnRAR, libraw.org for LibRaw, XcodeGen's GitHub release, PyPI for the wheels (`--require-hashes`). The scripts that make the data (`build_map_data.py`, `build_globe_data.py`) take their inputs from the archive releases `map-source-…` and `globe-source-…` the same way.

## Tests

Unit tests run via SwiftPM. The script vendors VLCKit and copies it into the test bundle, since SwiftPM doesn't embed binary frameworks there:

```bash
./Scripts/test.sh
```

End-to-end UI tests use XCUITest, which needs an Xcode project generated from `project.yml` with [xcodegen](https://github.com/yonaskolb/XcodeGen):

```bash
export PATH="$(./Scripts/fetch_xcodegen.sh):$PATH"   # the version CI uses, checksum-verified
xcodegen generate
xcodebuild test -project Schnellbild.xcodeproj -scheme Schnellbild \
  -destination 'platform=macOS' -only-testing:SchnellbildUITests
```

CI runs them against the bundle `build_app.sh` makes (`TEST_RUNNER_SCHNELLBILD_APP=<path to Schnellbild.app>` before `xcodebuild`), so the app runs in the App Sandbox exactly as it ships; the Xcode build alone gets Xcode's own exceptions for testing (read access to the whole disk). Against such a bundle the scheme `SchnellbildUITests` with `TEST_TARGET_NAME=` after the other arguments builds the tests without the app's Debug build, as CI does. The tests keep their folders in `/Users/Shared/SchnellbildUITests` (make it first) and open them to the app through the open panel; the tests of other volumes want a disk image mounted at `/Volumes/SchnellbildUITests` (`hdiutil create -size 64m -fs APFS -volname SchnellbildUITests x.dmg && hdiutil attach x.dmg`).

CI runs both on every push to `main` that changes something the build or the tests read (`ci.yml`'s `paths`; `CIPathsTests` checks the list).

## Screenshots

The README pictures come from the workflow **Screenshots** (`gh workflow run screenshots.yml`). On a clean GitHub runner it draws a sample library of photos and videos (`Scripts/make_sample_media.swift`, the same on every run), drives the app through its views (`UITests/ReadmeScreenshots.swift`) and photographs the window with its shadow, in light and dark mode. `-f language=<lang>` takes one of the app's languages (`en`, `de`, `pt-BR`, `zh-Hans` …), `-f language=all` every one; each language's PNGs land in the artifact `screenshots-<lang>`. The pictures have two pixels a point (a virtual Retina display on the runner). The originals live in a pre-release, the repository keeps only the WebP sizes the website and README load:

```bash
gh run download <run id> -n screenshots-en -D shots/en       # one folder per language
python3 Scripts/make_site_images.py publish shots/*         # originals into a new pre-release screenshots-<date>[-<n>] and build/screenshots/
python3 Scripts/make_site_images.py shots                   # the sizes the website and README load
Scripts/fetch_screenshots.sh                                # elsewhere: the originals into build/screenshots/
python3 Scripts/build_site.py --check
```

## Releases

```sh
Scripts/release.sh 1.2.3   # on a clean main that is origin/main
```

It sets the version in `Resources/Info.plist` (the build number one higher), `project.yml` and `CLAUDE.md`, builds the website (its pages name the version), checks all of it with `Scripts/check_release_version.sh`, commits "Version 1.2.3 (build)", pushes `main` and pushes the tag `v1.2.3`. It stops before changing anything when `main` has changes, isn't `origin/main` or the tag exists. Stopped after the commit (the push failed): `git push origin main && git tag v1.2.3 && git push origin v1.2.3` finishes it by hand.

The tag `vX.Y.Z` first checks that it is the version in `Resources/Info.plist` and `project.yml` (`Scripts/check_release_version.sh`), then builds the app, signs it with the Developer ID, packs the DMG and submits it to Apple for notarization; once Apple accepts it, the DMG is attached to the GitHub Release (`release.yml`, `mac-release.yml`). The workflow **DMG preview** photographs the DMG window in Finder.
