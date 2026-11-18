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
- Key tray: how it closes: `docs/exec-plans/active/key-tray-motion.md`
- Tablets and wide windows: `docs/exec-plans/active/tablet-layouts.md`
- Prepare the host for herdr-core: `docs/exec-plans/active/herdr-core.md`
- Media by path (send photos as paths, show any image any time): `docs/exec-plans/active/media-by-path.md`
- Voice: talk to the fleet through a conductor on the host: `docs/exec-plans/active/voice-conductor.md`
- Voice: where speech is lost between the mic and the turn: `docs/exec-plans/active/voice-loss.md`
- Prune the agent-terminal-dev skill's lessons: `docs/exec-plans/active/skill-lessons-cleanup.md`
