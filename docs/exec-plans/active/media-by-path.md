# Media by path: send photos as paths, show any image any time

Last verified: 2026-11-14

Status: drafting
Owner: unassigned
Final outcome:

## Objective

- Task: (1) hand photos to every harness as a path in the prompt text instead
  of pasting them into the composer, and (2) let the phone fetch any image a
  turn names from the host, so the zen view shows it any time.
- Why now: sending fails in ways the phone can't see (tokens dropped,
  Enter swallowed), and photos show only while the app that picked them is
  still running.
- Non-goals: video playback, images inside the raw view, Claude images pasted
  as base64 from elsewhere (a later step, see Options).

## Today

- Send (DECISIONS 15): the phone uploads `<sha256>.<ext>` to
  `~/.local/state/agent-terminal/uploads/`. The host bracketed-pastes each photo
  path into the composer (`KeyAction::Paste`), waits 500 ms per photo
  (`ATTACH_SETTLE`, `crates/hermes/src/media.rs:24`,
  `crates/harness/src/media.rs:15`), types the caption, presses Enter and reads
  the composer back (`Adapter::unsent`). Failure points:
  - the token is dropped if the composer changes while it is still loading;
  - `/image` only works on an empty composer;
  - Enter can be swallowed;
  - Claude re-encodes the image, so the ids are remapped in memory
    (`crates/host/src/sent_media.rs`) and lost on a host restart.
- View: previews live in an in-memory map for one app run
  (`app/lib/state/media.dart:64` `mediaPreviews`). Anything sent before a
  restart or from elsewhere is a plain tile. The host has no way to send an
  image back to the phone.
- Retention (DECISIONS 29): uploads swept after 7 days
  (`crates/host/src/uploads.rs:27` `UPLOAD_RETAIN`), capped at 1 GB.
- Measured 14 Nov: 24 uploads on disk; 4 have a Hermes `native-inputs` copy, 3
  appear in Claude/Codex logs. Not a failure rate: most Hermes rows naming them
  are debugging sessions. Measure properly in step 1.

## Decisions (Miguel, 14 Nov 2026)

- Agents see a photo one tool call later, instead of attached directly.
  Claude Code's Read loads images directly, Codex has `view_image`, and Hermes's
  `vision_analyze` hands the pixels to the main model when it takes images
  (`~/.hermes/hermes-agent/tools/vision_tools.py` `_native_tool_result_images`).
- Uploads are kept until the 1 GB cap, oldest deleted first; no 7-day sweep.
- Copy for a file that is gone: `no longer available`. Never name the host
  machine in app copy.
- The folder stays the private uploads dir (0700). Never `/tmp`: other
  accounts can read it (the leak DECISIONS 29 fixed).

## Part 1: send as path

- `prompt_with_media` for every adapter (Hermes, Claude, Codex, default) builds one
  text: the caption, a blank line, then one `[Image attached at: <abs path>]`
  per photo and `[Video attached at: <abs path>]` per video. Multi-line, so it
  goes as one `KeyAction::Paste`, `Wait(REDRAW)`, Enter. Shared in
  `at_harness::media`; the Hermes copy goes away.
- With no caption, a short default line asks the agent to look at the
  attached image(s); the reader drops that line, as it drops Hermes's
  `What do you see in this image?` today.
- Readers: the hint lines already map to ids (`media_id` from the file stem),
  in Hermes (`split`) and the shared `caption`. Claude and Codex readers stop
  reading image blocks / `local_image` for phone media and read the hint lines
  in the user text. Delete `sent_media.rs` and its use in `serve.rs`.
- `unsent` matches the end of the whole text, as for any prompt.
- Retention: replace `UPLOAD_RETAIN` with oldest-first eviction while the folder
  is over 1 GB. The 10-minute `.part` sweep stays.
- Rewrite DECISIONS 15 and 29 in place (per the intro rule); update the
  `Photos, videos` rows in `docs/HARNESSES.md`.

## Part 2: fetch any image

- Proto: `ClientMsg::Fetch { id, request }`; `ServerMsg::Media { id, seq,
  data, last }` in base64 chunks of `UPLOAD_CHUNK`, and
  `ServerMsg::FetchFailed { id, request, reason }` (`gone` → `no longer
  available`). A new `ServerMsg` is safe before the APK; the new client
  message needs a host that knows it, so ship the host first.
- Host lookup: the host serves only ids it put in turns it sent on that
  connection (an id → path table filled as turns go out). Without this the
  phone could request any file the host can read. Sources: uploads,
  Hermes `native-inputs/<id>/`, Codex `local_image` paths, and absolute image
  paths in agent text (see Detection). Size cap 16 MB per file;
  refuse anything whose magic bytes are not an image.
- Detection: agent and you turns get `media` for absolute paths ending in a
  photo extension that exist and are readable. Non-content-addressed files
  get their id from a sha256 computed on demand, cached by (path, mtime,
  size). Bounded per poll so a reply listing 500 paths can't stall the host.
- Phone: replace `mediaPreviews` with a disk cache keyed by id under the app
  support dir, LRU-bounded (200 MB). Tiles fetch when they first build,
  at most 2 fetches in flight, with a spinner, then the image, or a
  `no longer available` tile. Photos the phone just sent go into the cache
  at once, so a sent message shows without a fetch.

## Options left open

| | What | Recommendation |
| --- | --- | --- |
| Thumbnails | Host downsizes before sending vs serves the original | Original first (uploads are ~400 KB); add a host-side preview only if agent screenshots turn out large |
| Claude base64 images | Images pasted into Claude elsewhere live only as base64 in its log | Later: hash the block and serve it from the log |

## Steps

1. Baseline: `scripts/send_media_probe.py` on a scratch Hermes profile, a
   scratch Claude and a scratch Codex (Miguel's OK first for live Claude/Codex
   runs), 10 sends each of 3 photos plus a long caption; count messages stored
   once with all photos. Keep the numbers for the PR.
2. Part 1 in `at-harness` + adapters + host, fixtures and corpus assertions for
   all three harnesses (parity rule), retention change. Rerun step 1 and check
   each agent looks at the photos (a tool call reading the path appears in its
   log).
3. Part 2 proto + host table + Fetch handler, probe it with a Python client on
   a test host.
4. Part 2 app: cache, tiles, `no longer available`, widget tests (a restart
   still shows a sent photo; a missing file shows the gone tile).

## Acceptance

- Step 1's probe: every message stored once with every photo, on all three
  harnesses, after the change.
- Each agent reads the image (tool call in its log) without being told in the caption.
- Kill the app, reopen a pane: earlier photos render. Restart the host: they still
  render.
- An image path an agent writes in a reply renders as a photo.
- A deleted upload shows `no longer available`; a Fetch for an id the host never
  sent is refused.
