# Key tray: how it closes

Last verified: 2026-11-14

Status: drafting
Owner: unassigned
Final outcome:

## Objective

- Task: settle the curve the raw view's key tray (decision M) closes on, in
  Open Design first, then in the app.
- Why now: the 14 Nov structure pass over the Open Design screens found the
  conflict and left it out on purpose (Miguel: "except the terminal keys").
  It needs its own look, with video.
- Non-goals: what the tray holds, the firm swipe that opens it, haptics on
  arming (that is `haptics.md`).

## The conflict

Open Design `design-system/DESIGN.md` §7 says two things that disagree:

- **Key tray:** "grid rows 0fr → 1fr with opacity, 260ms in and 180ms out",
  with no curve named. `app/terminal.html` closes it on `--ease-out`
  (`.tray`, and the attach tray `.atray` the same way).
- **Closing a height is a morph, not an exit:** use `--ease-in-out` and fade
  the content at once, because a strong ease-out empties the space in about
  40 ms and reads as a snap. The folded runs and the Next row (decision AI)
  already close that way, in 220 ms (`--t-close`).

The app copies the screen: `app/lib/screens/terminal.dart` `_keys`
(`tEnter`/`tExit`) through `_keysCurve` (`easeOut` / `reverseEaseOut`) into a
`SizeTransition`.

## Options (to render as a frame-exact review, 60 fps + slow, beats strip)

| | Close | Reads as |
| --- | --- | --- |
| A (today) | 180 ms `--ease-out` | quick, but the pane jumps down in the first frames |
| B | 220 ms `--ease-in-out`, keys fade at once | the same morph as folded runs and Next |
| C | 180 ms `--ease-in-out`, keys fade at once | B's shape at today's speed |

Recommendation to bring: **B**. It is the rule §7 already states for every other height
that closes, and the tray is the one exception left. Ask about the attach tray
(`.atray`, columns, decisions AB/AF) in the same review: it has the same shape.

## Steps

1. Render A/B/C in Open Design from a scratch copy of `app/terminal.html`
   (`?demo=rawkeys`, close on a timer), per `open-design-runtime-inspection`
   § motion review; send with `devbox-notify --file`.
2. On Miguel's pick: write the lettered decision row in `specs/flow.md`, fix
   §7's key tray line, update `.tray`/`.atray` in `app/terminal.html`.
3. App: `_keysCurve`'s `reverseCurve` (and `reverseDuration` if it changes) in
   `terminal.dart`, plus the attach tray if it was decided too; widget test that
   the tray's height at 25% of the close is still above half (an ease-out fails
   that).

## Acceptance

- One lettered decision in `specs/flow.md`; §7 has one rule for the tray.
- `terminal.html` and `terminal.dart` close the tray on the same curve and
  duration; `flutter analyze` and the terminal tests pass.
