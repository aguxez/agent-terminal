#!/usr/bin/env bash
# Builds libosewa.so (osewa's C API, crates/ffi) from vendor/osewa at the tag
# devbox runs, for Android (arm64-v8a, x86_64) and for this Linux host.
# The app's osewa must match the host's: clients restore the host's binary snapshots.
set -euo pipefail

OSEWA_TAG=v0.1.2
root=$(cd "$(dirname "$0")/.." && pwd)
src="$root/vendor/osewa"
out="$root/target/osewa"
export ANDROID_NDK_HOME=${ANDROID_NDK_HOME:-$HOME/.local/share/datfit-toolchains/android-sdk/ndk/27.1.12297006}

if [[ ! -d $src/.git ]]; then
	git clone --quiet --branch "$OSEWA_TAG" --depth 1 https://github.com/rjyo/osewa "$src"
fi
[[ $(git -C "$src" describe --tags --exact-match 2>/dev/null) == "$OSEWA_TAG" ]] || {
	echo "vendor/osewa is not at $OSEWA_TAG" >&2
	exit 1
}

mkdir -p "$out/android" "$out/linux-x86_64"
(cd "$src" && ./scripts/build-android-lib.sh --all-abis)
cp -r "$src/target/android/." "$out/android/"

(cd "$src" && ./scripts/libghostty.sh >/dev/null && cargo build -q -p osewa-ffi --release)
cp "$src/target/release/libosewa_ffi.so" "$out/linux-x86_64/libosewa.so"
cp "$src/crates/ffi/include/osewa.h" "$out/osewa.h"
echo "$out"
