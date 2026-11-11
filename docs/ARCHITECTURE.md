# Architecture

A phone client for herdr on a remote dev machine. herdr owns workspaces, tabs, panes and agent state; the app only views and drives it.

```
 phone (Slint + Rust)                                   devbox
 ┌───────────────────────────────┐                     ┌──────────────────────────────────────┐
 │ ui     .slint screens, tokens │                     │ osewa.service   tailnet :7322        │
 │ core   state + reducer        │                     │   ├ holder per raw session           │
 │ term   libghostty-vt + grid   │   one osewa Link    │   └ forward → 127.0.0.1:7461         │
 │ link   libosewa.so (C API)    ├─────────────────────┤                                      │
 │        ├ forward → gateway    │  QUIC, else TLS WS  │ agent-terminal-host serve            │
 │        └ sessions → raw view  │  Ed25519 both ends  │   ├ gateway 127.0.0.1:7461 (JSON)    │
 │ shim   Java: pairing link,    │                     │   ├ pair    127.0.0.1:7462 (HTTP)    │
 │        key storage            │                     │   ├ herdr client (socket API)        │
 └───────────────────────────────┘                     │   └ adapters: hermes                 │
                                                       │ agent-terminal-host mirror <pane>    │
                                                       │   (inside an osewa session, raw view)│
                                                       │ herdr server --session <session>     │
                                                       └──────────────────────────────────────┘
```

## Traffic

1. **Gateway stream.** Fleet, questions, answers, zen turns, prompts. One TCP connection from the phone's local forward port to the host's `127.0.0.1:7461`, carried by `osewa_link_forward`. Messages are `at-proto` types, one JSON object per line. Forwards end with the osewa connection; the app reconnects with `Hello` and gets a full `Fleet`.
2. **Raw sessions.** One osewa session per opened pane, `argv = ["agent-terminal-host","mirror","<pane>"]`, tagged `pane:<pane>` so a second open reuses it. Osewa gives snapshot on attach, exactly-once input and resume. The app feeds osewa's VT bytes into its own libghostty-vt terminal and paints the grid.

## Rules that keep it safe

- Every answer names its episode (herdr `state_change_seq` when the agent turned blocked). The host sends the keys only if the pane is still blocked in that episode; otherwise `Refused`.
- osewa is linked as `libosewa.so` through `osewa.h`, never as Rust crates, so its private libghostty never meets the app's libghostty-vt.
- The app's osewa is the same tag as the host's (`docs/DECISIONS.md` 1).

## Host: `agent-terminal-host`

- `serve`: herdr socket client (subscribe to events, snapshot to resync), gateway server, pairing HTTP server, Hermes adapter (`at-hermes`) for questions, answers and zen turns.
- `pair`: asks the running `serve` for a one-time token (2 minutes) and prints the QR code and the link as text.
- `mirror <pane>`: runs inside an osewa session; repaints the herdr pane into its own PTY on `pane_output_changed` and relays stdin to the pane.
- Runs as a systemd user unit, deployed from `pi-remote-infra`.

## App

- `core`: state and reducer, gateway client, pairing store. No UI types.
- `term`: libghostty-vt fed with osewa bytes, painted into a `slint::Image`.
- `link`: safe wrapper over `osewa.h` (dlopen or link to `libosewa.so`).
- `ui`: Slint screens Home (rows + agent sheet), Terminal (zen + raw), Connect, Settings, following the Open Design project's design system.
- Android: the same crate as a `cdylib` with `android_main`, plus a small Java shim for the pairing link intent and key storage.
