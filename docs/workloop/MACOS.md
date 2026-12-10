# Building the macOS app

Opens in the three-region desktop layout (`1280 × 820`, decision CQ) and scales
down through the tablet and phone layouts as the window narrows (`minSize`
`360 × 600`). On the Mac, with Xcode, Flutter, Rust and zig 0.17 on PATH (the
script fetches the zig 0.15.2 the app's libghostty-vt needs into `target/zig/`):

    scripts/build-macos.sh        # builds the dylibs into target/macos/, then bundles redil.app
    scripts/build-macos.sh run    # builds missing dylibs into target/macos/, then flutter run
    scripts/build-macos.sh dmg    # the release redil.app in target/redil.dmg, to drag to Applications

Set `AT_REBUILD_NATIVE=1` to force rebuilding `libosewa.dylib`,
`libghostty-vt.dylib` and `libat_bridge.dylib`. Release `.app` builds bundle
the dylibs inside `Contents/Frameworks/`; `run` loads them from `target/macos/`.
It runs unsandboxed and keeps its pairing in the login keychain.

Without a signing identity the app is signed ad hoc, which runs on the Mac that
built it; on another Mac Gatekeeper refuses it until it is opened with
right-click → Open. To ship it, set `AT_MACOS_SIGN_ID` to a Developer ID
Application identity (`security find-identity -v -p codesigning`): the dylibs,
the app (hardened runtime, `Release.entitlements`) and the dmg are signed with
it. Add `AT_NOTARY_PROFILE`, a profile saved once with
`xcrun notarytool store-credentials`, and the dmg is notarized and stapled too.

To pair, run `redil pair` (or `redil pair --ssh`) on the host and open or paste
the link it prints on the Mac (the QR code needs a camera): `open 'redil://pair?…'`.
Camera and photo gallery are phone-only.
