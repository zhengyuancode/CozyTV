#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../../.."
bash tool/legacy_tv/client/prepare.sh
host="$PWD/build/legacy-tv/qjs-host"
cmake -S packages/cozy_js_runtime/src -B "$host" -DCMAKE_BUILD_TYPE=Release
cmake --build "$host" -j3
cp test/drpy_runtime_test.dart build/legacy-tv/client/test/
cd build/legacy-tv/client
export COZY_QJS_LIBRARY="$host/libflutter_qjs_plugin.dylib"
flutter test --no-pub -r expanded test/drpy_runtime_test.dart
