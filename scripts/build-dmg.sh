#!/usr/bin/env bash
#
# Build, Developer ID–sign, notarize, and staple a distributable rufus4mac DMG.
#
# Release build. Set ARCH=arm64 (default: native) or ARCH=x86_64 for Intel/Hackintosh.
# The bundled Homebrew wimlib must match the target arch.
# Signing and notarization require the keychain credentials listed below.
#
# Prerequisites
#   1. Developer ID Application cert in the keychain:
#        security find-identity -v -p codesigning
#      (expected: "Developer ID Application: HUCONN Co.,Ltd. (XGJ87M8ZZR)")
#   2. A notarytool keychain profile named "rufus4mac-notary":
#        xcrun notarytool store-credentials rufus4mac-notary \
#          --apple-id "<your-apple-id>" --team-id XGJ87M8ZZR --password "<app-specific-pw>"
#   3. xcodegen + Xcode 26 installed.
#
set -euo pipefail
cd "$(dirname "$0")/.."

IDENTITY="${CODE_SIGN_IDENTITY:-}"
NOTARY_PROFILE="${NOTARY_PROFILE:-}"
ARCH="${ARCH:-$(uname -m)}"
if [ -z "$IDENTITY" ] && security find-identity -v -p codesigning 2>/dev/null | grep -q "Developer ID Application"; then
    IDENTITY="$(security find-identity -v -p codesigning | awk -F'"' '/Developer ID Application/{print $2; exit}')"
fi
if [ -z "$IDENTITY" ]; then
    echo "No Developer ID identity found; falling back to ad-hoc signing (no notarization)."
    IDENTITY="-"
fi
BUILD_DIR="build"
DERIVED="$BUILD_DIR/DerivedData"
APP="$BUILD_DIR/Release/RufusApp.app"
# Version comes from the Xcode project (project.yml is not committed).
VERSION="$(awk -F'= ' '/MARKETING_VERSION =/{gsub(/[; ]/,"",$2); print $2; exit}' rufus4mac.xcodeproj/project.pbxproj)"
[ -n "$VERSION" ] || { echo "could not read MARKETING_VERSION from project.pbxproj" >&2; exit 1; }
DMG="$BUILD_DIR/rufus4mac-$VERSION.dmg"

if [ -f project.yml ]; then
    echo "==> Regenerating project"
    xcodegen generate
else
    echo "==> project.yml not found; using committed xcodeproj"
fi

echo "==> Building RufusApp (Release, $ARCH, identity: $IDENTITY)"
rm -rf "$BUILD_DIR/Release"
mkdir -p "$BUILD_DIR/Release"
SIGN_FLAGS=""
[ "$IDENTITY" != "-" ] && SIGN_FLAGS="DEVELOPMENT_TEAM=XGJ87M8ZZR CODE_SIGN_STYLE=Manual"
# shellcheck disable=SC2086
xcodebuild -project rufus4mac.xcodeproj -scheme RufusApp -configuration Release \
    -derivedDataPath "$DERIVED" -destination 'platform=macOS' \
    ARCHS="$ARCH" ONLY_ACTIVE_ARCH=NO \
    CODE_SIGN_IDENTITY="$IDENTITY" \
    $SIGN_FLAGS \
    build
cp -R "$DERIVED/Build/Products/Release/RufusApp.app" "$APP"

echo "==> Bundling wimlib-imagex ($ARCH)"
bash scripts/bundle-wimlib.sh "$APP/Contents/Resources/wimlib" "$ARCH"

# Sign inside-out: the bundled wimlib binary + dylib were mutated by install_name_tool
# (which invalidates their signatures), so they MUST be re-signed individually with the
# hardened runtime before the app bundle is sealed — otherwise AMFI refuses to exec the
# bundled wimlib-imagex in the distributed (hardened-runtime) app.
echo "==> Signing bundled wimlib (inside-out)"
RUNTIME_FLAG="--options runtime"
TIMESTAMP_FLAG="--timestamp"
[ "$IDENTITY" = "-" ] && { RUNTIME_FLAG=""; TIMESTAMP_FLAG=""; }
# shellcheck disable=SC2086
codesign --force $RUNTIME_FLAG $TIMESTAMP_FLAG --sign "$IDENTITY" \
    "$APP/Contents/Resources/wimlib/"*.dylib
# shellcheck disable=SC2086
codesign --force $RUNTIME_FLAG $TIMESTAMP_FLAG --sign "$IDENTITY" \
    "$APP/Contents/Resources/wimlib/wimlib-imagex"

# There is no embedded privileged helper — the privileged write goes through Apple's `authopen`.
echo "==> Signing app bundle"
# shellcheck disable=SC2086
codesign --force $RUNTIME_FLAG $TIMESTAMP_FLAG \
    --sign "$IDENTITY" "$APP"

echo "==> Verifying signatures"
codesign --verify --deep --strict --verbose=2 "$APP"

echo "==> Creating DMG"
rm -f "$DMG"
STAGING="$(mktemp -d "$BUILD_DIR/dmg-staging.XXXXXX")"
trap 'rm -rf "$STAGING"' EXIT
ditto "$APP" "$STAGING/RufusApp.app"
ln -s /Applications "$STAGING/Applications"
hdiutil create -volname "rufus4mac $VERSION" -srcfolder "$STAGING" -ov -format UDZO "$DMG"

if [ "$IDENTITY" != "-" ] && [ -n "$NOTARY_PROFILE" ]; then
    codesign --force --timestamp --sign "$IDENTITY" "$DMG"

    echo "==> Notarizing (this can take a few minutes)"
    xcrun notarytool submit "$DMG" --keychain-profile "$NOTARY_PROFILE" --wait

    echo "==> Stapling"
    xcrun stapler staple "$DMG"

    echo "==> Gatekeeper assessment"
    xcrun stapler validate "$DMG"
    spctl --assess --type open --context context:primary-signature --verbose=2 "$DMG"

    echo "Done. Notarized DMG: $DMG"
else
    echo "Done. Ad-hoc-signed DMG (no notarization): $DMG"
fi
