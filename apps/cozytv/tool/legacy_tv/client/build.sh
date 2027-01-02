#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../../.."
bash tool/legacy_tv/client/prepare.sh
cd build/legacy-tv/client
dart analyze lib
flutter test --no-pub -j 2 -r expanded test/shared test/platform
flutter build apk --release --target-platform android-arm64 --no-pub
cd ../../..
bash tool/legacy_tv/client/package.sh
