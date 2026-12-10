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
	case $(uname -m) in
		arm64) zig_arch=aarch64 zig_sha=3cc2bab367e185cdfb27501c4b30b1b0653c28d9f73df8dc91488e66ece5fa6b ;;
		x86_64) zig_arch=x86_64 zig_sha=375b6909fc1495d16fc2c7db9538f707456bfc3373b14ee83fdd3e22b3d43f7f ;;
		*) echo "no zig 0.15.2 for $(uname -m)" >&2; exit 1 ;;
	esac
	zig_name=zig-$zig_arch-macos-0.15.2
	zig015="$root/target/zig/$zig_name/zig"
	if [[ ! -x $zig015 ]]; then
		mkdir -p "$root/target/zig"
		curl -fsSL -o "$root/target/zig/$zig_name.tar.xz" "https://ziglang.org/download/0.15.2/$zig_name.tar.xz"
		(cd "$root/target/zig" && echo "$zig_sha  $zig_name.tar.xz" | shasum -a 256 -c -)
		tar -xJf "$root/target/zig/$zig_name.tar.xz" -C "$root/target/zig"
		rm "$root/target/zig/$zig_name.tar.xz"
	fi
	# zig 0.15.2 links against the SDK's libSystem.tbd, and recent SDKs (Xcode 26
	# on) list only arm64e-macos there, so the build runner fails with every libc
	# symbol undefined. Point that zig at an installed SDK that still lists the
	# host's plain <arch>-macos target, through an xcrun that answers for it.
	case $(uname -m) in arm64) sdk_target=arm64-macos ;; *) sdk_target=x86_64-macos ;; esac
	# Only libSystem's own targets (the first document, up to install-name) count.
	sdk_lists_target() { sed -n '1,/^install-name:/p' "$1/usr/lib/libSystem.B.tbd" 2>/dev/null | grep -Eq "[[ ]$sdk_target[], ]"; }
	zig015_path=$PATH
	if ! sdk_lists_target "$(xcrun --sdk macosx --show-sdk-path)"; then
		sdk=
		for candidate in "$(xcode-select -p)"/Platforms/MacOSX.platform/Developer/SDKs/MacOSX*.*.sdk /Library/Developer/CommandLineTools/SDKs/MacOSX*.*.sdk; do
			if sdk_lists_target "$candidate"; then sdk=$candidate; break; fi
		done
		[[ -n $sdk ]] || {
			echo "zig 0.15.2 needs a macOS SDK that lists $sdk_target (macOS 15's does); install the Command Line Tools for Xcode 16" >&2
			exit 1
		}
		mkdir -p "$root/target/zig/sdk-shim"
		cat > "$root/target/zig/sdk-shim/xcrun" <<-SHIM
			#!/bin/sh
			[ "\$1" = --sdk ] && [ "\$2" = macosx ] && { shift 2; exec /usr/bin/xcrun --sdk "$sdk" "\$@"; }
			exec /usr/bin/xcrun "\$@"
		SHIM
		chmod +x "$root/target/zig/sdk-shim/xcrun"
		zig015_path="$root/target/zig/sdk-shim:$PATH"
	fi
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
