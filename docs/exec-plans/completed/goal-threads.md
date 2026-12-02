# Goals in threads, each with its own lead, on the harness and model you pick

Last verified: 2026-11-24

Status: shipped — phases 1-4 (agent-terminal #146, #147, #150; devbox-remote-infra #128; decisions 60-65; Open Design BO, BP, BQ) and the four leftovers of phase 4's review (goal #745: agent-terminal #151 ab7c7c7 and #154 0cc0b58, Open Design BR), deployed on the core host at 0cc0b58 with the APK sent (Telegram 10400)
Owner: orchestrator
Final outcome: every top-level message in a channel opens a goal, a board task whose thread holds its conversation, with a lead of its own that the host starts on the channel's harness and model and ends with the goal; workers start on the channel's setting, over the host's agents config. The phone draws goals, their threads, their states (waiting, failed, who closed or gave up on one, `N new`), closes a goal and sets a channel's lead and workers. Not proven live (task #760): a reply reaching only its own goal's lead, and a task's `agent=`/`model=` being overruled (unit test only); and the end of goal #621's lead left no `board-ended.jsonl` record.

## Objective

- Task: every new message in a channel opens a goal. The goal is a board task
  whose thread holds the whole conversation about it, and it gets a lead of
  its own that the host starts and later ends. Which harness and model a lead
  and its workers run is configured, per channel from the phone, over host
  defaults.
- Why:
  - Miguel, channel `agent-terminal` #196: isolate goals, work on several in
    parallel, and talk about each one in its own thread.
  - Today one lead serves the whole channel, in one conversation. Phase 5 of
    the channels plan starts it fresh only when no task in the channel is
    open (`crates/host/src/board/fresh.rs:45`, `at_rest`), and a task waiting
    on the person or on another task counts as open. On 2026-11-23 channel
    `agent-terminal` had five such tasks (#156, #164, #166, #168, #170), so
    the rule could not fire and every new goal landed in the same
    conversation.
  - Miguel, #184 and #197: he wants to pick the harness and model of the lead
    and of the workers ("a Hermes lead on one model, Codex workers on
    another"), not have a fixed preference written into the host.
- Non-goals: model choice in New agent outside a channel (#197: "in the
  future we'll only use channels"); a brief the lead keeps on the board
  (phase 5 option C, still parked); a manual "start fresh" action (#179: not
  needed, and moot once each goal has its own lead).

## What this supersedes

| Now (channels plan, `docs/exec-plans/completed/channels.md`) | Here |
| --- | --- |
| One lead per channel: the bound terminal with no `parent` (`board/channels.rs:252`, `lead_of`) | One lead per goal thread; a channel can hold several |
| A message that `@`s nobody rings the channel's lead | A new top-level message opens a goal; a reply in a goal's thread rings that goal's lead |
| Phase 5: a fresh conversation for the lead when the channel is at rest (`fresh.rs`) | Moot: every goal's lead starts with a clean conversation |
| Option A of #187 (count only tasks someone works on) | Not built; superseded by this plan (#196) |
| Parked: worker harness and model, a host preference order | Configured per channel over host defaults (answers below) |
| A worker is its task's `agent=` label, else the lead's kind (`board/workers.rs:15`) | A worker is the channel's configured worker harness and model; a lead's `agent=`/`model=` never overrides it |

## Current state (measured 2026-11-23)

- Agents start with fixed arguments: `Adapter::launch_args`
  (`crates/harness/src/lib.rs:84`), turned into `Launcher { kind, args }` by
  `adapters::launchers` (`crates/host/src/adapters.rs:38`). No model is ever
  passed, so every harness runs its own default.
- Workers: at most `MAX_WORKERS` = 3 per workspace
  (`crates/host/src/board/workers.rs:33`). Removed in goal #4251, for
  throughput: workers have no cap now.
- What each harness can say about its models, tried on devbox:
  - Codex: `codex debug models` prints the catalog as JSON; the entries with
    `visibility: "list"` are the pickable ones (10, e.g. `gpt-6.2-sol`). A
    debug command, so its shape may change between versions.
  - Antigravity: `agy models` prints `id<TAB>name` lines
    (`gemini-3.8-flash-high	Gemini 3.8 Flash (High)`).
  - Claude Code: no list command. `claude --help` names the aliases that
    follow the newest model of each family (`fable`, `opus`, `sonnet`) and
    accepts a full model name.
  - Hermes: no list command. Its picker caches each provider's model list in
    `~/.hermes/provider_models_cache.json` (an internal file; providers on
    devbox: `copilot`, `opencode-go`, `anthropic`), and a Hermes model goes
    with a provider. `-m` takes the model.

## Decided (Miguel, 2026-11-23)

From #184/#193/#197 (configuration) and #196 (goal threads):

1. Configuration lives in two places: a host file with the defaults
   (deployed by the `redil` role) and per-channel settings from the phone
   that override them (#197, 1c).
2. A change applies from the next goal: a lead already running keeps its
   harness and model (#197, 2a).
3. The model list comes from each harness where it can (#197, 3), not typed
   by hand.
4. A lead cannot override the configured harness or model per task (#197,
   4): a task's `agent=`/`model=` that disagrees is ignored and the host logs
   why.
5. Model choice only in channels, not in New agent (#197, 5).
6. Goals live in threads with a lead each (#196); option A is not built.
7. Every top-level message the person posts opens a goal (#211: a goal is
   work that splits into tasks, but to keep it simple every message is
   one).
8. The goal's lead closes it, and it also closes by itself once all its
   tasks are done and merged, through their PRs where they have one (#211).
9. At most 3 goals at once per workspace for now (#211). Removed in goal
   #4251, for throughput: every open goal gets its lead at once and no goal
   waits.
10. The worker cap stays 3 per workspace, across goals, for now (#211).
    Removed in goal #4251, for throughput: every ready task nobody can take
    gets its own worker at once.
11. Hermes: the choice is provider and model together, one list
    (`anthropic · claude-opus-5-5`). Configuration starts with Hermes only;
    the other harnesses follow (#211, "usemos Hermes por ahora", read as
    both).

## Proposal

### Goals

- A top-level message the person posts in a channel opens a goal: the host
  makes that message a board task owned by the person (`vb tasks create <id>`
  turns an existing thread into a task) and starts a lead for it. The goal's
  state is the task's: working, needs you, done.
- The goal's lead is bound to that thread: it is rung for replies in it and
  for the tasks it creates (they carry a `goal=<root id>` label), never for
  another goal's.
- Workers stay under their goal's lead (`parent`), in their own worktrees,
  with the cap of 3 counted per workspace across goals.
- A goal ends when its lead closes it, or by itself once all its tasks are
  completed and their work merged (through their PRs where they have one).
  Then its lead ends the way a worker does today: idle,
  holding nothing, its work in the checkout.
- At most N goals run at once per workspace; a goal past the cap waits, and
  its line says so.

### Configuration

- `at-harness` gains `Adapter::models` (how to list the harness's models)
  and `Adapter::model_args(model)` (`-m <m>`, `--model <m>`), one per
  adapter, with fixtures of each CLI's output. Harness parity: every adapter
  implements both or `docs/HARNESSES.md` says why not.
- The host reads the lists at start and on a refresh, falls back to the
  host file's list when a harness gives none or fails, and sends them to the
  phone with the launchers.
- The host file: per role (lead, worker) a default harness and model, plus
  per harness an optional model list. Per channel settings are kept on the
  host (or the board), keyed by the channel path.
- Starting a lead or a worker reads the channel's settings, else the
  defaults, and passes `model_args`.

### The phone (Open Design first)

- The channel log draws goals as lines like task lines; a goal opens its
  thread, where the conversation and the goal's tasks live.
- The channel's menu gets its settings: lead harness and model, workers'
  harness and model, from the host's lists.
- Copy and states (a waiting goal, a goal done, a list that failed to load)
  are drawn before anything is built.

## Open questions

1. Settled in phase 4 (decision 63): per-channel settings are host state,
   `$XDG_STATE_HOME/redil/channel-settings.json`. Board 0.54.0 keeps nothing
   per channel but its path (`GET /channels`, `POST /channels` in its
   `03-http.md`).
2. Settled by BO: the person can close a goal from the phone (hold the goal
   line, `Close goal`; it reads `canceled`).
3. Settled in phase 3 (decision 61): a goal is done by itself once every task
   of it is completed and each one's result names a commit (7 to 40 hex
   digits with a digit in them) that `git merge-tree --write-tree main <sha>`
   finds in the goal lead's checkout's `main`, the test a worker's
   retirement uses, so a squash-merged pull request counts. A result that
   names only a pull request has no commit to check: that goal is its
   lead's to complete. The host then lets the lead's claim run out and
   completes the goal as the person.

## Phases

1. Open Design: goals in the channel log and their threads, the channel's
   settings, the states above. Sent to Miguel; recorded as a decision.
2. `at-harness`: `models` and `model_args`, Hermes first (provider and
   model from its picker cache), with captured fixtures; the host reads the
   lists and the host file. The other adapters follow, or `docs/HARNESSES.md`
   names why not. No phone change.
3. Host: goals (a top-level post becomes a task, a lead per goal, rings by
   goal, the goal cap, ending a goal's lead); configured starts. The record
   behind decision BM's `ended` line and the started line is a label on the
   lead's terminal (`ended.<worker>`, #143); once leads end with their goal
   it would go with them, so this phase keeps it per channel instead.
4. Proto and app, per the drawing.

## Acceptance

- Two goals posted one after the other in one channel each get their own
  lead, in parallel; a reply in one goal's thread reaches only its lead.
- A lead and its workers start on the harness and model the channel is set
  to; with no channel setting, on the host defaults.
- A task whose `agent=`/`model=` disagrees with the setting starts the
  configured one, and the host logs why.
- A goal that ends closes its lead once its work is in the checkout.

## Progress

- 2026-11-23: drafted from #184, #193, #196, #197 in channel
  `agent-terminal`; model listing tried per harness on devbox (above).
- 2026-11-23: questions 1-5 answered by Miguel (#211), recorded under
  Decided (7-11).
- 2026-11-23: phase 1 drawn and accepted as Open Design decision BO
  (Miguel, #252 "si"): goal lines, a goal's thread, a waiting goal, three ways
  to close, Channel settings under Channel in the workspace menu, the model
  list and its failure. The waiting goal's empty middle column is
  provisional ("not sure about C, I'll try it").
- 2026-11-23: phase 2 shipped (decision 60): agent-terminal #146 `8b648b6`
  (`Adapter::models`/`model_args`, `--agents-config`), and
  devbox-remote-infra #127 `0b60ff4`, which sets devbox workers to Hermes
  `anthropic · claude-opus-5-5`.
- 2026-11-23: phase 3 built on branch `board/hermes-3` (task #274, decision
  61), not merged: every top-level post the person makes is a goal (labelled
  `goal=<id>`, made a task the person owns) with its own lead on the config's
  `lead` role; rings go by goal; three goals per channel, the rest waiting in
  the channel cache; a finished goal ends its lead; a goal settles by itself
  per open question 3; the ended record moved to `board-ended.jsonl` in the
  host's state folder; `board/fresh.rs` removed. Measured for today's app:
  the post comes back as a task line and stays an outlined `sending` block
  until phase 4. Open question 1 stays for phase 4.
- 2026-11-23: review fixes for phase 3 (task #289, decision 61): a goal
  delivered twice keeps its label; the host keeps the feed's cursor so posts
  made while it is down open goals (one page of catch-up); a base commit no
  longer settles a goal; a lead or worker that took a turn is not closed;
  a new lead's first ring, and a lost lead's workers and done lines, wait
  instead of being dropped; the goal cap counts only its own channel; the
  ended record keeps 500 per channel.
- 2026-11-23: agent coordination, from #289 (decision 80, task #337): a
  worker asked its question on its own screen and held its task for six
  hours, kept alive by its own renew loop. Rings that hand out work now say
  to ask with `vb tasks block`; a claimant idle 15 min on its pane is nudged
  once, and 15 min after that its lead hears with the end of its screen. A
  stuck goal lead reaching the person waits for Open Design (#350).
- 2026-11-23: review fixes for the nudge (task #355, decision 80): a goal
  lead waiting on its tasks or workers is not stuck; the host reads the
  pane fresh before typing (idle, an adapter, no turn or question, an
  empty composer); no lead means asking again; the tail stops at the
  composer and drops credentials; marks carry the claim's epoch and clear
  with it; the TUI runtime has no labels, so the rule is core's.
- 2026-11-24: phase 4 host side, goals in the feed, built on branch
  `board/hermes-8` (task #379, decision 62), not merged: a goal's root is
  served as `ChannelEntry::Goal` (lead, tasks, waiting, on hold, who closed
  it), every task carries its goal, the settle marks a goal
  `settled=<commit>`, an ended goal lead's name is kept beside the ended
  workers, and `CloseGoal` cancels a goal and its open tasks. Ships only with
  the app task of goal #362 (the app on main drops a goal entry).
- 2026-11-24: phase 4, host side of channel settings (task #382, decision
  63), on the phase 4 proto (`2e79091`): the store, `ReadChannelSettings`,
  `SetChannelSettings` and `ReadModels` on the gateway, and configured
  starts per channel (a goal's lead on the channel's lead setting; its
  workers on the choice its lead recorded at start as `worker.*` labels;
  goal-less workers on the channel's current setting). Open question 1
  settled as host state.
- 2026-11-24: phase 4, the app's channel side (task #385, decision 64):
  goal lines under your block, the waiting and closed host lines, a goal's
  thread with its tasks inline, the channel's log without a goal's tasks
  and replies, and close-goal request tracking. The goal menu (hold, `Close
  goal`) waits for its drawing (task #412).
- 2026-11-24: phase 4, Close goal from the channel (task #481, decision 64,
  Open Design BP): holding a goal line that is not over opens its menu, which
  confirms with Close workspace's slide; a refusal shows the host's reason,
  and a dropped link reads as one.
- 2026-11-24: phase 4, Channel settings in the workspace menu (task #392,
  decision 65, BP): the settings level, the model list and its failed read,
  `harness default`, the harness list and a refused set (drawn after the
  build and accepted as Open Design decision BQ, #581).
- 2026-11-24: phase 4 review fixes (task #613, decisions 62-64): an entry of
  a kind the app does not know costs its own line, not the channel's log; a
  task whose goal is older than the page stays in the channel; the host
  rings no task and starts no worker for a finished goal; a goal whose
  cancel went through answers `GoalClosed` whatever its tasks do; a worker
  starts on the harness and model of one settings read; a Hermes model with
  no provider is refused. The four things it left are goal #745.
- 2026-11-24: phase 4 shipped (goal #642): agent-terminal #150 `a718f33`,
  devbox-remote-infra #128 `1b130e8`, decisions 62-65, Open Design BO/BP/BQ.
  The four leftovers of its review are goal #745.
- 2026-11-24: leftover fix (task #758, goal #745): a goal whose lead failed to
  start no longer counts as running in another goal's waiting line; the plan
  counts the goals with a lead or booting one and the directory hands that
  count to the log. How a not-started goal reads itself is task #754, held.
- 2026-11-24: the four goal states drawn as Open Design decision BR (#754,
  #820) and built (task #762, decisions 62, 64, 65): the settings file that
  did not load, `N new` on a goal line, a failed goal's `gave up on` line and
  reason, and a goal whose lead never started reading failed until a reply in
  its thread tries again.
- 2026-11-24: acceptance read from the live host on a718f33 (task #760,
  read-only). Met: two goals in a row get their own leads in parallel
  (nails-development #716, #738); a lead and its workers start on the
  channel's setting (agent-terminal workers on sonnet over the host's
  opus), and leads on the host default where a channel has none; ended goals
  close their leads (#362, #672). Not exercised: a reply reaching only its
  goal's lead (the board shows it, the panes were not read); workers on the
  host default; a task's `agent=`/`model=` overruled and logged (no task
  carries one; unit test only). Gap: the end of goal #621's lead left no
  `board-ended.jsonl` record.

- 2026-11-24: shipped (goal #745, Miguel's "ship it" #1028): agent-terminal
  #154 `0cc0b58` (#152 rebased onto main after #153), host deployed at
  0cc0b58, APK sent (Telegram 10400). Plan closed.

## Decision Log

- 2026-11-23: goals live in threads with a lead each (Miguel, #196); this
  replaces option A of #187 and makes phase 5's fresh-lead rule moot once
  built.
- 2026-11-23: harness and model are configured (host defaults, per-channel
  overrides from the phone), take effect from the next goal, come from each
  harness's own list, and cannot be overridden by a lead (Miguel, #197).
- 2026-11-23: every message is a goal; a goal closes by its lead or once its
  tasks are done and merged; 3 goals and 3 workers per workspace; Hermes
  first, provider and model as one choice (Miguel, #211).
- 2026-11-23: the drawing is decision BO; the person can close a goal from
  the phone (Miguel, #252).
