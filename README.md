# redil

Your coding agents, in your pocket.

Redil lets you follow and answer the coding agents running on your computer
(Claude Code, Codex, Hermes, Antigravity) from your phone or your Mac: see
what each one is doing, approve what it asks, reply to its questions, start new
ones, and open its terminal when you need to.

It runs on your own computer and reaches your phone over your own private
network. Redil has no server of its own, and nothing is put on the public
internet.

## Get started

Setting it up means installing a few programs on the computer your agents run
on and pairing your phone with it. The easiest way is to let your coding agent
do it: open your agent in this folder and say

> Set up Redil for me, following SETUP.md.

It builds Redil and runs `redil setup`, one command that checks and sets up
everything else, and asks you for the few things only you can do, like signing
in to Tailscale and scanning a code with your phone.

[SETUP.md](SETUP.md) is that guide, if you'd rather read it yourself.

## Build and test

For people working on Redil itself. `scripts/env.sh` sets up the JDK, Android
SDK/NDK, zig and Flutter.

```bash
. scripts/env.sh

cargo build
cargo clippy --all-targets -- -D warnings
cargo test

(cd app && flutter pub get && flutter analyze && flutter test)
(cd packages/at_native && flutter pub get && flutter analyze && flutter test)

scripts/build-osewa.sh     # libosewa for Android and Linux
```

For the macOS app, see [MACOS.md](docs/workloop/MACOS.md). How it fits together
is in [ARCHITECTURE.md](docs/architecture/ARCHITECTURE.md).
