#!/bin/bash
#
# Builds, signs and packages mac-ssd-monitor.
#
#   Local build (default)  ad-hoc signed, for this Mac only -> dist/local
#   Release build          Developer ID signed and notarized -> dist/release
#
# A release build needs both of these:
#   DEVELOPER_ID_APPLICATION  "Developer ID Application: Name (TEAMID)"
#   NOTARY_PROFILE            notarytool keychain profile
#
# Create the notary profile once with:
#   xcrun notarytool store-credentials "your-notary-profile"

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PROJECT="$ROOT_DIR/mac-ssd-monitor.xcodeproj"
SCHEME="mac-ssd-monitor"
APP_NAME="$SCHEME.app"
BUILD_DIR="$ROOT_DIR/build/package"
DIST_DIR="$ROOT_DIR/dist"

DEVELOPER_ID_APPLICATION="${DEVELOPER_ID_APPLICATION:-}"
NOTARY_PROFILE="${NOTARY_PROFILE:-}"

fail() {
  echo "error: $*" >&2
  exit 1
}

# Runs a noisy command, showing its output only if it fails.
run_logged() {
  local log="$1"
  shift
  if ! "$@" >"$log" 2>&1; then
    cat "$log" >&2
    fail "$1 failed (log: $log)"
  fi
}

notarize() {
  xcrun notarytool submit "$1" --keychain-profile "$NOTARY_PROFILE" --wait
}

# Check the settings before building anything.
if [[ -n "$DEVELOPER_ID_APPLICATION" && -n "$NOTARY_PROFILE" ]]; then
  MODE="release"
  IDENTITY_PATTERN='^Developer ID Application: .+ \(([A-Z0-9]{10})\)$'
  [[ "$DEVELOPER_ID_APPLICATION" =~ $IDENTITY_PATTERN ]] ||
    fail 'DEVELOPER_ID_APPLICATION must look like "Developer ID Application: Name (TEAMID)"'
  TEAM_ID="${BASH_REMATCH[1]}"
  IDENTITIES="$(security find-identity -v -p codesigning)"
  [[ "$IDENTITIES" == *"\"$DEVELOPER_ID_APPLICATION\""* ]] ||
    fail "no valid certificate in the keychain for $DEVELOPER_ID_APPLICATION"
  SUFFIX=""
  SIGNING_SETTINGS=(
    CODE_SIGN_STYLE=Manual
    "CODE_SIGN_IDENTITY=$DEVELOPER_ID_APPLICATION"
    "DEVELOPMENT_TEAM=$TEAM_ID"
    OTHER_CODE_SIGN_FLAGS=--timestamp
  )
elif [[ -z "$DEVELOPER_ID_APPLICATION" && -z "$NOTARY_PROFILE" ]]; then
  MODE="local"
  SUFFIX="-local"
  SIGNING_SETTINGS=(CODE_SIGN_IDENTITY=-)
else
  fail "set both DEVELOPER_ID_APPLICATION and NOTARY_PROFILE for a release, or neither for a local build"
fi

# Everything is made here and moved to dist/ only once it is complete.
WORK_DIR="$BUILD_DIR/$MODE"
STAGED="$WORK_DIR/output"
ARCHIVE="$WORK_DIR/$SCHEME.xcarchive"
rm -rf "$WORK_DIR"
mkdir -p "$STAGED"

echo "==> Archiving $SCHEME ($MODE)"
run_logged "$WORK_DIR/archive.log" xcodebuild clean archive -quiet \
  -project "$PROJECT" \
  -scheme "$SCHEME" \
  -configuration Release \
  -destination 'generic/platform=macOS' \
  -derivedDataPath "$BUILD_DIR/DerivedData" \
  -archivePath "$ARCHIVE" \
  "${SIGNING_SETTINGS[@]}"

APP="$STAGED/$APP_NAME"
if [[ "$MODE" == "release" ]]; then
  echo "==> Exporting with $DEVELOPER_ID_APPLICATION"
  EXPORT_OPTIONS="$WORK_DIR/ExportOptions.plist"
  plutil -create xml1 "$EXPORT_OPTIONS"
  plutil -insert method -string developer-id "$EXPORT_OPTIONS"
  plutil -insert destination -string export "$EXPORT_OPTIONS"
  plutil -insert signingStyle -string manual "$EXPORT_OPTIONS"
  plutil -insert signingCertificate -string "$DEVELOPER_ID_APPLICATION" "$EXPORT_OPTIONS"
  plutil -insert teamID -string "$TEAM_ID" "$EXPORT_OPTIONS"
  run_logged "$WORK_DIR/export.log" xcodebuild -exportArchive \
    -archivePath "$ARCHIVE" \
    -exportPath "$WORK_DIR/export" \
    -exportOptionsPlist "$EXPORT_OPTIONS"
  ditto "$WORK_DIR/export/$APP_NAME" "$APP"
else
  ditto "$ARCHIVE/Products/Applications/$APP_NAME" "$APP"
fi

codesign --verify --deep --strict "$APP"
ENTITLEMENTS="$(codesign -d --entitlements - --xml "$APP" 2>/dev/null)"
if [[ "$ENTITLEMENTS" == *com.apple.security.get-task-allow* ]]; then
  fail "the app is signed with get-task-allow, so other processes could debug it"
fi

if [[ "$MODE" == "release" ]]; then
  echo "==> Notarizing the app"
  NOTARY_ZIP="$WORK_DIR/notarize.zip"
  ditto -c -k --keepParent "$APP" "$NOTARY_ZIP"
  notarize "$NOTARY_ZIP"
  xcrun stapler staple "$APP"
  spctl --assess --type execute --verbose=2 "$APP"
fi

VERSION="$(plutil -extract CFBundleShortVersionString raw -o - "$APP/Contents/Info.plist")"
BASENAME="$SCHEME-$VERSION$SUFFIX"

echo "==> Creating zip"
ditto -c -k --sequesterRsrc --keepParent "$APP" "$STAGED/$BASENAME.zip"

echo "==> Creating DMG"
DMG="$STAGED/$BASENAME.dmg"
DMG_ROOT="$WORK_DIR/dmg"
mkdir -p "$DMG_ROOT"
ditto "$APP" "$DMG_ROOT/$APP_NAME"
ln -s /Applications "$DMG_ROOT/Applications"
run_logged "$WORK_DIR/dmg.log" diskutil image create from \
  --format UDZO \
  --volumeName "$SCHEME" \
  "$DMG_ROOT" \
  "$DMG"

if [[ "$MODE" == "release" ]]; then
  echo "==> Signing and notarizing the DMG"
  codesign --timestamp --sign "$DEVELOPER_ID_APPLICATION" "$DMG"
  notarize "$DMG"
  xcrun stapler staple "$DMG"
  spctl --assess --type open --context context:primary-signature --verbose=2 "$DMG"

  # The archive holds the dSYM needed to read crash reports from this release.
  SAVED_ARCHIVE="$DIST_DIR/archives/$BASENAME-$(date +%Y%m%d-%H%M%S).xcarchive"
  mkdir -p "$DIST_DIR/archives"
  ditto "$ARCHIVE" "$SAVED_ARCHIVE"
fi

# Swap in the finished output.
OUTPUT_DIR="$DIST_DIR/$MODE"
mkdir -p "$DIST_DIR"
if [[ -e "$OUTPUT_DIR" ]]; then
  mv "$OUTPUT_DIR" "$WORK_DIR/previous"
fi
mv "$STAGED" "$OUTPUT_DIR"
rm -rf "$WORK_DIR/previous"

echo
echo "Packaged $SCHEME $VERSION ($MODE):"
echo "  $OUTPUT_DIR/$APP_NAME"
echo "  $OUTPUT_DIR/$BASENAME.dmg"
echo "  $OUTPUT_DIR/$BASENAME.zip"
if [[ "$MODE" == "release" ]]; then
  echo "  $SAVED_ARCHIVE (keep this to read crash reports)"
else
  echo
  echo "This build is for this Mac only. Do not share it."
fi
echo
echo "Copy $APP_NAME to /Applications before enabling Launch at Login."
