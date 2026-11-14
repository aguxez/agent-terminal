# Haptic feedback across the app

Last verified: 2026-11-14

Status: drafting
Owner: unassigned
Final outcome:

## Objective

- Task: give the app's gestures and commits the same kind of haptic feedback
  the pinch tick (decision AJ) and the terminate slider already have, so a
  finger knows a gesture counted before it lifts and an action landed without
  looking.
- Why now: Miguel liked the pinch tick (14 Nov 2026) and asked for more of it
  around the app. Kept out of the pinch PR (#46) so that one stays one feature.
- Non-goals: sound; vibration patterns for notifications (the OS owns those);
  haptics on plain taps of ordinary buttons.

## Repo Context

Haptics today (`grep -rn HapticFeedback app/lib`):

- `screens/slide_to_confirm.dart`: `selectionClick` when the thumb passes the
  commit point (armed), `mediumImpact` on commit (Terminate, Close workspace).
- `screens/home.dart`: `lightImpact` when a 450 ms hold opens a menu
  (`HoldName`, `HoldSpace`).
- `screens/terminal.dart`: `selectionClick` where a pinch starts to switch
  views (AJ, PR #46).

The rule those share, and the one to extend: **one tick where letting go starts
to count** (a threshold), **one impact when something opens or commits**. No
haptic while a value merely changes.

## Candidates (to settle with Miguel, then draw in Open Design)

| Where | Gesture or moment | Proposed | Code |
| --- | --- | --- | --- |
| Pane switcher (Z) | two fingers pass 40% of the sheet | `selectionClick` on arming | `terminal.dart` `_pullTo` / `_openAt` |
| Key tray (M) | firm swipe up passes 72 px | `selectionClick` on arming | `terminal.dart` `_firm` |
| Raw input line (M) | each 28 px cursor step, each history step | `selectionClick` per step, like a detent | `terminal.dart` input swipes |
| Attach tray (AB, AF) | right-to-left swipe opens the tray | `selectionClick` on arming | `terminal.dart` `_swipe` on the box |
| Voice (AF) | done ✓ / cancel ✕ / swipe cancel | `lightImpact` on done, none on cancel | `_finishVoice`, `_cancelVoice` |
| Answer (F) | an approve / choose / text answer is sent | `lightImpact` once sent | `question_controls.dart` |
| Send | a prompt leaves the composer | none, or `lightImpact`; decide | `_sendComposer`, `_sendRaw` |
| Next (AG) | the next agent opens in place | none (a tap) | next row in `terminal.dart` |
| Stop (U) | interrupt sent | `lightImpact` | `onStop` |

## Questions to settle

1. Send and Stop: a tick on every send could become noise; is it only for
   gestures and irreversible acts?
2. Raw cursor detents: per step, or only at the line's ends?
3. Does reduced motion also mean no haptics? (Android has its own touch
   feedback switch; check on the phone whether Flutter's `HapticFeedback`
   follows it.)

## Acceptance

- Each accepted row has a lettered decision in Open Design `specs/flow.md` and a
  line in `design-system/DESIGN.md` §7.
- Each haptic has a widget test that mocks `SystemChannels.platform` and counts
  `HapticFeedback.vibrate` calls, including "no second tick while held past the
  threshold" (pattern: `screens_test.dart` pinch tick test).
- Felt on Miguel's Android phone before shipping.

## Progress

- 2026-11-14: drafted from the pinch tick; nothing built.

## Decision Log

- 2026-11-14: the pinch tick's rule (tick on arming, again only after backing
  off) is the reference for every threshold gesture.
