# Prune the agent-terminal-dev skill's lessons

Last verified: 2026-11-18

Status: shipped
Owner: orchestrator (executed by a subagent on a scratch copy)
Final outcome: all ten rows handled in the live skill on 2026-11-18. PR and date narration stripped, the duplicates merged, and the doubled skill paths in `testing.md` and `media-uploads.md` fixed. The `camera_android_camerax` lint workaround is still needed: a release build without the `lint {}` block fails at `:camera_android_camerax:lintVitalAnalyzeRelease` (JavaDocParser `NoSuchMethodError`). The Hermes pane-width lessons were rechecked in a scratch herdr session (24 cols: no `❯` in `pane read`; 40 cols: one). The coverage check found 0 missing tokens for kept lessons. `SKILL.md` is 14,651 bytes. `voice-conductor.md` was not split.

## Objective

- Task: go through the lessons in the `agent-terminal-dev` skill
  (`~/.hermes/skills/software-development/agent-terminal-dev/`). Merge the
  duplicates, strip PR-number and date narration, and drop or refresh the ones
  that no longer hold.
- Why now: on 2026-11-17 the skill was split for progressive disclosure.
  `SKILL.md` went from 100,123 chars (the skill tool's hard limit, so it could
  not be edited) to a ~14.6k index. The ~130 pitfalls moved verbatim into
  topic files under `references/`. Moving them verbatim kept every lesson, but
  it also carried over the overlaps and the stale lines. The reference tree is
  now ~202 KB.
- Non-goals: changing the index's structure or routing table, except where a
  merge removes a row. Rewriting lessons that still hold. Any repo code.

## Current state (measured)

- `wc -c references/*.md`: 201,909 bytes in 36 files. The largest is
  `voice-conductor.md` at ~41 KB, now the next candidate to split by topic.
- Candidates the restructuring subagent flagged (none removed):

| File:line (2026-11-17) | Lesson | Proposed action |
| --- | --- | --- |
| `host-herdr.md:7` | "Since #38 a host binds its ports before herdr answers…" | Keep the rule, drop "Since #38". |
| `harness-claude-codex.md:14` | Claude zen frozen while the terminal moves ("Since #82") | Keep the rule, drop the PR number. |
| `host-gateway.md:5` and `:8` | Two bullets on cancel-safety inside the gateway `select!` (the second is the #64 fix) | Merge into one. |
| `delegating.md:13` | "Two workers, one widget file" stated twice in one bullet | Say it once. |
| `herdr-pane-io.md` and `herdr-runtime-landscape.md:92` | Two recipes for reproducing the raw view without a phone | Keep one recipe; leave a pointer at the other site. |
| `build.md:12` | Release lint crashing inside `camera_android_camerax` | The plugin is still in use (`camera: ^0.12.2`, registered in `GeneratedPluginRegistrant.java`). Check whether the lint workaround is still needed: run a release build with it removed. |
| `testing.md:16` (`stty cols N`) and the Hermes narrow-pane prompt icon bullet (find it with `grep -n narrow references/harness-hermes.md`) | Pane-width tricks for Hermes captures | Check against a live Hermes pane in a scratch herdr session. |
| `herdr-pane-io.md:37` | osewa 0.1.2 draws a fresh attach at READY | Version-pinned. Re-check on the next osewa vendor bump, not now. |
| `delegating.md:16` | Subagents on a small model ran out of iterations | Keep the rule (live capture stays with the orchestrator), drop the incident. |
| `app-gestures.md:9`, `media-uploads.md:6`, `notifications.md:39`, `design-od.md:5` | Dated phrases ("13 Nov 2026", "14 Nov 2026", "since 17 Nov 2026") | Drop the dates and keep the rules. |

## Steps

1. Copy the skill directory to scratch and edit only the copy. A background
   curator patches the live skill, so diff the original copy against the live
   one before swapping back, and carry over anything it wrote in between.
2. Work the table row by row. For every "check" row, run the check and record
   the command and its output in the PR body.
3. Rerun the coverage check from the restructuring: every backticked token,
   path and number of a kept lesson is still present. A dropped lesson is
   listed with its reason.
4. Confirm that every `references/*.md` is routed from `SKILL.md`, that every
   route resolves, and that `SKILL.md` stays under 20k chars.
5. Swap the copy in with `mv`, keep the old tree in scratch, and load the
   skill once through `skill_view` to prove it parses.

## Acceptance

- Every row in the table is either applied or kept, with a stated reason.
- There is no PR-number or date narration left in `references/`
  (`grep -nE '#[0-9]+|20[0-9]{2}' references/*.md` is reviewed line by line;
  links to DECISIONS entries and version pins may stay).
- The coverage check reports no missing token for any kept lesson.

## Open questions

- Should `voice-conductor.md` (~41 KB) be split in this pass or its own?
  Recommendation: in its own pass, after this one, with the same coverage
  check.

## Decision Log

- 2026-11-17: Drafted after the progressive-disclosure split, at Miguel's
  request. Not started.
- 2026-11-18: Executed. The subagent dropped the read-only raw-view repro against session `pi` as a write test; the orchestrator restored it, because AGENTS.md allows read-only use of `pi` and the recipe never types, and pointed it at Phase D for repros that need input.
