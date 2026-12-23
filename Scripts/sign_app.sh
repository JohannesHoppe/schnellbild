#!/bin/bash
# Signs Schnellbild.app (Scripts/build_app.sh), from the inside out, every part
# in the App Sandbox:
#   the app                  Sandbox/Schnellbild.entitlements
#   the thumbnail extension  Sandbox/SchnellbildThumbnails.entitlements
#   the media extension      FormatReader/FormatReader.entitlements
#   the update service       Sandbox/SchnellbildUpdates.entitlements (XPC,
#                            the DMG build only: network.client, no files)
#
# One app, three ways to sign it:
#   APPSTORE_SIGN_IDENTITY  the Mac App Store ("Apple Distribution: …"): each
#                           part with its App Store profile (APP_PROFILE,
#                           THUMBNAILS_PROFILE, FORMATS_PROFILE); the update
#                           service is removed first (the Store updates the
#                           app, and the Store build never goes online).
#                           SCHNELLBILD_APPSTORE=1 makes that variant without
#                           the identity (an ad hoc dry run of the package)
#   MACOS_SIGN_IDENTITY     the DMG ("Developer ID Application: …", notarized):
#                           Hardened Runtime; the media extension with its
#                           Developer ID profile (FORMATS_PROFILE), which its
#                           entitlement needs
#   neither                 ad hoc, for local and CI builds
# The entitlements only a profile allows (App ID, team, the media extension's)
# are left out where there is no profile for them; where there is one, it is
# checked against them before anything is signed (check_profile).
#
#   Scripts/sign_app.sh <Schnellbild.app>
set -euo pipefail
# A relative argument names a path of the caller's: made absolute before the cd
for arg in "$@"; do shift; case "$arg" in /*|'') set -- "$@" "$arg" ;; *) set -- "$@" "$PWD/$arg" ;; esac; done
cd "$(dirname "$0")/.."
ROOT="$(pwd)"
APP="${1:?usage: sign_app.sh <Schnellbild.app>}"
trim() { printf '%s' "$1" | sed 's/^ *//; s/ *$//'; }
STORE_ID="$(trim "${APPSTORE_SIGN_IDENTITY:-}")"
DEVID="$(trim "${MACOS_SIGN_IDENTITY:-}")"
APPEX="$APP/Contents/PlugIns/SchnellbildThumbnails.appex"
FORMATS="$APP/Contents/Extensions/SchnellbildFormats.appex"
UPDATES="$APP/Contents/XPCServices/SchnellbildUpdates.xpc"
TMP="$(mktemp -d)"
# bash 3.2 reports an aborted expansion (an unset variable) as success once an
# EXIT trap runs: the trap fails unless the script got to its end.
trap 'rm -rf "$TMP"; [ -n "${finished:-}" ] || exit 1' EXIT

APP_ENT="$ROOT/Sandbox/Schnellbild.entitlements"
THUMB_ENT="$ROOT/Sandbox/SchnellbildThumbnails.entitlements"
FORMATS_ENT="$ROOT/FormatReader/FormatReader.entitlements"
UPDATES_ENT="$ROOT/Sandbox/SchnellbildUpdates.entitlements"
STORE_VARIANT=""
if [ -n "$STORE_ID" ] || [ "${SCHNELLBILD_APPSTORE:-}" = 1 ]; then STORE_VARIANT=1; fi

# The Mac App Store build has no update check: its XPC service goes before
# anything is signed (removing it afterwards would break the app's seal)
if [ -n "$STORE_VARIANT" ] && [ -e "$APP/Contents/XPCServices" ]; then
  echo "==> The App Store build: the update service left out"
  rm -rf "$APP/Contents/XPCServices"
fi

# without_profile <entitlements> <out>: what only a profile allows, left out
without_profile() { "$ROOT/Scripts/entitlements.sh" "$1" "$2"; }

# The SHA-1 of each certificate of the keychains' signing identities named
# <identity> (its name, or its SHA-1 itself)
#   identity_hashes <identity>
identity_hashes() {
  security find-identity -v -p codesigning 2>/dev/null \
    | sed -nE 's/^ *[0-9]+\) ([0-9A-F]{40}) "(.*)"$/\1 \2/p' \
    | while read -r hash name; do
        if [ "$name" = "$1" ] || [ "$hash" = "$1" ]; then echo "$hash"; fi
      done
}

# check_profile <profile> <entitlements> <bundle> <identity>: the profile allows
# what the bundle is signed with (its App ID is the bundle's, its team and
# every entitlement only a profile grants match), was made for the
# certificate of the identity that signs (a new certificate needs new
# profiles, docs/SIGNING.md), and hasn't run out. macOS would refuse to start
# a part whose profile doesn't, and App Store Connect the upload.
check_profile() {
  local profile="$1" ent="$2" bundle="$3" identity="$4" decoded name bundle_id key want got app_id team expires i cert hashes found=""
  name="$(basename "$bundle")"
  decoded="$TMP/$name.profile.plist"
  security cms -D -i "$profile" > "$decoded" 2>/dev/null \
    || { echo "!! $profile (for $name) is not a provisioning profile" >&2; exit 1; }
  bundle_id="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$bundle/Contents/Info.plist")"
  app_id="$(/usr/libexec/PlistBuddy -c 'Print :Entitlements:com.apple.application-identifier' "$decoded" 2>/dev/null || true)"
  team="$(/usr/libexec/PlistBuddy -c 'Print :TeamIdentifier:0' "$decoded" 2>/dev/null || true)"
  [ -n "$team" ] && [ "$app_id" = "$team.$bundle_id" ] \
    || { echo "!! the profile for $name is for the App ID '$app_id', the bundle is $bundle_id (team '$team')" >&2; exit 1; }
  for key in com.apple.application-identifier com.apple.developer.team-identifier \
             com.apple.developer.mediaextension.formatreader; do
    want="$(/usr/libexec/PlistBuddy -c "Print :$key" "$ent" 2>/dev/null)" || continue
    got="$(/usr/libexec/PlistBuddy -c "Print :Entitlements:$key" "$decoded" 2>/dev/null || echo '(not in the profile)')"
    [ "$want" = "$got" ] \
      || { echo "!! $name is signed with $key = $want, its profile allows $got" >&2; exit 1; }
  done
  hashes="$(identity_hashes "$identity")"
  [ -n "$hashes" ] || { echo "!! no signing identity \"$identity\" in the keychains" >&2; exit 1; }
  for ((i = 0; ; i++)); do
    cert="$(plutil -extract "DeveloperCertificates.$i" raw -o - "$decoded" 2>/dev/null)" || break
    cert="$(printf '%s' "$cert" | base64 -D | openssl x509 -inform der -noout -fingerprint -sha1 2>/dev/null \
      | sed 's/.*=//; s/://g')" || continue
    if [ -n "$cert" ] && printf '%s\n' "$hashes" | grep -qx "$cert"; then found=1; break; fi
  done
  [ -n "$found" ] \
    || { echo "!! the profile for $name wasn't made for the certificate of $identity (make the profile again with it, docs/SIGNING.md)" >&2; exit 1; }
  expires="$(plutil -extract ExpirationDate raw -o - "$decoded")"
  [[ "$expires" > "$(date -u +%Y-%m-%dT%H:%M:%SZ)" ]] \
    || { echo "!! the profile for $name ran out on $expires (docs/SIGNING.md)" >&2; exit 1; }
  echo "   profile for $name: $app_id, until $expires"
}

if [ -n "$STORE_ID" ]; then
  echo "==> Signing for the Mac App Store with: $STORE_ID"
  for name in APP_PROFILE THUMBNAILS_PROFILE FORMATS_PROFILE; do
    [ -f "${!name:-}" ] || { echo "!! $name (an App Store provisioning profile) is missing" >&2; exit 1; }
  done
  check_profile "$APP_PROFILE" "$APP_ENT" "$APP" "$STORE_ID"
  check_profile "$THUMBNAILS_PROFILE" "$THUMB_ENT" "$APPEX" "$STORE_ID"
  check_profile "$FORMATS_PROFILE" "$FORMATS_ENT" "$FORMATS" "$STORE_ID"
  cp "$APP_PROFILE" "$APP/Contents/embedded.provisionprofile"
  cp "$THUMBNAILS_PROFILE" "$APPEX/Contents/embedded.provisionprofile"
  cp "$FORMATS_PROFILE" "$FORMATS/Contents/embedded.provisionprofile"
  OPTS=(--force --sign "$STORE_ID" --options runtime --timestamp)
else
  without_profile "$APP_ENT" "$TMP/app.entitlements"; APP_ENT="$TMP/app.entitlements"
  without_profile "$THUMB_ENT" "$TMP/thumbnails.entitlements"; THUMB_ENT="$TMP/thumbnails.entitlements"
  if [ -n "$DEVID" ]; then
    echo "==> Signing with: $DEVID"
    OPTS=(--force --sign "$DEVID" --options runtime --timestamp)
    if [ -n "${FORMATS_PROFILE:-}" ] && [ -f "$FORMATS_PROFILE" ]; then
      check_profile "$FORMATS_PROFILE" "$FORMATS_ENT" "$FORMATS" "$DEVID"
      cp "$FORMATS_PROFILE" "$FORMATS/Contents/embedded.provisionprofile"
    else
      echo "   (media extension without its entitlement: no FORMATS_PROFILE)"
      without_profile "$FORMATS_ENT" "$TMP/formats.entitlements"; FORMATS_ENT="$TMP/formats.entitlements"
    fi
  else
    echo "==> Ad hoc signing (the media extension without its entitlement)"
    OPTS=(--force --sign -)
    without_profile "$FORMATS_ENT" "$TMP/formats.entitlements"; FORMATS_ENT="$TMP/formats.entitlements"
  fi
fi

# A release (Developer ID or Mac App Store) carries only a VLCKit that passes
# the module check: the copy in the app is checked, whoever built it
if [ -n "$STORE_ID$DEVID" ]; then
  MACOS_SIGN_IDENTITY="$DEVID" APPSTORE_SIGN_IDENTITY="$STORE_ID" \
    "$ROOT/Scripts/check_vlckit.sh" "$APP/Contents/Frameworks/VLCKit.framework/Versions/A/VLCKit"
fi

is_macho() {
  case "$(xxd -p -l 4 "$1")" in
    cffaedfe|cafebabe|cefaedfe|bebafeca) return 0 ;;
    *) return 1 ;;
  esac
}
MAIN="$APP/Contents/MacOS/Schnellbild"
# Every other file with machine code, longest paths first (nested before what
# holds it), handed to codesign in that order: it signs its paths one by one
find "$APP/Contents" -type f ! -path "$MAIN" ! -path "$APPEX/Contents/MacOS/*" ! -path "$FORMATS/Contents/MacOS/*" \
  ! -path "$UPDATES/Contents/MacOS/*" -print0 \
  | while IFS= read -r -d '' f; do if is_macho "$f"; then printf '%s\n' "$f"; fi; done \
  | awk '{ print length, $0 }' | sort -rn | cut -d' ' -f2- \
  | tr '\n' '\0' | xargs -0 codesign "${OPTS[@]}"
codesign "${OPTS[@]}" "$APP/Contents/Frameworks/VLCKit.framework"
codesign "${OPTS[@]}" --entitlements "$THUMB_ENT" "$APPEX"
codesign "${OPTS[@]}" --entitlements "$FORMATS_ENT" "$FORMATS"
PARTS=("$APP" "$APPEX" "$FORMATS")
if [ -d "$UPDATES" ]; then
  codesign "${OPTS[@]}" --entitlements "$UPDATES_ENT" "$UPDATES"
  PARTS+=("$UPDATES")
fi
codesign "${OPTS[@]}" --entitlements "$APP_ENT" "$APP"
codesign --verify --strict --deep "$APP"

# Every part must be in the App Sandbox. The App Store build never goes
# online: no update service, no part with a network entitlement. Entitlements
# that can't be read fail.
if [ -n "$STORE_VARIANT" ] && [ -e "$APP/Contents/XPCServices" ]; then
  echo "!! the App Store build carries the update service" >&2; exit 1
fi
for part in "${PARTS[@]}"; do
  signed="$(codesign -d --entitlements - --xml "$part" 2>/dev/null)" && [ -n "$signed" ] \
    || { echo "!! no entitlements in the signature of $part" >&2; exit 1; }
  [[ "$signed" == *com.apple.security.app-sandbox* ]] \
    || { echo "!! not in the App Sandbox: $part" >&2; exit 1; }
  if [ -n "$STORE_VARIANT" ] && [[ "$signed" == *com.apple.security.network* ]]; then
    echo "!! the App Store build may go online: $part" >&2; exit 1
  fi
done
echo "==> Signed; app and extensions in the App Sandbox"
finished=1
