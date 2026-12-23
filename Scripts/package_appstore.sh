#!/bin/bash
# Wraps the app signed for the Mac App Store (Scripts/build_app.sh with
# APPSTORE_SIGN_IDENTITY and the App Store profiles) in the installer package
# App Store Connect takes, signed with APPSTORE_INSTALLER_IDENTITY ("3rd Party
# Mac Developer Installer: …" / "Mac Installer Distribution: …"); without it
# the package is unsigned (a dry run: App Store Connect refuses it).
#
#   Scripts/package_appstore.sh [<Schnellbild.app>] [<Schnellbild.pkg>]
#
# Upload: Transporter (Mac App Store), or
#   xcrun altool --upload-package build/Schnellbild.pkg --type macos --apple-id <app.json appleId> \
#     --bundle-id art.haushoppe.schnellbild --bundle-short-version-string <version> --bundle-version <build> \
#     --apiKey … --apiIssuer …   (what .github/workflows/appstore.yml runs)
set -euo pipefail
# A relative argument names a path of the caller's: made absolute before the cd
for arg in "$@"; do shift; case "$arg" in /*|'') set -- "$@" "$arg" ;; *) set -- "$@" "$PWD/$arg" ;; esac; done
cd "$(dirname "$0")/.."
APP="${1:-build/Schnellbild.app}"
PKG="${2:-build/Schnellbild.pkg}"
INSTALLER="$(printf '%s' "${APPSTORE_INSTALLER_IDENTITY:-}" | sed 's/^ *//; s/ *$//')"

# The App Store build has no update check and never goes online: its XPC
# service is left out when signing (sign_app.sh with APPSTORE_SIGN_IDENTITY
# or SCHNELLBILD_APPSTORE=1); a bundle that still carries it is refused,
# signed package or dry run
[ ! -e "$APP/Contents/XPCServices" ] \
  || { echo "!! $APP carries the update service (Contents/XPCServices): the App Store build never goes online" >&2; exit 1; }

# Every variant sign_app.sh makes is in the App Sandbox; only the App Store's
# carries its provisioning profile, the App ID only a profile grants and the
# App Store certificate. A signed package takes nothing else; a dry run (no
# installer identity) takes any sandboxed build
ENTITLEMENTS="$(codesign -d --entitlements - --xml "$APP" 2>/dev/null)" && [ -n "$ENTITLEMENTS" ] \
  || { echo "!! no entitlements in the signature of $APP" >&2; exit 1; }
[[ "$ENTITLEMENTS" == *com.apple.security.app-sandbox* ]] \
  || { echo "!! $APP is not in the App Sandbox" >&2; exit 1; }
# Neither the app nor an extension may go online
for part in "$APP" "$APP"/Contents/PlugIns/*.appex "$APP"/Contents/Extensions/*.appex; do
  [ -d "$part" ] || continue
  signed="$(codesign -d --entitlements - --xml "$part" 2>/dev/null)" && [ -n "$signed" ] \
    || { echo "!! no entitlements in the signature of $part" >&2; exit 1; }
  if [[ "$signed" == *com.apple.security.network* ]]; then
    echo "!! $part may go online: the App Store build never does" >&2; exit 1
  fi
done
if [ -n "$INSTALLER" ]; then
  [ -f "$APP/Contents/embedded.provisionprofile" ] \
    || { echo "!! $APP is not the App Store variant (no provisioning profile)" >&2; exit 1; }
  [[ "$ENTITLEMENTS" == *com.apple.application-identifier* ]] \
    || { echo "!! $APP is not the App Store variant (no App ID entitlement)" >&2; exit 1; }
  codesign -dvv "$APP" 2>&1 | grep -qE '^Authority=(Apple Distribution|3rd Party Mac Developer Application): ' \
    || { echo "!! $APP is not signed for the App Store (Apple Distribution)" >&2; exit 1; }
fi
rm -f "$PKG"
if [ -n "$INSTALLER" ]; then
  productbuild --component "$APP" /Applications --sign "$INSTALLER" "$PKG"
else
  echo "   (no APPSTORE_INSTALLER_IDENTITY: an unsigned package, as a dry run)"
  productbuild --component "$APP" /Applications "$PKG"
fi
pkgutil --check-signature "$PKG" || true
echo "==> $PKG"
