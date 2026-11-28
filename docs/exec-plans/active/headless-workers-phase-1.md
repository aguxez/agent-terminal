# Headless workers, phase 1: the driver and the ACP binding — implementation plan

> Historical plan. Antigravity headless support was removed. Follow the current [Antigravity policy](../../../AGENTS.md#antigravity-and-google-accounts) for any further work.

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** `redil agent hermes|agy` runs a harness headless over ACP, takes messages from the host on a unix socket in A2A shapes, reports status through OSC 7501, and prints a readable transcript to its terminal.

**Architecture:** A new crate `at-a2a` holds the A2A shapes and the host↔driver wire (the contract phase 2's host and phase 5's leads read into). The driver lives in `crates/host/src/agent/`: a JSON-RPC peer and ACP binding over any `AsyncRead`/`AsyncWrite` (so tests run in memory), a pure `Driver` state machine that turns host messages and binding events into effects, and `run` that wires the child process, the socket and stdout.

**Tech Stack:** Rust 2021, tokio (process, net, io-util, sync), serde/serde_json, clap. No new dependencies.

**Spec:** `docs/exec-plans/active/headless-workers.md` (phase 1 of "Phases").

## Global Constraints

- No `unwrap()`/`expect()` outside tests and `main` startup; no `unsafe`.
- `cargo clippy --all-targets -- -D warnings` and `cargo test` pass for `at-a2a` and `redil`.
- Comments only for a non-obvious why; no TODOs, no commented-out code.
- Commit after every verified step; scratch notes in `PROGRESS-headless-workers.md` (gitignored).
- Devbox: never send to herdr session `pi` or core session `at-phone`. Live checks use `HC_SESSION=at-hw-scratch`, stopped after (`HC_SESSION=at-hw-scratch hc server stop`). Nothing binds a TCP port; the driver's socket is a unix socket, mode 0600.
- No copy the host writes into a channel. The transcript is the driver's own terminal output (the raw view), not channel copy.
- Task ids are board task ids (`TaskId(String)`); no store beside the board.

## Review Focus

1. The harness exits mid-turn: the host must hear the turn ended (stop `exited`), status goes `error`, nothing hangs. Test in Task 4.
2. The host disconnects mid-turn and reconnects: the reply produced while it was away is delivered on reconnect, and `Ready` says which task is open in what state. Test in Task 5.
3. A `Send` for another task while one is open: refused, nothing typed to the harness. Test in Task 4.
4. An answer for a question that is not pending (stale, wrong id, after cancel): ignored, nothing sent to the harness. Test in Task 4.
5. Agent text or a session id with ESC, BEL or `:` must not break the 7501 record or the transcript. Test in Task 2 and Task 6.

---

### Task 1: `at-a2a`, the shapes and the wire

**Files:**
- Create: `crates/a2a/Cargo.toml`, `crates/a2a/src/lib.rs`, `crates/a2a/src/task.rs`, `crates/a2a/src/wire.rs`
- Modify: `Cargo.toml` (workspace member `crates/a2a`, dependency `at-a2a = { path = "crates/a2a" }`), `AGENTS.md` layout table (owner: orchestrator)

**Interfaces:**
- Produces (`at_a2a`):
  - `TaskId(pub String)`, serde transparent.
  - `TaskState { Submitted, Working, InputRequired, Completed, Failed, Canceled }`, serde `kebab-case` (`"input-required"`).
  - `Role { User, Agent }`; `Part { Text { text: String }, Data { data: serde_json::Value } }` tagged `kind`; `Message { message_id: String, task: TaskId, role: Role, parts: Vec<Part> }`; `Artifact { artifact_id: String, name: String, parts: Vec<Part> }`.
  - `Question { id: String, title: String, options: Vec<Choice> }`, `Choice { id: String, label: String, allow: bool }`.
  - `StopReason { EndTurn, Cancelled, Refused, MaxTokens, Exited }`, serde `snake_case`.
  - `ToDriver` tagged `type`, `snake_case`: `Send { task: TaskId, message: Message }`, `Answer { question: String, choice: String }`, `Cancel { task: TaskId }`.
  - `FromDriver` tagged `type`: `Ready { harness: String, session: String, open: Option<Open> }` with `Open { task: TaskId, state: TaskState }`; `Status { task: TaskId, state: TaskState }`; `Asked { task: TaskId, question: Question }`; `TurnEnded { task: TaskId, stop: StopReason, reply: Message }`; `Refused { task: TaskId, reason: String }`; `Exited { reason: String }`.
    > Since the final review: `Open` also carries `question: Option<Question>` (the pending question, omitted when none) so a host that reconnects can answer it.
  - `fn encode(msg: &impl Serialize) -> Result<String, serde_json::Error>` (one line, `\n` appended); `fn decode<T: DeserializeOwned>(line: &str) -> Result<T, serde_json::Error>`.

- [ ] **Step 1: Write the failing tests** in `wire.rs`:
  - `send_round_trips`: encode `ToDriver::Send` → the line ends with `\n`, contains `"type":"send"`, decodes back equal.
  - `turn_ended_reads_from_fixture`: decode `{"type":"turn_ended","task":"42","stop":"end_turn","reply":{"message_id":"m1","task":"42","role":"agent","parts":[{"kind":"text","text":"ok"}]}}` → `TurnEnded` with `stop == StopReason::EndTurn`.
  - `input_required_is_kebab`: `serde_json::to_string(&TaskState::InputRequired) == "\"input-required\""`.
- [ ] **Step 2:** `cargo test -p at-a2a` → FAIL (types missing).
- [ ] **Step 3:** Implement the types and `encode`/`decode`; derive `Debug, Clone, PartialEq, Eq, Serialize, Deserialize` (no `Eq` where `serde_json::Value` is held).
- [ ] **Step 4:** `cargo test -p at-a2a && cargo clippy -p at-a2a --all-targets -- -D warnings` → PASS.
- [ ] **Step 5:** Commit `Add at-a2a: the A2A shapes and the host-driver wire`.

### Task 2: OSC 7501 from the driver, checked against core

**Files:**
- Create: `crates/host/src/agent/mod.rs`, `crates/host/src/agent/osc.rs`
- Modify: `crates/host/src/lib.rs` (`pub mod agent;`), `crates/host/Cargo.toml` (`at-a2a.workspace = true`)

**Interfaces:**
- Produces: `enum OscState { Idle, Working, Blocked, Error }`; `fn record(state: OscState, app: &str, session: Option<&str>, kind: Option<&str>) -> String` returning `ESC ] 7501 ; <fields> ESC \`. The app is `redil-agent/<harness>` so `hc::agent_of` (which matches known names inside `app`) still finds the harness.
  > Measured form (Task 2, superseding the line above): `record(state, app, kind)` takes no session; the app is `redil-agent-<harness>` and no `id` is written. See the spec's "Measured" section; the session reaches the host via `FromDriver::Ready`.

- [ ] **Step 1: Find the exact field syntax on a scratch core.** On devbox, in a scratch dir:
  `HC_SESSION=at-hw-scratch hc run --bg -- sh -c 'printf "\033]7501;state=working:app=redil-agent/hermes:id=s-1\033\\\\"; sleep 30'`, then `HC_SESSION=at-hw-scratch hc get <t> --json`.
  Expected: `status.state == "working"`, `status.app == "redil-agent/hermes"`, `status.id == "s-1"`. If not, try the root-record form the hc binary's query string implies (`7501;?:states=…` → fields `k=v` joined by `:`) until `hc get` reads all three, and record the form in `PROGRESS-headless-workers.md`. Then `hc kill <t>` and `HC_SESSION=at-hw-scratch hc server stop`.
  > Found: only the root form sets the status, `7501;state=working:app=redil-agent-hermes`; `app=redil-agent/hermes` drops it and `id=s-1` files a separate record, so neither is written (spec, "Measured").
- [ ] **Step 2: Write the failing tests** in `osc.rs`:
  - `working_record`: `record(OscState::Working, "redil-agent/hermes", Some("s-1"), None)` equals the form found in Step 1, byte for byte.
    > As built: `record(OscState::Working, "redil-agent-hermes", None)` is `ESC ]7501;state=working:app=redil-agent-hermes ESC \` (the measured form; no session, no `/`).
  - `blocked_carries_kind`: `Blocked` with `Some("permission")` contains `state=blocked` and `kind=permission`.
  - `unsafe_bytes_are_dropped`: a session `"a:b\x1b\x07c"` yields a record with no ESC or BEL inside the payload and no extra `:` field (characters other than `[A-Za-z0-9._/-]` removed from values).
- [ ] **Step 3:** `cargo test -p redil agent::osc` → FAIL.
- [ ] **Step 4:** Implement `record`; `Error` writes `state=error`.
- [ ] **Step 5:** Tests and clippy pass. Commit `Driver reports its state through OSC 7501`.

### Task 3: JSON-RPC peer and the ACP binding

**Files:**
- Create: `crates/host/src/agent/jsonrpc.rs`, `crates/host/src/agent/acp.rs`

**Interfaces:**
- Produces:
  - `enum Event { Text(String), Tool { id: String, title: String, status: Option<String> }, Permission { request: serde_json::Value, question: at_a2a::Question }, TurnEnded(at_a2a::StopReason), Exited(String) }` in `acp.rs` (the binding's events; later bindings emit the same enum, which moves to `agent/binding.rs` in phase 3).
  - `struct Acp` with `async fn start<R, W>(reader: R, writer: W, cwd: &Path, resume: Option<&str>, model: Option<&str>) -> anyhow::Result<(Acp, String /*session*/, mpsc::Receiver<Event>)>` where `R: AsyncRead + Unpin + Send + 'static`, `W: AsyncWrite + Unpin + Send + 'static`.
  - `Acp::prompt(&self, text: &str) -> anyhow::Result<()>`: sends `session/prompt` and returns at once; its response arrives later as `Event::TurnEnded` (`stopReason` mapped: `end_turn`, `cancelled`, `refusal`→`Refused`, `max_tokens`).
  - `Acp::answer(&self, request: serde_json::Value, choice: &str) -> anyhow::Result<()>`: replies `{"outcome":{"outcome":"selected","optionId":choice}}` to that request id.
  - `Acp::cancel(&self) -> anyhow::Result<()>`: notification `session/cancel {sessionId}`.
- Wire facts (measured 2026-11-27, see spec): `initialize {protocolVersion:1, clientCapabilities:{fs:{readTextFile:false,writeTextFile:false},terminal:false}}`; `session/new {cwd, mcpServers:[]}` → `sessionId`; resume is `session/load {sessionId, cwd, mcpServers:[]}` (both harnesses advertise `loadSession`); updates arrive as `session/update` with `update.sessionUpdate` in `agent_message_chunk` (`content.text`), `tool_call`/`tool_call_update` (`toolCallId`, `title`, `status`), others ignored; approval is the request `session/request_permission {options:[{optionId,name,kind}], toolCall:{title}}`, `allow` = `kind` starts with `allow`. Any other request from the agent is answered with JSON-RPC error `-32601`.
- Model: if `session/new`'s result has a `configOptions` entry with `category == "model"`, send `session/set_config_option {sessionId, configId: <its id>, value: model}`; else if it has `models.availableModels`, send `session/set_model {sessionId, modelId: model}`; else fail `start` with "this harness takes no model over ACP". Verified live in Task 7.

- [ ] **Step 1: Write the failing tests** in `acp.rs`, each against an in-memory fake agent (`tokio::io::duplex`) written in the test module that answers `initialize`, `session/new` (`"sessionId":"s1"`), `session/load`, and `session/prompt` per test:
  - `start_returns_the_session`: session is `"s1"`; the fake saw `initialize` then `session/new` with the given cwd.
  - `resume_loads_instead_of_new`: `resume: Some("s0")` → the fake saw `session/load` with `"sessionId":"s0"`, no `session/new`.
  - `a_prompt_streams_text_then_ends`: fake sends two `agent_message_chunk` (`"he"`, `"llo"`) then answers the prompt with `end_turn` → events `Text("he")`, `Text("llo")`, `TurnEnded(EndTurn)` in order.
  - `permission_is_asked_and_answered`: fake sends `session/request_permission` id 7 with options `allow_once`/`deny` → `Event::Permission` whose question has two choices, `allow_once` with `allow: true`; `answer(request, "allow_once")` → the fake receives `{"id":7,"result":{"outcome":{"outcome":"selected","optionId":"allow_once"}}}`.
  - `unknown_agent_request_gets_method_not_found`: fake sends `fs/read_text_file` id 9 → receives error code `-32601`.
  - `closed_stream_is_exited`: fake drops its end mid-turn → `Event::Exited(_)`.
  - `model_goes_by_config_option`: `session/new` result with `configOptions:[{"id":"model","category":"model"}]` and `model: Some("m")` → fake saw `session/set_config_option` with `value:"m"`.
- [ ] **Step 2:** Run → FAIL.
- [ ] **Step 3:** Implement `jsonrpc.rs`: `Peer` with a writer task, a reader task routing responses to pending `oneshot`s by id, and incoming requests/notifications to an `mpsc`; then `acp.rs` over it.
- [ ] **Step 4:** Tests and clippy pass. Commit `ACP binding for headless Hermes and agy`.

### Task 4: The driver state machine

**Files:**
- Create: `crates/host/src/agent/driver.rs`

**Interfaces:**
- Consumes: `at_a2a::{ToDriver, FromDriver, TaskId, TaskState, Message, Part, Role, StopReason}`, `acp::Event`, `osc::OscState`.
- Produces:
  - `enum Effect { Prompt(String), Answer { request: serde_json::Value, choice: String }, CancelTurn, ToHost(FromDriver), Osc(OscState, Option<&'static str>), Transcript(String) }`.
  - `struct Driver` with `fn new(harness: &str, session: &str) -> Self`, `fn on_host(&mut self, msg: ToDriver) -> Vec<Effect>`, `fn on_event(&mut self, event: Event) -> Vec<Effect>`, `fn ready(&self) -> FromDriver` (the `Ready` to send on each new connection).
- Rules:
  - `Send` with no open task: open it, emit `Prompt(text of its Text parts joined by "\n")`, `ToHost(Status{working})`, `Osc(Working)`, `Transcript("› " + text)`.
  - `Send` for the open task while idle between turns (follow-up): same as above. While a turn runs: `Refused { reason: "a turn is running" }`. For another task while one is open: `Refused { reason: "busy with task <id>" }`.
  - `Event::Text` appends to the turn's reply; `Event::Tool` emits a transcript line only.
  - `Event::Permission`: keep it pending under a question id the driver mints (`q<n>`), emit `ToHost(Asked)`, `ToHost(Status{input-required})`, `Osc(Blocked, Some("permission"))`.
  - `Answer` for the pending question id: `Answer{request, choice}`, `Status{working}`, `Osc(Working)`; any other id: no effect.
  - `Cancel` for the open task while a turn runs: `CancelTurn`; pending question dropped.
  - `Event::TurnEnded(stop)`: `ToHost(TurnEnded{task, stop, reply})` with the reply as one `Text` part, `Osc(Idle)`; the task stays open for follow-ups (the host closes it in phase 2 by sending nothing more; a new task's `Send` replaces it once idle).
  - `Event::Exited(reason)`: if a turn runs, `TurnEnded{stop: Exited}` first; then `ToHost(Exited{reason})`, `Osc(Error)`.

- [ ] **Step 1: Write the failing tests** (pure, no I/O), one per rule above, including the Review Focus ones: `second_task_is_refused_and_not_prompted`, `send_mid_turn_is_refused`, `stale_answer_does_nothing`, `answer_after_cancel_does_nothing`, `exit_mid_turn_ends_the_turn_then_exits`, `follow_up_reuses_the_open_task`, `reply_joins_text_chunks`.
- [ ] **Step 2:** Run → FAIL.
- [ ] **Step 3:** Implement `Driver`.
- [ ] **Step 4:** Tests and clippy pass. Commit `Driver state machine: host messages and harness events to effects`.

### Task 5: The socket, the host side's client, and holding replies while the host is away

**Files:**
- Create: `crates/host/src/agent/socket.rs`, `crates/host/src/agent/client.rs`

**Interfaces:**
- Produces:
  - `struct Outbox` in `socket.rs`: `fn push(&mut self, msg: FromDriver)`, `fn drain(&mut self) -> Vec<FromDriver>`: messages produced while no host is connected are kept (bounded at 256; past that the oldest `Status` messages go first, `TurnEnded`/`Asked`/`Exited` are never dropped).
  - `async fn listen(path: &Path) -> anyhow::Result<UnixListener>`: removes a stale socket file, binds, sets mode 0600.
  - `struct DriverClient` in `client.rs`: `async fn connect(path: &Path) -> anyhow::Result<Self>`, `async fn send(&mut self, msg: &ToDriver) -> anyhow::Result<()>`, `async fn next(&mut self) -> anyhow::Result<Option<FromDriver>>`. Phase 2's host uses it.
- One host connection at a time; a new connection replaces the old one. On each connection the driver writes `Driver::ready()` first, then `Outbox::drain()`.

- [ ] **Step 1: Write the failing tests:**
  - `outbox_keeps_turn_ended_when_full`: push 300 `Status` then one `TurnEnded` → `drain` has 256 items and ends with the `TurnEnded`.
  - `socket_is_private`: `listen` on a temp path → file mode `0o600`.
  - `client_round_trips` (tokio test): a listener task echoes a `Ready` then reads one line; `DriverClient` receives `Ready` and its `send(Cancel)` arrives as the `cancel` line.
- [ ] **Step 2:** Run → FAIL. **Step 3:** Implement. **Step 4:** Tests and clippy pass.
- [ ] **Step 5:** Commit `Driver socket, its client, and replies held while the host is away`.

### Task 6: The transcript

**Files:**
- Create: `crates/host/src/agent/transcript.rs`

**Interfaces:**
- Produces: `fn line(kind: Line, text: &str) -> String` with `enum Line { You, Agent, Tool, Asked, Note }`; prefixes `› `, `‹ `, `• `, `? `, `· `; control characters (C0 except `\n`, and DEL) removed; multi-line text indented two spaces after the first line. The driver's `Transcript` effects go through it.

- [ ] **Step 1: Failing tests:** `agent_text_is_prefixed`, `escapes_are_removed` (input `"a\x1b]7501;state=idle\x1b\\b"` → no ESC in output), `lines_are_indented`.
- [ ] **Step 2–4:** Run → FAIL, implement, pass.
- [ ] **Step 5:** Commit `Driver transcript for the raw view`.

### Task 7: `redil agent`, end to end

**Files:**
- Create: `crates/host/src/agent/run.rs`
- Modify: `crates/host/src/main.rs` (subcommand `Agent(AgentArgs)`), `crates/host/src/agent/mod.rs`

**Interfaces:**
- Consumes: everything above.
- Produces: `struct AgentOptions { harness: Harness, socket: PathBuf, cwd: PathBuf, model: Option<String>, resume: Option<String>, command: Vec<String> }`, `enum Harness { Hermes, Agy }`, `pub async fn run(options: AgentOptions) -> anyhow::Result<()>`.
  CLI: `redil agent <hermes|agy> --socket <path> --cwd <dir> [--model <m>] [--resume <session>] [-- <command…>]`; the default command is `hermes acp` / `agy acp`. The child's stderr goes to `<socket>.log`.
- `run` loop (`tokio::select!`): host lines → `Driver::on_host`; binding events → `Driver::on_event`; effects → binding calls, the socket or `Outbox`, and stdout (OSC records and transcript lines). The driver exits 0 when the child exits, after writing `Exited`.

- [ ] **Step 1: Failing integration test** `crates/host/tests/agent_driver.rs`: start `run` in-process with `command` = `["python3", "-I", "<fixture>"]`, where `crates/host/tests/fixtures/fake_acp.py` is a 40-line ACP agent (initialize, session/new, a prompt answered with `"pong"` then `end_turn`); connect `DriverClient`; expect `Ready{harness:"hermes", session:"s1", open:None}`; send `Send{task:"7", text "ping"}`; expect `Status{working}` then `TurnEnded{stop:EndTurn, reply text "pong"}`.
- [ ] **Step 2:** Run → FAIL. **Step 3:** Implement `run` and the subcommand. **Step 4:** Test and clippy pass. Commit `redil agent: a headless worker driver over ACP`.
- [ ] **Step 5: Live, Hermes (Mac, scratch dir).** `cargo run -p redil -- agent hermes --socket $TMPDIR/hw-hermes.sock --cwd <scratch>`; from a second shell a 15-line python client sends `Send{task:"1","Remember walrus. Reply only: ok"}`, then `Send{task:"1","What word? One word."}`. Expected: replies `ok`, `walrus`; the driver's terminal shows the transcript; a write-file prompt yields `Asked`, and answering `allow_once` writes the file.
- [ ] **Step 6: Live, agy on a scratch core (devbox).** `HC_SESSION=at-hw-scratch hc run --bg -- <worktree>/target/debug/redil agent agy --socket /tmp/hw-agy.sock --cwd <scratch> --model <first id from agy models>`; drive it with the same client; `HC_SESSION=at-hw-scratch hc get <t> --json` reads `working` during the turn and `idle` after, `app` `redil-agent/agy`, `id` the session. Kill the client mid-turn, reconnect: `Ready.open` names task 1 and the reply arrives. Then `hc kill`, `HC_SESSION=at-hw-scratch hc server stop`, remove the scratch dir.
  > Measured form (for `app` and `id` above): `app` reads `redil-agent-agy` and core has no root `status.id`; the session is checked in `Ready.session` instead (see the spec's "Measured" section).
- [ ] **Step 7:** Commit any fix from the live runs, each with its test.

### Task 8: Pull request

- [ ] **Step 1:** In the worktree: `cargo clippy --all-targets -- -D warnings && cargo test` (whole workspace) → PASS.
- [ ] **Step 2:** Update the spec's Status to `implementing (phase 1 merged)` and record the 7501 form found in Task 2 under "Measured".
- [ ] **Step 3:** `git push -u origin headless-workers`; write the PR body (what, why, how it was verified live, the lines of host glue this does not remove yet, end with the attribution line) to `$TMPDIR/hw-pr1.md`; `scp` it to devbox; `ssh devbox forgejo-pr agent-terminal headless-workers "Headless workers, phase 1: the driver and the ACP binding" /tmp/hw-pr1.md --merge` → `merged True <sha>` (Miguel asked for merge as we go, 2026-11-27).
- [ ] **Step 4:** `git -C ../redil pull` on `main`; the next phase's plan starts from that `main` in a fresh branch.
