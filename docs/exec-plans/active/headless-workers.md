# Headless workers that answer their lead: a driver per worker, A2A shapes, the board as the record

Last verified: 2026-12-05

Status: implementing (phases 1–3 merged; Hermes and Codex workers are headless by default, also under a goal's Branch or Full access; Claude and agy wait for phase 4's approvals behind `--driver-kinds`; phase 4 next)
Owner: orchestrator
Final outcome:

Antigravity (`agy acp`) is a headless driver again. Google's terms §6 and FAQ allow
spawning the unmodified CLI on its own sign-in (checked 2026-12-01); see
[AGENTS.md](../../../AGENTS.md#antigravity-and-google-accounts) for the limits.

## Objective

- Task: run a channel's workers without a TUI. The host starts each worker as
  a small driver (`redil agent`) in a core terminal; the driver runs the
  harness headless (Claude `stream-json`, Codex `app-server`, Hermes and
  Antigravity `acp`) and the host talks to it over a local socket in A2A's
  shapes (Task, Message, Artifact, task states). A lead hands work to a worker
  with `redil a2a send` and gets the worker's reply back in its own turn, or a
  task to check later. The board stays the record: every A2A task is a board
  task.
- Why:
  - Miguel, 2026-11-27: agents keep using tools to talk to each other, and
    the host has to make up for agents that speak no protocol. The doorbell
    types into an idle composer, done lines are parsed, leases are renewed
    from what the screen says. A bigger fleet needs coordination that does
    not depend on any of that.
  - Every harness has a structured mode for turns, status, tool calls and
    approvals (measured below). Zen and the adapters read the same things off
    a screen, unreliably.
  - Redil does not need its agents to be terminals: it never implemented
    shells for that reason. The terminal is wanted only for logging in and
    for looking when zen fails, and a handoff is enough for both (Miguel,
    2026-11-27).
- Non-goals (this plan's phase 1): leads stay TUIs; no `at-proto` or app
  change; full A2A over HTTP (agent cards, auth, push); agents on other
  machines; watching a headless session live from a TUI (Codex can, the
  others cannot; a handoff is enough).
- Anti-goals: an A2A task store beside the board (two truths for one piece of
  work); a layer that adds code and deletes none of the doorbell,
  done-line or screen-status glue it exists to replace; any new copy the host
  writes into a channel without Open Design.

## Measured (2026-11-27)

Run on the Mac (Claude Code 2.1.332, Codex 0.172.0, Hermes 0.23.0) and devbox
(agy 1.5.18; devbox has Codex 0.171.0, Hermes 0.22.5, hc 0.1.21, vb 0.54.0).
Scripts and logs were scratch, not kept.

| | Claude Code | Codex | Hermes | agy |
| --- | --- | --- | --- | --- |
| Mode | `-p --input-format stream-json --output-format stream-json --verbose` | `app-server` (JSON-RPC; `--listen stdio://`, `unix://`, `ws://`) | `hermes acp` (ACP) | `agy acp` (ACP) |
| Several turns, one process | yes, one `session_id` | `thread/start`, then `turn/start` | `session/prompt` | `session/prompt` |
| Remembers earlier turns | yes | yes | yes | yes |
| End of a turn | `result` event | `turn/completed`; `thread/status/changed` → `idle` | `stopReason: end_turn` | `end_turn` |
| Status | events while running | `active`, `idle`, `active` + `waitingOnApproval` | `session/update` stream | `session/update` stream |
| Approval to the client | `control_request` `can_use_tool` with `--permission-prompt-tool stdio` after an `initialize` control request; answered `allow` + `updatedInput` | server request `item/commandExecution/requestApproval`; answered `{"decision":"accept"}` | `session/request_permission` for edits (`edit_approval_policy`: `ask`); shell commands go through `approvals.mode`, default `smart` (an LLM guard that approved `rm -rf junk` itself); `manual` bridges to the client (`acp_adapter/permissions.py`, read, not run) | `session/request_permission`; answered with the `allow` option |
| Structured final answer | `--json-schema` | `outputSchema` on `turn/start` | none seen | `--json-schema` |
| Models | none | `model/list` | ACP config option `model` | `availableModels` in `session/new` |
| Back in a TUI by id | `--resume <id>` (resumed from another process, same id, remembered) | `codex --remote <addr> resume <id>` showed the history and a host turn live | `hermes --cli --resume <id>` (remembered; `-z --resume` fails `invalid_params`) | `--conversation <id>` (resumed an ACP session) |

Also measured:

- Claude's `--permission-prompts none` denies anything that would ask, and
  says so in the turn (`permission_denials` on `result`).
- A Claude `--bg` session is a TUI in Claude's own pty: `attach` and `logs`
  reach it, nothing lets a host type into it. It is not the headless path.
- `hc send --wait` waits for the turn the send started; `hc wait --children
  any|all` waits on a terminal's children.
- The Codex TUI prints OSC 7501 itself (`7501;state=idle:app=codex`).
- A driver's OSC 7501 (scratch core on devbox, phase 1 Task 2): only the root
  record sets a terminal's status, written `7501;state=<s>[:kind=<k>]:app=<a>`
  with `app` `redil-agent-<harness>`. A `/` in `app` drops the status; an `id`
  field files a separate record under `records[id]` instead of the
  terminal's status. Core never fills a root `status.id`, so the session id
  reaches the host through the driver's `Ready`, not through the terminal.

## Measured, phase 2 (2026-11-27)

A scratch core, board and host on devbox (branch head 335ca67), one clock for
the board's `created_at`, the host's journal, `hc events` and the lead's
`redil` calls.

| | Time |
| --- | --- |
| Task created → worker's first turn, new Hermes driver | 8.7–9.1 s (about 1 s glue pass and worktree, the rest Hermes's ACP start) |
| Task created → worker's first turn, new agy driver | 3.2–4.5 s |
| Task created → worker's first turn, idle driver reused | 1.35 s (most of it the claim through `vb`) |
| Turn end → the lead's `redil a2a` returns | ~5 ms (within the clock's resolution); the board's `completed` follows +0.65 s |
| Turn end → the lead knowing, old ring path | 58 s (the doorbell waits for the lead to go idle) |

## Measured, phase 3 (2026-11-27)

Same scratch core, board and host on devbox (`--driver-kinds hermes,codex,claude`), Codex 0.171.0 and Claude Code 2.1.332. Both ran their `PreToolUse` guard hooks in their own process with the worker's own task id (`AT_GUARD_TASK_FILE`), held `cat .env` at `hardline=production-or-secrets`, and resumed after Allow once + unblock.

| | Time |
| --- | --- |
| Task created → worker's first turn, new Codex driver | 1.31–1.36 s |
| Task created → worker's first turn, idle Codex driver reused | 1.36–1.46 s (reuse turn end-to-end 2.78 s) |
| Task created → worker's first turn, new Claude driver | 1.61 s (full commit turn end-to-end 7.46 s) |
| Task created → worker's first turn, idle Claude driver reused | 1.46 s (reuse turn end-to-end 2.54 s) |
| Turn end → the lead's `redil a2a` returns | ~5 ms (same host path as phase 2) |

## Approaches

Where a headless worker's process lives (Miguel picked 2, 2026-11-27):

1. Inside the host: `redil serve` starts the harness as a child and owns its
   stdio. Fewest parts, but core no longer sees workers, the fleet's
   parent/child and `board=`/`channel=` labels need a second source, and
   every host restart (every deploy) kills a worker mid-turn.
2. **A driver in a core terminal.** The host starts `redil agent <kind> …`
   with `terminal.run`, labelled as workers are today. The driver runs the
   harness headless and serves a socket the host connects to. Workers
   outlive the host; core still lists them under their lead; the driver
   reports OSC 7501 from real events, so status, leases and the fleet keep
   working, Hermes included; a handoff happens in the same terminal.
3. Full A2A over HTTP, one endpoint per agent. Agent cards, auth and HTTP for
   agents on one machine; dropped for now. Option 2's socket speaks A2A's
   shapes, so moving to real A2A later changes the wire, not the model.

How a lead calls a worker (proposed, not objected to): a CLI,
`redil a2a send`, like the `vb` the lead already uses, over an MCP tool.
Harnesses cut long tool calls off (Claude's Bash at 2 to 10 minutes), so a
send waits a bounded time and otherwise returns a task, which is A2A's own
shape; and one CLI serves every lead harness without four MCP configs.

## The design

### Parts

| Part | Owns | New or changed |
| --- | --- | --- |
| `redil agent` (driver) | One harness session: starts it headless, turns A2A messages into turns, events into task state, approvals into questions; prints a readable transcript to its terminal; emits OSC 7501 | New mode of the `redil` binary |
| Binding, one per protocol | The harness's wire: ACP (Hermes, agy), Codex app-server, Claude stream-json + control protocol | New; ACP is one binding for two harnesses |
| Host | Starts drivers for workers, connects to their sockets, routes `a2a` calls, mirrors tasks to the board, answers questions from the phone | `board/glue`, `workers`, `doorbell` change for driver workers |
| `redil a2a` | The lead's CLI: `send`, `get`, `wait`, `cancel` | New; talks to the running host on a local socket |
| Board | Goals, tasks, claims, dependencies, the log | Unchanged |
| herdr-core | The driver's terminal, status, parent/child, the handoff | Unchanged |

The shared contract (the messages between host and driver, the task states,
the binding trait) belongs in `at-harness` or a new crate the orchestrator
owns, so phase 2's leads read into the same shapes.

### A task's life

1. The lead runs `redil a2a send <to> "<text>" [--wait <s>]`. `<to>` is a
   worker by profile, or `new` (the channel's configured worker harness and
   model, as `workers.rs` picks today).
2. The host creates the board task (labelled with the goal, as the lead's own
   `vb tasks create` is), and claims it as the worker's profile. The board
   task id is the A2A task id; nothing else stores it.
3. If no worker is free, the host starts one at once (there is no cap on
   workers, goal #4251): worktree as today, then `terminal.run` of `redil
   agent <kind> --socket … --cwd <tree> [--model …] [--resume <session>]`
   under the lead, with today's labels.
4. The host sends the driver the message; the driver starts a turn.
5. The driver streams status back: `working`, `input-required` (an approval
   the phone must answer), and the turn's end with its stop reason. It emits
   7501 to match, so core and the lease renewal see the truth. `completed`,
   `failed` and `canceled` are the host's to decide (step 7), from the
   turn's end and the structured answer: one writer of task state.
6. When the turn ends, the driver returns the reply as a Message and its
   structured result as an Artifact: the worker's final answer in the
   harness's structured mode (status done / needs input / failed, a summary),
   and the commits the worktree has over the lead's branch, read from git,
   not from text.
7. The host settles the board task from that result: complete with the
   summary and commits, or leave it claimed and the reply in its thread for
   the lead. The lead's `send --wait` returns the reply and the state; if it
   timed out, the lead has the task id for `redil a2a get|wait`.
8. A follow-up to the same worker is a new message on the same task, in the
   same harness session, while the task is open.

A worker lives until its goal ends (Miguel, 2026-11-27). After a task it
stays idle with its harness session, and later tasks of its goal, sent by
profile or picked as "free" in step 3, reuse it with its context. With no
cap on workers, an idle one is never ended to make room for a new start.
When its goal ends, its workers end with it (their trees and branches go as
`retirable` and `worktree::absorbed` say today).

A ready task the lead made with `vb tasks create` (no `a2a`) takes the same
path from step 3: the host delivers it to a driver instead of ringing.

When the lead did not wait, or its wait ran out, it hears the result the way
a TUI lead can in phase 1: one ring with the worker's reply and the task's
state, typed when the lead is idle (today's `Note::Done`, built from the
driver's result instead of a done line). That ring goes in phase 5, when the
lead is a driver and the result arrives as a message. (Builder check; my
call: an idle TUI has no other way to learn it.)

The host is the only writer of a driver worker's task state: it claims,
completes, fails and releases as the worker's profile. A driver worker is not
given the board introduction and does not run `vb`; what it has to say goes
in its reply (a question for its lead ends the turn with "needs input"). So
`finishers` and `retirable` read the host's completion as the worker's.
(Builder check; my call: two writers on one task breaks `done` and
`finishers`.)

### Approvals

The driver gets the approval as data. The host turns it into the pane's
`Question` the way adapters do today (the driver's terminal is the pane), so
the phone asks and answers it with no app change; the answer goes back to the
driver as the protocol's allow or deny. The episode rule stays: an answer
names the episode it was asked in.

Each harness keeps the approval behaviour its workers have today (Miguel,
2026-11-27): Codex with its own approver (today's `--approve-for-me`, in the
app-server's terms), Claude with the user's settings allow rules, Hermes with
`approvals.mode` as configured (`smart` by default), agy with its defaults.
Only what those pass on reaches the phone. The prototype tests the protocol,
not a policy change; tightening it is a decision of its own.

### Goal access (27 Nov 2026)

Every goal the phone sends carries terms, and #186 kept every worker of a
goal with terms a TUI, so no phone goal got a headless worker. A driver now
carries its goal's access as a TUI launch does:

- Branch and Full run headless. The host writes the preset (its Hermes
  home with `approvals.mode` and the guard's `pre_tool_call` hook) and puts
  its environment on the driver's line; Full adds `hermes --yolo acp`. Ask
  stays a TUI: it asks before every command, and a driver's question has
  nowhere to go until phase 4.
- A Hermes driver has a preset home of its own,
  `launch/<access>/hermes-<profile>`. A Hermes home runs one gateway owner
  (`$HERMES_HOME/gateway.sock`), and every agent on it runs its turns there
  with the environment of the agent that started it, so on the shared home
  the guard judged a worker's commands as its lead's task and tree.
- The driver writes its current task to `AT_GUARD_TASK_FILE` as each task
  arrives; the guard reads it on every call, so task-scoped grants match,
  and tells such an agent to end its turn with the ask instead of running
  `vb`. The guard's log names the task.
- When a driver's turn ends after a refusal of its task, the host posts the
  reply, labels the task `hardline=<kind>` and holds it as the worker,
  instead of completing it. The person's answer lifts the hold, and the
  task goes back to its driver with the answer after its text.
- `hermes acp` asks before every file write; a Hermes TUI under Branch or
  Full never does, so a Hermes driver answers edit requests itself.

Checked on a scratch core, board and host on devbox: an edit-and-commit
task completed headless with its commit; a `cat .env` was refused as the
worker's task, held, allowed once, run once and completed.

### What the phone sees

Nothing new. The worker is a pane as today; its raw view shows the driver's
transcript (turns, tool calls, results), which is the "look at what it is
doing" for a worker without a handoff. Zen's turns for a driver pane come
from the driver's events, not the screen. Anything the host would write into
a channel goes under the worker's profile with the worker's own words; no
new host copy.

### Handoff

`redil a2a handoff <worker>` (and the same from the phone later, through Open
Design): the driver finishes or interrupts its turn, closes the harness and
execs the harness's TUI with its resume flag in the same terminal. When the
TUI exits, the driver starts headless again on the same session. While handed
off, the host treats the worker as a screen agent (today's adapter) and sends
it nothing.

### Restarts

The driver outlives the host. On start the host finds driver terminals by
label, reconnects to their sockets and reads each one's open task. A driver
whose harness exits starts it again with resume; a driver that cannot resume
fails its open task with the reason.

### What goes away for driver workers

Rings into workers (a ready task, a mention), done-line parsing
(`done_by_worker`), commits read from result text (`all_in_main` input),
workers' screen-read status, and workers running `vb`. The lead's result ring
stays until phase 5. Measured in the prototype: the lines that
become dead for driver workers are named in the PR.

## Phases

1. **Driver and one binding.** `redil agent` with the ACP binding (Hermes and
   agy), the host-driver socket, OSC 7501, the transcript. Proven with a
   scratch herdr-core session and a scratch board.
2. **`redil a2a` and the board mirror.** Send, get, wait, cancel; task create
   and settle; commits from git. One goal end to end in a scratch channel: a
   lead delegates, the reply lands in its turn, the doorbell is not used on
   that path.
3. **Codex and Claude bindings.** The same proof per harness.

   Phases 1–3 shipped (#182, #185, #189 with #187); their implementation plans
   are `docs/exec-plans/completed/headless-workers-phase-{1,2,3}.md`.
4. **Approvals, handoff, restart.** Questions on the phone from a driver;
   handoff and back; host restart mid-turn. Checked 2026-12-05: approvals not
   started (the registry marks `Asked` as `input-required`, but the host never
   sends `ToDriver::Answer` and driver panes are left out of `blocked_panes`);
   no handoff; restart half done (`Drivers::adopt` reconnects and settles a
   held turn, but a driver whose harness exits is not restarted with resume).
5. **Leads (next plan).** Once workers and `a2a` hold up: the lead becomes a
   driver too. Zen draws from its events instead of the screen (fixes zen's
   parsing), the person's posts reach a lead as messages instead of rings,
   leads can `a2a` each other. This changes `at-proto` and the app, so it
   starts in Open Design.

## Done when

- One goal in a scratch channel runs end to end with headless workers on
  each of the four harnesses: the lead's `send --wait` returns the worker's
  reply in its turn, the board shows the task claimed and completed with the
  commits, and nothing was typed into the worker.
- A worker's approval is asked and answered from the phone.
- A handoff opens the worker's TUI in its terminal with its history, and the
  worker goes back to headless after.
- A host restart mid-turn loses nothing.
- Measured against today: time from a task's creation to the worker's first
  turn, and from its last turn to the lead knowing.

## Left to the builder

- The socket protocol's encoding (one JSON object per line, as the gateway).
- Where `redil a2a` finds the host (a socket under the host's runtime folder,
  like the mint socket).
- The structured-final-answer schema and its fallback for Hermes, which has
  no schema mode.
- How the Claude binding sends `initialize` and answers `can_use_tool`
  (measured above).
- How Codex's `--approve-for-me` is said to the app-server: `thread/start`
  and `turn/start` take `approvalsReviewer` (seen in the schema, not run).
