#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
source tool/apple_env.sh

flutter build macos --release "$@"
app=build/macos/Build/Products/Release/CozyTV.app
plist="$app/Contents/Info.plist"
version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$plist")
number=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$plist")
identifier=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$plist")
expected=$(awk '$1 == "version:" {print $2}' pubspec.yaml)
if [[ "$identifier" != app.cozytv.cozytv || "$version+$number" != "$expected" ]]; then
  echo "Unexpected macOS build: $identifier $version+$number (expected $expected)" >&2
  exit 1
fi
codesign --verify --deep --strict --verbose=2 "$app"
out="$PWD/build/macos/dmg"
mkdir -p "$out"
tmp=$(mktemp -d "$out/.package.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/image"
ditto --norsrc --noextattr "$app" "$tmp/image/CozyTV.app"
ln -s /Applications "$tmp/image/Applications"
hdiutil create -quiet -volname "CozyTV $version" -srcfolder "$tmp/image" \
  -format UDZO -fs HFS+ "$tmp/CozyTV.dmg"
hdiutil verify -quiet "$tmp/CozyTV.dmg"
mv -f "$tmp/CozyTV.dmg" "$out/CozyTV.dmg"
printf '%s %s (%s)\n%s\n' "$identifier" "$version" "$number" "$out/CozyTV.dmg"
