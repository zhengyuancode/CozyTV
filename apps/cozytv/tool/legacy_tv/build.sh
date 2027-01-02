#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
sdk=${ANDROID_HOME:?Set ANDROID_HOME}
tools="$sdk/build-tools/36.0.0"
api="$sdk/platforms/android-22/android.jar"
out="$PWD/../../build/legacy-tv"
mkdir -p "$out"
work=$(mktemp -d "$out/build.XXXXXXXX")
res="$work/res"
mkdir -p "$res"/{raw,drawable,mipmap-xhdpi} "$work"/{classes,dex,java}
cp ../../android/app/src/main/res/drawable/tv_banner.xml "$res/drawable/"
cp ../../android/app/src/main/res/mipmap-xhdpi/ic_launcher.png "$res/mipmap-xhdpi/"
ffmpeg -loglevel error -f lavfi -i testsrc2=size=640x360:rate=24 \
    -t 12 -c:v libx264 -profile:v baseline -level:v 3.0 -pix_fmt yuv420p \
    -g 24 -b:v 480k -an -movflags +faststart "$res/raw/sample.mp4"
"$tools/aapt2" compile --dir "$res" -o "$work/res.zip"
"$tools/aapt2" link -I "$api" --manifest AndroidManifest.xml --java "$work/java" \
    -0 mp4 -o "$work/base.apk" "$work/res.zip"
javac -encoding UTF-8 --release 8 -classpath "$api" -d "$work/classes" \
    CheckActivity.java "$work/java/app/cozytv/tvcheck/R.java"
"$tools/d8" --min-api 22 --lib "$api" --output "$work/dex" "$work/classes/app/cozytv/tvcheck/"*.class
(cd "$work/dex" && zip -q "$work/base.apk" classes.dex)
"$tools/zipalign" -f 4 "$work/base.apk" "$work/aligned.apk"
cd "$out"
apk=CozyTV-TV-Check.apk
"$tools/apksigner" sign --ks "$HOME/.android/debug.keystore" --ks-pass pass:android \
    --v1-signing-enabled true --v2-signing-enabled true --out "$apk" "$work/aligned.apk"
"$tools/apksigner" verify --verbose --min-sdk-version 22 "$apk"
"$tools/zipalign" -c 4 "$apk"
shasum -a 256 "$apk" > "$apk.sha256"
shasum -a 256 -c "$apk.sha256"
