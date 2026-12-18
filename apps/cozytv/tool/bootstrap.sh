#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
if ! command -v flutter >/dev/null 2>&1; then
  echo '需要 Flutter SDK：请先安装并将 flutter/bin 加入 PATH。' >&2
  exit 1
fi
# Flutter supplies the standard, version-matched native runners.
if [[ ! -d macos || ! -d windows ]]; then
  flutter create --platforms=macos,windows --org app.cozytv --project-name cozytv --no-pub .
fi
python3 tool/configure_macos.py
flutter pub get
