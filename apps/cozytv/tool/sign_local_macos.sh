#!/bin/bash
# Local release signing only. CI and other developers use their own identity.
set -euo pipefail
cd "$(dirname "$0")/.."
pin=../../.tools/cozytv-signing.sha1
[[ -f "$pin" ]] || exit 0
trap 'echo "CozyTV local signing failed at line $LINENO" >&2' ERR
identity=$(cat "$pin")
[[ "$identity" =~ ^[0-9A-F]{40}$ ]] || exit 1
app=build/macos/Build/Products/Release/CozyTV.app
[[ -d "$app" && ! -L "$app" ]] || exit 1
id=app.cozytv.cozytv
[[ "$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$app/Contents/Info.plist")" = "$id" ]]
grep -Eq '^FLUTTER_TARGET=(.*/)?lib/main\.dart$' macos/Flutter/ephemeral/Flutter-Generated.xcconfig
req="identifier \"$id\" and certificate leaf = H\"$identity\""
if ! /usr/bin/codesign --verify --deep --strict -R="$req" "$app" 2>/dev/null; then
  details=$(/usr/bin/codesign -dv "$app" 2>&1)
  if grep -q '^Signature=adhoc$' <<< "$details"; then
    /usr/bin/codesign --verify --strict --deep "$app"
  else
    # Flutter can replace App.framework after Xcode skips a relink.
    # Only repair our own release with that one specific change.
    dr=$(/usr/bin/codesign -dr- "$app" 2>&1)
    lower=$(echo "$identity" | tr A-F a-f)
    grep -Fxq "designated => ${req/$identity/$lower}" <<< "$dr"
    fw="$PWD/$app/Contents/Frameworks/App.framework"
    report=$(LC_ALL=C /usr/bin/codesign --verify --deep --strict --verbose=1 "$app" 2>&1 || true)
    [[ "$report" == "$app: nested code is modified or invalid"$'\n'"file modified: $fw" ]]
    /usr/bin/codesign --verify --strict --deep "$fw"
  fi
  /usr/bin/codesign --force --timestamp=none --sign "$identity" \
    --entitlements macos/Runner/Release.entitlements "$app"
fi
/usr/bin/codesign --verify --deep --strict -R="$req" "$app"
/usr/bin/codesign -d -r- "$app"
