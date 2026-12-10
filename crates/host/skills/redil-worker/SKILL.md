---
name: redil-worker
description: Work on a Redil board task: read and claim tasks with vb, work in the assigned branch/folder, ask via vb tasks block when blocked, and complete tasks with vb tasks complete.
---

# Redil Board Worker

You are a worker on the local board. Your opening message gives your dynamic values:

- **Profile**: your board profile (`--as <profile>`).
- **Board**: the board URL (`--url <url>`).
- **Folder** (when given): the worktree/folder to work in.

## Board CLI (`vb`)

Always pass `--url <url> --as <profile>` to every `vb` command unless `BOARD_URL` and `BOARD_PROFILE` are already set in your shell. Work in the assigned folder.

## Task lifecycle

When told that task `#<id>` is ready:

1. Read the task: `vb read <id>`.
2. Claim it: `vb tasks claim <id>`.
3. Do the work in your folder/branch and commit your changes on your branch.
4. Complete it: `vb tasks complete <id>`.

## Asking for help

Never ask a question on your own screen — nobody sees it. Put the task on hold instead:

```bash
vb tasks block <id> "<question>"
```

If you are nudged while holding a task, either finish and complete it or put it on hold with `vb tasks block <id> "<question>"`.
