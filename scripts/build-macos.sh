#!/usr/bin/env bash
# Builds the app for macOS on a Mac: libosewa, libghostty-vt and libat_bridge
# as dylibs into target/macos/, then the app with that folder baked in
# (AT_NATIVE_DIR), since a macOS build does not bundle them.
#
# Needs Xcode, Flutter, Rust (cargo) and zig 0.17 on PATH. osewa's own
# libghostty needs zig 0.17, while the app's pinned libghostty-vt needs exactly
# 0.15.2, which this script downloads into target/zig/.
# Usage: scripts/build-macos.sh [build|run]   (default: build)
set -euo pipefail

OSEWA_TAG=v0.1.2
GHOSTTY_PIN=$(sed -n 's/^PIN=//p' "$(dirname "$0")/../packages/at_native/scripts/build-ghostty.sh")
root=$(cd "$(dirname "$0")/.." && pwd)
out="$root/target/macos"
mode=${1:-build}
rebuild=${AT_REBUILD_NATIVE:-0}

[[ $(uname -s) == Darwin ]] || { echo "build-macos.sh runs on macOS" >&2; exit 1; }
for tool in cargo zig flutter cc; do
	command -v "$tool" >/dev/null || { echo "$tool is not on PATH" >&2; exit 1; }
done
mkdir -p "$out"

if [[ $rebuild == 1 || ! -f $out/libosewa.dylib ]]; then
	osewa="$root/vendor/osewa"
	if [[ ! -d $osewa/.git ]]; then
		git clone --quiet --branch "$OSEWA_TAG" --depth 1 https://github.com/rjyo/osewa "$osewa"
	fi
	[[ $(git -C "$osewa" describe --tags --exact-match 2>/dev/null) == "$OSEWA_TAG" ]] || {
		echo "vendor/osewa is not at $OSEWA_TAG" >&2
		exit 1
	}
	(cd "$osewa" && ./scripts/libghostty.sh >/dev/null && cargo build -q -p osewa-ffi --release)
	cp "$osewa/target/release/libosewa_ffi.dylib" "$out/libosewa.dylib"
fi

if [[ $rebuild == 1 || ! -f $out/libghostty-vt.dylib ]]; then
	ghostty="$root/target/ghostty/src"
	if [[ ! -d $ghostty/.git ]]; then
		mkdir -p "$root/target/ghostty"
		git clone --filter=blob:none https://github.com/ghostty-org/ghostty.git "$ghostty"
	fi
	git -C "$ghostty" cat-file -e "$GHOSTTY_PIN^{commit}" 2>/dev/null || git -C "$ghostty" fetch --filter=blob:none origin "$GHOSTTY_PIN"
	git -C "$ghostty" checkout -q "$GHOSTTY_PIN"
	. "$root/scripts/zig015-macos.sh"
	(cd "$ghostty" && PATH=$zig015_path "$zig015" build -Demit-lib-vt=true -Doptimize=ReleaseFast -Dapp-runtime=none --prefix "$root/target/ghostty/install/macos")
	cp -fL "$root/target/ghostty/install/macos/lib/libghostty-vt.dylib" "$out/libghostty-vt.dylib"
fi

if [[ $rebuild == 1 || ! -f $out/libat_bridge.dylib || $root/packages/at_native/src/at_bridge.c -nt $out/libat_bridge.dylib ]]; then
	cc -dynamiclib -O2 -Wall -Werror -install_name @rpath/libat_bridge.dylib \
		-o "$out/libat_bridge.dylib" "$root/packages/at_native/src/at_bridge.c"
fi

# A locally built dylib must carry a signature before a hardened app loads it.
for lib in "$out"/*.dylib; do codesign --force --sign - "$lib"; done

# AT_MACOS_SIGN_ID names a Developer ID identity; without one the bundle is
# signed ad hoc, which runs only on the Mac that built it.
sign_id=${AT_MACOS_SIGN_ID:--}
sign() {
	if [[ $sign_id == - ]]; then
		codesign --force --sign - "$@"
	else
		codesign --force --timestamp --options runtime --sign "$sign_id" "$@"
	fi
}

bundle="$root/app/build/macos/Build/Products/Release/Redil.app"
release() {
	(cd "$root/app" && flutter build macos --release --dart-define=AT_NATIVE_DIR="$out" "$@")
	mkdir -p "$bundle/Contents/Frameworks"
	cp -f "$out"/*.dylib "$bundle/Contents/Frameworks/"
	# Inside out: each dylib, then the bundle, which keeps its entitlements
	# because the hardened runtime of a Developer ID build reads them.
	for lib in "$bundle/Contents/Frameworks"/*.dylib; do sign "$lib"; done
	sign --deep --entitlements "$root/app/macos/Runner/Release.entitlements" "$bundle"
}

case $mode in
	run) cd "$root/app" && flutter run -d macos --dart-define=AT_NATIVE_DIR="$out" "${@:2}" ;;
	build)
		release "${@:2}"
		echo "$bundle"
		;;
	dmg)
		release "${@:2}"
		dmg="$root/target/Redil.dmg"
		stage=$(mktemp -d)
		trap 'rm -rf "$stage"' EXIT
		cp -R "$bundle" "$stage/"
		ln -s /Applications "$stage/Applications"
		hdiutil create -quiet -volname Redil -srcfolder "$stage" -ov -format UDZO "$dmg"
		if [[ $sign_id != - ]]; then
			codesign --force --timestamp --sign "$sign_id" "$dmg"
			# AT_NOTARY_PROFILE is a `xcrun notarytool store-credentials` profile.
			if [[ -n ${AT_NOTARY_PROFILE:-} ]]; then
				xcrun notarytool submit "$dmg" --keychain-profile "$AT_NOTARY_PROFILE" --wait
				xcrun stapler staple "$dmg"
			fi
		fi
		echo "$dmg"
		;;
	*) echo "usage: $0 [build|run|dmg]" >&2; exit 1 ;;
esac
