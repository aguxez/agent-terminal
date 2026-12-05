# Host CLI review

Last verified: 2026-11-13

Status: drafting
Owner: unassigned
Final outcome:

## Objective

- Task: review `redil`'s command line (the host CLI, once `agent-terminal-host`), and how it drives osewa,
  before anything new is added to it. The question is whether the commands are
  the right ones, and whether the CLI is direct or convoluted.
- Why now: on 12 Nov a test cleanup rewrote `~/.config/osewa/devices` by hand
  as 0664 and osewa refused every device for about 1.5 hours. The option of a
  host-owned `unenroll` command was set aside until this review; the devbox
  guard (`devbox-remote-infra` PR 54, "Devices guard" in its osewa notes) covers
  the file meanwhile.
- Non-goals: changing osewa itself (vendored from `rjyo/osewa` at v0.1.2);
  the gateway protocol.

## Repo Context

- Commands today (`crates/host/src/main.rs`): `serve` (gateway + pairing, eleven
  flags on 13 Nov, 21 by 5 Dec, including `--device-name-prefix`/`AT_DEVICE_NAME_PREFIX`), `pair` (mint a
  token through the running serve's socket), `mirror <pane>` (raw view through
  osewa); since then also `guard` and `agent`.
- Enrollment: `crates/host/src/pairing.rs` shells out to `osewa enroll`; names
  are composed in `enroll_name.rs` (`docs/architecture/DECISIONS.md` 12).
- osewa offers `enroll` but no remove verb, so cleanup of test enrollments is a
  manual edit (AGENTS.md "Safety on devbox", the `agent-terminal-dev` skill).
- Every test recipe repeats the same serve flags (ports, mint socket, pair URL,
  prefix): see the skill's "End to end" section.

## Questions to settle

1. Which flags of `serve` are real choices and which are test plumbing that a
   single "test host" switch (or a profile) should set together.
2. Whether the host should own the device lifecycle: `unenroll` (and removing a
   test host's own enrollments on exit) through osewa's `devices.lock`, keeping
   the file's mode, versus leaving it to osewa upstream.
3. Whether `pair` and `mirror` belong in the same binary as `serve`, given who
   calls them (the operator, osewa's exec, the app).
4. Help text and errors: can an agent run the e2e recipe from `--help` alone.

## Acceptance

- A short written proposal (commands, flags, what is removed) agreed with Miguel
  before any code changes.
- The e2e recipe in the skill and AGENTS.md becomes shorter, with no step that
  edits `~/.config/osewa/devices` by hand.

## Progress

- [ ] Inventory every flag and who sets it (unit file, skill recipes, tests).
- [ ] Proposal.
- [ ] Agreement.

## Decision Log

- 2026-11-13: devbox guard chosen as the immediate fix; CLI changes wait for
  this review.
