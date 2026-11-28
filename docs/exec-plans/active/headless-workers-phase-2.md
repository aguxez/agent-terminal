# Headless workers, phase 2: the host drives workers, `redil a2a` for leads — implementation plan

> Historical plan. Antigravity headless support was removed. Follow the current [Antigravity policy](../../../AGENTS.md#antigravity-and-google-accounts) for any further work.

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** the host starts a channel's Hermes and agy workers as `redil agent` drivers, delivers ready tasks to them over their sockets instead of ringing, settles the board task from the turn's end, and a lead hands work over with `redil a2a send` and gets the reply back in its own turn.

**Architecture:** A ready task still comes from the board, whoever made it: `redil a2a send` creates it as the lead (`vb tasks create … --as <lead>`), so the lead's own `vb tasks create` and `a2a` take one path. The doorbell never rings a driver terminal; `Glue::work` hands a ready task to an idle driver worker (or starts one), claims it as the worker's profile and sends it. A `Drivers` manager owns the connections; a pure registry turns driver messages into board writes (`vb … --as <worker>`, the CLI path `renew_claim` already uses) and wakes waiting leads. The host's `a2a.sock` serves the lead CLI.

**Tech Stack:** Rust 2021, tokio, serde/serde_json, clap; the `vb` CLI for writes as a profile; git for commits. No new dependencies.

**Spec:** `docs/exec-plans/active/headless-workers.md` (phase 2 of "Phases"; "A task's life", "Restarts", "What goes away for driver workers"). Phase 1's plan, `headless-workers-phase-1.md`, defines the driver this builds on.

## Global Constraints

- No `unwrap()`/`expect()` outside tests and `main` startup; no `unsafe`.
- `cargo clippy --all-targets -- -D warnings` and `cargo test` pass for `at-a2a` and `redil` on devbox (the reference toolchain; this Mac flags `board/log.rs:508` and fails 3 host tests that are not ours).
- Comments only for a non-obvious why; no TODOs, no commented-out code. Name the data shape first; pure logic, I/O at the edges.
- Commit after every verified step; scratch notes in `PROGRESS-headless-workers-2.md` (gitignored).
- On by default (Miguel, 2026-11-27: he is the only user). `redil serve --driver-workers=false` (env `AT_DRIVER_WORKERS=0`) turns it off and restores today's behaviour exactly. Only `hermes` and `agy` workers become drivers; `claude` and `codex` workers stay TUIs until phase 3.
- The board is the record: an A2A task id is the board task id; the host keeps waiters and the last reply in memory only, and after a restart reads state and result from the board.
- The host is the only writer of a driver worker's task state, always `--as <worker profile>` through the `vb` CLI (`Glue.cli`), so the claim file `renew_claim` reads is the same one.
- Sockets: `$XDG_RUNTIME_DIR/redil/a2a.sock` (host, 0600) and `$XDG_RUNTIME_DIR/redil/drivers/<profile>.sock` (drivers, 0600, in a 0700 dir made with `pairing::ensure_private_dir`). Nothing binds a TCP port.
- No new copy into a channel. What a driver worker says goes into its task thread as its own profile with its own words; the lead's Done ring is today's `Note::Done`.
- Devbox: never send to herdr session `pi` or core session `at-phone`; every `hc` call carries `HC_SESSION=at-hw2-scratch`; the scratch host runs with `--device-name-prefix at-dev-`, its own `XDG_RUNTIME_DIR`/`XDG_STATE_HOME`, `127.0.0.1` only; never pair against the real host; stop everything you started.

## Review Focus

1. A lead's `--wait` runs out mid-turn: it gets the task id and `working`; a later `redil a2a wait` returns the reply; since no lead collected it, the lead's Done ring fires once. Tests in Task 6 and Task 8.
2. The host restarts while a driver is mid-turn: it finds the driver by its `driver` label, reconnects, the held `TurnEnded` settles the task exactly once (a second settle of a completed task is a no-op, not an error loop). Test in Task 6.
3. A driver's socket closes or it reports `Exited`: its open task is failed with the reason, the worker is dropped from the registry and nothing is dispatched to it again. Test in Task 6.
4. Two ready tasks and one idle driver worker in a pass: exactly one is claimed and sent; the other stays ready for the next pass or a new worker. Test in Task 7.
5. `redil a2a send` from a terminal that is not a lead (unknown `--as`, a worker, no `BOARD_PROFILE`): a clear error and no task created. Test in Task 8.

---

### Task 1: The driver's parked edges

Phase 1's final review parked three driver edges; they bite once the host drives workers.

**Files:**
- Modify: `crates/a2a/src/wire.rs`, `crates/host/src/agent/driver.rs`, `crates/host/src/agent/acp.rs`, `crates/host/src/agent/run.rs` (match arms only)

**Interfaces:**
- Produces: `FromDriver::AnswerRefused { task: TaskId, question: String, reason: String }` (`"type":"answer_refused"`), sent where an answer names a choice the question does not have (today that reuses `Refused`). `Refused` stays for a refused `Send` only.

- [ ] **Step 1: Failing tests** in `driver.rs`:
  - `a_permission_during_a_cancel_is_declined`: send, `Cancel`, then `Event::Permission` → effects are exactly `[Effect::Decline(request)]`, no `Asked`.
  - `questions_left_when_a_turn_ends_are_declined`: send, two permissions, `TurnEnded(EndTurn)` → effects contain `Decline` for the second request (the head was asked and not answered: both requests are declined), and `TurnEnded` to the host.
  - `an_answer_that_is_not_an_option_is_refused` (exists): now expects `AnswerRefused { question: "q1", .. }`.
  - in `acp.rs`: `answer_after_cancel_sends_nothing` and `decline_after_cancel_sends_nothing`: with a fake peer, a request answered by `cancel()` gets no second response from `answer`/`decline`.
  - in `wire.rs`: `answer_refused_round_trips`.
- [ ] **Step 2:** `cargo test -p at-a2a -p redil agent::` → the new tests FAIL.
- [ ] **Step 3:** Implement: `OpenTask.cancelling: bool` set by `cancel`, cleared when the turn ends; `permission` while cancelling → `Decline`; `end_turn` emits `Decline` for every pending request before `TurnEnded`; `Acp::answer`/`decline` respond only if the request is still in `asked` (return `Ok(())` without sending otherwise); `AnswerRefused` in the wire and the driver.
- [ ] **Step 4:** `cargo test -p at-a2a -p redil && cargo clippy -p at-a2a -p redil --all-targets -- -D warnings` → PASS (on devbox).
- [ ] **Step 5:** Commit `Driver: decline what a cancel or a turn's end leaves open`.

### Task 2: The lead's wire in `at-a2a`

**Files:**
- Create: `crates/a2a/src/lead.rs`; Modify: `crates/a2a/src/lib.rs`

**Interfaces:**
- Produces (`at_a2a`), tagged `op`/`type`, `snake_case`, one JSON object per line with the existing `encode`/`decode`:
  - `LeadRequest::{ Send { from: String, to: String, text: String, wait_s: Option<u64> }, Get { task: TaskId }, Wait { task: TaskId, timeout_s: u64 }, Cancel { from: String, task: TaskId } }`. `to` is a worker profile or `"new"`.
  - `TaskView { task: TaskId, state: TaskState, worker: Option<String>, reply: Option<String> }`.
  - `LeadReply::{ Task(TaskView), Error { reason: String } }`.

- [ ] **Step 1: Failing tests**: `send_request_round_trips` (`"op":"send"`, `wait_s` omitted when `None`), `task_reply_reads_from_fixture` (decode `{"type":"task","task":"812","state":"completed","worker":"hermes-2","reply":"done"}`), `error_reply_round_trips`.
- [ ] **Step 2:** `cargo test -p at-a2a` → FAIL.
- [ ] **Step 3:** Implement; `skip_serializing_if = "Option::is_none"` on the options.
- [ ] **Step 4:** `cargo test -p at-a2a && cargo clippy -p at-a2a --all-targets -- -D warnings` → PASS.
- [ ] **Step 5:** Commit `at-a2a: the lead's requests and the task view`.

### Task 3: Starting a driver terminal, and keeping screen reads off it

**Files:**
- Modify: `crates/host/src/runtime/mod.rs` (trait), `runtime/core/mod.rs`, `runtime/core/hc.rs`, `runtime/tui/mod.rs`, `runtime/fake.rs`, `board/mod.rs`, `board/glue.rs` (`bound`), `board/doorbell.rs` (`Terminal`), `serve.rs` (`agent_panes`, `blocked_panes`, `probe_waiting`, `current_questions`, `scan_failures`, `read_subagents`, `read_zen`)

**Interfaces:**
- Produces:
  - `board::DRIVER_LABEL = "driver"` (value: the driver's socket path) and `pub fn is_driver(labels: &BTreeMap<String, String>) -> bool`.
  - `Runtime::open_driver(&self, workspace: &str, cwd: &str, argv: &[String], parent: Option<&str>, labels: &[(&str, &str)]) -> BoxFuture<'_, Result<(String, String)>>` (tab, pane). Core: `client.run(Some(argv), Some(cwd), labels + workspace, parent)`. Tui: `Err` ("drivers need herdr-core").
  - `hc::driver_argv(exe: &Path, kind: &str, socket: &Path, cwd: &str, model: Option<&str>, hermes_home: Option<&HermesHome>) -> Vec<String>`: `[env HERMES_HOME=… HERMES_GATEWAY_LOCK_DIR=…]` (Hermes only, as `agent_line` sets them, no `BOARD_*`) then `exe agent <kind> --socket <socket> --cwd <cwd> [--model <id>]`.
  - `CoreRuntime::driver_argv(...)` passing its own `hermes_home`, so callers do not reach into it.
  - `doorbell::Terminal.driver: bool`, set by `glue::bound` from the label.
  - FakeRuntime: `Call::OpenDriver { workspace, cwd, argv, parent, labels }`; it adds a pane with the labels and a `RuntimeAgent` of the `agent` label's kind (Idle, ready).

- [ ] **Step 1: Failing tests**:
  - `hc.rs`: `a_hermes_driver_gets_the_hosts_hermes_home_and_no_board_env`, `an_agy_driver_has_no_env_prefix`, `a_model_is_passed_by_id`.
  - `core/mod.rs`: `a_driver_terminal_is_not_read_off_the_screen` (a terminal with `driver` label and no 7501 yet is not handed to `derive`'s adapter).
  - `serve.rs`: `driver_panes_are_not_screen_read` (a fleet with a Hermes driver pane: `current_questions`, `read_zen`, `scan_failures`, `read_subagents` and `probe_waiting` make no `Call::Screen` for it).
  - `glue.rs`: `bound_marks_driver_terminals`.
- [ ] **Step 2:** `cargo test -p redil` → the new tests FAIL.
- [ ] **Step 3:** Implement. Filter driver panes in `agent_panes`/`blocked_panes` once rather than in each reader where they share it.
- [ ] **Step 4:** tests + clippy → PASS.
- [ ] **Step 5:** Commit `Open driver terminals in core; never read a driver's screen`.

### Task 4: Board writes as a worker, commits from git

**Files:**
- Create: `crates/host/src/board/as_profile.rs`; Modify: `board/mod.rs`, `board/worktree.rs`

**Interfaces:**
- Produces:
  - `pub struct Vb { cli: String, url: String }`, `Vb::new(cli, url)`, each running `<cli> … --as <profile> --url <url> --json` with `BOARD_URL` set, as `renew_claim` does:
    - `create(&self, lead: &str, channel: &str, text: &str, goal: Option<&str>, for_profile: Option<&str>) -> Result<TaskId>`: `tasks create <channel> - --label goal=<goal> [--for <p>]`, text on stdin; the id read from the JSON output.
    - `claim(&self, profile: &str, task: &TaskId) -> Result<bool>` (false: someone else holds it or it is not ready — not an error).
    - `complete(&self, profile, task, result: &str) -> Result<()>`, `fail(&self, profile, task, reason: &str) -> Result<()>`, `release(&self, profile, task) -> Result<()>`: a task already in that end state is `Ok`.
    - `reply(&self, profile, task, text: &str) -> Result<()>`: `reply <task> --file -`.
  - `worktree::commits(lead_cwd: &str, branch: &str) -> Result<Vec<String>>`: `git rev-list --reverse HEAD..<branch>` in the lead's tree, full shas.
  - `pub fn result_line(reply: &str, commits: &[String]) -> String`: the reply's first line cut to 300 chars, then ` — commits: <sha> <sha>…` (full shas, which `all_in_main` checks) when any; `goals::shas` must read every commit back from it.

- [ ] **Step 1: Failing tests** with `recording_vb` (glue tests' helper, moved to `crate::testing` if needed):
  - `create_runs_as_the_lead_with_the_goal_label` (args contain `tasks create ch - --label goal=g1 --as lead-1 --url U --json`; stdin is the text), `create_names_the_worker_with_for`.
  - `claim_refused_is_false_not_error`, `complete_twice_is_ok`.
  - `result_line_keeps_every_commit_readable` (`goals::shas(&result_line(reply, &commits)) == commits`, full shas, also when the reply's first line is longer than 300 chars).
  - `commits_lists_the_branch_over_head` (a temp git repo, two commits on `board/w1`).
  - Opt-in real board (`AT_TEST_VB`, `board::served::Served`): `vb_round_trip_on_a_real_board`: create as lead, claim/complete as worker; the task reads `completed`, claimed by `<principal>+<worker>`. This test pins the JSON field the id is read from.
- [ ] **Step 2:** FAIL. **Step 3:** implement. **Step 4:** tests + clippy PASS, and the opt-in test on devbox with `AT_TEST_VB=$(which vb)`.
- [ ] **Step 5:** Commit `Write a worker's task state as its profile; read its commits from git`.

### Task 5: Driver connections

**Files:**
- Create: `crates/host/src/board/drivers/mod.rs` (module root, re-exports), `board/drivers/conn.rs`

**Interfaces:**
- Produces:
  - `pub fn socket_dir() -> Result<PathBuf>`: `$XDG_RUNTIME_DIR/redil/drivers`, made 0700 (`pairing::ensure_private_dir`, made `pub(crate)`).
  - `pub fn socket_for(dir: &Path, profile: &str) -> PathBuf` (`<profile>.sock`).
  - `pub async fn connect_ready(path: &Path, within: Duration) -> Result<(Ready, DriverReader, DriverWriter)>` with `pub struct Ready { harness: String, session: String, open: Option<at_a2a::Open> }`: retries the connect until `within`, then waits for `FromDriver::Ready` within what is left; anything else first is an error.
  - `pub const READY_WITHIN: Duration = Duration::from_secs(20);`

- [ ] **Step 1: Failing tests** (`tests/agent_driver.rs` style, the real `agent::run` over `fake_acp.py`): `connect_ready_reads_ready`, `a_socket_that_never_says_ready_times_out` (a bare `UnixListener` that accepts and stays silent; `within` 300 ms → `Err` naming the timeout), `socket_dir_is_private` (mode 0700 under a temp `XDG_RUNTIME_DIR`).
- [ ] **Step 2:** FAIL. **Step 3:** implement. **Step 4:** PASS + clippy.
- [ ] **Step 5:** Commit `Connect to a driver and wait for its Ready`.

### Task 6: The registry and the `Drivers` manager

**Files:**
- Create: `board/drivers/registry.rs` (pure), modify `board/drivers/mod.rs` (manager)

**Interfaces:**
- Produces, pure (`registry.rs`):
  - `Worker { profile, pane, channel, goal: Option<String>, kind, lead: String, lead_cwd: String, busy: Option<TaskId>, idle_since: u64 }`.
  - `Record { task: TaskId, worker: String, state: TaskState, reply: Option<String>, waiters: usize, collected: bool }`. A task that ends while `waiters > 0` is `collected` at that moment, before its board writes run, so the `task.completed` feed event can never beat the waiter to the Done ring.
  - `Registry` with `add(worker)`, `remove(profile) -> Option<Worker>`, `idle_in(channel, goal: Option<&str>, kind: Option<&str>) -> Option<&Worker>` (longest idle first), `sent(profile, task)`, `view(task) -> Option<TaskView>`, `watch(task)`/`unwatch(task)` (count waiters), `collected(task) -> bool`, and `on_driver(profile, msg: FromDriver) -> Vec<Action>`.
  - `Action::{ Complete { profile, task, reply }, Fail { profile, task, reason }, Release { profile, task }, Woke(TaskId) }`. Rules: `TurnEnded{EndTurn|MaxTokens}` → `Complete` (state `completed`); `Refused`/`Exited` stop → `Fail` with the stop named; `Cancelled` → `Woke` only (the canceller already settled it); `Refused{task}` for a `Send` → `Release`; `Exited` → `Fail` for a busy task, then the worker is removed; `Status`/`Asked` → state only, `Woke`. Every settle also emits `Woke(task)`.
- Produces, manager (`mod.rs`): `pub struct Drivers` (`Arc`, built in `serve::run` unless driver workers are turned off), holding `Registry` in a `Mutex`, writers by profile, a `watch::Sender<u64>` bumped on every `Woke`, `Vb`, the socket dir.
  - `async fn start(&self, host: &Host, start: &workers::Start, tree: &worktree::Made) -> Result<String>`: `open_driver` under the lead with today's labels (`workspace`, `agent=<kind>`, `name`/`board=<profile>`, `channel`, `goal`, `started`) plus `driver=<socket>`; `connect_ready`; on failure close the pane; `add`; spawn the reader.
  - `async fn adopt(&self, host: &Host, terminals: &[Terminal])`: every `driver` terminal not in the registry is connected and added; a `Ready.open` task is marked busy. Called each glue pass (cheap when all are known).
  - `async fn dispatch(&self, profile: &str, task: &TaskId, text: &str) -> Result<bool>`: `Vb::claim` as the profile, then `ToDriver::Send`; false when the claim is refused.
  - `async fn cancel(&self, from: &str, task: &TaskId) -> Result<TaskView>`: `ToDriver::Cancel` to the busy worker, then `client.cancel(task, "cancelled by <from>")` (the principal's cancel, so the board reads canceled and nothing re-dispatches it); the record reads `canceled`.
  - `async fn wait(&self, task: &TaskId, within: Duration) -> TaskView`: `watch`es the task, returns at the first `Woke` that leaves it in an end state or `input-required`, or at `within` with the state then, and `unwatch`es. Falls back to the board (`client.thread`) when the registry does not know the task.
  - `async fn end(&self, host: &Host, profile: &str)`: close the driver's pane and remove it.
  - The reader task applies `on_driver` and runs each `Action` with `Vb`: `Complete` → `worktree::commits(lead_cwd, board/<profile>)`, `Vb::reply` with the full reply, `Vb::complete` with `result_line`. A socket that closes is `Exited { reason: "driver socket closed" }`.

- [ ] **Step 1: Failing tests**, registry (pure): `end_turn_completes_the_busy_task`, `exited_fails_the_busy_task_and_drops_the_worker` (Review Focus 3), `refused_send_releases`, `idle_in_prefers_the_goal_then_the_longest_idle`, `a_turn_end_for_a_settled_task_settles_nothing` (Review Focus 2, the replay half).
  Manager (fake runtime + `recording_vb` + real `agent::run` over `fake_acp.py`): `start_opens_a_labelled_driver_and_registers_it`, `dispatch_claims_then_sends_and_complete_writes_reply_then_result`, `wait_times_out_with_working_then_returns_the_reply` (Review Focus 1), `adopt_reconnects_and_settles_the_held_turn_once` (kill the manager mid-turn, a new manager `adopt`s the same socket; `complete` recorded once — Review Focus 2).
- [ ] **Step 2:** FAIL. **Step 3:** implement. **Step 4:** PASS + clippy.
- [ ] **Step 5:** Commit `Drivers: start, adopt, dispatch and settle headless workers`.

### Task 7: The glue hands ready tasks to drivers

**Files:**
- Modify: `crates/host/src/main.rs` + `serve.rs` (`ServeOptions.driver_workers`, default `true`, `--driver-workers=<bool>`/`AT_DRIVER_WORKERS`, build `Drivers`), `board/glue.rs`, `board/doorbell.rs`, `board/workers.rs`, `board/mod.rs` (`introduction`)

**Interfaces:**
- Consumes: `Drivers` (Task 6), `Terminal.driver` (Task 3).
- Changes, all only when `Glue.drivers` is `Some`:
  - `Doorbell::note`: a driver terminal is never a ring target. A `Ready` that would go to one (assigned to it, or the channel's idle worker) waits `To::Channel`; a `Mention` of a driver worker is dropped.
  - `Glue::work`: first, for each unserved `Ready`, `drivers.idle_in(channel, goal, wanted)` (or the assigned profile) → `dispatch`; then `plan_with` over what is left, but a `Start` whose kind is `hermes`/`agy` goes through `drivers.start` (then `dispatch` of its task) instead of `host.start_worker`. There is no cap on workers (#184, goal #4251), so a start never ends an idle driver to make room.
  - `retire` skips driver terminals; `end_goals` ends a goal's driver workers with it (`drivers.end`), and their trees go as `retire` does today (`clean` + `absorbed` → `worktree::remove`).
  - `done_by_worker`: a completion by a driver worker whose task a lead `collected` rings nothing; otherwise today's `Note::Done`.
  - `Host::greet` and introductions skip driver workers.
  - `board::introduction` for a lead, when drivers are on, gains one sentence: ``Hand work to a worker with `redil a2a send new "<what to do>" --wait 540`; it returns the worker's reply, or a task id for `redil a2a wait <id>`.`` (agent-facing, not channel copy).
  - `Glue::run` calls `drivers.adopt` before `catch_up`, and each pass before `work`.

- [ ] **Step 1: Failing tests** (`glue.rs` with `goal_host`, `recording_vb`, a `Drivers` over a fake driver socket):
  - `a_ready_task_goes_to_an_idle_driver_not_the_doorbell` (no `Call::Prompt`, a `claim --as <worker>` and a `Send`).
  - `two_ready_tasks_and_one_idle_driver_send_one` (Review Focus 4).
  - `a_hermes_start_opens_a_driver_and_a_claude_start_a_tui` (`Call::OpenDriver` vs `Call::CreateTab`+`StartAgent`).
  - `driver_workers_are_not_retired_after_a_task_but_end_with_their_goal`.
  - `a_collected_completion_does_not_ring_the_lead` and `an_uncollected_one_does` (Review Focus 1, ring half).
  - `with_drivers_off_nothing_changes`: the existing glue tests, built with `drivers: None`, pass untouched; parse tests `serve_args_default_to_driver_workers` and `driver_workers_false_turns_them_off`.
- [ ] **Step 2:** FAIL. **Step 3:** implement. **Step 4:** whole `cargo test -p redil` + clippy PASS.
- [ ] **Step 5:** Commit `Hand ready tasks to driver workers instead of ringing them`.

### Task 8: `a2a.sock` and `redil a2a`

**Files:**
- Create: `crates/host/src/a2a.rs` (pub); Modify: `lib.rs`, `main.rs`, `serve.rs` (bind after the mint socket, remove in `stop_serving`), `tests/lifecycle.rs`

**Interfaces:**
- Produces:
  - `pub fn socket_path() -> Result<PathBuf>` (`$XDG_RUNTIME_DIR/redil/a2a.sock`), bound like `pairing::bind_mint` (private dir, live/stale check, 0600); not bound when driver workers are off.
  - `pub async fn handle(drivers: &Drivers, host: &Host, req: LeadRequest) -> LeadReply`: `Send` resolves `from` to a bound lead terminal (no parent; else `Error`: "<from> is not a lead here"), creates the task with `Vb::create` as that lead (`for_profile` = `to` unless `"new"`; `goal` = the lead's goal label), then `wait(task, wait_s)` or returns at once with `submitted`. `Get` → `wait(task, 0)`. `Wait` → `wait(task, timeout_s)`. `Cancel` → `drivers.cancel`.
  - `pub async fn call(socket: &Path, req: &LeadRequest) -> Result<LeadReply>`: one line out, one line in.
  - CLI: `redil a2a send <to> <text> [--wait <s>] [--as <profile>]`, `get <task>`, `wait <task> [--timeout <s>]` (default 540), `cancel <task> [--as]`; `--as` defaults to `$BOARD_PROFILE`, missing both → exit 2 with a usage error; `--socket` overrides the path. Prints `task <id> <state>[ <worker>]` then the reply on the following lines; `Error` → stderr, exit 1.

- [ ] **Step 1: Failing tests**: `send_from_a_non_lead_is_refused_and_creates_nothing` (Review Focus 5, `recording_vb` shows no `create`), `send_new_creates_as_the_lead_with_its_goal`, `send_to_a_profile_names_it_with_for`, `send_without_wait_returns_submitted`; CLI parse tests (`Cli::try_parse_from`) for each subcommand and the `$BOARD_PROFILE` default; `lifecycle.rs`: `a2a_socket_is_removed_on_sigterm` (default flags).
- [ ] **Step 2:** FAIL. **Step 3:** implement. **Step 4:** whole workspace tests + clippy PASS.
- [ ] **Step 5:** Commit `redil a2a: send, get, wait and cancel over the host's socket`.

### Task 9: One goal end to end on devbox, the docs, the PR

**Files:**
- Modify: `docs/exec-plans/active/headless-workers.md` (status, measured timings), `docs/ARCHITECTURE.md` (the a2a socket and driver workers, a short paragraph), `AGENTS.md` only if a path's owner changed

- [ ] **Step 1:** On devbox, in a detached scratch worktree at this branch's head: `cargo build --release`; start `HC_SESSION=at-hw2-scratch` core, a scratch `vb serve` (as `board::served` does) with a scratch channel, and the scratch host (`--device-name-prefix at-dev-`, own `XDG_RUNTIME_DIR`/`XDG_STATE_HOME`, a free 127.0.0.1 port, pointed at the scratch core and board). The channel's worker is `hermes`.
- [ ] **Step 2:** Open a goal so the host starts a lead (claude). Tell the lead to hand one small change to a worker with `redil a2a send new … --wait 540`. Check: a `redil-agent-hermes` terminal under the lead (`hc list`), the board task created by the lead and claimed/completed by `<principal>+<worker>` with a commit in its result, the reply in the lead's turn, and no `Call::Prompt`/`hc send` to the worker in the host log. Repeat once with an `agy` worker.
- [ ] **Step 3:** Restart the scratch host while a worker is mid-turn; the task completes once after it comes back.
- [ ] **Step 4:** Measure (from the host log / board timestamps): task created → worker's first turn, and last turn → lead knowing; write both into the spec's "Measured", with today's ring path for comparison if the log has one.
- [ ] **Step 5:** Stop the scratch host, core and board; remove the scratch worktree, sockets and any `at-dev-*` device lines it made.
- [ ] **Step 6:** Update the docs; commit `Docs: driver workers and redil a2a`.
- [ ] **Step 7:** Push, open the PR with `forgejo-pr agent-terminal headless-workers-2 "Headless workers, phase 2: the host drives workers, redil a2a for leads" <body> --merge`; the body names the lines that are dead for driver workers (rings, `done_by_worker` for collected tasks, worker screen reads, `vb` in workers) and what phase 3 picks up.
