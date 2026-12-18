# Shared by the iOS and macOS packaging scripts from the client root.
tools="${COZY_TOOLS:-$PWD/../../.tools}"
if [[ -z "${COZY_TOOLS:-}" && ! -x "$tools/flutter/bin/flutter" ]] &&
   common=$(git rev-parse --path-format=absolute --git-common-dir 2>/dev/null); then
  tools="$(dirname "$common")/.tools"
fi
if [[ -x "$tools/flutter/bin/flutter" ]]; then
  export PATH="$tools/flutter/bin:$tools/bin:$PATH"
  if [[ -d "$tools/pub-cache" ]]; then export PUB_CACHE="$tools/pub-cache"; fi
  if [[ -d "$tools/gems" ]]; then export GEM_HOME="$tools/gems"; fi
fi
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
export PATH="$DEVELOPER_DIR/usr/bin:$PATH"
export COCOAPODS_DISABLE_STATS=true
