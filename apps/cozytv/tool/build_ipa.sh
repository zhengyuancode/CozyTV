#!/usr/bin/env bash
# Build a device release for local signing. Publish only after checking the ZIP.
set -euo pipefail
cd "$(dirname "$0")/.."
source tool/apple_env.sh
export PATH="$PWD/ios/toolchain:$PATH"

flutter build ios --release --no-codesign "$@"
app=build/ios/iphoneos/Runner.app
plist="$app/Info.plist"
version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$plist")
number=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$plist")
identifier=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$plist")
out="${COZY_IPA_DIR:-$PWD/build/ios/ipa}"
mkdir -p "$out"
tmp=$(mktemp -d "$out/.package.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/Payload"
ditto --norsrc --noextattr "$app" "$tmp/Payload/Runner.app"
(cd "$tmp" && /usr/bin/zip -qry CozyTV.ipa Payload && /usr/bin/unzip -tq CozyTV.ipa)
mv -f "$tmp/CozyTV.ipa" "$out/CozyTV.ipa"
printf '%s %s (%s)\n%s\n' "$identifier" "$version" "$number" "$out/CozyTV.ipa"
