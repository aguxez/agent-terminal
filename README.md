# redil

A phone client for herdr: a host on the dev machine (`redil serve`, `pair`, `mirror`) and a Flutter app, Android first.

See [ARCHITECTURE.md](docs/architecture/ARCHITECTURE.md) for how the parts talk and [DECISIONS.md](docs/architecture/DECISIONS.md) for why.

## Layout

| Path | What |
| --- | --- |
| `crates/host` | The `redil` binary. |
| `crates/proto`, `crates/a2a` | The gateway contract and the worker driver wire. |
| `crates/harness` | The adapter contract every harness implements. |
| `crates/hermes`, `claude`, `codex`, `antigravity` | One adapter per harness. |
| `crates/voice` | `redil-voice`, the voice gateway client. |
| `app/` | The Flutter app. |
| `apps/voice` | Full-duplex voice router prototype ([README](apps/voice/README.md)). |
| `packages/at_native` | `dart:ffi` bindings and the terminal painter. |
| `scripts/` | Environment, native library builds and checks. |
| `fixtures/` | Captured screens and wire shapes for tests. |
| `deploy/` | The systemd user unit for the host. |
| `docs/` | Architecture, working notes and active plans. |

## Build and test

`scripts/env.sh` sets up the JDK, Android SDK/NDK, zig and Flutter. Its paths are those of the development machine, so adjust them elsewhere. Building `redil-voice` also needs cmake.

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

## Setup for agents

1. Read [AGENTS.md](AGENTS.md). Those are the rules.
2. Read [ARCHITECTURE.md](docs/architecture/ARCHITECTURE.md), then [DECISIONS.md](docs/architecture/DECISIONS.md).
3. Before the first edit, make your own worktree and branch. The main checkout stays on `main`:

   ```bash
   git worktree add ../redil-<name> -b <name>
   ```

4. Load the toolchain with `. scripts/env.sh`.
5. Before a pull request, pass the build and test commands above for what you touched, plus:

   ```bash
   scripts/check-source.sh
   scripts/check-docs.sh
   ```

Safety on the development machine:

- Never send input to, create, close or focus anything in herdr session `pi`. It is live work. Write tests run in a session you start yourself.
- The host binds `127.0.0.1` only.
- Start any test host with `--device-name-prefix at-dev-`, and remove only your own `at-dev-` lines afterwards.

The full safety, design and parity rules are in [AGENTS.md](AGENTS.md).
