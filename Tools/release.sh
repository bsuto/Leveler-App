#!/bin/zsh
# Builds a Release app, signs it with Developer ID, optionally notarizes, packages a DMG,
# and optionally publishes it on beardfm.app: the download for new users plus a Sparkle update
# for existing users.
#
# Usage:  Tools/release.sh [--notarize] [--upload]
#   --notarize   uses the notarytool keychain profile in $NOTARY_PROFILE (default "ipodpromax-notary",
#                the team-wide profile shared with iPod Pro Max and Shortcuts Menu). Create one with:
#                xcrun notarytool store-credentials <name> --apple-id you@example.com --team-id J9228F689B
#   --upload     (requires --notarize) signs the DMG for Sparkle with the EdDSA key in the keychain
#                (account "leveler"), copies it into the beardfm.app site as downloads/Leveler-<version>.dmg
#                and downloads/Leveler.dmg, adds it to leveler/appcast.xml (with release-notes/<version>.html
#                if present), then publishes the site with its scripts/publish.sh: commit, push to main (beardfm.app, which
#                serves the appcast and download) and `npm run fm:deploy` (beard.fm/app, the pages people see).
#
# Output: dist/Leveler <version>.dmg
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
SITE="${BEARDFM_SITE:-$HOME/Movies/Apps/beardfm.app}"
NOTARIZE=0
UPLOAD=0
for arg in "$@"; do
  case "$arg" in
    --notarize) NOTARIZE=1 ;;
    --upload) UPLOAD=1 ;;
    *) echo "Unknown option: $arg"; exit 1 ;;
  esac
done
[[ $UPLOAD -eq 1 && $NOTARIZE -eq 0 ]] && { echo "--upload requires --notarize so users never get an unnotarized build."; exit 1; }
NOTARY_PROFILE="${NOTARY_PROFILE:-ipodpromax-notary}"
# notarytool credentials: the keychain profile when this keychain has it, otherwise the
# App Store Connect API key that Tools/appstore.mjs on the App-Store branch also uses.
ASC_KEY_ID="${ASC_KEY_ID:-Z5YD293RLM}"
ASC_ISSUER_ID="${ASC_ISSUER_ID:-69a6de84-dcf8-47e3-e053-5b8c7c11a4d1}"
if xcrun notarytool history --keychain-profile "$NOTARY_PROFILE" > /dev/null 2>&1; then
  NOTARY=(--keychain-profile "$NOTARY_PROFILE")
else
  NOTARY=(--key "$HOME/.appstoreconnect/private_keys/AuthKey_$ASC_KEY_ID.p8" --key-id "$ASC_KEY_ID" --issuer "$ASC_ISSUER_ID")
fi

BUILD="$ROOT/build/release"
DIST="$ROOT/dist"
rm -rf "$BUILD"
mkdir -p "$BUILD" "$DIST"

echo "▶ Building Release…"
xcodebuild -project "Leveler.xcodeproj" -scheme "Leveler" -configuration Release \
  -destination 'platform=macOS' -derivedDataPath "$BUILD/DerivedData" build \
  CODE_SIGN_IDENTITY="-" CODE_SIGNING_ALLOWED=YES 2>&1 | grep -E "error:|BUILD" || true

APP="$BUILD/DerivedData/Build/Products/Release/Leveler.app"
[[ -d "$APP" ]] || { echo "Build failed: app not found"; exit 1; }
VERSION=$(/usr/libexec/PlistBuddy -c "Print CFBundleShortVersionString" "$APP/Contents/Info.plist")
BUILDNUM=$(/usr/libexec/PlistBuddy -c "Print CFBundleVersion" "$APP/Contents/Info.plist")
echo "▶ Version $VERSION ($BUILDNUM)"

DEVID=$(security find-identity -v -p codesigning | grep -o '"Developer ID Application: [^"]*"' | head -1 | tr -d '"' || true)
[[ -n "$DEVID" ]] || { echo "No Developer ID Application certificate found in the keychain."; exit 1; }
echo "▶ Signing with $DEVID"
# Sign Sparkle's nested code inside-out (per Sparkle's docs), then the app.
# No entitlements: the app is unsandboxed and needs no hardened-runtime exceptions.
SPARKLE="$APP/Contents/Frameworks/Sparkle.framework"
sign() { codesign --force --options runtime --timestamp --sign "$DEVID" "$@"; }
sign "$SPARKLE/Versions/B/XPCServices/Installer.xpc"
sign --preserve-metadata=entitlements "$SPARKLE/Versions/B/XPCServices/Downloader.xpc"
sign "$SPARKLE/Versions/B/Autoupdate"
sign "$SPARKLE/Versions/B/Updater.app"
sign "$SPARKLE"
sign "$APP"
codesign --verify --strict --verbose=2 "$APP"

if [[ $NOTARIZE -eq 1 ]]; then
  echo "▶ Notarizing app…"
  ZIP="$BUILD/app.zip"
  ditto -c -k --keepParent "$APP" "$ZIP"
  xcrun notarytool submit "$ZIP" "${NOTARY[@]}" --wait
  xcrun stapler staple "$APP"
fi

echo "▶ Packaging DMG…"
STAGE="$BUILD/dmg"
rm -rf "$STAGE"; mkdir -p "$STAGE"
cp -R "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Applications"
DMG="$DIST/Leveler $VERSION.dmg"
rm -f "$DMG"
hdiutil create -volname "Leveler" -srcfolder "$STAGE" -ov -format UDZO -imagekey zlib-level=9 "$DMG" > /dev/null
codesign --force --timestamp --sign "$DEVID" "$DMG"
if [[ $NOTARIZE -eq 1 ]]; then
  echo "▶ Notarizing DMG…"
  xcrun notarytool submit "$DMG" "${NOTARY[@]}" --wait
  xcrun stapler staple "$DMG"
  spctl --assess --type open --context context:primary-signature --verbose=2 "$DMG"
fi

if [[ $UPLOAD -eq 1 ]]; then
  [[ -d "$SITE/site/static" ]] || { echo "beardfm.app site not found at $SITE (set BEARDFM_SITE)."; exit 1; }
  SPARKLE_BIN=$(find "$BUILD/DerivedData/SourcePackages/artifacts" -type d -name bin -path "*parkle*" | head -1)
  [[ -x "$SPARKLE_BIN/sign_update" ]] || { echo "Sparkle's sign_update tool wasn't found."; exit 1; }
  echo "▶ Signing update for Sparkle…"
  SIGNATURE=$("$SPARKLE_BIN/sign_update" --account leveler "$DMG")
  MIN_MACOS=$(/usr/libexec/PlistBuddy -c "Print LSMinimumSystemVersion" "$APP/Contents/Info.plist")
  UPDATE_NAME="Leveler-$VERSION.dmg"

  echo "▶ Copying into beardfm.app…"
  mkdir -p "$SITE/site/static/downloads" "$SITE/site/static/leveler"
  cp "$DMG" "$SITE/site/static/downloads/$UPDATE_NAME"
  cp "$DMG" "$SITE/site/static/downloads/Leveler.dmg"

  echo "▶ Publishing Sparkle update…"
  NOTES=()
  [[ -f "$ROOT/release-notes/$VERSION.html" ]] && NOTES=("$ROOT/release-notes/$VERSION.html")
  "$ROOT/Tools/update-appcast.py" "$SITE/site/static/leveler/appcast.xml" "$VERSION" "$BUILDNUM" "$MIN_MACOS" \
    "https://beardfm.app/downloads/$UPDATE_NAME" "$SIGNATURE" "${NOTES[@]}"
  echo "▶ Publishing the site (push to main, then beard.fm)…"
  "$SITE/scripts/publish.sh" "Leveler $VERSION: DMG and Sparkle update" \
    "site/static/downloads/$UPDATE_NAME" site/static/downloads/Leveler.dmg site/static/leveler/appcast.xml
  echo "▶ Update $VERSION ($BUILDNUM) published. If site/pages/leveler.html shows the version or size, update it and publish again."
fi

ls -la "$DMG"
echo "✔ Done: $DMG"
