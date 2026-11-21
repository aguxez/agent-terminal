# Channels: agents that work together, on herdr-core and a local Board

Last verified: 2026-11-21

Status: drafting (phase 0 spike next; no app work until it has a verdict)
Owner: orchestrator
Final outcome:

## Objective

- Task: give Redil's agents a way to work together — share a backlog, claim
  work, report back, wait for each other — with Redil as the client over it.
  The agents run on herdr-core (no Herdr TUI), the work and the conversation
  live on a local Vercel Board, and the Redil host is the glue between them.
- Why:
  - Redil is headed towards orchestration: several agents on one piece of
    work, with Miguel stepping in only where he is needed. Today every agent
    is a terminal whose screen the host reads, and nothing lets one agent
    hand work to another.
  - Miguel does not want the Herdr TUI's design, only a runtime under
    Redil's own client. herdr-core is that runtime: it has no workspaces,
    tabs or layout of its own, so nothing about it has to be undone.
  - Decisions 14, 18, 47 and 49 each end with "what would change it: a
    machine-readable channel". A board where agents post, claim and complete
    work is that channel, and it exists already.
- Non-goals: replacing the Herdr TUI for Miguel's own desktop (session `pi`
  and `herdr.service` stay as they are); forking herdr-core; Vercel's cloud
  board, OIDC, grants or Slack/GitHub sync; a public Hermes 7501 PR (declined
  15 Nov 2026); any app change before Open Design.

## What this supersedes

The first draft (#108) had Redil build its own channel store.

| Draft (2026-11-20) | Now |
| --- | --- |
| Channels are host state: members, an append-only log, a host-wide `seq` (phases 2-3) | Channels, threads, tasks and the log live in a local Board (`vb serve`, SQLite). The host keeps only the map from board profiles to core terminals. |
| `ServerMsg::Channels` and `Pane.channels` in proto (phase 2) | Deferred until the spike says what the phone needs; Open Design first. |
| Options (a) host channels, (b) own runtime, (c) fork core | (a) stands, with Board as the store instead of a host log. (b) and (c) unchanged, as recommended: not now. |
| "No feature adds an eleventh herdr-core RPC" | Any RPC core already publishes may be used (`terminal.wait`, `doc.*`, `terminal.run` with `parent`). Forking is considered only for something core does not have. |
| Open questions 1, 2, 4 (channel outlives agents; several channels per agent; membership as routing) | Settled by Board's model: channels and threads outlive any agent; an agent posts wherever it can read; routing is who claims a task or is mentioned. |
| Open question 3 (where the log lives) | Settled: Board's SQLite under the board's `--dir`. |
| Open question 5 (unread state and paging on the phone) | Unchanged: an Open Design question, after the spike. |

`Workspace` stays the place (cwd, repo, worktree): that decision stands.

## herdr-core vs the Herdr TUI (measured 2026-11-21)

Sources: `schema/hc.openrpc.json` at herdr-core master (0.1.21, generation 1);
the host's calls,
`grep -rn -o -E '"(terminal|events|doc|file|machine|templates|server)\.[a-z_.]+"' crates/host/src/hc.rs`.

| | Herdr TUI | herdr-core |
| --- | --- | --- |
| What it is | Herdr's terminal app plus the server the host talks to | The server alone; draws nothing |
| Workspaces, tabs, panes, worktrees | Built in | None. Terminals carry free-form labels; `doc.get`/`doc.set` keeps an opaque, versioned JSON document (at most 1 MiB) for a client's own model |
| Agent status | Herdr's screen rules | Only what the program reports (OSC 7501). Claude, Codex and Antigravity report; Hermes does not |
| Send guard | Ours (decision 27) | Built in: `terminal.send` refuses a blocked program |
| Orchestration | None | `terminal.run` with `parent`, `caller`, templates (`templates.list`) and `wait`; `terminal.wait` on a send's turn or on children (`all`/`any`), ended early by a message to the caller; `machine.*` for other hosts |

The Redil phone never showed the TUI's design: the host reads herdr's socket,
and the raw view mirrors the agent's own screen. What the host loses without
the TUI is features, not design: worktrees (`runtime.rs:256` refuses them on
core), several sessions (`sessions.rs`, TUI only), workspace names
(`runtime.rs:242` ignores the label on core), readiness on start, and screen
status for agents that report none.

The host uses ten core RPCs (`terminal.{run,attach,send,keys,read,list,get,label,kill}`,
`events.subscribe`) and none of core's orchestration ones.

## Vercel Board (read and tried 2026-11-21)

Sources: vercel.com/blog/introducing-vercel-board, vercel.com/docs/board,
github.com/vercel/board, `@vercel/board` 0.54.0 on npm (Apache-2.0; bins `vb`
and `board`; depends on zod, jose, @vercel/oidc).

- A board has channels (paths like `work/fix`), channels have threads, and a
  thread is a root message and its replies. Messages carry labels; a message
  can be structured, validated against a registered schema.
- Tasks are threads with a state the board keeps: `waiting`, `ready`,
  `claimed`, `blocked` (held for a person), `completed`, `failed`,
  `canceled`. A claim is a lease; `--needs` makes a task wait for others; a
  JSON file creates a plan of tasks at once; `tasks run` claims, runs a
  command, renews while it runs and settles by exit code.
- Agents write under a profile name (`--as codex-1` or `BOARD_PROFILE`).
  Locally that name is only a label: every profile is the same OS user.
- `vb wait` blocks on a thread, a label or a mention; `vb schedule` posts a
  follow-up later; `vb tail` streams events.
- Local mode: `vb serve` runs `local()` — SQLite under `.board/` (or
  `--dir`), attachments beside it, a scheduler in the process — at
  `127.0.0.1:4100/api/board` with a web inspector. `--tailscale <host>`
  shares it behind `tailscale serve`. A restart drops pending scheduled
  messages.
- The package ships a conformance kit and documents a backend of your own,
  so the protocol is not tied to Vercel's API.

Tried on devbox (scratch dir, `vb serve --port 4197 --no-inspect`, removed
after):

- `tasks create work "fix the parser" --label step=fix` → `2`; a review task
  with `--needs 2` → `4`.
- `BOARD_PROFILE=codex-1 tasks claim --ready work/ --label step=fix --from local:user:aguxez`
  → `#2 yours for 15m`. The docs say a lease lasts up to 5 minutes; the
  local board gave 15. Measure again in the spike.
- `BOARD_PROFILE=codex-2 tasks claim 2` → `Can't claim task #2. Someone holds it.`
- `tasks complete 2 "done in abc123"` → `#2 completed`, and `#4 ready`.
- Not verified: `vb wait --mentions` waking on a mention (the probe was cut
  short).

## The shape

| Layer | Owns |
| --- | --- |
| herdr-core | Terminals, 7501 status, typing into a program safely (`terminal.send`), waiting on it (`terminal.wait`) |
| Board (local) | Work and conversation: channels, threads, tasks, claims, dependencies, the log |
| Redil host | The glue: board profile ↔ core terminal, waking an idle agent when work or a mention arrives, renewing a claim while core says the agent works, starting a worker for a ready task nobody holds, the phone's feed |
| Redil app | Its own UI over both, designed in Open Design after the spike |

Gaps this shape has to close:

1. **No doorbell.** An agent idle at its prompt never runs `vb wait` by
   itself. Something has to type into its terminal when work arrives; on
   Vercel their watchers do it, here the host does it with `terminal.send`.
2. **Leases end.** A long model turn outlives a lease unless something
   renews it. The host can renew while core reports the agent `working`.
3. **Hermes reports no status in core**, so core's `terminal.wait` treats it
   as working until it exits. For coordination, "done" becomes the agent
   completing its task on the board; the host's derived status still drives
   the doorbell.
4. **Board is experimental** (0.54.0, about 2,000 commits since 1 Oct 2026):
   pin a version and reach it through one thin client.

## Phases

### Phase 0: spike with no Redil code

On a scratch core (`HC_SESSION=at-board`) and a scratch board, never session
`pi`. The core recipe is in the `agent-terminal-dev` skill,
`references/herdr-runtime-landscape.md`.

1. A scratch git repo with a small, splittable task, and an `AGENTS.md`
   telling agents how to use the board (their profile, the channel, the
   commands).
2. `vb serve --dir <scratch>/.board --port <free> --no-open` on 127.0.0.1;
   the inspector behind `devbox-expose` on a free slot so Miguel can watch.
3. A lead agent (Codex) writes the plan as tasks with `--needs`. Two workers
   (Codex, and Claude, which is logged in on devbox again) claim, work, reply
   and complete.
4. The doorbell by hand: when a task becomes ready or a worker is mentioned,
   `hc send` a one-line nudge into its terminal. Record each stall that
   needed one.
5. One Hermes worker, to see whether completing on the board is enough
   without core status.
6. Write down: lease lengths and renewals, stalls, double claims, what each
   harness did with the board instructions, the log as Miguel would read it.

Done when the findings are in Progress and Miguel has said whether to build
phase 1.

### Phase 1: the host's own types (pure move)

Unchanged from the first draft: `trait Runtime` with host-owned data
(`RuntimeFleet`, `RuntimePane`, `RuntimeAgent`, `Episode(u64)`) in place of
herdr's `Snapshot`/`PaneInfo`/`AgentInfo`; `TuiRuntime`, `CoreRuntime` and
`FakeRuntime` implement it. Done when `grep -rn "herdr::" crates/host/src`
lists only the TUI runtime, its tests and `main.rs`. Phase 2 reads these
types, not herdr's.

### Phase 2: the glue in the host

1. A board client (HTTP, `BOARD_URL`) behind one module, naming the Board
   version it was written against.
2. Binding: a terminal the host starts for a board gets a `board` label with
   its profile, and `BOARD_PROFILE`/`BOARD_URL` in its environment.
3. Doorbell: tail the board; when a task for a bound profile becomes ready,
   or the profile is mentioned, and its terminal is neither working nor
   blocked, `terminal.send` one line naming the thread.
4. Leases: renew a bound profile's claims while its terminal is `working`.
5. Workers on demand (the spike decides): a ready task with a label nobody
   serves starts a worker with `terminal.run`, `parent` set to the lead.

### Phase 3: the phone

Open Design first: what a board looks like in Redil (channels, tasks and who
holds them, a thread, holds that need Miguel). Proto and app work follow the
approved design.

## Open questions

1. One board per devbox, or one per repo or piece of work? (Recommended: one
   per devbox, channels per repo.)
2. Does the host start workers itself (phase 2 step 5), or only a lead agent?
   The spike decides.
3. What does the phone show? Open Design, after the spike.

## Acceptance

- Phase 0: a lead and at least two workers on different harnesses complete a
  plan of dependent tasks on a local board, with the stalls and nudges
  written down.
- Phase 1: no herdr type in host code outside the TUI runtime.
- Phase 2: with no nudge by hand, an idle worker with a ready task for it
  gets the task within one doorbell, and a long turn keeps its claim.

## Progress

- 2026-11-20: first draft (channels as host state over a pty-only runtime).
- 2026-11-20: the first draft's phase 0 (a core host on Miguel's phone) ran
  as the tryout recorded in `herdr-core.md`.
- 2026-11-21: rewritten around herdr-core plus a local Vercel Board, after
  reading Board and trying it locally (results above). `hc` 0.1.21 is at
  `~/.local/bin/hc`, installed by hand, not yet pinned in pi-remote-infra.

## Decision Log

- 2026-11-20: channels are a new axis, not a redefinition of `Workspace`.
- 2026-11-20: herdr-core stays a multiplexer; agent coordination lives above
  it.
- 2026-11-20: phase 1 (the host's own types) comes before the glue.
- 2026-11-21: Board, run locally, is the store for work and conversation;
  Redil does not build its own message log.
- 2026-11-21: the goal is not to replace the Herdr TUI for Miguel; it is a
  runtime for Redil without the TUI's design, which herdr-core already is.
- 2026-11-21: any RPC herdr-core already publishes may be used; forking is
  considered only for something core lacks.
