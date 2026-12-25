#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
if ! command -v flutter >/dev/null 2>&1; then
  echo '需要 Flutter SDK：请先安装并将 flutter/bin 加入 PATH。' >&2
  exit 1
fi
# The native runners contain custom platform code. A template cannot restore it.
for file in macos/Runner.xcodeproj/project.pbxproj ios/Runner.xcodeproj/project.pbxproj windows/runner/main.cpp packages/cozy_js_runtime/pubspec.yaml pubspec.lock; do
  if [[ ! -f "$file" ]]; then
    echo "缺少 $file，请检查是否已完整克隆 CozyTV 仓库。" >&2
    exit 1
  fi
done
flutter pub get --enforce-lockfile
