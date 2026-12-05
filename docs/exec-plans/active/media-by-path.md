# Media by path: send photos as paths

Last verified: 2026-11-14

Status: drafting
Owner: unassigned
Final outcome:

## Objective

- Task: hand photos to every harness as a path in the prompt text instead of
  pasting them into the composer.
- Why now: sending fails in ways the phone can't see (tokens dropped, Enter
  swallowed).
- Not here: showing media later, which decision 71 shipped as host-made
  previews (`FetchPreview`).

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
- The folder stays the private uploads dir (0700). Never `/tmp`: other
  accounts can read it (the leak DECISIONS 29 fixed).

## Send as path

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
  `Photos, videos` rows in `docs/architecture/HARNESSES.md`.

## Steps

1. Baseline: a probe script (`send_media_probe.py`) on a scratch Hermes profile, a
   scratch Claude and a scratch Codex (Miguel's OK first for live Claude/Codex
   runs), 10 sends each of 3 photos plus a long caption; count messages stored
   once with all photos. Keep the numbers for the PR.
2. The change in `at-harness` + adapters + host, fixtures and corpus assertions for
   all three harnesses (parity rule), retention change. Rerun step 1 and check
   each agent looks at the photos (a tool call reading the path appears in its
   log).

## Acceptance

- Step 1's probe: every message stored once with every photo, on all three
  harnesses, after the change.
- Each agent reads the image (tool call in its log) without being told in the caption.
