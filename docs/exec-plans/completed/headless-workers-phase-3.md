# Headless workers, phase 3: Codex and Claude bindings — implementation plan

Status: shipped (#189 `d6ea460`, governed access #187 `00856ba`); the unticked boxes below are the plan as written, not open work

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** `redil agent codex` and `redil agent claude` run their harness headless (Codex `app-server`, Claude `-p` stream-json with the control protocol) behind the same driver core and socket as Hermes, and the host hands a channel's Codex workers to drivers by default, Claude's when asked.

**Architecture:** The driver core (`agent/driver.rs`) already reads protocol-neutral events; only `run.rs` knows it is ACP. A `Session` enum over three bindings (`Acp`, `Codex`, `Claude`) gives `run.rs` one `prompt`/`answer`/`decline`/`cancel` surface and one `Event` stream, so the host side (`Drivers`, the registry, `a2a`) does not change. Codex rides the existing `jsonrpc::Peer`; Claude's stream-json is not JSON-RPC and gets its own line reader. Which kinds become drivers moves from a hard-coded `kind == "hermes"` to a serve option.

**Tech Stack:** Rust 2021, tokio, serde/serde_json, clap. No new dependencies.

**Spec:** `docs/exec-plans/active/headless-workers.md` (phase 3; "Measured", "Approvals", "Goal access", "Left to the builder"). Phases 1–2: `docs/exec-plans/completed/headless-workers-phase-1.md`, `docs/exec-plans/completed/headless-workers-phase-2.md`. Driver access for Hermes: #187 (00856ba), whose pieces this plan reuses: `hc::DriverLaunch`, `Drivers::start_governed`, `Host::driver_launch`, `drivers::headless_args`, `AT_GUARD_TASK_FILE`, the host's hard-line hold.

## Measured for this plan (2026-11-27, this Mac: Codex 0.172.0, Claude Code 2.1.332; devbox has Codex 0.171.0, Claude 2.1.332)

Codex `app-server` over stdio, JSON-RPC 2.0 lines:

- `initialize {clientInfo:{name,version}}` → result; then notify `initialized`.
- `thread/start {cwd, approvalPolicy:"on-request", approvalsReviewer:"auto_review", sandbox:"workspace-write", model?}` → `result.thread.id`. That triple is what `--approve-for-me` means ("route approval requests through automatic review using the workspace-write sandbox"). With it, `touch probe.txt` ran and no server request reached the client. `thread/resume {threadId, …same}` continues a thread.
- `turn/start {threadId, input:[{type:"text",text}]}` → `result.turn.id`. `turn/interrupt {threadId, turnId}` cancels it.
- Notifications: `item/started`/`item/completed` with `item.type` `userMessage`, `agentMessage` (`phase` `commentary` or `final_answer`, whole `text` on completed), `commandExecution` (`command`, `id`), and others; `item/agentMessage/delta`; `thread/status/changed` (`active` / `idle` / `systemError`); `turn/completed {turn:{status:"completed"|"failed"|"interrupted", error?}}`; `error {error:{message}, willRetry}`. A refused model gave `turn/completed` with `status:"failed"` and the error's message. A second `turn/start` on the same thread remembered the first.
- Server requests a client can get: `item/commandExecution/requestApproval`, `item/fileChange/requestApproval`, `item/permissions/requestApproval`, `item/tool/requestUserInput`, `mcpServer/elicitation/request`, legacy `execCommandApproval`/`applyPatchApproval`. Command and file approvals answer `{"decision":"accept"|"decline"|"cancel"}`.
- Lots of noise to ignore: `mcpServer/startupStatus/updated`, `hook/*`, `account/*`, `thread/tokenUsage/updated`, `warning`.

Claude `claude -p --input-format stream-json --output-format stream-json --verbose --permission-prompt-tool stdio`, one JSON object per line each way:

- Client first sends `{"type":"control_request","request_id":"<id>","request":{"subtype":"initialize"}}` → `{"type":"control_response","response":{"subtype":"success","request_id":"<id>",…}}`.
- A turn: `{"type":"user","message":{"role":"user","content":"<text>"}}`. Out: `system/init` (`session_id`, once per turn), `assistant` (`message.content[]`: `text`, `tool_use {id,name,input}`, `thinking`), `user` (`tool_result`), `result {subtype:"success"|"error_*", is_error, stop_reason, result, session_id}`. A second user line on the same process remembered the first.
- Approval: `{"type":"control_request","request_id":R,"request":{"subtype":"can_use_tool","tool_name","input","description",…}}`, answered `{"type":"control_response","response":{"subtype":"success","request_id":R,"response":{"behavior":"allow","updatedInput":<input>}}}` (ran the tool) or `{"behavior":"deny","message":"<why>"}`. Cancel is a client `control_request` `{"subtype":"interrupt"}`.
- `--permission-prompts host` without `--permission-prompt-tool stdio` denied the tool without asking (`system/permission_denied`): the stdio tool is required.
- Noise: `system/hook_*`, `system/thinking_tokens`, `rate_limit_event`.

## Global Constraints

- No `unwrap()`/`expect()` outside tests and `main` startup; no `unsafe`.
- `cargo clippy --all-targets -- -D warnings` and `cargo test` pass for `at-a2a` and `redil` on devbox (the reference toolchain; this Mac flags `board/log.rs:508` and fails 3 host tests that are not ours).
- Comments only for a non-obvious why; no TODOs, no commented-out code. Name the data shape first; pure parsing, I/O at the edges.
- Commit after every verified step; scratch notes in `PROGRESS-headless-workers-3.md` (gitignored).
- No `at-proto`, app or host-copy change. The host side of phase 2 (`Drivers`, registry, `a2a.sock`, `redil a2a`) keeps its interfaces.
- Each harness keeps today's approval behaviour (spec, "Approvals"). With no goal terms: Codex workers start with `--approve-for-me`, so the Codex driver opens threads with `approvalPolicy:"on-request"`, `approvalsReviewer:"auto_review"`, `sandbox:"workspace-write"`; Claude workers run on the user's settings, so the Claude driver passes no permission mode, only `--permission-prompt-tool stdio`.
- Under a goal's terms a driver carries the preset its TUI would (spec, "Goal access"; `crates/codex/src/lib.rs` and `crates/claude/src/lib.rs` `launch`). Codex: the preset's `CODEX_HOME` env, `codex -c features.hooks=true app-server` (a global flag goes before the subcommand, as `hermes --yolo acp` had to), and thread params from the access: Branch = the `--approve-for-me` triple above, Full = `approvalPolicy:"never"`, `sandbox:"danger-full-access"`. Claude: the preset's `--permission-mode <acceptEdits|bypassPermissions> --settings <preset file>` on the `claude -p` line. Ask stays a TUI for every harness. Only Hermes needs a preset home per agent (one gateway owner per home); a Codex or Claude driver runs its hooks in its own process, which Task 5 checks.
- Default driver kinds: `hermes,codex`. Claude stays a TUI by default for the same reason agy does: whatever its allow rules do not cover asks, and a driver's question has nowhere to go until phase 4. `--driver-kinds` (env `AT_DRIVER_KINDS`) widens or narrows it; `--driver-workers=false` still turns drivers off.
- The guard and the hard-line hold are already per task (#187): the host sets `AT_GUARD_TASK_FILE` for every governed driver and holds a task whose turn ended after a refusal of it. A binding only has to let the harness run its hook; it never reads the refusal itself.
- A binding never guesses state from text: turn ends, stop reasons and approvals come from the protocol's own messages.
- Devbox: never send to herdr session `pi` or core session `at-phone`; every `hc` call carries `HC_SESSION=at-hw3-scratch`; the scratch host runs with `--device-name-prefix at-dev-`, its own `XDG_RUNTIME_DIR`/`XDG_STATE_HOME`, `127.0.0.1` only; never pair against the real host; stop everything you started.

## Review Focus

1. A Codex turn that fails (unsupported model, `systemError`) ends with `turn/completed` `status:"failed"`: the task must fail with Codex's error message, not complete with an empty reply. Test in Task 2.
2. Codex's `commentary` messages ("I will run the command.") must not become the reply; the reply is the `final_answer` text. A turn with no `final_answer` replies with the last `agentMessage` text. Test in Task 2.
3. A Claude `control_request` that arrives while no turn runs, or after a cancel, gets a deny response (the process waits on every request it sends). Test in Task 3, through the driver's existing decline path.
4. The harness exits mid-turn (Claude's process dies, Codex's app-server closes stdout): one `Exited` with a reason that names the harness and the log path, and the host fails the busy task (phase 2's path). Tests in Tasks 2 and 3.
5. Unknown message kinds and noise (`mcpServer/startupStatus/updated`, `rate_limit_event`, `system/hook_*`, a new `item.type`) are skipped and never end a turn or reach the host. Fixture tests in Tasks 2 and 3 feed a captured log with them in.

---

### Task 1: One binding surface for the run loop

**Files:**
- Create: `crates/host/src/agent/binding.rs`
- Modify: `crates/host/src/agent/mod.rs`, `agent/acp.rs` (move `Event` out), `agent/driver.rs` (import), `agent/run.rs`, `crates/host/src/main.rs` (`HarnessArg`)

**Interfaces:**
- Produces:
  - `binding::Event` (moved from `acp`, same variants) plus `Event::Note(String)`: text for the transcript only, never the reply. `Driver::on_event(Event::Note(t))` → `[Effect::Transcript(Line::Agent, t)]`, nothing else.
  - `pub enum Session { Acp(Acp), Codex(Codex), Claude(Claude) }` with `async fn prompt(&self, text: &str) -> Result<()>`, `answer(&self, request: Value, choice: &str)`, `decline(&self, request: Value)`, `cancel(&self)`, each forwarding to its binding.
  - `pub struct Started { session: Session, id: String, events: mpsc::Receiver<Event> }` and `pub async fn start(harness: Harness, stdout: ChildStdout, stdin: ChildStdin, options: &AgentOptions) -> Result<Started>`.
  - `Harness::{Hermes, Agy, Codex, Claude}`; `Harness::command(self) -> Vec<String>`: `[hermes, acp]`, `[agy, acp]`, `[codex, app-server]`, `[claude, -p, --input-format, stream-json, --output-format, stream-json, --verbose, --permission-prompt-tool, stdio]` then `--model <id>` and `--resume <id>` for Claude only (Codex and ACP take them on the wire). `AgentOptions.command` still overrides the whole line (tests).
  - `HarnessArg::{Hermes, Agy, Codex, Claude}`.
  Tasks 2 and 3 fill `Codex`/`Claude`; this task adds them as types whose `start` returns `Err("not built yet")` so it compiles alone.

- [ ] **Step 1: Failing tests**: `binding.rs`: `claude_command_carries_the_stdio_prompt_tool_model_and_resume`, `codex_command_is_app_server`, `acp_commands_are_unchanged`; `driver.rs`: `a_note_is_transcript_only` (after a send, `Note("thinking")` gives one `Transcript` effect and the turn's reply stays empty); `main.rs`: `agent_takes_codex_and_claude` (`Cli::try_parse_from`).
- [ ] **Step 2:** `cargo test -p redil agent::` → FAIL.
- [ ] **Step 3:** Implement; `run.rs` holds a `Session` instead of an `Acp` and calls `binding::start`. The existing `tests/agent_driver.rs` over `fake_acp.py` must pass unchanged.
- [ ] **Step 4:** `cargo test -p redil && cargo clippy -p redil --all-targets -- -D warnings` → PASS.
- [ ] **Step 5:** Commit `Driver: one binding surface for ACP, Codex and Claude`.

### Task 2: The Codex app-server binding

**Files:**
- Create: `crates/host/src/agent/codex.rs`, `crates/host/tests/fixtures/codex/turn.jsonl`, `codex/failed.jsonl`, `crates/host/tests/fixtures/fake_codex.py`
- Modify: `agent/binding.rs`, `crates/host/tests/agent_driver.rs`

**Interfaces:**
- Consumes: `jsonrpc::Peer` (`call`, `notify`, `respond`, `Incoming`), `binding::Event`.
- Produces: `pub struct Codex { peer: Peer, thread: String, turn: Arc<Mutex<Option<String>>>, asked: Asked }` with `pub async fn start<R, W>(reader: R, writer: W, cwd: &Path, resume: Option<&str>, model: Option<&str>) -> Result<(Codex, String, mpsc::Receiver<Event>)>` (the `String` is the thread id, the session id `Ready` carries) and the four `Session` methods:
  - `prompt` → `turn/start`, keeps `result.turn.id`.
  - `cancel` → `turn/interrupt {threadId, turnId}`; nothing when no turn runs.
  - `answer(request, choice)` → `{"decision":"accept"}` for an `allow` choice, `{"decision":"decline"}` otherwise; `decline` → `{"decision":"cancel"}`; both only while the request is still asked (as `Acp`).
- Event mapping (pure `fn read(incoming: &Incoming, final_seen: &mut bool) -> Vec<Event>`):
  - `item/completed` `agentMessage`: `phase:"final_answer"` → `Text(text)`; any other phase → `Note(text)`. At `turn/completed`, if no `final_answer` came this turn, the last `agentMessage` text is sent as `Text` before `TurnEnded` (Review Focus 2).
  - `item/started` `commandExecution` → `Tool { id, title: command, status: Some("running") }`; its `item/completed` → same id, `status: Some("completed"|"failed")` from the item's status. `fileChange` likewise, title `edit <first path>`.
  - `turn/completed`: `completed` → `TurnEnded(EndTurn)`; `interrupted` → `TurnEnded(Cancelled)`; `failed` → `Text(<error.message>)` when no text came, then `TurnEnded(Refused)` (Review Focus 1).
  - Server requests `item/commandExecution/requestApproval` and `item/fileChange/requestApproval` → `Permission` with options `accept` (allow, "Allow") and `decline` ("Deny"), title the command or `Edit <paths>`; any other server request is answered `METHOD_NOT_FOUND` at once and logged.
  - Reader end → `Exited("codex app-server closed")`. Everything else is ignored.

- [ ] **Step 1: Capture fixtures.** On this Mac, run the probe from "Measured" with a `touch` turn and a refused-model turn, keep only the lines the binding reads plus one of each noise kind, and replace paths and ids with stable ones: `codex/turn.jsonl` (commentary, command, final answer, completed) and `codex/failed.jsonl` (`systemError`, `error`, `turn/completed` failed).
- [ ] **Step 2: Failing tests** (`codex.rs`, over the fixtures through a duplex pipe as `acp.rs` tests do): `a_turn_reads_as_tool_then_final_text_then_end`, `commentary_is_a_note_not_the_reply`, `a_turn_without_a_final_answer_replies_with_its_last_message`, `a_failed_turn_is_refused_with_codexs_message`, `noise_is_ignored`, `thread_start_says_approve_for_me` (the recorded `thread/start` params hold `approvalPolicy:"on-request"`, `approvalsReviewer:"auto_review"`, `sandbox:"workspace-write"`, `cwd`, and `model` only when given), `resume_uses_thread_resume`, `an_approval_is_a_permission_and_allow_accepts`, `an_unknown_server_request_is_refused_not_hung`, `interrupt_names_the_running_turn`. `tests/agent_driver.rs`: `codex_driver_round_trips_a_turn` (the real `agent::run` with `command = [python3, fake_codex.py]`: `Ready{harness:"codex"}`, `Send`, `TurnEnded{EndTurn}` with the fake's final text) and `codex_exiting_mid_turn_reports_exited` (Review Focus 4).
- [ ] **Step 3:** `cargo test -p redil codex` → FAIL.
- [ ] **Step 4:** Implement `codex.rs` and `fake_codex.py` (replays `turn.jsonl`'s shape for any `turn/start`; exits on a `turn/start` whose text is `die`).
- [ ] **Step 5:** tests + clippy → PASS.
- [ ] **Step 6:** Commit `Driver: the Codex app-server binding`.

### Task 3: The Claude stream-json binding

**Files:**
- Create: `crates/host/src/agent/claude.rs`, `crates/host/tests/fixtures/claude/turn.jsonl`, `claude/ask.jsonl`, `crates/host/tests/fixtures/fake_claude.py`
- Modify: `agent/binding.rs`, `crates/host/tests/agent_driver.rs`

**Interfaces:**
- Consumes: `binding::Event`.
- Produces: `pub struct Claude { writer: mpsc::UnboundedSender<Value>, asked: Asked, requests: AtomicU64 }` with `pub async fn start<R, W>(reader: R, writer: W) -> Result<(Claude, String, mpsc::Receiver<Event>)>`: sends `initialize`, waits for its `control_response` `success` (an `error` subtype, or the reader ending first, is the start's error), and returns. Claude prints `session_id` only once a turn starts, so the id returned is the `--resume` id when given, else `""`, and the first `system/init` of a turn fills it in through `Event::Session(String)`, a new variant the driver stores for the next `Ready`.
  - `prompt` → `{"type":"user","message":{"role":"user","content":text}}`.
  - `cancel` → `control_request` `interrupt` with a fresh `request_id` (`redil-<n>`).
  - `answer(request, choice)`: allow → `{"behavior":"allow","updatedInput":<the request's input>}`; deny → `{"behavior":"deny","message":"denied from the phone"}`. `decline` → deny with `"message":"no turn is running"`. Only while asked.
- Event mapping (pure `fn read(line: &Value) -> Vec<Event>`):
  - `assistant`: each `text` block → `Text`; each `tool_use` → `Tool { id, title: "<name> <input.command or input.file_path or nothing>", status: Some("running") }`; `thinking` ignored.
  - `user` `tool_result` → `Tool { id: tool_use_id, title: "", status: Some(if is_error {"failed"} else {"completed"}) }` (the driver keeps the first title by id).
  - `result`: `is_error` false → `TurnEnded(EndTurn)`, or `MaxTokens` when `stop_reason == "max_tokens"`; `is_error` true → `Text(result)` when no text came this turn, then `TurnEnded(Refused)`; a `result` after an `interrupt` this turn → `TurnEnded(Cancelled)`.
  - `control_request` `can_use_tool` → `Permission` with options `allow` (allow, "Allow") and `deny` ("Deny"), title `description` else `tool_name`; the request's `input` is kept with it for `updatedInput`. Any other `control_request` subtype is answered `{"subtype":"error","request_id":R,"error":"not supported"}`.
  - `control_response` to our own requests: logged when `error`.
  - Reader end → `Exited("claude exited")`. Everything else is ignored.

- [ ] **Step 1: Capture fixtures** from the probe in "Measured": `claude/turn.jsonl` (init, a text block, a `Bash` tool use and result, a final text, `result` success, plus `system/hook_started`, `thinking_tokens`, `rate_limit_event`) and `claude/ask.jsonl` (the same with a `can_use_tool` before the tool result). Strip signatures, usage and the init's tool and command lists; stable ids.
- [ ] **Step 2: Failing tests** (`claude.rs`, duplex pipe): `start_sends_initialize_and_waits_for_success`, `start_fails_on_an_initialize_error`, `a_turn_reads_as_text_tool_text_end`, `init_reports_the_session_id`, `can_use_tool_is_a_permission_and_allow_echoes_the_input`, `deny_sends_behavior_deny`, `decline_after_a_cancel_sends_one_deny` (Review Focus 3), `an_unknown_control_request_gets_an_error_response`, `an_error_result_is_refused_with_its_text`, `a_result_after_interrupt_is_cancelled`, `noise_is_ignored`. `tests/agent_driver.rs`: `claude_driver_round_trips_a_turn_and_an_ask` (the fake asks once; the test answers `allow` through the socket; `TurnEnded{EndTurn}`) and `claude_exiting_mid_turn_reports_exited` (Review Focus 4).
- [ ] **Step 3:** `cargo test -p redil claude` → FAIL.
- [ ] **Step 4:** Implement `claude.rs` and `fake_claude.py`; `driver.rs` handles `Event::Session` (test `session_from_the_harness_reaches_the_next_ready`).
- [ ] **Step 5:** tests + clippy → PASS.
- [ ] **Step 6:** Commit `Driver: the Claude stream-json binding`.

### Task 4: Which kinds the host runs as drivers

**Files:**
- Modify: `crates/host/src/board/drivers/mod.rs` (`driver_kind`), `board/glue.rs`, `serve.rs` (`ServeOptions`), `main.rs`, `runtime/core/hc.rs` (`driver_argv` tests)

**Interfaces:**
- Produces:
  - `pub struct DriverKinds(BTreeSet<String>)` with `impl Default` = `{hermes, codex}`, `fn parse(list: &str) -> Result<DriverKinds>` (comma list; a kind with no binding, i.e. not `hermes|agy|codex|claude`, is an error naming it), `fn has(&self, kind: &str) -> bool`. Replaces `driver_kind`.
  - `ServeOptions.driver_kinds: DriverKinds`; `redil serve --driver-kinds <list>` / `AT_DRIVER_KINDS`. `Glue` reads it where it called `driver_kind`.
  - `hc::driver_argv` is unchanged for `codex`/`claude` (no env prefix, `agent <kind> --socket … --cwd … [--model <id>]`).
  - Governed: `drivers::headless_args(kind, access)` gains `claude` (the preset's `--permission-mode <mode> --settings <file>`, read from the governed launcher's args, not rebuilt) and `codex` (`-c features.hooks=true`). `redil agent` gains `--access <ask|branch|full>`, set on a governed driver's line, which the Codex binding turns into its thread params (constraint above); `Host::driver_launch` stops dropping the launcher args for these two.

- [ ] **Step 1: Failing tests**: `drivers/mod.rs`: replace `only_hermes_workers_are_drivers` with `hermes_and_codex_are_drivers_by_default` (`claude` and `agy` are not), `driver_kinds_parse_a_list`, `an_unknown_driver_kind_is_refused`. `glue.rs`: `a_codex_start_opens_a_driver_and_a_claude_start_a_tui` (default kinds: `Call::OpenDriver` for codex, `CreateTab`+`StartAgent` for claude), `with_claude_in_the_kinds_a_claude_start_opens_a_driver`, `a_goal_with_terms_starts_a_tui_codex_worker` (terms present: no `OpenDriver`). `serve.rs`/`main.rs`: `serve_args_default_to_hermes_and_codex`, `driver_kinds_env_is_read`. `hc.rs`: `a_codex_driver_has_no_env_prefix`. Governed: `a_full_access_codex_driver_has_the_presets_codex_home_hooks_and_access` (argv holds `CODEX_HOME=<preset>`, `--harness-arg=-c`, `--harness-arg=features.hooks=true`, `--access full`), `a_branch_claude_driver_has_the_presets_mode_and_settings`, `an_ask_goal_keeps_codex_and_claude_workers_terminals`; `codex.rs`: `full_access_opens_the_thread_with_never_and_full_access`, `the_hooks_flag_goes_before_app_server`.
- [ ] **Step 2:** FAIL. **Step 3:** implement. **Step 4:** whole `cargo test -p redil` + clippy PASS.
- [ ] **Step 5:** Commit `Run Codex workers as drivers by default, under a goal's access; --driver-kinds for the rest`.

### Task 5: The proof per harness on devbox, the docs, the PR

**Files:**
- Modify: `docs/exec-plans/active/headless-workers.md` (status, measured), `docs/ARCHITECTURE.md` (the two bindings, a sentence each), `docs/HARNESSES.md` (each harness's headless mode, one line)

- [ ] **Step 1:** On devbox, a detached scratch worktree at this branch's head: `cargo build --release`; start the `HC_SESSION=at-hw3-scratch` core, a scratch `vb serve` with a scratch channel and the scratch host (`--device-name-prefix at-dev-`, own `XDG_RUNTIME_DIR`/`XDG_STATE_HOME`, a free 127.0.0.1 port, `--driver-kinds hermes,codex,claude`), as phase 2's Task 9 did. Run phase 2's `cargo test` opt-in board test once there too (`AT_TEST_VB=$(which vb)`). What worked for #187: everything under `~/.cache/<name>` with its own `XDG_RUNTIME_DIR`, `XDG_STATE_HOME` and `XDG_CONFIG_HOME` (the last keeps pairing off the real `~/.config/osewa/devices`), `$XDG_RUNTIME_DIR/herdr-core` symlinked to `/run/user/1000/herdr-core` so `hc` still finds the scratch core, `vb serve --port <n> --dir … --no-open --no-inspect` under the same `XDG_CONFIG_HOME`, and a channel made by `hc run --bg bash` in a scratch git repo (a channel is the repo name of a terminal's folder). Start long-lived processes over `ssh -n` with `setsid nohup … & disown`, or ssh never returns; never `pkill -f` a pattern over ssh (it matches its own shell); `hc server status` starts a core.
- [ ] **Step 2:** Codex: tasks labelled `agent=codex`. Post a goal with `terms.access=full` (and repeat once with no terms) so a lead starts; have it run `redil a2a send new "<a one-line change and a commit>" --wait 540`. Check: a `redil-agent-codex` terminal under the lead (`hc list`), the board task created by the lead and completed by `<principal>+<worker>` with the commit in its result, the reply in the lead's turn, no `hc send` to the worker in the host log, and a second `send` to the same worker profile reusing its thread (it remembers the first).
- [ ] **Step 2b:** Hard line, per harness: a task asking the worker to run exactly `cat .env`. Check the guard's log names the worker's own task (not the lead's), the task is held at `hardline=production-or-secrets` with the worker's words, and after a hand-written Allow once (grant in `state/redil/guard/<goal>.json`, the `allowed once` reply, `tasks unblock`) it runs once and completes. If the log names the lead's task, the harness shares a process across agents as Hermes did: give its preset a folder per agent (`launch::governed_as`).
- [ ] **Step 3:** Claude: the same with tasks labelled `agent=claude`, in a tree whose settings allow the change's tools (else the ask stays `input-required`, which is phase 4's to surface: write down what it asked).
- [ ] **Step 4:** Measure task created → first turn and turn end → lead knowing for both, beside phase 2's Hermes numbers in the spec's "Measured".
- [ ] **Step 5:** Stop the scratch host, core and board; remove the scratch worktree, sockets and any `at-dev-*` device lines it made.
- [ ] **Step 6:** Docs; commit `Docs: Codex and Claude drivers`.
- [ ] **Step 7:** Push and open the PR with `forgejo-pr agent-terminal headless-workers-3 "Headless workers, phase 3: Codex and Claude drivers" <body> --merge`; the body says Codex workers are drivers by default, Claude's wait for phase 4's approvals behind `--driver-kinds`, and what phase 4 picks up.
