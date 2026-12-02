#!/usr/bin/env bash
# Build libghostty-vt.so for Android with zig.
#
# Output: $AT_TARGET_DIR/ghostty/android/<abi>/libghostty-vt.so
#         (defaults to <repo>/target/ghostty/android, gitignored).
#
# Usage: scripts/build-ghostty.sh [--force] [arm64-v8a] [x86_64]
# With no ABI argument it builds the ABIs in AT_ABIS (default both).
# Idempotent: an existing .so is left alone unless --force (or the pinned
# commit changed, which rebuilds it).
set -euo pipefail

PIN=a887df42c56f6de86c0fe6da9c4eeca37931e083
REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)
TARGET=${AT_TARGET_DIR:-$REPO/target}
SRC=$TARGET/ghostty/src
INSTALL=$TARGET/ghostty/install
OUT=$TARGET/ghostty/android
stamp=

force=0
abis=()
for arg in "$@"; do
  case "$arg" in
    --force) force=1 ;;
    *) abis+=("$arg") ;;
  esac
done
if [ ${#abis[@]} -eq 0 ]; then read -r -a abis <<<"${AT_ABIS:-arm64-v8a x86_64}"; fi

triple() {
  case "$1" in
    arm64-v8a) echo aarch64-linux-android ;;
    x86_64) echo x86_64-linux-android ;;
    *) echo "unknown ABI: $1" >&2; return 1 ;;
  esac
}

if ! command -v zig >/dev/null; then
  echo "zig is not on PATH; run '. scripts/env.sh' from the repo root first" >&2
  exit 1
fi

if [ ! -d "$SRC/.git" ]; then
  mkdir -p "$TARGET/ghostty"
  git clone --filter=blob:none https://github.com/ghostty-org/ghostty.git "$SRC"
fi
if ! git -C "$SRC" cat-file -e "$PIN^{commit}" 2>/dev/null; then
  git -C "$SRC" fetch --filter=blob:none origin "$PIN"
fi
git -C "$SRC" checkout -q "$PIN"

for abi in "${abis[@]}"; do
  dest=$OUT/$abi/libghostty-vt.so
  stamp=$OUT/$abi/.commit
  if [ -f "$dest" ] && [ "$force" -eq 0 ] && [ "$(cat "$stamp" 2>/dev/null)" = "$PIN" ]; then
    echo "ghostty $abi: up to date ($dest)"
    continue
  fi
  echo "ghostty $abi: building $PIN with $(zig version)"
  (
    cd "$SRC"
    zig build -Demit-lib-vt=true -Doptimize=ReleaseFast -Dcpu=baseline \
      -Dtarget="$(triple "$abi")" -Dapp-runtime=none \
      --prefix "$INSTALL/$abi"
  )
  mkdir -p "$OUT/$abi"
  # The install tree has a versioned .so plus a symlink; Android wants one
  # plain libghostty-vt.so per ABI directory, resolved.
  cp -fL "$INSTALL/$abi/lib/libghostty-vt.so" "$dest"
  strip_bin=$(command -v llvm-strip || true)
  if [ -z "$strip_bin" ] && [ -n "${ANDROID_NDK_HOME:-}" ]; then
    strip_bin=$ANDROID_NDK_HOME/toolchains/llvm/prebuilt/linux-x86_64/bin/llvm-strip
  fi
  [ -x "$strip_bin" ] && "$strip_bin" --strip-unneeded "$dest"
  printf '%s\n' "$PIN" > "$stamp"

  # 16 KB page alignment is required by Android 15+ devices.
  for align in $(readelf -lW "$dest" | awk '$1 == "LOAD" { print $NF }'); do
    if [ $((align)) -lt 16384 ]; then
      echo "ghostty $abi: LOAD segment alignment $align is below 16 KB" >&2
      exit 1
    fi
  done
  # The one export we must not have is osewa_*: libosewa.so owns that
  # namespace. The remaining C++ (simdutf) exports are mangled, and libosewa
  # exports only osewa_*, so nothing looks them up.
  # grep -q would close the pipe on the first match and pipefail would
  # count nm's SIGPIPE as a failure, so read the symbols once.
  syms=$(nm -D --defined-only "$dest")
  if grep -q ' osewa_' <<<"$syms"; then
    echo "ghostty $abi: exports osewa_* symbols" >&2
    exit 1
  fi
  for sym in ghostty_terminal_new ghostty_terminal_vt_write ghostty_render_state_update; do
    if ! grep -q " T $sym$" <<<"$syms"; then
      echo "ghostty $abi: missing $sym" >&2
      exit 1
    fi
  done
  echo "ghostty $abi: $dest ($(stat -c %s "$dest") bytes)"
done
