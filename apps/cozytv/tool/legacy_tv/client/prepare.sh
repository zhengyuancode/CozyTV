#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../../.."
project="$PWD/build/legacy-tv/client"
src="$PWD/tool/legacy_tv/client"
if [[ ! -f "$project/android/settings.gradle.kts" ]]; then
  mkdir -p "$project"
  (cd "$project" && flutter create --platforms=android -a java --no-pub --org app.cozytv --project-name legacy .)
fi
mkdir -p "$project/lib/engine"
app="$project/android/app"
java="$app/src/main/java"
mkdir -p "$java/app/cozytv/legacy" "$java/io/snowpine/iroh_flutter" "$app/src/main/jniLibs/arm64-v8a"
cp "$src/VlcBridge.java" "$java/app/cozytv/legacy/"
cp android/app/src/main/java/io/snowpine/iroh_flutter/IrohFlutterPlugin.java "$java/io/snowpine/iroh_flutter/"
bash "$src/iroh.sh"
cp build/legacy-tv/cargo/aarch64-linux-android/release/libirohdart_ffi.so "$app/src/main/jniLibs/arm64-v8a/"
cp "$src/vlc.pro" "$app/"
aar="$app/libvlc-all-3.6.5.aar"
if [[ ! -f "$aar" ]]; then
  curl -fSL --retry 2 "https://repo.maven.apache.org/maven2/org/videolan/android/libvlc-all/3.6.5/libvlc-all-3.6.5.aar" -o "$aar.tmp"
  mv "$aar.tmp" "$aar"
fi
echo "6a15a1f7acd0738a31acce0c7e5eb6f5f340b62e6b64d8f83df547da56a44b47  $aar" | shasum -a 256 -c -
cp "$src/pubspec.yaml" "$project/"
# Application version is read from the main pubspec during adaptation.
python3 "$src/adapt.py"
mkdir -p "$project/assets/licenses"
cp "$src/initial_catalog.json" "$project/assets/"
cp assets/licenses/script_components.txt "$project/assets/licenses/"
cp "$src/app.gradle.kts" "$project/android/app/build.gradle.kts"
if [[ -f "$src/pubspec.lock" ]]; then cp "$src/pubspec.lock" "$project/"; fi
cp "$src/AndroidManifest.xml" "$project/android/app/src/main/"
cp android/app/src/main/res/drawable/tv_banner.xml "$project/android/app/src/main/res/drawable/"
for dir in android/app/src/main/res/mipmap-*; do
  cp "$dir/ic_launcher.png" "$project/$dir/"
done
mkdir -p "$project/test/shared"
for suite in cozy_engine global_search source_checker source_discovery douban_recommendations; do
  cp "test/${suite}_test.dart" "$project/test/shared/"
done
cd "$project"
flutter pub get
