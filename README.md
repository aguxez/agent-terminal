# redil

A mobile-first experience for managing your agents. Built for mobile and desktop

## Build and test

`scripts/env.sh` sets up the JDK, Android SDK/NDK, zig and Flutter.

```bash
. scripts/env.sh

cargo build
cargo clippy --all-targets -- -D warnings
cargo test

(cd app && flutter pub get && flutter analyze && flutter test)
(cd packages/at_native && flutter pub get && flutter analyze && flutter test)

scripts/build-osewa.sh     # libosewa for Android and Linux
```

For the macOS app, see [MACOS.md](docs/workloop/MACOS.md).