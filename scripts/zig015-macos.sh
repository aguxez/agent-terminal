# shellcheck shell=bash
# Sourced by build-macos.sh and build-ios.sh with $root set. Downloads the zig
# 0.15.2 the app's pinned libghostty-vt needs into target/zig/ and sets
# $zig015 (the binary) and $zig015_path (the PATH to run it with).
: "${root:?}"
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
sdk_lists_target() { sed -n '1,/^install-name:/p' "$1/usr/lib/libSystem.B.tbd" 2>/dev/null | grep -Eq "[[ ]${sdk_target}[], ]"; }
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
	# shellcheck disable=SC2034 # read by the script that sources this one
	zig015_path="$root/target/zig/sdk-shim:$PATH"
fi
