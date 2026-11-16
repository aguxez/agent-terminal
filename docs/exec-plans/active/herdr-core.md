# Prepare the host for herdr-core

Last verified: 2026-11-15

Status: drafting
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
     captured transcript in `docs/HARNESSES.md`.
2. **A runtime boundary in the host.** The next time `crates/host/src/herdr.rs`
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

Step 1 above. Done when a capture in `docs/HARNESSES.md` shows each state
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
   - Episode: the `seq` of the event that turned the terminal blocked. This is
     one counter for the whole core, as decision 33 needs. Confirm in the
     spike that `seq` never repeats across a core restart; if it can, prefix
     it with core's start time.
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
   with Ansible and restart only `agent-terminal-host`. Pairing and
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
   Hermes (decision 9), and update `docs/ARCHITECTURE.md`. Mark the
   superseded decisions in `docs/DECISIONS.md`.

Alternative, not recommended: a composite runtime that shows TUI and core
panes on the phone together during the drain. It avoids using Moshi for old
agents, but it is code written to be deleted, and pane ids from the two
backends would have to be namespaced across the proto.

## Open questions

1. Does core's event `seq` give a per-terminal episode strong enough for
   decision 27's guard, or do we keep our own?
2. Where do workspaces live after the switch: core's `doc`, using the Herdr
   app's own document (shared with Moshi and the desktop app), or Redil's own?
3. Does Miguel move his desktop to the Herdr app, or stay on Moshi Desktop
   over a bare core?

## Progress

- 2026-11-15: drafted from a conversation with Miguel; nothing built.
- 2026-11-15: added the implementation (phases A–D) and migration plans.

## Decision Log

- 2026-11-15: stay on the TUI for now. Hermes reporting OSC 7501 and the
  `Runtime` boundary come first, because both pay off whether or not we
  switch.
