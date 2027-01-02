#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../../.."
tools="${ANDROID_HOME:?Set ANDROID_HOME}/build-tools/36.0.0"
version=$(awk '/^version: / {print $2; exit}' pubspec.yaml)
cd build/legacy-tv
source_apk=client/build/app/outputs/flutter-apk/app-release.apk
"$tools/apksigner" verify --min-sdk-version 22 "$source_apk"
metadata=$("$tools/aapt" dump badging "$source_apk")
grep -F "package: name='app.cozytv.legacy' versionCode='${version#*+}' versionName='${version%+*}'" <<< "$metadata"
grep -Fx "application-label:'CozyTV'" <<< "$metadata"
grep -Fx "sdkVersion:'22'" <<< "$metadata"
grep -F "leanback-launchable-activity:" <<< "$metadata"
grep -Fx "native-code: 'arm64-v8a'" <<< "$metadata"
for name in flutter app flutter_qjs_plugin irohdart_ffi vlc vlcjni; do
  unzip -Z1 "$source_apk" "lib/arm64-v8a/lib$name.so"
done
apk=CozyTV-Android-5.1-arm64.apk
cp "$source_apk" "$apk"
shasum -a 256 "$apk" > "$apk.sha256"
shasum -a 256 -c "$apk.sha256"
