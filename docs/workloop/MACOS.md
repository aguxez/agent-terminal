# Building the macOS app

Opens in the three-region desktop layout (`1280 × 820`, decision CQ) and scales
down through the tablet and phone layouts as the window narrows (`minSize`
`360 × 600`). On the Mac, with Xcode, Flutter, Rust and zig 0.17 on PATH (the
script fetches the zig 0.15.2 the app's libghostty-vt needs into `target/zig/`):

    scripts/build-macos.sh        # builds the dylibs into target/macos/, then bundles Redil.app
    scripts/build-macos.sh run    # builds missing dylibs into target/macos/, then flutter run
    scripts/build-macos.sh dmg    # the release Redil.app in target/Redil.dmg, to drag to Applications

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

## Diagnostic log

Temporary, for the desk holding back new content until a resize or a dialog
(board task 16451). The macOS and Linux builds write it as they run; there is
nothing to turn on. On the Mac:

    ~/Library/Application Support/com.redil.mobile/diag/desk-diag.log
    ~/Library/Application Support/com.redil.mobile/diag/desk-diag.log.1   # the megabyte before

When it happens again, leave the window alone for five seconds, note the time,
then do what brings the content in. Send both files and the time. They hold
message kinds, ids, counts and window sizes, never message text.

A `notified mid-frame` line is a change the app raised while a frame was being
drawn, with the stack of who raised it. It is drawn after that frame; the stack
is the call to move out of build or layout.

An `ERROR` line is an error the release build swallowed, with its stack: one
from build or layout can leave part of the window undrawn while hover and the
cursor still draw, so look for one just before the time first.

A `STALL` line names the missing step: `no frame built`, or `built, not
rasterized`. `frames ... again` says how long it lasted and what came last. No
`STALL` around the time means frames were built and rasterized, so look at the
`host` lines (did the change arrive?) or, if it did, at the screen
presentation.
