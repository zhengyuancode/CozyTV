#!/usr/bin/env bash
# Build a device release for local signing. Publish only after checking the ZIP.
set -euo pipefail
cd "$(dirname "$0")/.."
tools="${COZY_TOOLS:-$PWD/../../.tools}"
if [[ -z "${COZY_TOOLS:-}" && ! -x "$tools/flutter/bin/flutter" ]] &&
   common=$(git rev-parse --path-format=absolute --git-common-dir 2>/dev/null); then
  tools="$(dirname "$common")/.tools"
fi
if [[ -x "$tools/flutter/bin/flutter" ]]; then
  export PATH="$tools/flutter/bin:$tools/bin:$PATH"
  if [[ -d "$tools/pub-cache" ]]; then export PUB_CACHE="$tools/pub-cache"; fi
  if [[ -d "$tools/gems" ]]; then export GEM_HOME="$tools/gems"; fi
fi
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
export PATH="$PWD/ios/toolchain:$DEVELOPER_DIR/usr/bin:$PATH"
export COCOAPODS_DISABLE_STATS=true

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
