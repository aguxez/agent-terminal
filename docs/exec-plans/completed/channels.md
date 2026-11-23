# Channels: agents that work together, on herdr-core and a local Board

Last verified: 2026-11-23

Status: shipped — phases 0-5 and the channel decisions BI-BL merged (#121-#126, #129, #131, #134-#138) and deployed on the core host (`redil-core`, `redil-board`, f528ccc); what is left is tracked as board tasks (Follow-ups)
Owner: orchestrator
Final outcome: Redil's agents work together on a local Vercel Board over herdr-core. Each workspace has a channel; a lead plans tasks, the host starts up to three workers in their own worktrees, rings idle agents, renews claims, hands a worker's work to its lead and ends the worker once the lead's checkout has it, and starts the lead fresh for each new goal. The phone reads and writes the channel as zen (BG-BL). Follow-ups below, each a task in board channel `agent-terminal`.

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
6. A worktree per worker, made by the host when it starts the terminal:
   the spike showed a shared tree works only while the plan is a chain, and
   Codex's sandbox cannot commit in it.
7. A Hermes worker gets its folder and board profile in its first prompt,
   since its tools do not see the terminal's environment.

### Phase 3: the phone

Design accepted as Open Design decision BG (`specs/flow.md` step 18,
`app/channel.html`, `app/sheet.html?demo=channel`):

- every workspace has a channel; holding the workspace opens its menu, and
  Channel is the first row (a tap still opens the drawer);
- the log reads as one story: your ink blocks, each agent's run under its
  32px tile in a left gutter, task lines inline with one right-aligned state
  column, quiet lines for what the host did;
- a board hold is a question block under its task with Reply and Resume; it
  counts in Next, notifies, and Next opens the channel;
- `@` lists the members; a task line opens its thread;
- workers a lead starts take AE's light in the member strip (plus a 1px ink
  edge), the Home row and the drawer;
- one "needs you" list (moved here from phase 2, step 8, on 2026-11-22): board
  holds and core `blocked` terminals in the input Next already reads. It waits
  for phase 3 because it has to reach the phone, which is a proto change.

Proto and app work follow this design; the copy in its frames is invented,
only the shape comes from the spike.

### Phase 4: a worker's work reaches the lead, and the worker ends

From open question 4's recommendation, taken up on 2026-11-22.

1. **The lead hears about a completed task.** When a task held by a worker
   (a bound terminal with a `parent`) completes, the lead is rung once with
   the worker's profile, the task and its branch, and told to review it and
   bring it into its own branch. A task the lead completes itself rings
   nobody.
2. **The host ends a worker whose work is in.** A worker is closed, and its
   tree and `board/<profile>` branch removed, when all of these hold: it is
   idle and up, it holds no claimed or blocked task, the doorbell owes it no
   ring (rung this idle stretch or a note held for it), its tree is clean,
   its branch moved since it was made (the branch's reflog), and its branch
   adds nothing to the lead's checkout:
   `git merge-tree --write-tree <lead HEAD> board/<profile>` gives the
   lead's own tree. That last test holds after a merge, a cherry-pick or a
   squash-merge the lead's checkout already has, and fails while any of the
   worker's changes is missing, so nothing removed holds work the lead
   lacks. A worker that fails it stays, and so does one that never
   committed: nothing says it is done. The check runs on the 60 s lease
   tick and reads only the board cache and git, so it survives a host
   restart.
3. Neither step adds anything the phone draws: a closed worker leaves the
   member strip like any closed agent. A quiet "ended" line in the log would
   be new copy and goes through Open Design first.

### Phase 5: a fresh lead for each goal (Miguel, 2026-11-22, #68)

A lead lives as long as its channel, and every ring lands in one
conversation, so its context only grows: slower, costlier turns, and a
compacted memory of old goals. Miguel picked option B of #66: every goal
starts in a clean conversation. The board already keeps what a lead needs
(tasks, results, holds and answers, threads), so a fresh lead re-reads it
instead of remembering it. Option C (a brief the lead writes and keeps on
the board) is parked: it needs more crafting and is easy to get wrong.

1. **Each harness says how it starts a new conversation**:
   `Adapter::fresh_command` in at-harness (Hermes `/new`, Claude Code
   `/clear`, Codex `/clear`, Antigravity `/clear`), typed through the
   composer's path like a slash command the phone sends.
2. **When.** A new goal is the person speaking to the lead (a message with
   no `@`, or one that mentions the lead) while the channel is at rest: no
   task in it is waiting, ready, claimed or on hold, and the lead has been
   idle for at least 10 minutes. A worker's done line or an agent's message
   never starts one, so a goal in progress keeps its conversation.
3. **What the fresh lead is told**, as one line ahead of the ring: the
   introduction (profile, `--url`, folder), that this is a fresh
   conversation for a new goal, and the channel's newest top-level messages
   as `#id author: first line`, so a follow-up like "revert that too" still
   resolves.
4. Workers are unchanged: they live within one goal and end once the lead
   has their work (phase 4).
5. Nothing new on the phone; zen already follows a harness's own new
   session. A "start fresh" action on the phone would need Open Design.

### Parked: choosing workers' harnesses and models (Miguel, 2026-11-22)

Parked by Miguel on 2026-11-22 (#63): workers stay as they are until a
need comes up; nothing here is built. Asked in #53 and proposed in #55. Today a worker is the
harness its task's `agent=` label names, else the lead's, on that harness's
default model, and nothing limits what a lead asks for. Miguel wants
spawned workers to prefer harnesses and models he picks, because a lead
choosing Codex for everything gets expensive. Proposed:

- a host config, deployed by the `redil` role: the harnesses a worker may
  be, in preference order (the first is the default when a task names
  none, instead of the lead's kind); a model and extra arguments per
  harness (`hermes -m`, `claude --model`, `codex -m`); the per-workspace cap
  of 3;
- a lead may pick per task within that list with `agent=` and `model=`
  labels; a choice outside it falls back to the first and the host logs
  why; the lead's introduction lists what it may pick;
- per-channel settings from the phone only after an Open Design pass.

When it is taken up, open: his preference order, a model per harness, and
whether a lead may choose the model per task.

## Open questions

1. One board per devbox, or one per repo or piece of work? Answered by what
   shipped: one per devbox (`redil-board`, port 4291), a channel per
   workspace.
2. Does the host start workers itself (phase 2 step 5), or only a lead agent?
   Answered 2026-11-22: the host starts them, at most 3 per workspace, each in
   its own worktree — the spike's chain left every other worker idle, and
   Codex's sandbox cannot commit in one shared tree.
3. What does the phone show? Answered: decision BG (phase 3).
4. Who cleans up after a worker? (Raised by Miguel, 2026-11-22.) Taken up
   as phase 4 on 2026-11-22, when Miguel said to carry on with what was
   planned: the recommendations below, with the removal test changed from
   `--is-ancestor` to `merge-tree`, because the repo squash-merges and a
   lead may cherry-pick, so a worker's commits are never ancestors of
   main. The host never removes a worker's worktree or `board/<profile>`
   branch, because they hold its commits, so every worker leaves both behind.
   Something has to end them: the worker itself once its task completes and
   its branch is merged, or the host when the PR carrying the branch merges.
   Not decided. The first device test made it concrete: both tasks
   completed, and the lead then had to tell Miguel the files were "not on
   main yet, only on branch board/codex-2". Two halves:
   - **How a worker's commits reach the lead's branch.** (a) The lead
     integrates: a completed task is the lead's cue to review the worker's
     commit and merge or cherry-pick it into its own branch, as any
     reviewer would; the host does nothing new. (b) The host merges on
     completion: fast, but a conflict then has no one to resolve it and the
     host starts writing to the lead's tree. (c) Each worker opens its own
     PR: ties the host to a forge and gives Miguel N PRs per goal.
     Recommended: (a), with one new ring: when a worker completes a task,
     the lead is told which branch holds it, so the lead owns one branch
     and one PR.
   - **Who removes the tree and branch.** Recommended: the host, only when
     the worker's terminal has ended, its tree is clean and
     `git merge-base --is-ancestor board/<profile> <lead HEAD>` holds, so
     nothing it removes holds a commit the lead lacks; a squash-merged or
     unmerged worker stays, and its tree is listed for the person.

## Acceptance

- Phase 0: a lead and at least two workers on different harnesses complete a
  plan of dependent tasks on a local board, with the stalls and nudges
  written down.
- Phase 1: no herdr type in host code outside the TUI runtime.
- Phase 2: with no nudge by hand, an idle worker with a ready task for it
  gets the task within one doorbell, and a long turn keeps its claim.
- Phase 3: from a phone stand-in on the gateway alone, a lead plans
  parallel tasks, the host starts its workers in the lead's workspace, a
  worker's hold reaches the person and its answer goes back to that worker,
  the answered hold survives a host restart, a message naming nobody reaches
  the lead, and an agent that was never bound joins on its first mention.

## Progress

- 2026-11-20: first draft (channels as host state over a pty-only runtime).
- 2026-11-20: the first draft's phase 0 (a core host on Miguel's phone) ran
  as the tryout recorded in `herdr-core.md`.
- 2026-11-21: rewritten around herdr-core plus a local Vercel Board, after
  reading Board and trying it locally (results above). `hc` 0.1.21 is at
  `~/.local/bin/hc`, installed by hand, not yet pinned in pi-remote-infra.
- 2026-11-21: phase 0 spike run (scratch core `at-board`, board `vb serve
  --port 4198` with the inspector on `devbox-expose` slot 8457, a scratch
  `textstats` repo with an `AGENTS.md` giving the board rules). Agents:
  `lead` (Codex 0.171.0, profile `codex-lead`), `codex-1`, `claude-1`
  (Claude Code, `acceptEdits` plus a Bash allowlist), `hermes-1`.
  - **It worked end to end in about 9 minutes.** The lead planned four tasks
    from one `--file` plan with `--needs` (tokenize → freq → CLI → review)
    30 s after its prompt. `codex-1` did #6 and #10, `claude-1` did #8 and
    the review #12, the lead posted a summary (#40). Three commits, 9/9
    tests. No double claim. The local lease was 15 min; nothing needed a
    renew (each task took under 3 min).
  - **The lead's plan was a straight chain**, so only one worker could work
    at a time and `hermes-1` lost every claim. Parallelism depends on how the
    lead splits the work; the lead's instructions have to ask for it.
  - **Board holds are the "needs Miguel" moments, and they worked.** Codex's
    `workspace-write` sandbox mounts `.git` read-only, so `codex-1` could not
    commit and used `tasks block` with a clear question, twice (#6, #10). I
    committed, ran `tasks unblock`, and `codex-1` carried on by itself (it
    was waiting on its task). A reply on #6 telling it not to block for this
    did not change what it did on #10: an agent does not reread a finished
    thread.
  - **Harness prompts are the other kind**, and core reports them as
    `blocked`: Claude asked three times for compound Bash commands with
    variables despite the allowlist ("A variable in this command can't be
    checked"). Redil already surfaces this kind on the phone.
  - **Hermes did not get the terminal's environment.** It started in `~`
    instead of the repo and its shell had no `BOARD_PROFILE`: Hermes runs
    tools in its gateway process, not in the terminal (the same reason it
    cannot write 7501). One nudge fixed the folder; it set the profile itself.
    A Hermes worker needs its folder and profile in the prompt, not the env.
  - **No doorbell was needed during the run**, because every worker sat in
    `vb tasks claim --wait 5m`. That costs two things: core shows a waiting
    worker as `working` the whole time, and after five minutes with nothing
    ready the worker gives up and goes idle, which is where the doorbell is
    needed.
  - What phase 2 needs from this: a worktree per worker (one shared tree and
    git index for several agents works only while the plan is a chain, and
    Codex's sandbox cannot commit in it); the doorbell for workers that went
    idle; a profile passed in the prompt for Hermes; and both kinds of hold
    (board `blocked`, core `blocked`) shown to Miguel as one "needs you"
    list.
  - Cleaned up: the four terminals, core `at-board` and its state dir, both
    Codex threads (`codex delete --force`), the Hermes session, the folder's
    trust block in `~/.codex/config.toml`, its `~/.claude.json` entry, its
    Claude project dir and history line. The board and its inspector stay up
    until Miguel has read the log.
- 2026-11-21: design rounds v1 and v2 (scratch copies, sent to Miguel on
  Telegram). He chose holding the workspace as the way in, the gutter author
  mark and inline tasks with a state column; written into Open Design as
  decision BG.
- 2026-11-22: phase 1 on branch `runtime-trait`. `trait Runtime` (boxed
  futures, held as `Arc<dyn Runtime>`) with host-owned `RuntimeFleet`,
  `RuntimePane`, `RuntimeAgent`, `Status`, `Episode`; `TuiRuntime` under
  `runtime/tui/` (herdr client, its mapping, named sessions, the TUI mirror
  half, `FakeHerdr`), `CoreRuntime` under `runtime/core/` (hc, derived
  status, the core mirror half) and a test-only `FakeRuntime`. Outside
  `runtime/tui/`, `grep -rn "herdr::" crates/host/src` finds only the serve
  tests' `FakeHerdr` import: those tests check herdr's wire (methods, enters,
  refusal codes), so they stay TUI tests. Two worktree tests moved to
  `FakeRuntime`. The host test names match main's (177); `cargo test
  `--workspace --no-fail-fast` and clippy `-D warnings` pass (the pairing
  `Text file busy` flake failed once and passed on rerun).
- 2026-11-22: phase 2, steps 1-4 and 7 on branch `board-glue`, off main's
  `8cb2032`.
  - **Step 1**, `board::client`: the one HTTP client for a board, loopback
    only, written against `@vercel/board` 0.54.0 and reading the token from
    `BOARD_TOKEN` or the file `vb serve` writes (matched by URL, never
    printed). `serve --board-url` with anything but `--runtime core` is a
    startup error, and `--board-cli` names the CLI (default `vb`).
  - **Step 2**, binding: a terminal the host starts for a board carries
    `board=<profile>` and `channel=<path>` labels and `BOARD_URL` /
    `BOARD_PROFILE` in its environment, the profile being the name the
    runtime gave the agent (`codex`, then `codex-2`). The glue reads the
    binding back from those labels, so a terminal somebody else started with
    them is bound too.
  - **Step 3**, `board::doorbell`: a task that becomes ready for a bound
    profile, or a mention of it, is typed as one line into its terminal, only
    when that terminal is neither working nor blocked, once per thread per
    idle stretch; an unassigned ready task rings the profile idle longest in
    its channel. A ring the runtime refuses waits for the profile's next
    idle.
  - **Step 4**, `board::leases`: every 60 s the glue lists the claimed tasks
    and, for each claim held by a profile whose terminal is working, runs
    `vb tasks renew <id> --as <profile>` with `BOARD_URL` set, when a third
    of the lease is left — the length learned from the jump a renewal leaves
    behind, five minutes until one has been seen. Idle and blocked terminals
    keep nothing alive; a failed renewal is one stderr line.
  - **Step 7**: a bound Hermes gets one prompt once herdr says it is ready
    (`You are board profile … Work in … The board is at …; pass --as … to
    every vb command.`), because its tools never see its terminal's
    environment or folder. Other harnesses are typed nothing.
  - Measured: `cargo test -p agent-terminal-host` gives 215 lib tests passed
    and 1 ignored, plus the lifecycle test; `cargo clippy --all-targets -D
    warnings` is clean. The board tests made old test races fire in 3 of 5
    runs (0 of 6 on main): fake scripts held open by another thread's fork
    (`Text file busy`), a dropped listener still answering through one, and a
    test swapping `PATH` under `git`. Those three are fixed: 0 failed runs in
    15, and `cargo test --workspace --no-fail-fast` passes 595. The ignored test
    starts a real `vb serve --port <free> --dir <tmp>/.board --no-open
    --no-inspect` under its own `XDG_CONFIG_HOME`, creates a task as
    `codex-1`, claims it as `codex-2` for a minute, renews it through the
    host's path, and checked `until` moved a whole lease later: `AT_TEST_VB=<vb>
    cargo test -p agent-terminal-host -- --ignored board` → `test
    board::leases::tests::a_real_board_moves_its_until_after_a_renewal ... ok`
    in 1.48 s. The unit tests check the exact argv the CLI gets
    (`tasks renew 12 --as codex-2`) and its `BOARD_URL` against a script that
    records both.
  - Not built here: steps 5, 6 and 8 (workers on demand, a worktree per
    worker, the phone's "needs you" list).
- 2026-11-22: phase 2 acceptance, run on a scratch core (`at-accept`), a
  scratch board (`vb serve` 0.54.0 on :4231 with its own config dir) and a
  test host from `board-glue` (`--runtime core --board-url`, `at-dev-`
  prefix, loopback ports), in a scratch `wordcount` repo whose `AGENTS.md`
  told workers not to wait on the board. Workers were started through the
  host's gateway (`start`), so the binding came from the real start path:
  `hc get` showed `board=codex`/`claude`, `channel=wordcount`.
  - **It found two bugs, both fixed on the branch.** A task made with no
    `needs` is ready at once and the board writes only `task.created` for
    it (`task.ready` is for a task whose needs completed), so the most
    common task never rang; the glue now reads every event that can leave a
    task ready. And the host's own lines went out through raw
    `runtime.prompt`, so Hermes, which drops an Enter right after it starts,
    kept its first prompt unsent in the composer; rings and the first prompt
    now go through `Host::send`, the composer's path (adapter, the
    question guard, Enter pressed again).
  - **An idle worker gets its task within one ring.** Task #2 (unassigned,
    both workers idle) rang Claude once from the start-up catch-up; it
    claimed, wrote `--lines` with tests, committed and completed in 22 s.
    Task #7 (made while the host ran) rang Codex within seconds; task #17
    (`--for claude`) rang Claude 6 s after it was made. No line was typed
    by hand.
  - **A long turn keeps its claim.** #17 was claimed with a 90 s lease at
    10:18:00 (until 10:19:30) by a worker told not to renew; the host
    renewed it at 10:18:05 (until 10:33:05, the CLI's 15 minutes) and the
    worker completed at 10:21:15, 105 s after the lease it took would have
    ended. On #7 Codex also renewed by itself, which a worker may do.
  - **Hermes:** the first prompt reached it and it answered as profile
    `hermes` in the repo; a task `--for hermes` rang it. Its `vb` then found
    no token, because Hermes's tools run in its own gateway process, which
    did not carry the scratch config dir the test board's token was in; with
    `vb serve`'s default `~/.config/board`, the one place every process on
    the box reads, that does not arise. Not run to completion here.
  - Seen, not acted on: a ring names `vb tasks claim <id>`, so a task that
    asks for a lease is claimed twice (Codex released and re-claimed with
    `--lease 90s`); Claude Code ran `sleep 60` in the background, so its
    terminal was idle during the work and only the first renewal came from
    a working turn.
  - Cleaned up: the terminals, the test host, the core and its state dir,
    the board, both Codex threads, both Hermes sessions, the folder's trust
    block in `~/.codex/config.toml`, its `~/.claude.json` entry, Claude
    project dir and history lines.
- 2026-11-22: phase 2 steps 5-6 on branch `board-workers`, off main's
  `183c1ed`.
  - **Lead and workers.** In a channel, a bound terminal with no core
    `parent` is a lead (the lowest terminal id when there are several); a
    worker is one whose `parent` is set. `RuntimePane` carries core's
    `parent`, and `create_tab` takes one. A channel with no lead gets no
    workers.
  - **Kind.** A task label `agent=<kind>` names the harness: the doorbell's
    unassigned-ready rule then rings only an idle terminal of that kind, and a
    worker started for it is that kind. Without the label (or with a kind the
    host does not launch) a worker is the lead's kind.
  - **When** (`board::workers`, a pure rule): an unassigned ready task waiting
    in its channel because no terminal of its kind there is idle gets one
    worker, while the channel's workers plus the starts in flight are under
    3. A task held for one profile after a refused ring is that profile's and
    starts nothing; an assigned task never starts one. Each task starts at
    most one worker for as long as the host runs, so a failed start is one
    stderr line, not a retry every tick.
  - **Worktree** (`board::worktree`): git, run by the host (core has none),
    makes `<repo parent>/<repo>-<profile>` on a new branch `board/<profile>`
    from the lead checkout's HEAD; a lead in a linked worktree is refused, and
    a profile whose branch or folder already exists is skipped. Making one is
    serialised, since starts run on tasks of their own. The worker's terminal
    is labelled with the tree (its own workspace in the fleet) and the lead's
    channel, and hangs under the lead. `Host::start` and `Host::start_worker`
    share one start path (`open_agent`), so a Hermes worker gets its first
    prompt too.
  - **A bound terminal takes a line only once its agent is up**
    (`interactive_ready`). The acceptance run found the doorbell typing into
    a worker's terminal while it was still the shell its launcher is typed
    into: one task line ran as a bash command, and a later one's Enter
    answered Claude's first-run trust question with its default, "No, exit".
    A terminal that is not up still counts toward the three.
  - Measured: `cargo test -p agent-terminal-host --lib` 247 passed, 1
    ignored; clippy `--workspace --all-targets -D warnings` clean.
  - **Acceptance** on a scratch core (`at-accept2`), a scratch board (:4232)
    and a test host from this branch: a Codex lead started through the
    gateway, then four tasks labelled `agent=claude` made at once. The host
    started exactly three Claude workers under the lead (`wordcount-claude-3`,
    `-4`, `-5`, skipping the `claude` and `claude-2` trees an earlier,
    failed run had left), the doorbell rang each once it was up, and each
    committed on its own `board/claude-N` branch; the fourth task went to
    `claude-3` when it went idle. All four completed within 90 s of the host
    starting; main kept its one commit. No line was typed by hand.
  - **Trust carries over.** Codex and Claude Code both treat a linked
    worktree as the repo it came from: neither asked to trust a worker's
    tree once the main checkout was trusted (Claude: "trusting it there
    lasts, and covers its whole repository"; `~/.claude.json` held only the
    main checkout's key afterwards). A repo Claude has never been trusted in
    stops each Claude worker at that question, which core reports as
    `blocked`.
  - Not built: removing a worker's tree or branch when it ends (they hold its
    commits), merging worker branches, the phone (phase 3).
  - Cleaned up: the terminals, the test host, the cores `at-accept2` and a
    `default` one a probe had started, their state dirs, the board, both Codex
    threads, the folder's trust block in `~/.codex/config.toml`, its
    `~/.claude.json` entry, four Claude project dirs and their history lines.

- 2026-11-22: phase 3, host side, on branch `channels-host` (off the contract
  on `channels`: `Workspace.channel`, `Pane.member`, `WatchChannel`/`Post`/
  `Resume`, `ServerMsg::Channel` and its answers; every field optional, so an
  older app decodes a newer host).
  - `board::channels` keeps each channel's tasks (read on start, per tick when
    stale, and on every board event for that channel, never per fleet build)
    and gives the fleet its summaries (`on_hold`, `in_play`) and each bound
    pane its `Member` (lead with no `parent`, `worker_of` its parent, `hold`
    the blocked task it holds). A change reaches clients as the usual
    `Changed`/`Fleet`.
  - `board::log` maps the board into `ChannelEntry` (pure, tested on JSON
    captured from a real `vb serve` 0.54.0): authors (the principal with no
    profile is the person), task lines (first line the title, the rest its
    detail, claimed reads `working`, completed `done`), holds (the blocker
    comes from the thread's `task.blocked` event; the real board sends
    `"blocked":{"kind":null}`), and mentions both ways between the board's
    `@[<principal>+<profile>]` and the gateway's `@[<pane id>]`.
  - The gateway streams a watched channel from 0 whenever the board's feed
    changes it, posts as the person (mentions converted, uploads as board
    files, or as path hints when the board keeps none), answers a hold by
    posting in its thread and unblocking it, and resumes with no words. A
    lifted hold rings its holder again when it is idle (`Doorbell::readmit`).
    The client re-reads the board's token once on a 401, so a restarted
    board does not need a restarted host.
  - Workers now open in the lead's workspace (the tree stays their folder),
    because decision BG draws them on the lead's Home row and drawer.
  - Measured: `cargo test -p agent-terminal-host --lib` 280 passed, 1 ignored;
    the ignored real-board test (post as the person, block as a profile, read
    the hold through the host's log, resume through the host) passes.
  - Known gaps: `finished_at`
    is taken from the thread's last reply; the log is the channel's newest 500 messages
    and is resent from 0 on each change.
- 2026-11-22: phase 3 acceptance run on a scratch core (`at-e2e4`), a scratch
  board (:4251) and a test host from `channels` at `2aae8cd`, driven by a
  phone stand-in on the gateway; a Codex lead started through the gateway and
  one Codex started outside the host in the same workspace.
  - **Passed.** One post asked the lead for two parallel tasks; it made #4 and
    #6, the host started `codex-2` and `codex-3` in the lead's workspace, #4
    completed with its commit, and #6's worker held it. The stand-in's fleet
    showed `on_hold` 1 and the hold on that worker's `member`. A reply in #6
    with `resume` went back to that worker, which wrote the answer and
    completed. After a host restart the reopened log still drew #6's question
    as answered. A post naming nobody rang the lead (`a message for you, the
    lead`), which answered in the thread. An `@` of the outside Codex bound it
    as `codex-4` with `lead=0` (the lead stayed the lead), its first ring
    carried the introduction, and it replied `pong` as itself.
  - **Two gaps.** A photo sent with a reply reaches the board as a file
    (`vb read` lists it), but the log the phone gets shows the message with
    no media: board attachments are still not mapped to `Media`. And the
    host's `started` lines are gone after a restart, since the host keeps
    them in memory.
  - Both gaps fixed the same day: each attachment is given the SHA-256 id the
    phone keys its own copy by (from its upload name, else read back from the
    board once and cached), and a worker's terminal carries a `started` label
    with its start time, which a restarted host reads back for the line.
  - Seen, not a bug: Codex asks before each `vb` call that reaches the
    network (its sandbox), so a joined Codex needs two approvals for one
    reply.
  - Cleaned up: the terminals, the test host, phone and board units, the core
    and its state dir, seven Codex threads, the folder's trust block in
    `~/.codex/config.toml`, the scratch dir.
- 2026-11-22: phase 3 merged (#126) and deployed with the host rename (#128):
  `redil-core` (session `at-phone`) and `redil-board` run a50b25c.
- 2026-11-22: Miguel's first device test (`channel-trial`, a Hermes lead,
  two Codex workers) went end to end: plan, two parallel tasks, a hold
  answered from the phone, both done. What it showed:
  - The answer to #6's hold rang a second terminal on the same profile
    `codex`, in another workspace, which claimed and later released it;
    `codex-2` then asked the same question again. Fixed the same hour by
    naming core agents from their `name` label (1c5e791, in #126).
  - The Hermes lead had no board until it found `--url` itself: its first
    prompt named the board's URL but only told it to pass `--as`.
  - The worker commits stayed on `board/codex-2`; open question 4.
- 2026-11-22: follow-ups, run as a channel: the lead (`hermes-2`) made three
  tasks labelled `agent=codex` and the host started `codex-3`, `-4`, `-5`
  in their own trees; each completed 3-6 minutes after it was made (#36
  only once the lead mentioned its holder, below), and the lead
  cherry-picked the commits onto `channels-next` after review.
  - The introduction (a Hermes's first prompt and a joiner's) now says
    `Pass --url <url> --as <profile> to every vb command`, from one
    formatter, `board::introduction`.
  - A ready ring now says to read, claim, do and complete the task. With the
    old line (`claim it with vb tasks claim N`) in a repo whose `AGENTS.md`
    has no board rules, `codex-3` claimed #36 and ended its turn; the
    doorbell never rings a claimed task again, so it sat until the lead
    mentioned it.
  - A watched channel is sent from the first entry that changed
    (`channel_update_from`), not from 0 on every change; the first batch
    after `WatchChannel` and a shorter or shifted log still go from 0.
  - Measured on the branch: clippy `--workspace --all-targets -D warnings`
    clean; `cargo test --workspace` 688 passed, 0 failed; the `AT_TEST_VB`
    real-board test passes.
- 2026-11-22: phase 4 on branch `worker-handoff`, off main's `d0187c3`.
  - `Note::Done` (doorbell): a `task.completed` whose actor is a bound
    terminal with a `parent` rings the channel's lead once: `board: <worker>
    completed task #N in channel C on branch board/<worker>; review it and
    bring it into your branch`. Its thread key is `<id>/done`, so a lead
    told about the task before still hears it.
  - `workers::retirable` (pure) picks idle, up workers that hold no claimed
    or blocked task and are owed no ring (`Doorbell::owed`);
    `worktree::absorbed` asks git (clean tree, the branch moved since its
    reflog's first entry, `merge-tree` of the lead's HEAD and the branch
    equals the lead's tree); `Host::retire_worker` closes the pane, then
    `worktree::remove` runs `git worktree remove` (no `--force`) and
    `git branch -D`. A first draft kept an in-memory set of who completed a
    task; it was replaced by the reflog test because a host restart (every
    deploy) emptied it and no finished worker would ever have ended, and a
    completed task on the board does not say who completed it.
  - Measured: clippy `--workspace --all-targets -D warnings` clean; `cargo
    test --workspace` 697 passed, 0 failed.
  - **Acceptance** on a scratch core (`wh-accept`), a scratch board (:4261)
    and a test host from this branch: a lead terminal (bash, labelled as a
    bound lead) and one task labelled `agent=codex`. The host started
    `codex` in `repo-codex`; after its trust prompt it committed `c5e67a8`
    and completed the task. The worker then stayed through a 70 s wait
    (the lead lacked its work); after `git merge --squash board/codex` and a
    commit on the lead's `main`, the host closed `t2` and removed the tree
    and branch within about 50 s (`board: codex ended; its work is in
    …/repo`). Not seen live: the lead's done ring, since the stand-in lead
    was not an agent the doorbell types into; it is covered by unit tests
    on the event shape the real board sends.
  - Cleaned up: the test host, board and core units, the core's state dir,
    two Codex threads, the folder's trust block in `~/.codex/config.toml`
    (re-parsed), the scratch dir.
- 2026-11-22: #129 and #131 deployed through the `redil` role (empty pin,
  so main at `e9d16e4`): `built-commit` e9d16e4, built and installed
  binaries share one sha256, both gateways answer a Hello. Within the first
  minute the core host ended `codex-3`, `-4` and `-5` (their work was on main
  through #129) and `codex-2` in `channel-trial`, whose branch held Miguel's
  reverted work, so it changed nothing against that checkout's `main`.
  `codex` there stays: its branch never moved. A branch ended this way
  loses its commits from the ref even when they cancel out; only their
  net change is guaranteed to be in the lead's checkout.
- 2026-11-22: phase 5 on branch `fresh-lead`, off main's `7d67c12`.
  - `Adapter::fresh_command` in at-harness, one per adapter; the Codex and
    Antigravity tests check it is in their captured slash list.
  - `board::fresh` (pure): `starts_goal` (lead idle and up, idle for
    `QUIET_MS` = 10 min by core's `status_ms`, every task in the channel
    finished) and `brief` (the introduction with `--url` and folder, then
    the newest 8 top-level messages before the rung one, as `#id author:
    first line`, cut at 100 characters). The glue checks it for rings from
    the person's own posts (a `Said`, or a `Mention` of the lead), then
    `Host::fresh_conversation` types the command through `Host::send`,
    waits 3 s, then up to 10 s for the agent to be up with fewer zen turns,
    and the ring goes out behind the brief.
  - Measured: clippy `--workspace --all-targets -D warnings` clean; `cargo
    test --workspace --no-fail-fast` 703 passed, 0 failed.
  - **Acceptance** on a scratch core (`fl-accept`), board (:4262) and a test
    host from this branch, with a Codex lead. A post told it a code word;
    after 10 idle minutes a second post was a new goal: the host logged
    `lead starts a new goal in repo in a fresh conversation`, Codex opened a
    new thread whose only user message was the brief and the ring.
  - **The run found a bug, fixed on the branch.** Codex's `/new`, in a git
    checkout, first asks where the new conversation runs (`Use current Git
    worktree` / `Create new Git worktree`). The brief typed into that picker
    until its `1` (in `http://127…`) picked the first row, so the thread
    began mid-URL. Codex now uses `/clear` (a new chat, no picker); a second
    run after the fix gave a thread whose first message was the whole
    brief. Hermes `/new` (`new session started`) and Claude Code `/clear`
    were typed into scratch terminals too: neither asks anything.
  - **Independent review** (read-only subagent) found no blocker; its
    should-fixes are applied: the fresh conversation is confirmed by the zen
    transcript showing fewer turns (an idle agent alone proved nothing), and
    when it is not seen within 10 s the brief still goes out with a log line
    saying so; the at-rest test reads the channel's tasks from the board,
    not the cache, which reads an unread channel as empty; control
    characters are dropped from the brief, which is typed into a terminal;
    the brief reads 200 messages and says "the newest messages", since
    thread replies count against the page; Claude Code's command is checked
    against its captured catalog like Codex's and Antigravity's. Left as
    they are: a refused ring re-sends the whole brief with its next ring (it
    is the same note), and the glue wiring has no fake-runtime test.
    After the fixes: clippy clean, `cargo test --workspace --no-fail-fast`
    705 passed, 0 failed. The confirmation through zen on core was not run
    live after the fix.
  - Cleaned up: the test host, board and core units, the core's state dir,
    six Codex threads, two Hermes sessions, the folder's trust block in
    `~/.codex/config.toml` (re-parsed), its `~/.claude.json` key, Claude
    project dir and history line, the scratch dir.
- 2026-11-22: Miguel (channel #74): the channel must behave as zen does at
  all times. Audit of `terminal.dart` against `channel.dart` found 14 gaps
  (posted in #76). 1-13 built on branch `zen-parity`: the shared pieces
  moved to `screens/conversation.dart` and `screens/next_row.dart`, and the
  channel builds from them (decision 55, Open Design BI, `AGENTS.md` § Zen
  and channel parity). Open, asked in #76: the pane switcher from the
  channel's box, and `since you left` on a channel.
- 2026-11-22/23: merged and deployed through the `redil` role (empty pin, so
  main): phase 5 (#134), BI zen parity (#135), BJ the pane switcher pulled
  from the channel's box (#136), BK `since you left` in a channel (#137),
  BL a long task description folds in its thread (#138).
  `~/.local/state/redil/built-commit` reads f528ccc. Phase 5 seen live: a
  Hermes lead in channel `agent-terminal` was started fresh with the brief
  for a new goal (#152). The plan closes here; what is left is below.

## Follow-ups

Tasks in board channel `agent-terminal` (Miguel, #155: create them, Open
Design first, the third group to be discussed before building).

- #158 → #164: the phone gets a channel's newest 500 messages
  (`CHANNEL_PAGE`, `crates/host/src/serve.rs:43`) and nothing older. Drawn
  first, then built.
- #162: a finished task's `finished_at` is its thread's last reply
  (`board/log.rs` `finished_time`), so a later reply moves its line in the
  log. Host only, no drawing.
- #160 → #166: a quiet log line when the host ends a worker. Drawn first.
- #168: starting the lead fresh from the phone. To discuss with Miguel.
- #170: which harness and model a worker is (the Parked section). Needs his
  preference order, a model per harness, and whether a lead picks the model.
- Not tasked: option C of phase 5 (a brief the lead keeps on the board)
  stays parked.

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
- 2026-11-21: each workspace is a channel, entered from the workspace menu
  (decision BG); Home is unchanged.
- 2026-11-22: the host reads only its own runtime types; each runtime maps
  its wire shapes into them, and refusal codes are one host-owned type.
- 2026-11-22: a claim is renewed through the documented `vb tasks renew <id>
  --as <profile>` CLI, not by the host reading or writing the CLI's claim
  files: a claim's token goes only to the claimer, so HTTP cannot renew it,
  and the claim files' format is undocumented. The CLI gets `BOARD_URL` in its
  environment, which is where the board is named everywhere else.
- 2026-11-22: the board glue runs only on the core runtime. `--board-url` with
  the TUI runtime is a startup error rather than a silent no-op: the TUI has
  neither terminal labels to bind a profile with nor the guarded send a ring
  needs.
- 2026-11-22: the host starts workers itself — a ready task nobody serves gets
  one, at most 3 per workspace, each in its own worktree. The spike's chain
  left every other worker idle, and Codex's sandbox cannot commit in a tree
  several agents share.
- 2026-11-22: a channel's lead is its bound terminal with no core `parent`;
  workers hang under it, and the cap of 3 counts terminals with a `parent`.
- 2026-11-22: a task's harness is its `agent=<kind>` label, else the lead's
  kind; the same label narrows who the doorbell rings.
- 2026-11-22: a worker's profile is fixed before its tree exists (the branch
  carries it), so a name taken meanwhile fails the start instead of renaming
  the agent; a task starts at most one worker per host run.
- 2026-11-22: worker trees sit next to the repo (`<repo>-<profile>`), like the
  repo's own worktree convention. They were never removed by the host until
  phase 4: now a worker whose branch the lead's checkout already has (by
  `merge-tree`) is closed and its tree and branch removed; one that fails
  that test still stays.
- 2026-11-22: a worker opens in its lead's workspace, with its own worktree as
  its folder (decision BG draws workers on the lead's Home row and drawer);
  this replaces step 5's "a worker is its own workspace".
- 2026-11-22: a message the person posts in a channel that `@`s nobody is for
  the channel's lead (Miguel, on the first device test): the lead owns the
  channel and hands work on through tasks, so talking into the channel is
  talking to it. An agent's message rings nobody, and a reply in a task's
  thread stays with that task (a hold's answer goes to who asked).
- 2026-11-22: a lifted hold is drawn from the board's history (the task's
  newest `task.blocked`), not from what one connection saw, so it stays
  answered after a reconnect or a host restart. The history is read forward
  from the start: the feed's `last` read leaves out a hold since cleared.
- 2026-11-22: an agent started on core is named by the `name` label the host
  gives it, which keeps board profiles unique across workspaces; a profile two
  terminals share rings neither of them.
- 2026-11-22: an agent joins a channel the first time the person `@`s it
  there (Miguel): the `@` list offers the workspace's other agents after the
  members, and a mention of one binds it (a profile no terminal on the host
  writes as, the channel's labels) and owes it one introduction (its profile,
  the board's URL, `--as`) typed with its first ring, since its terminal never
  had `BOARD_URL` or `BOARD_PROFILE`. A joiner never displaces the channel's
  lead; the first joiner of a channel with none is its lead.
- 2026-11-22: a worker's commits reach main through its lead (open question
  4, phase 4): the host rings the lead when a worker completes, and ends a
  worker only when git shows the lead's checkout already has all of its
  branch (`merge-tree`, which survives squash merges and cherry-picks).
- 2026-11-22: a lead starts each goal in a fresh conversation (Miguel, #68,
  option B of #66): the person speaking to the lead while the channel is at
  rest and the lead has been idle for 10 minutes is a new goal. A brief the
  lead keeps on the board (option C) is parked.
