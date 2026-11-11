# Decisions

Newest last. Each one says what, why, and what would change it.

1. **osewa v0.1.2 in the app.** devbox pins osewa 0.1.2 (`roles/cli_tools`); the client restores the host's binary snapshot, so the app's `libosewa.so` is built from the same tag (`scripts/build-osewa.sh`). Bump both together.
2. **Raw view is R1, the pane mirror.** The app opens an osewa session with `argv = ["agent-terminal-host", "mirror", "<pane_id>"]`, `tag = "pane:<pane_id>"`, at the pane's herdr size. The mirror repaints herdr's ANSI screen into its PTY and relays input to the pane. R2 (a herdr client inside osewa) was not tried because attaching a second client at phone size could change the layout of Miguel's live Mac session; revisit after the MVP.
3. **Pairing is P1 through a link, not an in-app camera.** `agent-terminal-host pair` prints a QR code holding `agentterminal://pair?d=<base64url PairCode>`. The phone's own camera opens the link, Android hands it to the app, the app generates its Ed25519 key and posts the public half to `pair_url` (`https://devbox.<tailnet>.ts.net:8455/pair`, `devbox-expose` of `127.0.0.1:7462`). The host runs `osewa enroll`. An in-app scanner is a later polish.
4. **Gateway on `127.0.0.1:7461`, JSON lines** (`at-proto`). Reached from the phone through `osewa_link_forward`.
5. **Hermes is the only adapter for the MVP.** Other agents show status and open raw.
6. **No phone notifications in the MVP.**
7. **Desktop build of the app is the dev loop.** The same Rust app runs on Linux against devbox's osewa; Android is packaging of the same crate.
