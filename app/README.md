# agent_terminal

A new Flutter project.

## Getting Started

This project is a starting point for a Flutter application.

A few resources to get you started if this is your first Flutter project:

- [Learn Flutter](https://docs.flutter.dev/get-started/learn-flutter)
- [Write your first Flutter app](https://docs.flutter.dev/get-started/codelab)
- [Flutter learning resources](https://docs.flutter.dev/reference/learning-resources)

For help getting started with Flutter development, view the
[online documentation](https://docs.flutter.dev/), which offers tutorials,
samples, guidance on mobile development, and a full API reference.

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
