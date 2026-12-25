# Shared by the iOS and macOS packaging scripts from the client root.
tools="${COZY_TOOLS:-$PWD/../../.tools}"
# Local worktrees share the main checkout's installer locations. Keep build
# intermediates and CI artifacts in the checkout that produced them.
cozy_package_root="$PWD/build"
if common=$(git rev-parse --path-format=absolute --git-common-dir 2>/dev/null); then
  main_root=$(dirname "$common")
  if [[ -z "${COZY_TOOLS:-}" && ! -x "$tools/flutter/bin/flutter" ]]; then
    tools="$main_root/.tools"
  fi
  if [[ -z "${CI:-}" && "$common" == */.git && -f "$main_root/apps/cozytv/pubspec.yaml" ]]; then
    cozy_package_root="$main_root/apps/cozytv/build"
  fi
fi
cozy_ipa_dir="${COZY_IPA_DIR:-$cozy_package_root/ios/ipa}"
cozy_dmg_dir="$cozy_package_root/macos/dmg"

# Called only after verification. Stage in the destination directory so the
# installer is replaced atomically even when the worktree is on another disk.
cozy_publish_installer() {
  local stage="$1" destination="$2" name="$3"
  (cd "$stage" && shasum -a 256 "$name" > "$name.sha256")
  mv -f "$stage/$name" "$destination/$name"
  mv -f "$stage/$name.sha256" "$destination/$name.sha256"
}
if [[ -x "$tools/flutter/bin/flutter" ]]; then
  export PATH="$tools/flutter/bin:$tools/bin:$PATH"
  if [[ -d "$tools/pub-cache" ]]; then export PUB_CACHE="$tools/pub-cache"; fi
  if [[ -d "$tools/gems" ]]; then export GEM_HOME="$tools/gems"; fi
fi
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
export PATH="$DEVELOPER_DIR/usr/bin:$PATH"
export COCOAPODS_DISABLE_STATS=true
