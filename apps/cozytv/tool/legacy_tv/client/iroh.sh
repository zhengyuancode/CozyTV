#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../../.."
bin=$(echo "$ANDROID_HOME"/ndk/28.2.13676358/toolchains/llvm/prebuilt/*/bin)
export CC_aarch64_linux_android="$bin/aarch64-linux-android22-clang"
export AR_aarch64_linux_android="$bin/llvm-ar"
export CARGO_TARGET_AARCH64_LINUX_ANDROID_LINKER="$CC_aarch64_linux_android"
rust=$(python3 - <<'PY'
from pathlib import Path
import json
from urllib.parse import urlparse, urljoin, unquote
path = Path('.dart_tool/package_config.json').resolve()
item = next(x for x in json.loads(path.read_text())['packages'] if x['name']=='iroh_quic')
print(unquote(urlparse(urljoin(path.as_uri(), item['rootUri'])).path))
PY
)
cargo build --release --locked --lib --manifest-path "$rust/rust/Cargo.toml" --target aarch64-linux-android --target-dir "$PWD/build/legacy-tv/cargo" -j 4
