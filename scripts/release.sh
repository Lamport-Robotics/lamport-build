#!/usr/bin/env bash
# builds Lamport Build for release, packs a zip (for the install script) and a dmg. signing, best first:
#   Developer ID:  SIGN_ID="Developer ID Application: Lamport Robotics (TEAMID)" APPLE_ID=… APPLE_TEAM_ID=… APPLE_PASSWORD=… scripts/release.sh
#   own identity:  SIGNING_ENV=/path/to/signing.env scripts/release.sh   (KEYCHAIN, KEYCHAIN_PASSWORD, SIGN_IDENTITY)
#   neither:       ad-hoc
# a stable identity keeps keychain access across updates; ad-hoc asks again after every build.
# with SPARKLE_BIN (sparkle's bin folder) and SPARKLE_KEY (the update key file) it also writes the update feed:
#   build/updates keeps every zip and the appcast between releases; PUBLISH (default build/publish) gets what goes
#   to https://lamport.si/mac/: appcast.xml, the new zip and dmg, and latest.json for builds older than sparkle.
#   release notes, if any, come from scripts/notes/<version>.md
# keep these files and passwords out of the repo.
set -euo pipefail
cd "$(dirname "$0")/.."
xcodegen generate >/dev/null
xcodebuild -project LamportBuild.xcodeproj -scheme LamportBuild -configuration Release -derivedDataPath build CODE_SIGNING_ALLOWED=NO build | grep -E "error:|\*\* BUILD" || true
APP="build/Build/Products/Release/Lamport Build.app"
ENGINE="$APP/Contents/Resources/engine/lamport-engine"
VERSION=$(/usr/libexec/PlistBuddy -c "Print CFBundleShortVersionString" "$APP/Contents/Info.plist")
SPK="$APP/Contents/Frameworks/Sparkle.framework/Versions/B"
# everything nested, innermost first: sparkle's helpers, the framework, the engine; the app itself goes last
nested() {
  for x in "$SPK/XPCServices/Installer.xpc" "$SPK/XPCServices/Downloader.xpc" "$SPK/Autoupdate" "$SPK/Updater.app" "$APP/Contents/Frameworks/Sparkle.framework"; do
    [ -e "$x" ] && "$@" "$x"
  done
  return 0
}
# inside out: the engine binary first, then the app around it
if [ -n "${SIGN_ID:-}" ]; then
  nested codesign --force --options runtime --timestamp --preserve-metadata=entitlements --sign "$SIGN_ID"
  [ -f "$ENGINE" ] && codesign --force --options runtime --timestamp --entitlements scripts/engine.entitlements --sign "$SIGN_ID" "$ENGINE"
  codesign --force --options runtime --timestamp --sign "$SIGN_ID" "$APP"
elif [ -n "${SIGNING_ENV:-}" ]; then
  set -a; . "$SIGNING_ENV"; set +a
  security unlock-keychain -p "$KEYCHAIN_PASSWORD" "$KEYCHAIN"
  # codesign only finds identities in keychains on the search list, so ours joins it just while signing
  OLD=(); while IFS= read -r k; do k="${k//\"/}"; OLD+=("${k#"${k%%[![:space:]]*}"}"); done < <(security list-keychains -d user)
  trap 'security list-keychains -d user -s "${OLD[@]}"' EXIT
  security list-keychains -d user -s "${OLD[@]}" "$KEYCHAIN"
  nested codesign --force --preserve-metadata=entitlements --keychain "$KEYCHAIN" --sign "$SIGN_IDENTITY"
  [ -f "$ENGINE" ] && codesign --force --keychain "$KEYCHAIN" --sign "$SIGN_IDENTITY" "$ENGINE"
  codesign --force --keychain "$KEYCHAIN" --sign "$SIGN_IDENTITY" "$APP"
  security list-keychains -d user -s "${OLD[@]}"; trap - EXIT
else
  codesign --force --deep --sign - "$APP"
fi
codesign --verify --strict --verbose=1 "$APP"
ZIP="build/Lamport-Build-$VERSION.zip"; rm -f "$ZIP"
ditto -c -k --keepParent "$APP" "$ZIP"
OUT="build/Lamport-Build-$VERSION.dmg"; rm -f "$OUT"
STAGE=$(mktemp -d); cp -R "$APP" "$STAGE/"; ln -s /Applications "$STAGE/Applications"
mkdir "$STAGE/.background"; cp scripts/dmg/background.tiff "$STAGE/.background/background.tiff"
# lay the window out on a writable copy, then compress it
RW="$(mktemp -d)/rw.dmg"
hdiutil create -volname "Lamport Build" -srcfolder "$STAGE" -ov -format UDRW -fs HFS+ -quiet "$RW"; rm -rf "$STAGE"
MOUNT=$(hdiutil attach -readwrite -noverify -noautoopen "$RW" | grep -o '/Volumes/.*$')
osascript <<EOF
tell application "Finder"
  tell folder (POSIX file "$MOUNT" as alias)
    open
    set current view of container window to icon view
    set toolbar visible of container window to false
    set statusbar visible of container window to false
    set bounds of container window to {200, 120, 800, 528}
    set opts to icon view options of container window
    set arrangement of opts to not arranged
    set icon size of opts to 112
    set text size of opts to 12
    set background picture of opts to file ".background:background.tiff"
    set position of item "Lamport Build.app" of container window to {170, 190}
    set position of item "Applications" of container window to {430, 190}
    update without registering applications
    delay 1
    close
  end tell
end tell
EOF
# finder drops a volume icon set before it lays the window out, so it goes on last
cp "$APP/Contents/Resources/AppIcon.icns" "$MOUNT/.VolumeIcon.icns"; SetFile -a C "$MOUNT"
sync; hdiutil detach "$MOUNT" -quiet
hdiutil convert "$RW" -format UDZO -imagekey zlib-level=9 -quiet -o "$OUT"; rm -f "$RW"
if [ -n "${SIGN_ID:-}" ]; then
  codesign --force --timestamp --sign "$SIGN_ID" "$OUT"
  if [ -n "${APPLE_ID:-}" ]; then
    xcrun notarytool submit "$OUT" --apple-id "$APPLE_ID" --team-id "$APPLE_TEAM_ID" --password "$APPLE_PASSWORD" --wait
    xcrun stapler staple "$OUT"
  fi
fi
if [ -n "${SPARKLE_BIN:-}" ] && [ -n "${SPARKLE_KEY:-}" ]; then
  UPD=build/updates; PUB=${PUBLISH:-build/publish}; mkdir -p "$UPD" "$PUB"
  cp "$ZIP" "$UPD/"
  NOTES="scripts/notes/$VERSION.md"; [ -f "$NOTES" ] && cp "$NOTES" "$UPD/Lamport-Build-$VERSION.md"
  "$SPARKLE_BIN/generate_appcast" --ed-key-file "$SPARKLE_KEY" --download-url-prefix https://lamport.si/mac/ --embed-release-notes --maximum-versions 10 "$UPD"
  cp "$UPD/appcast.xml" "$ZIP" "$OUT" "$PUB/"
  printf '{ "version": "%s", "url": "https://lamport.si/mac/%s", "notes": "%s" }\n' "$VERSION" "$(basename "$OUT")" "Lamport Build $VERSION. Updates install by themselves from here on." > "$PUB/latest.json"
  # https://lamport.si/mac points here; rsync -a carries the symlink
  ln -sfn "$(basename "$OUT")" "$PUB/Lamport-Build.dmg"
  ls -la "$PUB"
else
  ls -la "$OUT" "$ZIP"
fi
