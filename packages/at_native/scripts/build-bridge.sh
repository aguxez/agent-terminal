#!/usr/bin/env bash
# Builds libat_bridge.so (src/at_bridge.c) for each Android ABI into
# <repo>/target/bridge/android/<abi>/, 16 KB page aligned. AT_ABIS picks the
# ABIs (default "arm64-v8a x86_64").
set -euo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
root=$(cd "$here/../.." && pwd)
ndk=${ANDROID_NDK_HOME:?source scripts/env.sh}
cc_dir="$ndk/toolchains/llvm/prebuilt/linux-x86_64/bin"
for abi in ${AT_ABIS:-arm64-v8a x86_64}; do
	case "$abi" in
	arm64-v8a) triple=aarch64-linux-android ;;
	x86_64) triple=x86_64-linux-android ;;
	*) echo "unknown ABI: $abi" >&2; exit 1 ;;
	esac
	out="$root/target/bridge/android/$abi"
	mkdir -p "$out"
	"$cc_dir/${triple}24-clang" -shared -fPIC -O2 -Wall -Werror \
		-Wl,-soname,libat_bridge.so -Wl,-z,max-page-size=16384 -Wl,-z,common-page-size=16384 \
		-o "$out/libat_bridge.so" "$here/src/at_bridge.c"
	"$cc_dir/llvm-strip" --strip-unneeded "$out/libat_bridge.so"
	echo "$out/libat_bridge.so"
done
