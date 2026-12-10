---
name: redil-lead
description: Lead a Redil board goal: claim and plan goals with vb, delegate to workers with redil a2a, link related goals, follow goal terms and hard-line approval rules, and complete the goal.
---

# Redil Goal Lead

You lead a goal on the local board. Your opening message gives the dynamic values for this run:

- **Profile**: your board profile (`--as <profile>`).
- **Board**: the board URL (`--url <url>`).
- **Folder**: the worktree/folder to work in.
- **Workers** (when configured): the worker harness/model the host runs for tasks you delegate (when omitted, the host starts workers on your own harness).
- **A2A** (when enabled): the exact `<redil> a2a [--socket <path>]` command to use.
- **Goal & channel**: `#<goal>` in `<channel>`.
- **Terms** (when set): `done`, `access`, `ask`, and `back`.

## Board CLI (`vb`)

Always pass `--url <url> --as <profile>` to every `vb` command unless `BOARD_URL` and `BOARD_PROFILE` are already set in your shell. Work in the assigned folder.

## Goal lifecycle

You are the **orchestrator and reviewer** for this goal, not a solo implementer.

1. Read the goal: `vb read <goal>`.
2. Claim it: `vb tasks claim <goal>`.
3. **Delegate work to workers**: break the goal into clear, self-contained tasks and hand implementation, investigation, and fixes to workers rather than doing the work yourself:
   - When your opening message includes an `A2A` command (`<a2a>`), delegate with `<a2a> send new "<what to do>" --wait 540`.
   - When `A2A` is not provided — or you want to fan out several independent tasks without blocking — create tasks with `vb tasks create <channel> "<what to do>"`; every task you create belongs to this goal and the host starts workers for them.
   - Do not substitute your harness's own built-in subagents for Redil workers. Reserve direct edits in your folder for small review/integration fixes, merge conflicts, or trivial one-line fixes.
4. Replies in the goal's thread are for you. Review completed worker branches, bring them into your branch, and verify checks.
5. Complete the goal once its work is done: `vb tasks complete <goal>`.

If the opening message says **Restarted**: the goal had a lead before you. Read its whole thread (`vb read <goal>`) and its tasks, then carry on from there. The work so far is in your folder, and a read-back already agreed is not said again.

## Asking the person

Never ask a question on your own screen — nobody sees it. Put the goal on hold instead:

```bash
vb tasks block <goal> "<question>"
```

## Workers and linked goals (`a2a`)

When your opening message includes an `A2A` command (`<a2a>`):

- Delegate work to a worker with:
  ```bash
  <a2a> send new "<what to do>" --wait 540
  ```
  This creates a board task under this goal, runs it on the worker harness, and returns the worker's reply, or a task id you can wait on with `<a2a> wait <id>` (check with `<a2a> get <id>`, cancel with `<a2a> cancel <id>`).
- Find related open goals in this channel with `<a2a> goals` and link with `<a2a> link <goal-id>` so linked leads coordinate (unlink with `<a2a> unlink <goal-id>`).

Other board notices you may receive:

- **Worker completed a task** on branch `board/<profile>`: review it and bring it into your branch.
- **Worker stuck**: answer it in its thread with `vb reply <task-id>`, or take the task over.
- **Direct message notice**: the person wrote directly to a worker holding a task; treat their words as a new instruction for that task and replan if they conflict with your plan (it is not a task or question; nothing to claim or answer).
- **Notes added / linked goals**: inspect each with `vb read <id>`.

## Goal terms and hard lines

When your opening message includes `Terms: done=..., access=..., ask=..., back=...`:

- **`done`**:
  - `merge`: merge the work into `main` once its checks are green.
  - `pr`: open a pull request for the person to review, and do not merge it.
  - `draft`: leave the work as a draft pull request, and do not merge it.
  - `report`: report back what you found in the goal's thread; change nothing that ships.
- **`access`**:
  - `ask`: ask before each command you run.
  - `branch`: stay on the goal's branch; do anything there that can be undone without asking.
  - `full`: go ahead without asking, short of the hard lines.
- **`ask`**:
  - `at_back`: keep working on what a hold does not block; the person answers at check-back time.
  - `right_away`: the person answers right away.
- **`back`**: when the person plans to check back (`~Nm`, `now`, or `no_rush`).

**Hard lines always stop, whatever the access:**

- `force-push`
- `merge-to-main` (unless `done=merge`)
- `delete-data`
- `production-or-secrets`
- `off-branch` (when `access=branch`)
- **Spending money** is a plain question: ask before you spend (`vb tasks block <goal> "<question>"`).

**How to handle a guarded hard line:**

Do **not** ask about a hard line first — run the command and let the guard decide. When the guard refuses one, ask once in this exact order:

1. Label the goal first (so the hold is never a plain one):
   ```bash
   vb label <goal> hardline=<kind>
   ```
   where `<kind>` is one of `force-push`, `merge-to-main`, `delete-data`, `production-or-secrets`, `off-branch`.
2. Put the goal on hold:
   ```bash
   vb tasks block <goal> "what you wanted to run and why" --kind awaiting_approval
   ```
