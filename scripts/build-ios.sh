#!/usr/bin/env bash
# Builds the app for iOS on a Mac: osewa, libghostty-vt and libat_bridge as
# dynamic frameworks in .xcframeworks under target/ios/, which the Runner
# project embeds and signs, then the app.
#
# Needs Xcode, Flutter, Rust (cargo, with the aarch64-apple-ios and
# aarch64-apple-ios-sim targets) and zig 0.17 on PATH. osewa's own libghostty
# needs zig 0.17, while the app's pinned libghostty-vt needs exactly 0.15.2,
# which this script downloads into target/zig/.
# The simulator slices are arm64 only (Apple silicon).
# Usage: scripts/build-ios.sh [build|run] [flutter arguments]   (default: build)
set -euo pipefail

OSEWA_TAG=v0.1.2
GHOSTTY_PIN=$(sed -n 's/^PIN=//p' "$(dirname "$0")/../packages/at_native/scripts/build-ghostty.sh")
# The Runner project's IPHONEOS_DEPLOYMENT_TARGET: a framework built for a
# newer iOS than the app's does not load on the older ones.
MIN_IOS=15.0
root=$(cd "$(dirname "$0")/.." && pwd)
out="$root/target/ios"
work="$out/work"
mode=${1:-build}
rebuild=${AT_REBUILD_NATIVE:-0}

case $mode in
	build | run) ;;
	*) echo "usage: $0 [build|run] [flutter arguments]" >&2; exit 1 ;;
esac
[[ $(uname -s) == Darwin ]] || { echo "build-ios.sh runs on macOS" >&2; exit 1; }
for tool in cargo zig flutter xcrun xcodebuild; do
	command -v "$tool" >/dev/null || { echo "$tool is not on PATH" >&2; exit 1; }
done
mkdir -p "$out"

# framework_plist <dir> <name> <platform>
framework_plist() {
	cat >"$1/Info.plist" <<-PLIST
		<?xml version="1.0" encoding="UTF-8"?>
		<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
		<plist version="1.0">
		<dict>
		  <key>CFBundleDevelopmentRegion</key><string>en</string>
		  <key>CFBundleExecutable</key><string>$2</string>
		  <key>CFBundleIdentifier</key><string>com.redil.$2</string>
		  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
		  <key>CFBundleName</key><string>$2</string>
		  <key>CFBundlePackageType</key><string>FMWK</string>
		  <key>CFBundleShortVersionString</key><string>1.0</string>
		  <key>CFBundleVersion</key><string>1</string>
		  <key>CFBundleSupportedPlatforms</key><array><string>$3</string></array>
		  <key>MinimumOSVersion</key><string>$MIN_IOS</string>
		</dict>
		</plist>
	PLIST
}

# xcframework <name>: packs the device and simulator <name>.framework of $work.
xcframework() {
	rm -rf "$out/$1.xcframework"
	xcodebuild -create-xcframework \
		-framework "$work/device/$1.framework" \
		-framework "$work/simulator/$1.framework" \
		-output "$out/$1.xcframework" >/dev/null
}

if [[ $rebuild == 1 || ! -d $out/Osewa.xcframework ]]; then
	osewa="$root/vendor/osewa"
	if [[ ! -d $osewa/.git ]]; then
		git clone --quiet --branch "$OSEWA_TAG" --depth 1 https://github.com/rjyo/osewa "$osewa"
	fi
	[[ $(git -C "$osewa" describe --tags --exact-match 2>/dev/null) == "$OSEWA_TAG" ]] || {
		echo "vendor/osewa is not at $OSEWA_TAG" >&2
		exit 1
	}
	(cd "$osewa" && MIN_IOS=$MIN_IOS ./scripts/build-ios-framework.sh >/dev/null)
	rm -rf "$out/Osewa.xcframework"
	cp -R "$osewa/target/Osewa.xcframework" "$out/"
fi

if [[ $rebuild == 1 || ! -d $out/GhosttyVt.xcframework ]]; then
	ghostty="$root/target/ghostty/src"
	if [[ ! -d $ghostty/.git ]]; then
		mkdir -p "$root/target/ghostty"
		git clone --filter=blob:none https://github.com/ghostty-org/ghostty.git "$ghostty"
	fi
	git -C "$ghostty" cat-file -e "$GHOSTTY_PIN^{commit}" 2>/dev/null || git -C "$ghostty" fetch --filter=blob:none origin "$GHOSTTY_PIN"
	git -C "$ghostty" checkout -q "$GHOSTTY_PIN"
	. "$root/scripts/zig015-macos.sh"
	# zig 0.15.2 cannot link libghostty-vt.dylib for iOS: the device SDKs'
	# libSystem.tbd lists only arm64e-ios, and the iOS 27 SDK's math.h no
	# longer gives its bundled libc++ INFINITY. The static libghostty-vt.a
	# needs neither, so Xcode's clang links it into the framework instead.
	# ghostty_slice <slice> <platform> <sdk> <clang target> <zig target> [zig arguments]
	ghostty_slice() {
		local slice=$1 platform=$2 sdk=$3 clang_target=$4 target=$5
		local prefix="$root/target/ghostty/install/ios-$slice" fw="$work/$slice/GhosttyVt.framework"
		rm -rf "$prefix"
		mkdir -p "$(dirname "$prefix")"
		# The install step fails on the dylib after the static library is in place.
		(cd "$ghostty" && PATH=$zig015_path "$zig015" build -Demit-lib-vt=true -Doptimize=ReleaseFast \
			-Dapp-runtime=none -Dtarget="$target" "${@:6}" --prefix "$prefix") >"$prefix.log" 2>&1 || true
		[[ -f $prefix/lib/libghostty-vt.a ]] || {
			cat "$prefix.log" >&2
			echo "zig did not build libghostty-vt.a for $target" >&2
			exit 1
		}
		rm -rf "$fw"
		mkdir -p "$fw"
		xcrun --sdk "$sdk" clang -dynamiclib -target "$clang_target" \
			-Wl,-force_load,"$prefix/lib/libghostty-vt.a" \
			-install_name @rpath/GhosttyVt.framework/GhosttyVt -o "$fw/GhosttyVt"
		framework_plist "$fw" GhosttyVt "$platform"
	}
	ghostty_slice device iPhoneOS iphoneos "arm64-apple-ios$MIN_IOS" "aarch64-ios.$MIN_IOS"
	# The CPU ghostty's own xcframework build gives the simulator.
	ghostty_slice simulator iPhoneSimulator iphonesimulator "arm64-apple-ios$MIN_IOS-simulator" \
		"aarch64-ios.$MIN_IOS-simulator" -Dcpu=apple_a17
	xcframework GhosttyVt
fi

bridge="$root/packages/at_native/src/at_bridge.c"
if [[ $rebuild == 1 || ! -d $out/AtBridge.xcframework || $bridge -nt $out/AtBridge.xcframework ]]; then
	# bridge_slice <slice> <platform> <sdk> <clang target>
	bridge_slice() {
		local fw="$work/$1/AtBridge.framework"
		rm -rf "$fw"
		mkdir -p "$fw"
		xcrun --sdk "$3" clang -dynamiclib -O2 -Wall -Werror -target "$4" \
			-install_name @rpath/AtBridge.framework/AtBridge -o "$fw/AtBridge" "$bridge"
		framework_plist "$fw" AtBridge "$2"
	}
	bridge_slice device iPhoneOS iphoneos "arm64-apple-ios$MIN_IOS"
	bridge_slice simulator iPhoneSimulator iphonesimulator "arm64-apple-ios$MIN_IOS-simulator"
	xcframework AtBridge
fi

cd "$root/app"
case $mode in
	run) flutter run "${@:2}" ;;
	build) flutter build ios --release "${@:2}" ;;
esac
