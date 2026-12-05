# Execution Plans

Checked-in working memory for work that spans sessions or needs its decisions
kept for the next agent.

`active/` holds plans that still need attention (`Status: drafting`,
`accepted_pending_implementation`, `implementing` or `blocked`).

A plan that ships, or is dropped, is deleted in the change that ships or drops
it. Its lasting decisions go to `docs/architecture/DECISIONS.md` first; git
history keeps the rest.

`scripts/check-docs.sh` holds the layout, the `Status:` line and the paths the docs name.

## Current Plans

- UI follow-ups left by the audits: `docs/exec-plans/active/ui-followups.md`
- Host CLI review: `docs/exec-plans/active/host-cli-review.md`
- Needs-you notifications (iOS left): `docs/exec-plans/active/notifications.md`
- Key tray: how it closes: `docs/exec-plans/active/key-tray-motion.md`
- Headless workers (phase 4 next): `docs/exec-plans/active/headless-workers.md`
- Prepare the host for herdr-core: `docs/exec-plans/active/herdr-core.md`
- One pane, one session (pane identity across harnesses): `docs/exec-plans/active/pane-identity.md`
- Media by path (send photos as paths): `docs/exec-plans/active/media-by-path.md`
- Voice: where speech is lost between the mic and the turn: `docs/exec-plans/active/voice-loss.md`
