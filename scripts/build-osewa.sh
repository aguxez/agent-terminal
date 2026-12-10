#!/usr/bin/env bash
# Builds libosewa.so (osewa's C API, crates/ffi) from vendor/osewa at the
# pinned tag, for Android (AT_ABIS, default "arm64-v8a x86_64") and for this
# Linux host (AT_SKIP_HOST_LIB=1 leaves the host library out, as CI does).
# The app's osewa must match the host's: clients restore the host's binary snapshots.
set -euo pipefail

OSEWA_TAG=v0.1.2
root=$(cd "$(dirname "$0")/.." && pwd)
src="$root/vendor/osewa"
out="$root/target/osewa"
if [[ -z ${ANDROID_NDK_HOME:-} ]]; then
	sdk=${ANDROID_HOME:-${ANDROID_SDK_ROOT:-$HOME/Android/Sdk}}
	ndk=$(ls -1d "$sdk"/ndk/* 2>/dev/null | sort -V | tail -n1 || true)
	[[ -n $ndk ]] || { echo "ANDROID_NDK_HOME is not set (source scripts/env.sh or install the Android NDK)" >&2; exit 1; }
	export ANDROID_NDK_HOME=$ndk
fi

if [[ ! -d $src/.git ]]; then
	git clone --quiet --branch "$OSEWA_TAG" --depth 1 https://github.com/rjyo/osewa "$src"
fi
[[ $(git -C "$src" describe --tags --exact-match 2>/dev/null) == "$OSEWA_TAG" ]] || {
	echo "vendor/osewa is not at $OSEWA_TAG" >&2
	exit 1
}

mkdir -p "$out/android"
abi_args=()
for abi in ${AT_ABIS:-arm64-v8a x86_64}; do abi_args+=(--abi "$abi"); done
(cd "$src" && ./scripts/build-android-lib.sh "${abi_args[@]}")
cp -r "$src/target/android/." "$out/android/"
cp "$src/crates/ffi/include/osewa.h" "$out/osewa.h"

if [[ ${AT_SKIP_HOST_LIB:-0} != 1 ]]; then
	mkdir -p "$out/linux-x86_64"
	(cd "$src" && ./scripts/libghostty.sh >/dev/null && cargo build -q -p osewa-ffi --release)
	cp "$src/target/release/libosewa_ffi.so" "$out/linux-x86_64/libosewa.so"
fi
echo "$out"
