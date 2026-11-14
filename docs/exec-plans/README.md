# Execution Plans

Checked-in working memory for work that spans sessions or needs its decisions
kept for the next agent.

- `active/` holds plans that still need attention (`Status: drafting`,
  `accepted_pending_implementation`, `implementing` or `blocked`).
- `completed/` holds plans that shipped or were closed (`shipped`, `abandoned`,
  `superseded`), moved there in the change that sets that status.

Every plan has a `Status: <state>` line before its first `##` heading.

## Current Plans

- Host CLI review: `docs/exec-plans/active/host-cli-review.md`
- Haptic feedback across the app: `docs/exec-plans/active/haptics.md`
- Needs-you notifications (Android and iOS): `docs/exec-plans/active/notifications.md`
