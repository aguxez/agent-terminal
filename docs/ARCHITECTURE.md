# Architecture

A phone client for herdr on a remote dev machine. herdr owns workspaces, tabs, panes and agent state; the app only views and drives it.

```
 phone (Flutter + dart:ffi)                             devbox
 ┌───────────────────────────────┐                     ┌──────────────────────────────────────┐
 │ ui     Flutter screens, tokens│                     │ osewa.service   tailnet :7322        │
 │ core   Dart state + reducer   │                     │   ├ holder per raw session           │
 │ term   libghostty-vt.so +     │
 │        CustomPainter grid     │   one osewa Link    │   └ forward → 127.0.0.1:7461         │
 │ link   libosewa.so (C API)    ├─────────────────────┤                                      │
 │        ├ forward → gateway    │  QUIC, else TLS WS  │ redil serve            │
 │        └ sessions → raw view  │  Ed25519 both ends  │   ├ gateway 127.0.0.1:7461 (JSON)    │
 │ plugins deep link, secure     │                     │   ├ pair    127.0.0.1:7462 (HTTP)    │
 │        key storage            │                     │   ├ herdr client (socket API)        │
 └───────────────────────────────┘                     │   └ adapters: hermes claude codex agy    │
                                                       │ redil mirror <pane>    │
                                                       │   (inside an osewa session, raw view)│
                                                       │ herdr server --session <session>     │
                                                       └──────────────────────────────────────┘
```

## Traffic

1. **Gateway stream.** Fleet, questions, answers, zen turns, the working bar, prompts, stops, agent starts and terminates, new workspaces. One TCP connection from the phone's local forward port to the host's `127.0.0.1:7461`, carried by `osewa_link_forward`. Messages are `at-proto` types, one JSON object per line. Forwards end with the osewa connection; the app reconnects with `Hello` and gets a full `Fleet`.
2. **Raw sessions.** One osewa session per opened pane, `argv = ["redil","mirror","<pane>"]`, tagged `pane:<pane>` so a second open reuses it. Osewa gives snapshot on attach, exactly-once input and resume. The app feeds osewa's VT bytes into its own libghostty-vt terminal and paints the grid.

## Rules that keep it safe

- Every answer names its episode (herdr `state_change_seq` when the agent turned blocked). The host sends the keys only if the pane is still blocked in that episode; otherwise `Refused`.
- osewa is linked as `libosewa.so` through `osewa.h`, never as Rust crates, so its private libghostty never meets the app's libghostty-vt.
- The app's osewa is the same tag as the host's (`docs/DECISIONS.md` 1).
- Pairing names an enrollment itself: the app's label plus a hex fingerprint of the key being enrolled (`enroll_name.rs`). `osewa enroll` replaces any line with the same name, whoever's key that line holds, so a name two devices could share is a way to lock one of them out; a name ending in its own key's fingerprint cannot be another device's.

## Host: `redil`

- `serve`: herdr socket client (subscribe to events, snapshot to resync), gateway server, pairing HTTP server. It always serves the session it was started for, and any other running session while a gateway connection's `Hello` names it (`sessions.rs`, DECISIONS 42). Everything harness-specific (questions, answers, prompts, the interrupt keys, the status rule, zen turns, subagents, launchers) goes through the pane's `at_harness::Adapter`, looked up in `adapters.rs`; `docs/HARNESSES.md` records what each harness draws. Adapters: Hermes (`at-hermes`), Claude Code (`at-claude`), Codex (`at-codex`), Antigravity CLI (`at-antigravity`, herdr kind `agy`).
- `pair`: asks the running `serve` for a one-time token (2 minutes) and prints the QR code and the link as text.
- `mirror <pane>`: runs inside an osewa session; repaints the herdr pane into its own PTY, scrolls herdr's history into the PTY's scrollback, turns on SGR mouse reports for alternate-screen agents, and relays stdin to the pane (DECISIONS 25).
- `board/`: the glue between a local Vercel Board and the terminals on herdr-core (`serve --board-url`, core only). `client` is the one HTTP client for a board (loopback, `@vercel/board` 0.54.0, token from `BOARD_TOKEN` or the file `vb serve` writes, re-read once when the board answers 401); `channel` turns a workspace into the channel path its agents serve; `doorbell` (who to type a ready task or mention into) and `leases` (which claim to renew, through `vb tasks renew`) are pure rules; `glue` runs them over the fleet and the board's event feed. `channels` keeps one cache of each channel's tasks and the actor that put a task on hold, and turns it plus the bound terminals into the fleet's `ChannelSummary` counts and `Member` holds (a bound terminal with no `parent` is a lead, one with a parent is its worker); `log` turns the board's messages, task threads, actor ids and `@[principal+profile]` mentions into `ChannelEntry` for the app (`@[pane]` for a member the fleet holds) and keeps a connection's answered holds. A terminal the host starts carries `board=<profile>` and `channel=<path>` labels, which is the binding it is read back from. `goals` (a pure rule, decision 61) reads goals: every top-level post the person makes is labelled `goal=<its id>` and made a task the person owns, and the host starts a lead for it, a bound terminal with no `parent` and the same `goal` label; every open goal gets its lead at once, with no cap and no waiting list (the cap of three was removed, goal #4251). Replies in a goal's thread, tasks its lead made (labelled with the goal) and their workers' done lines go to that goal's lead only; a thread from before goals goes to the channel's lead, its bound terminal with no `parent` and no `goal`. A finished goal ends its lead once it is idle, holds nothing, has no workers and its checkout is clean; a goal whose tasks all completed naming commits that git finds in `main` is completed by the host. `workers` (a pure rule) decides which ready task needs an agent of its own: a waiting task with no idle terminal of its goal and kind gets one worker under that goal's lead (the configured worker, else the task's `agent=<kind>`, else the lead's), with no cap per channel (the cap of three was removed, goal #4251). `ended` keeps the record behind a channel's `ended` lines in `board-ended.jsonl` under the host's state folder. `worktree` makes that worker's tree with git — `<repo>-<profile>` on a new `board/<profile>` from the lead's checkout — because core has no worktrees and two agents in one tree collide in its git index. The worker starts in its lead's workspace, with its own tree as the tab's folder, labelled with that tree and the lead's channel, and hangs under the lead as a child. The gateway serves the channel log (`WatchChannel`), a person's post or a resume (`Post`, `Resume`), and rings a holder again when its hold is lifted.
- Notifications (decision 6): the phones that registered with `RegisterPush` live in `$XDG_STATE_HOME/redil/push.json`; a notifier task follows the host's own `Asked` / `Resolved` and the adapters' failed turns, so a phone hears about an agent waiting on you with no gateway client connected. Each note is sealed to that phone's X25519 key (`push/seal.rs`), and a `PushSender` takes it: the outbox writes it to a folder for dev and tests; FCM and APNs wait on credentials tied to the app's id.
- Runs as a systemd user unit, deployed from `pi-remote-infra`. It binds its ports before reading herdr and retries a session that is not answering yet (a herdr unit that starts late is not a crash loop), accepts gateway clients only once the fleet is known — proto has no "fleet unknown" message, so an early client would be told an empty session — and on SIGTERM or SIGINT stops accepting, removes the mint socket it bound and exits 0.

## Headless workers and `redil a2a`

- With a board, a channel's Hermes and Codex workers run headless by default (`docs/exec-plans/active/headless-workers.md`; `--driver-kinds` / `AT_DRIVER_KINDS` widens or narrows the set, e.g. to include `claude` or `agy`): the host opens each as `redil agent <kind>` in a core terminal labelled `driver=<its socket>`, and talks to it over `$XDG_RUNTIME_DIR/redil/drivers/<profile>.sock` in A2A's shapes (`at-a2a`). Behind a uniform `Session` surface (`agent/binding.rs`), Hermes and agy speak ACP (`agent/acp.rs`), Codex speaks JSON-RPC 2.0 to `codex app-server` (`agent/codex.rs`), and Claude speaks newline-delimited `stream-json` with the stdio control protocol (`agent/claude.rs`). The doorbell never types into a driver; the glue claims a ready task as the worker and sends it over the socket. Claude and agy stay TUI workers by default until a driver's approvals reach the phone (phase 4). Antigravity is a headless driver (`agy acp`, unmodified, on the CLI's own sign-in) under Google's terms and FAQ as checked 2026-12-01; the boundary is in `AGENTS.md`.
- The host is the only writer of a driver's tasks, always through `vb … --as <worker>`: claim, the reply in the thread, then complete or fail with the commits git finds on the worker's branch. A write the board misses is retried, and a task whose end the board never heard is settled again rather than sent out again.
- A lead hands work over with `redil a2a send|get|wait|cancel`, which reaches the host on `$XDG_RUNTIME_DIR/redil/a2a.sock`. Only a host with a board binds it; its introduction names the host's own binary and `--socket`. A send's task id comes back first, and a stopping host answers every open request with its task as it stands. A lead cancels only its goal's tasks or the ones it made.
- `AT_DRIVER_WORKERS=0` (or `--driver-workers=false`) starts all workers as TUIs the board rings, as before.

## App (Flutter)

- `app/`: the Flutter app. Dart state and reducer over `at-proto` messages, with what the phone asked and the host does not show yet kept apart as a mutation queue the screens draw on top (decision 74) (the JSON shapes are mirrored in Dart, tested against fixtures produced by the Rust crate), gateway client, pairing, screens following the Open Design project's design system.
- `packages/at_native/`: a Dart package with the `dart:ffi` bindings. `libosewa.so` (osewa's C API, `osewa.h`) and `libghostty-vt.so` (Ghostty's stable C API) are loaded with `DynamicLibrary.open`. osewa callbacks arrive on osewa's threads and cross into Dart with `NativeCallable.listener`. The raw view is a `CustomPainter` over libghostty-vt's render state.
- `app/lib/voice/`: dictation for the zen message box (decision 32). The mic is read with `record` (16 kHz PCM) and transcribed on the phone by sherpa-onnx's Parakeet TDT 0.6B v3 (int8), which Settings downloads into the app's support folder. Nothing about voice reaches the host.
- Android first. iOS later from the same code: osewa ships an iOS framework, libghostty-vt builds for iOS.

## Android APK

`.forgejo/workflows/apk.yml` builds a release APK for arm64-v8a only on every push to `main` and publishes it as a prerelease named `apk-<run>-<sha>` with `redil-<version>-arm64.apk` attached; download it from the repo's Releases page on the phone. A run started by hand (Actions > Android APK > Run workflow) builds and publishes the same way, for a commit already on `main`. A pull request that touches the workflow, the native build scripts or `app/android` builds the same APK with `REDIL_ALLOW_NO_FIREBASE=true` and a throwaway debug key, and publishes nothing.

The build number is the run number, so each APK installs over the one before. That holds only while the signing key is stable, so a push run fails if `ANDROID_DEBUG_KEYSTORE_B64` is empty. Repo secrets the push run needs:

- `ANDROID_DEBUG_KEYSTORE_B64`: `base64 -w0 ~/.android/debug.keystore`, restored to `~/.android/debug.keystore` before the build (release signs with the debug config).
- `FIREBASE_API_KEY`, `FIREBASE_APP_ID`, `FIREBASE_SENDER_ID`, `FIREBASE_PROJECT_ID`: passed as `--dart-define`.

`AT_ABIS` (default `arm64-v8a x86_64`) narrows `scripts/build-osewa.sh`, `packages/at_native/scripts/build-ghostty.sh`, `build-bridge.sh` and `stageNativeLibs`; `AT_SKIP_HOST_LIB=1` leaves the Linux `libosewa.so` out of `build-osewa.sh`. The workflow sets both.
