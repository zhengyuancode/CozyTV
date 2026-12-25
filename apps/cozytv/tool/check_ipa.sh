#!/usr/bin/env bash
# CI tag, Flutter version, and the actual device package must agree.
set -euo pipefail
cd "$(dirname "$0")/.."
version=$(awk '$1 == "version:" {print $2}' pubspec.yaml)
if [[ ! "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+\+[0-9]+$ ]]; then
  echo "Invalid pubspec.yaml version: $version" >&2
  exit 1
fi
if [[ "${GITHUB_REF_TYPE:-}" == tag && "${GITHUB_REF_NAME:-}" != "v${version%+*}" ]]; then
  echo "Expected v${version%+*}, got ${GITHUB_REF_NAME:-no tag}" >&2
  exit 1
fi
if [[ "${1:-}" == --version-only ]]; then exit 0; fi

source tool/apple_env.sh
ipa="$cozy_ipa_dir/CozyTV.ipa"
unzip -tq "$ipa"
plist=$(mktemp)
trap 'rm -f "$plist"' EXIT
unzip -p "$ipa" Payload/Runner.app/Info.plist > "$plist"
check_field() {
  local value
  value=$(/usr/libexec/PlistBuddy -c "Print :$1" "$plist")
  if [[ "$value" != "$2" ]]; then
    echo "$1: expected $2, got $value" >&2
    exit 1
  fi
}
check_field CFBundleIdentifier com.zhengyuancode.cozytv
check_field CFBundleShortVersionString "${version%+*}"
check_field CFBundleVersion "${version#*+}"
check_field CFBundleSupportedPlatforms:0 iPhoneOS
echo "Verified CozyTV $version"
