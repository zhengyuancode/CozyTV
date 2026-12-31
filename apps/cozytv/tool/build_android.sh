#!/usr/bin/env bash
# Local Android preview. Verify that all native components made it into the APK.
set -euo pipefail
cd "$(dirname "$0")/.."
: "${ANDROID_HOME:?Set ANDROID_HOME to the Android SDK root}"
export PATH="$ANDROID_HOME/cmake/3.22.1/bin:$PATH"
flutter build apk --release --target-platform android-arm64 --no-pub
cd build/app/outputs/flutter-apk
apk=app-release.apk
entries=$(unzip -Z1 "$apk")
if grep -E '^lib/' <<<"$entries" | grep -v '^lib/arm64-v8a/' >/dev/null; then
  echo "ARM64 包含其他架构的原生库" >&2
  exit 1
fi
for lib in libflutter libapp libmpv libmediakitandroidhelper libflutter_qjs_plugin libirohdart_ffi; do
  grep -Fxq "lib/arm64-v8a/$lib.so" <<<"$entries" || {
    echo "APK 缺少 $lib.so" >&2
    exit 1
  }
done
"$ANDROID_HOME/build-tools/36.0.0/zipalign" -c -P 16 4 "$apk"
"$ANDROID_HOME/build-tools/36.0.0/apksigner" verify --verbose "$apk"
shasum -a 256 "$apk" > "$apk.sha256"
shasum -a 256 -c "$apk.sha256"
