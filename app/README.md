# agent_terminal

The Redil phone app (Flutter, Android first). See `docs/ARCHITECTURE.md` at the repo root.

## macOS

A phone-sized window over the same screens, for keeping up with the agents
from a Mac. On the Mac, with Xcode, Flutter, Rust and zig 0.17 on PATH (the
script fetches the zig 0.15.2 the app's libghostty-vt needs into `target/zig/`):

    scripts/build-macos.sh        # builds the dylibs into target/macos/, then the .app
    scripts/build-macos.sh run    # same, but flutter run

The app loads its dylibs from `target/macos/` of the checkout it was built
in, so keep that folder. It runs unsandboxed and keeps its pairing in the
login keychain.

To pair, run `redil pair` on the host and open the link it prints on the
Mac (the QR code needs a camera): `open 'agentterminal://pair?…'`.
Camera, photos and voice are phone-only.
