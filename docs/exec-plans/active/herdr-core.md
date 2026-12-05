# Prepare the host for herdr-core

Last verified: 2026-11-15

Status: implementing (new work starts in core from the phone; session `pi` and the 7461 host stay until the desktop question is answered)
Owner: unassigned
Final outcome:

## Objective

- Task: get ready to move Redil's host from the Herdr TUI server (herdr 0.9.5,
  session `pi`) to herdr-core (`hc`). Take the steps that pay off in either
  world now, and leave the switch itself for when the conditions below hold.
- Why: Herdr, Inc. now builds its desktop app on herdr-core and moves its
  effort there. The TUI has had no release since v0.9.5 (2026-10-14), after
  shipping every few days before. herdr.dev now presents the app first and
  keeps the TUI at herdr.dev/tui. Core's raw stream and declared status would
  remove the screen-reading workarounds behind decisions 9, 25 and 26.
- Non-goals: switching now; changing Miguel's own desktop setup (Moshi Desktop
  on the laptop, Moshi on the phone); touching session `pi` or
  `herdr.service`.

## What herdr-core is (read 2026-11-15)

Sources: `herdrdev/herdr-core` README and `schema/README.md`,
`schema/hc.openrpc.json` (v0.1.21, "preview", protocol generation 1),
getmoshi.app/docs/herdr, getmoshi.app/articles/herdr-core-vs-tui.

- Headless runtime. It draws nothing and has no workspaces, tabs, panes or
  worktrees; those belong to the Herdr desktop app, which keeps them in core
  with `doc.set`.
- JSON-RPC on a Unix socket. `hc connect` carries the same protocol over
  stdio, so `ssh box hc connect` reaches a remote core. The API only grows: a
  test fails on any change that would break clients of the released schema.
- Methods: `terminal.{run,get,list,read,send,keys,interrupt,kill,wait,label,
  keep,attach,put,rm}`, `events.subscribe` (snapshot, then ordered `created`,
  `status`, `turn`, `title`, `finished`… with `seq`, plus `missed`), `doc.*`,
  `file.*`, `machine.*`, `templates.list`, `server.*`.
- Status is whatever the program reports through OSC 7501 (Program Status
  Protocol). Core never infers it from the screen and does not recognise agent
  brands. A program that sends no 7501 has no status.
- `terminal.send` refuses a blocked program and waits for quiet before it
  pastes. This is decision 27's guard, built into core.
- `terminal.attach` gives a raw byte stream on a framed connection.

## Gap against what the host uses today

| Host today (TUI socket) | herdr-core |
| --- | --- |
| `pane.agent_detected`, `agent.get` status from screen rules | OSC 7501 only; no status for Hermes |
| `state_change_seq` episode (decision 27, Next order) | event `seq` and `status`/`turn` events; episode equivalent to confirm |
| `agent_session` → Claude log (decision 18) | none; the host knows what it launched, or reads `app=`/`id=` from 7501 |
| `agent.start` waits for readiness | `terminal.run` returns once the program runs; a template sends its first message when the agent is ready |
| `workspace.*`, `worktree.create`, tabs (19, 22, 31) | none; grouping is the client's, stored with `doc.set` |
| `pane.read` `recent` + mirror repaint (25) | `terminal.attach` raw stream; terminal modes come with the bytes |
| restore and resume after a reboot | fresh shell (`--keep`), no resume |

Facts about the tools on devbox (2026-11-15):

- Claude Code 2.1.325 sends 7501 (since 2.1.295), but only when the terminal
  answers the `OSC 7501 ; ?` probe within about 2 s.
- Codex 0.166.0 sends it (since 0.163.0).
- Hermes v0.22.5 does not: `grep -rn 7501 ~/.hermes/hermes-agent` finds only
  issue numbers.
- moshi-hook 0.4.50 is pinned in pi-remote-infra. Moshi lists core terminals
  through moshi-hook from 0.4.45 on, but core terminals do not scroll over
  mosh.

## Steps

1. **Hermes speaks OSC 7501.** This pays off in every world: the TUI, core,
   Moshi and any 7501 terminal.
   - Report `idle`, `working`, `blocked` (`kind=question|permission|auth`, with
     `msg`), `done` and `error` from the TUI and from the classic CLI, and
     answer the probe the same way Claude does.
   - Prefer an upstream change in Hermes, or a plugin if Hermes's hooks can see
     turn start, end and pending prompts.
   - Fallback: a wrapper that turns `at-hermes` screen reads into 7501. It is
     a stopgap and should be dropped once Hermes emits 7501 itself.
   - Done when a scratch `hc` core reports each state for a Hermes run, with a
     captured transcript in `docs/architecture/HARNESSES.md`.
2. **A runtime boundary in the host.** The next time `crates/host/src/runtime/tui/herdr.rs`
   or its callers (`serve.rs`, `fleet.rs`, `mirror.rs`) change for a feature,
   put the calls the host makes behind a `Runtime` trait shaped by what the
   host needs (fleet snapshot, events, send/answer with episode guard, start,
   read/attach, close), not by herdr's method names. `fake_herdr.rs` becomes
   the test implementation. Keep it a pure move: same behaviour, same tests.
3. **Spike on a scratch core** (no `pi`, no services, `--device-name-prefix
   at-dev-`). Install `hc` at user level, pinned as pi-remote-infra pins tools.
   Then:
   - Run Claude, Codex and (after step 1) Hermes, and record which statuses
     arrive.
   - Feed a `terminal.attach` stream to the phone through osewa, and check
     that history and alternate-screen scrolling work without the mirror's
     repaint.
   - Check how Moshi shows a core that has no Herdr desktop app on top: the
     open question is whether spaces exist without the app.
   - Write the findings and the go/no-go into this plan.
4. **Switch** only when the switch conditions below hold. The switch is a
   `Runtime` implementation for core plus decisions for what replaces
   workspaces, tabs and worktrees on the phone.

## Switch conditions

Switch when both of these hold:

- Hermes reports its status inside core (step 1 done and verified).
- Moshi shows core history over mosh, or Miguel moves to SSH for it.

Switch earlier if the TUI stops being maintained in practice: no release and
no fix for a bug that affects us for about two months.

## Implementation plan

Each phase lands as its own PR with `cargo clippy --all-targets -- -D
warnings` and `cargo test` green, and leaves the host shippable on the TUI.

### Phase A: the `Runtime` boundary (pure move)

Today `herdr.rs` holds the socket client and herdr's JSON shapes (`Snapshot`,
`PaneInfo`, `AgentInfo`, `WorkspaceInfo`), and `fleet.rs`, `serve.rs` and
`mirror.rs` read those shapes directly.

1. Name the host's own data: `RuntimeFleet` (workspaces, panes, agent,
   status, `episode`), `RuntimeEvent` (changed, resolved,
   closed, missed) and `Episode(u64)`. `fleet.rs` turns these into proto, so
   proto never sees a backend type.
2. Define `trait Runtime` from what the host does, not from herdr's method
   names: `fleet()`, `events()`, `pane(id)`, `read_screen(id)`,
   `read_history(id)`, `type_text(id, guard)`, `press_keys(id, guard)`,
   `start(kind, place)`, `close_pane(id)`, and the workspace ops
   (`create_workspace`, `create_worktree`, `close_workspace`) behind a
   `Workspaces` capability, because core has none of them.
3. `TuiRuntime` wraps today's `herdr::Client` and is the only code that reads
   herdr's JSON. `fake_herdr.rs` becomes `FakeRuntime`.
4. Done when every existing test passes unchanged in meaning and `grep -rn
   "herdr::" crates/host/src` lists only `tui_runtime.rs` and `main.rs`.

### Phase B: Hermes reports OSC 7501

Step 1 above. Done when a capture in `docs/architecture/HARNESSES.md` shows each state
from a real Hermes run inside a scratch `hc` core, and the TUI host still
reads Hermes as before.

### Phase C: `CoreRuntime` behind a flag

1. `serve --runtime tui|core` (default `tui`), `--hc-socket <path>`; same for
   `mirror`. The flag lives in the systemd unit, so flipping it is a one-line
   Ansible change.
2. Mapping:
   - Terminal → pane. Agent kind comes from the launch (`terminal.run` argv)
     or from 7501 `app=`.
   - Status → proto `AgentStatus` from 7501 `state`; `kind` gives the
     question kind.
   - Episode: the terminal's `status_ms` (see Spike results: `seq` restarts
     with the core).
   - The answer guard (decision 27): re-read `terminal.get` and compare the
     episode before sending, the same as today. `terminal.send`'s own
     blocked refusal is a second check, not a replacement.
   - Raw view: `mirror` attaches with `terminal.attach` and writes the bytes
     to its PTY, replacing the repaint and `recent` alignment. Keep the
     repaint path for `tui`.
   - Adapters keep reading the screen (`terminal.read`) for question text,
     the working bar and subagents. 7501 replaces only the status rule.
   - Workspaces and worktrees: the answer to open question 2. Until then
     `CoreRuntime` reports one workspace per cwd and refuses workspace ops
     with a reason, which the phone already shows (`Refused`).
3. A contract test suite runs against `FakeRuntime` in CI and against a
   scratch core (`cargo test -- --ignored`) on devbox, with the same cases for
   both: fleet, blocked → answer → resolved, stale episode refused, send to a
   shell refused, close.
4. No proto change is planned. If the phone needs to know which runtime it is
   on (e.g. to hide New worktree), add it to `Hello` through the orchestrator.

### Phase D: end-to-end on a scratch stack

A host on a scratch core with `--device-name-prefix at-dev-` and its own
ports, an emulator AVD `at-herdr-core`, and Claude, Codex and Hermes agents.
Run the decision 27 cases, Next order, Stop, raw scroll, reattach after an app
restart, and a core restart with `--keep`. Record the results here.

## Migration plan

Panes do not move between the TUI server and core: an agent started in one
never appears in the other. So the migration moves where new work starts and
lets old work finish. Nothing in it kills a running agent.

1. **Preconditions.**
   - The switch conditions hold.
   - Phases A–D are merged and verified.
   - Miguel has picked his desktop (open question 3).
   - `hc` is pinned and deployed by pi-remote-infra as a user-level unit, next
     to `herdr.service`.
2. **Start new work in core.** From cutover day Miguel starts agents in core
   (Herdr app or Moshi). Agents already in session `pi` keep running there and
   stay reachable from Moshi, which reads both.
3. **Cutover of Redil's host.** Change the unit to `--runtime core`, deploy
   with Ansible and restart only `redil.service`. Pairing and
   `~/.config/osewa/devices` do not depend on the runtime: no re-pairing, and
   no edit to the devices file.
4. **Read-back check right after the cutover.**
   - The phone's fleet lists core terminals.
   - A send, an answer and a Stop land on a scratch agent in core.
   - The raw view scrolls.
   - The host log has no runtime errors.

   Report the evidence, not "it should work".
5. **Rollback.** Flip the unit back to `--runtime tui` and restart the host.
   Core agents keep running and stay in Moshi. Old osewa sessions tagged
   `pane:<id>` from the other runtime are left for the phone to treat as gone
   panes; check that path during phase D.
6. **Drain the TUI.** Miguel ends his session `pi` agents when their work is
   done. Stopping `herdr.service` is his call, made as a pi-remote-infra
   change, never an ad-hoc `systemctl`.
7. **Delete the old path.** After one stable release on core, remove
   `TuiRuntime`, the repaint mirror and the screen-status workarounds for
   Hermes (decision 9), and update `docs/architecture/ARCHITECTURE.md`. Mark the
   superseded decisions in `docs/architecture/DECISIONS.md`.

Alternative, not recommended: a composite runtime that shows TUI and core
panes on the phone together during the drain. It avoids using Moshi for old
agents, but it is code written to be deleted, and pane ids from the two
backends would have to be namespaced across the proto.

## Spike results (2026-11-15, hc 0.1.21, scratch core `HC_SESSION=at-spike`)

Release tarball `herdr-core-linux-x86_64.tar.gz`, sha256 `78424755…41c1`
checked against `releases.herdr.dev/core/latest.json`. The source build needs
the ghostty submodule; the install script restarts a core, so neither was used.

- **7501 wire format:** `ESC ] 7501 ; state=blocked:kind=question:msg=<base64> ESC \`.
  Fields are separated by `:`, and `title` and `msg` are base64. A record with
  `;` separators or a plain-text `msg` is silently dropped, and `terminal.send`
  then types into the unreported question.
- **Guard:** `terminal.send` to a blocked terminal answers `-32000 "t2 is
  blocked (question)"` with `data.kind = "blocked"`. With 7501 reported it is
  the decision 27 guard for free.
- **Episode:** each terminal's `turn` goes up whenever the status leaves
  `working` (blocked q1 → 1, working, blocked q2 → 2). The event `seq` is
  global but **restarts at 1 when the core restarts**, while `turn` and
  `status_ms` survive it. So the proto `episode` for core is `status_ms`
  (milliseconds when the status word last changed): it orders Next across
  terminals like `state_change_seq`, and it survives restarts.
- **Keys:** `terminal.keys` took 60 ms, both on a quiet terminal and under a
  spinner. Raw bytes (an adapter's `KeyAction::Text` with control bytes, the
  mirror's relay) have no plain-mode method: they go as DATA on an attach
  channel, which needs framed mode
  (`[channel u32 LE][kind u8][len u32 LE][payload]`).
- **Reading:** `terminal.read` gives text only (no ANSI). With `lines` above
  the screen on a full-screen app it may "stitch" by scrolling the app, the
  same trap as herdr's text reads, so the host reads the screen only.
- **Hermes:** the TUI runs its agent in one shared gateway process with no
  terminal (`ps`: python + node `ui-tui` per pane, the agent in a tty-less
  gateway). A Hermes plugin's hooks fire in that gateway, so a plugin cannot
  write 7501 into the right pane. Core has no RPC to report status: 7501 only
  travels in the terminal's output. So:
  - Hermes reporting 7501 itself means changing `ui-tui` upstream
    (NousResearch/hermes-agent). That is a public PR, and it needs Miguel's go.
  - Redil does not need to wait for it: on core, the host derives a Hermes
    pane's status from its screen, which the adapter already reads (asks, the
    working bar). Moshi would still see no Hermes status until upstream ships.

## Open questions

1. Where do workspaces live after the switch: core's `doc`, using the Herdr
   app's own document (shared with Moshi and the desktop app), or Redil's own?
2. What does Miguel use on the desktop to reach core? Moshi Desktop does not
   show core sessions, and he means to leave Moshi anyway, so the question is
   now which alternative: the Herdr desktop app over `ssh devbox hc connect`
   (not tried yet), a bare `hc attach` in an SSH terminal (no workspaces), or
   something of our own. This gates the cutover of the 7461 host and the end
   of session `pi`.

## Progress

- 2026-11-15: drafted from a conversation with Miguel; nothing built.
- 2026-11-15: added the implementation (phases A–D) and migration plans.
- 2026-11-15: spike on a scratch core (results above); phase A started.
- 2026-11-15: phase A done (`Runtime` in `crates/host/src/runtime/mod.rs`, TUI
  behaviour unchanged, 347 workspace tests green). Phase C built:
  `serve --runtime core`, `hc.rs`, derived Hermes status, mirror through
  attach. Checked live against a scratch core (`HC_SESSION=at-spike`, test
  host on 27471/27472, `at-dev-` prefix, `/bin/false` osewa):
  - create_workspace, then start Hermes: `started` in 1.7 s;
  - a send: working at +3.3 s (core's quiet wait), idle at +4.8 s, and zen
    turns read from the right Hermes session through `HC_TERMINAL_*`;
  - a clarify: asked with episode = `status_ms`, pick 1 answered `kiwi`;
  - guards: a send while blocked gets `send_failed`, a stale episode gets
    `refused`, the right one `resolved`, and nothing extra was typed;
  - mirror in a pty: first paint 6 KB, typing reaches the program, and the
    terminal follows the pty from 100x30 to 120x40.
  Not done yet: phase D on a phone or emulator, Claude and Codex on core (live
  runs need Miguel's OK), and Hermes emitting 7501 upstream (needs Miguel's go
  for a public PR).
- 2026-11-15: Miguel: no upstream Hermes PR; Hermes keeps its derived status.
- 2026-11-15: phase D on a scratch core (`HC_SESSION=at-d`, test host
  27481/27482, AVD `at-herdr-core`, enrollment `at-dev-Android phone · 3a7607`):
  - Codex: update prompt (Skip) and folder trust answered through the gateway,
    then its own 7501; a turn with a network approval answered `Yes, proceed`
    went working → blocked → done, zen showed the turns.
  - Claude: start, a Send refused while its trust prompt was up (27), trust
    answered, then its own 7501 (`claude-code`). No turn: Claude Code is not
    logged in on devbox.
  - App: pairing, Home (finished/resting tiles, Next), zen chat, a send from
    the composer, the raw view through osewa running `mirror --runtime core`,
    and typing plus Enter in the raw view.
  - Found and fixed: derived statuses went stale (no core event for screen
    changes), the raw view opened at core's headless 200x120, and Enter in the
    raw view stayed in Codex's draft.
  Phase D is done except a logged-in Claude turn. What is left is the
  migration itself, which waits for Miguel.
- 2026-11-20: the tryout on Miguel's phone (scratch core `at-phone`, test host
  on 27491/27492, real osewa, `at-dev-` enrollment) found the raw view broken
  on core: no zoom resize and no swipe. Not a stale binary — the installed
  host was built from `origin/main` — but two gaps that never had a core path.
  `phone_sizing` was true only for the TUI (it is what appends `--phone-size`
  and wraps the session in `PhoneSizedSession`), and `run_core` relayed stdin
  straight to the program, so the phone's JSON would have been typed into it
  once sizing was on; it also never enabled SGR mouse, which is the only way a
  swipe reaches a program that does not ask for the mouse itself. Fixed on
  branch `core-raw`: `phone_sizing` for core too, `CoreSizing` reads the same
  commands the TUI mirror does and answers a resize with a RESIZE frame, and
  an agent takes the wheel as it does on the TUI. Verified with a pty probe
  against the scratch core: grid 200x120 → 100x40 while attached, `echo`
  reaching the program, no phone JSON in its input, SGR mouse on for a
  labelled agent and off for a shell.
- 2026-11-21: two Codex in one core workspace showed the same conversation —
  the second pane's chat was the first one's. Codex spins a braille mark in
  front of its terminal title (`⠹ <thread> | <folder>`), so the title never
  matched the thread's own name in `state_5.sqlite`; `thread_for` then fell
  back to the newest thread in the pane's folder, which was the other pane's
  log. `strip_status_glyph` moved to `at-harness::text` (it also strips any
  braille spinner, for the display title too) and the folder fallback is gone:
  a title that names no thread is an empty chat, which is what decision 18
  asks for. Verified live on the scratch core, two Codex panes in one
  workspace, each zen chat holding its own thread. Claude on core had the same
  shape of gap — it resolved its log by herdr's `agent_session`, which core
  did not carry — and that is addressed in
  `docs/exec-plans/active/pane-identity.md`: no adapter stands in the folder's
  newest log any more, core's 7501 `id` is carried into the pane, and what is
  left is verifying that id per harness once Miguel's Claude Code login is back.
- 2026-11-20 (later): Miguel's second check found a Hermes turn on core ending
  as resting, never finished. The derived status was stateless — question,
  working bar, else idle — so a turn that ended had no `done`, which is the
  check and the Next entry the TUI gets from herdr. The derivation now
  remembers it was working and reports `done` when the screen stops without a
  question, holding it until the agent works again. Every harness that reports
  7501 (Claude, Codex, Antigravity) was already unaffected.

## Decision Log

- 2026-11-15: keep herdr's method names in `Runtime` where core can express
  them (a tab is a shell terminal, start types the launcher into it) and
  reshape only where it cannot. A smaller diff, the same seam.
- 2026-11-15: stay on the TUI for now. Hermes reporting OSC 7501 and the
  `Runtime` boundary come first, because both pay off whether or not we
  switch.
- 2026-11-20: the raw view on core is expected to behave like the TUI's —
  zoom resizes the program, a swipe reaches an agent — so a difference is a
  bug in the core path, not a property of the runtime.
- 2026-11-22: Miguel starts new work in core from the phone (the core phone
  host on 27491, where channels and the board live) and keeps session `pi`
  and the 7461 host running until he is confident in the switch or has a
  desktop alternative (open question 2): Moshi Desktop can't reach core, and
  giving up the desktop now would limit him too much. Nothing in `pi` is
  stopped or moved.
