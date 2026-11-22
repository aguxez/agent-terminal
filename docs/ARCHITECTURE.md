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
 │        ├ forward → gateway    │  QUIC, else TLS WS  │ agent-terminal-host serve            │
 │        └ sessions → raw view  │  Ed25519 both ends  │   ├ gateway 127.0.0.1:7461 (JSON)    │
 │ plugins deep link, secure     │                     │   ├ pair    127.0.0.1:7462 (HTTP)    │
 │        key storage            │                     │   ├ herdr client (socket API)        │
 └───────────────────────────────┘                     │   └ adapters: hermes claude codex agy    │
                                                       │ agent-terminal-host mirror <pane>    │
                                                       │   (inside an osewa session, raw view)│
                                                       │ herdr server --session <session>     │
                                                       └──────────────────────────────────────┘
```

## Traffic

1. **Gateway stream.** Fleet, questions, answers, zen turns, the working bar, prompts, stops, agent starts and terminates, new workspaces. One TCP connection from the phone's local forward port to the host's `127.0.0.1:7461`, carried by `osewa_link_forward`. Messages are `at-proto` types, one JSON object per line. Forwards end with the osewa connection; the app reconnects with `Hello` and gets a full `Fleet`.
2. **Raw sessions.** One osewa session per opened pane, `argv = ["agent-terminal-host","mirror","<pane>"]`, tagged `pane:<pane>` so a second open reuses it. Osewa gives snapshot on attach, exactly-once input and resume. The app feeds osewa's VT bytes into its own libghostty-vt terminal and paints the grid.

## Rules that keep it safe

- Every answer names its episode (herdr `state_change_seq` when the agent turned blocked). The host sends the keys only if the pane is still blocked in that episode; otherwise `Refused`.
- osewa is linked as `libosewa.so` through `osewa.h`, never as Rust crates, so its private libghostty never meets the app's libghostty-vt.
- The app's osewa is the same tag as the host's (`docs/DECISIONS.md` 1).
- Pairing names an enrollment itself: the app's label plus a hex fingerprint of the key being enrolled (`enroll_name.rs`). `osewa enroll` replaces any line with the same name, whoever's key that line holds, so a name two devices could share is a way to lock one of them out; a name ending in its own key's fingerprint cannot be another device's.

## Host: `agent-terminal-host`

- `serve`: herdr socket client (subscribe to events, snapshot to resync), gateway server, pairing HTTP server. It always serves the session it was started for, and any other running session while a gateway connection's `Hello` names it (`sessions.rs`, DECISIONS 42). Everything harness-specific (questions, answers, prompts, the interrupt keys, the status rule, zen turns, subagents, launchers) goes through the pane's `at_harness::Adapter`, looked up in `adapters.rs`; `docs/HARNESSES.md` records what each harness draws. Adapters: Hermes (`at-hermes`), Claude Code (`at-claude`), Codex (`at-codex`), Antigravity CLI (`at-antigravity`, herdr kind `agy`).
- `pair`: asks the running `serve` for a one-time token (2 minutes) and prints the QR code and the link as text.
- `mirror <pane>`: runs inside an osewa session; repaints the herdr pane into its own PTY, scrolls herdr's history into the PTY's scrollback, turns on SGR mouse reports for alternate-screen agents, and relays stdin to the pane (DECISIONS 25).
- `board/`: the glue between a local Vercel Board and the terminals on herdr-core (`serve --board-url`, core only). `client` is the one HTTP client for a board (loopback, `@vercel/board` 0.54.0, token from `BOARD_TOKEN` or the file `vb serve` writes, re-read once when the board answers 401); `channel` turns a workspace into the channel path its agents serve; `doorbell` (who to type a ready task or mention into) and `leases` (which claim to renew, through `vb tasks renew`) are pure rules; `glue` runs them over the fleet and the board's event feed. `channels` keeps one cache of each channel's tasks and the actor that put a task on hold, and turns it plus the bound terminals into the fleet's `ChannelSummary` counts and `Member` holds (a bound terminal with no `parent` is a lead, one with a parent is its worker); `log` turns the board's messages, task threads, actor ids and `@[principal+profile]` mentions into `ChannelEntry` for the app (`@[pane]` for a member the fleet holds) and keeps a connection's answered holds. A terminal the host starts carries `board=<profile>` and `channel=<path>` labels, which is the binding it is read back from. `workers` (a pure rule) decides which ready task needs an agent of its own: a channel's lead is its bound terminal with no `parent`, and a waiting task with no idle terminal of its kind gets one worker of the task's `agent=<kind>` (else the lead's), at most three per channel. `worktree` makes that worker's tree with git — `<repo>-<profile>` on a new `board/<profile>` from the lead's checkout — because core has no worktrees and two agents in one tree collide in its git index. The worker starts in its lead's workspace, with its own tree as the tab's folder, labelled with that tree and the lead's channel, and hangs under the lead as a child. The gateway serves the channel log (`WatchChannel`), a person's post or a resume (`Post`, `Resume`), and rings a holder again when its hold is lifted.
- Runs as a systemd user unit, deployed from `pi-remote-infra`. It binds its ports before reading herdr and retries a session that is not answering yet (a herdr unit that starts late is not a crash loop), accepts gateway clients only once the fleet is known — proto has no "fleet unknown" message, so an early client would be told an empty session — and on SIGTERM or SIGINT stops accepting, removes the mint socket it bound and exits 0.

## App (Flutter)

- `app/`: the Flutter app. Dart state and reducer over `at-proto` messages (the JSON shapes are mirrored in Dart, tested against fixtures produced by the Rust crate), gateway client, pairing, screens following the Open Design project's design system.
- `packages/at_native/`: a Dart package with the `dart:ffi` bindings. `libosewa.so` (osewa's C API, `osewa.h`) and `libghostty-vt.so` (Ghostty's stable C API) are loaded with `DynamicLibrary.open`. osewa callbacks arrive on osewa's threads and cross into Dart with `NativeCallable.listener`. The raw view is a `CustomPainter` over libghostty-vt's render state.
- `app/lib/voice/`: dictation for the zen message box (decision 32). The mic is read with `record` (16 kHz PCM) and transcribed on the phone by sherpa-onnx's Parakeet TDT 0.6B v3 (int8), which Settings downloads into the app's support folder. Nothing about voice reaches the host.
- Android first. iOS later from the same code: osewa ships an iOS framework, libghostty-vt builds for iOS.
