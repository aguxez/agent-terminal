# One pane, one session: giving every pane its own identity

Last verified: 2026-11-21

Status: implementing
Owner: unassigned
Final outcome:

## Objective

- Task: make "which transcript is this pane's" an answer the host knows, not a
  guess each adapter makes from a folder. Every harness resolves the same way:
  an identity the runtime or the harness itself reports, and an empty chat when
  there is none.
- Why: two Codex in one herdr-core workspace showed the same conversation, and
  the same class of leak is still possible for Claude and Hermes on core
  (evidence below). Decision 18 has promised since 12 Nov 2026 that a pane
  with no log of its own shows an empty chat rather than another pane's
  session; the code did not keep that promise anywhere it could not name a
  session. Codex reviewed the first fix and called it what it was: a local
  patch over a design flaw.
- Non-goals: a proto change (the app is coupled to `at-proto`); touching the
  TUI's own resolution path, which keeps herdr's `agent_session`; a Hermes
  upstream 7501 change (declined 15 Nov 2026).

## Evidence (measured 2026-11-21)

- Claude on core had no identity at all: `crates/host/src/runtime/core/hc.rs` set
  `agent_session: None` for every core pane, so `log_for` fell through to
  `newest_log(dir)` — two Claudes in one folder shared the newest log.
- Hermes ended its resolution chain with `newest_in(conn, cwd)`: session →
  resumed → banner label → title → process → the folder's newest session.
- Codex matched its thread name against `state_5.sqlite` and then fell back to
  the newest thread in the pane's folder, which is how the reported leak
  happened (the title carries a braille spinner on core, so the name never
  matched).
- Core's OSC 7501 record can carry an `id`, the one thing on core that ties a
  terminal to a transcript; `hc::Status` parsed only state, kind, msg and app.
- Codex (0.171.0, read-only review) ranked the fixes: refuse to guess; carry
  7501 `id`; bind at spawn; keep verified bindings in a registry; use
  uniqueness only as a rejection check. Its acceptance test is adopted below.

## The rule

1. A pane's session comes from evidence: the runtime (herdr `agent_session`,
  core's 7501 `id`), the harness's own store matched by an identity the pane
  displays (Hermes banner/title/process, Codex thread name, agy conversation
  id), or the host's record of what it launched in that pane.
2. With no evidence the pane reads **empty**, never the folder's newest log.
3. Two candidates that both match are an ambiguity, and an ambiguity reads
  empty: a name, a title or a folder that two panes could claim belongs to
  neither.
4. Resolving is the host's job and happens once per read, so `session_id` and
  `turns` cannot disagree about the same pane.

## What landed (21 Nov 2026)

- `hc::Status` parses 7501 `id` and `snapshot_of` carries it as the pane's
  `agent_session`, so on core a harness that reports an id resolves exactly —
  Claude by log name, Codex by `rollout_of(db, thread)`.
- No adapter falls back to the folder's newest session any more: Claude reads
  an empty chat, Hermes returns an empty transcript (not "unreadable"), Codex
  refuses a name no single thread claims, and agy already refused by design.
- `Adapter::turns` documents the contract in `at-harness`, so a new harness
  inherits the rule instead of re-deciding it.
- Tests: Claude's `log_for` with no session, Hermes "a pane that names no
  session reads empty rather than the folder's newest", Codex "two threads
  with one name are claimed by neither pane", plus the existing per-harness
  fixtures. `cargo test --workspace` 556 passed, clippy `-D warnings` clean.

## What is left

1. **Verify 7501 `id` per harness.** Blocked on Miguel's Claude Code login
   (his usage limit resets later today): does Claude's `id` equal its session
   uuid, i.e. the `.jsonl` name? Does Codex's `id` equal the thread id?
   If either is something else (a turn id, a request id), carrying it is worse
   than useless — it would point at another pane's log for real. Record the
   answer here, with the captured record.
2. **Bind at spawn** for agents the host starts: `Runtime::start_agent` knows
   the pane and the moment, so the host records `(scope, pane, started_at)` and
   accepts a log created after that by a harness with no other claim. Manually
   started agents (the user types `codex` in a shell) keep relying on their
   title, which is fine while the title is unique.
3. **A binding registry** in the host: keep the verified answer per
   `(scope, pane, process incarnation)`, rebind on a verified resume or a
   `continued-in` chain, expire on exit. This is also where "two panes claim
   one session" is detected and both are refused, which no adapter can see
   alone.
4. **Resolve once**: `read_zen` calls `session_id` and `turns` separately today;
   the registry makes both read one answer.

## Acceptance test

For every harness (Hermes, Claude Code, Codex, agy), on a scratch herdr-core:
two agents in one workspace, interleaved distinct markers. Each pane's zen chat
must hold only its own marker through (a) the normal case, (b) two identical
titles, (c) a recency reversal — newer log in the older pane, (d) a core
restart, and (e) an unbound pane, which must read empty. Replay the TUI
fixtures for parity, since the TUI must not regress.

## Open questions

1. Where does the registry live: in memory per host process (lost on restart,
   re-derived on the next read) or on disk beside the uploads? Recommended: in
   memory, derived again from the same evidence, because a stale on-disk
   binding is exactly the failure being fixed.
2. Does a spawn binding survive `hc server stop`/restart? Core keeps terminals
   with `--keep` but gives them fresh shells, so a binding should die with the
   process: yes.
3. Should the app ever show "this pane has no chat yet" instead of an empty
   chat? That is copy, so it needs Open Design; not needed for correctness.

## Progress

- 2026-11-21: Codex review of the Codex-only fix (verdict: local patch over a
  design flaw); the four changes above landed, tests green, deployed to the
  scratch core for Miguel to look at. Phases left: 7501 `id` verification
  (needs his Claude login), spawn bindings, the registry.

## Decision Log

- 2026-11-21: no adapter may stand in the folder's newest log for a pane that
  cannot name its own session. Empty is the answer, on both runtimes.
- 2026-11-21: 7501 `id` is carried into the pane's `agent_session` before its
  meaning is verified per harness; verifying it is the next step, and a wrong
  meaning must be caught by the acceptance test's ambiguity and unbound cases.
