# Animation audit of `app/lib/`

Four of Emil Kowalski's skills run over the Flutter app (board goal #7581): `find-animation-opportunities` (#7603), `animation-performance` (#7605), `review-animations` (#7607) and `remove-animations` (#7647, which also applied the safe fixes). The three audits read the code at `756ab49`; `file:line` points at that commit.

**The rule for what was applied:** only changes that leave what Open Design draws as it is, or bring the app back to it. Anything that needs a design change is listed and left alone. Zen and the channel share every changed piece (decision BI).

No motion was judged by feel on a phone. "From code" means read from source; tests prove behaviour, not smoothness.

## 1. find-animation-opportunities

Nothing in this section was built: this change only subtracts and fixes. Rows marked **Drawn** are already specified by Open Design and can be built without a design change.

### Part 1: Opportunities (by leverage)

| # | Location | Today | Purpose | Frequency | Suggested motion | Design |
|---|---|---|---|---|---|---|
| 1 | `screens/menu_parts.dart:75` (`MenuRow`); sheet back chevrons `menu_parts.dart:207`, `agent_menu.dart:141`, `home_menu.dart:176`, `workspace_menu.dart:345, 654, 760` | No press feedback | Feedback | Occasional to tens a day | The existing `Pressable`: scale 1 → 0.97, `tPress` 120ms, `easeOut`. A null tap stays still | Drawn (`app/sheet.html` `dir press`, `wm-back press`) |
| 2 | `screens/agent_sheet.dart:117-127` | An answered question becomes a 12px gap | State indication | Occasional to tens | `✓ Sent “<answer>”. <harness> is working again.` in `BlurIn` (opacity 0 → 1, blur 2 → 0, `tFade` 200ms, `easeOut`), close after a 1100ms hold; a lapsed answer brings the question back. Reduced motion: at once, same hold. Every harness | Drawn (`app/sheet.html:89-90, 506-511`) |
| 3 | `screens/terminal.dart:1579, 1588` (background strip) | Chevron flips and the list jumps | State indication | Occasional | `AnimatedRotation(turns: open ? .5 : 0, tFade, easeOut)`; list `AnimatedSize(topCenter)`, open `tEnter` `easeOut`, close `tClose` `easeInOut` with the content gone at once | Chevron drawn; list height needs OD |
| 4 | `screens/agent_menu.dart:82`, `goal_menu.dart:92`, `workspace_menu.dart:219-239` | The sheet's top edge teleports between levels | Preventing a jarring change | Occasional | `AnimatedSize(tClose 220ms, easeInOut, topCenter)` around the level; skip levels that raise the keyboard. Reduced motion: zero | Needs OD |
| 5 | `screens/terminal.dart:1252`, `channel.dart:2573` (attached strip) | The foot and log jump about 93px | Preventing a jarring change | Occasional | `FoldSlot`: `tEnter` `easeOut` in, `tClose` `easeInOut` out; zen and channel together | Needs OD |
| 6 | `app.dart:309-324` (Home ⇄ Settings) | Root swap, instant | Preventing a jarring change | Occasional | `RouteFade`, `tExit` 180ms, `easeOut` in, `reverseEaseOut` out; reduced motion: zero | Needs OD |
| 7 | `screens/question_controls.dart:148-168` (More ways to allow) | Rows appear and Deny/Allow jump | Preventing a jarring change | Rare | `AnimatedSize(tEnter, easeOut, topCenter)` with the rows in `BlurIn`; every harness | Needs OD (`sheet.html:375-379` swaps instantly) |

### Part 2: Rejected candidates

- `screens/quiet_lines.dart:121, 181`, unfolding a result line. **Function:** decision 71 says neither moves.
- `screens/home.dart:285, 1290`, `app.dart:302-308`, row status changes, list stagger, empty-state entrance. **Frequency / Function:** Home has no entrance motion (DESIGN §7).
- `screens/terminal.dart:1177-1210`, composer swapping to a question. **Function:** the agent starts it, and Deny/Allow must be stable targets at once.
- `screens/terminal.dart:2014-2055`, `+ N more lines`. **Speed / Function:** relayout of long markdown every frame in a lazy log.
- `screens/terminal.dart:1332-1345`, slash list entrance. **Frequency:** keyboard-initiated.

### Part 3: Verdict

The app needs little more motion: gestures, sends, folds and sheets are covered. What is left mostly lags behind its own design. Row 1 has the highest leverage (no new design, an existing widget, many taps). Rows 1, 2 and the chevron of 3 are drawn already; 4–7 go to Open Design first. Camera, media gallery and voice were only spot-checked. Hand off with `improve-animations plan <row>`.

## 2. remove-animations

### Part 1: Removed and reduced

| # | Location | Was | Verdict | Deciding branch | Hazards |
|---|---|---|---|---|---|
| 1 | `screens/menu_parts.dart:222` `BlurIn` as a sheet or screen opens (agent, goal, Home and workspace menus) | A second 200ms entrance, blurred from invisible while the sheet still slid up | Deleted; a later level still blurs | Seen tens a day, no purpose: the sheet is the entrance, and DESIGN gives the blur to state changes in place | Hidden start state: the tween starts at 1. No waits |
| 2 | `screens/terms_line.dart:201` `BlurInWord` on a phrase the line first shows | 200ms blur on every terms line shown | Deleted; a changed phrase still blurs | No purpose: nothing changed | Hidden start state: starts sharp |
| 3 | `screens/terminal.dart:969` keyboard activation of the view switch | AJ's 180/260ms crossfade | Deleted: switches at once | Keyboard-triggered | The crossfade's post-frame wait goes with it; a running one is dropped. Focus does not move |
| 4 | `design/motion.dart:51` reveal of a row made from the phone | 260ms smooth scroll | Deleted: in view at once | Documented the other way: DESIGN §7 and AE, "never smoothly" | Nothing waited on it |
| 5 | `screens/media_sheet.dart:198` snap under reduced motion | 260ms snap | Deleted under reduced motion (1ms, the sheet rejects zero) | Reduced motion turns movement off (§7) | None |
| 6 | `screens/terminal.dart:1993` `show` / `hide` blur filters at rest | A filter layer on every folded run | Deleted at rest | No purpose | None |
| 7 | `screens/terminal.dart:1966` lines of a folded run | Built, laid out and driven while hidden | Not built while folded | No purpose | `test/long_log_guard_test.dart` passes |

### Every animation on trial

| Animation | Gate result |
|---|---|
| Press scale (`style.dart:181`, Home names, strip tiles) | Keep: feedback, 120ms |
| `AtSwitch`, `AtSegmented` colour and thumb | Keep: state indication, 200ms, drawn |
| Sheets, docked pane, `RouteFade` routes, terms choices card | Keep: modal/drawer class, drawn |
| Home ⇄ channel drag, thread swipe, `PageTurn`, zen/raw swipe, goal drop and its rows, pane switcher, slide to confirm, photo pager | Keep: gesture-driven or spatial (BB, BS, BT, BU, Z, BD, BF) |
| Send fade, ink wipe and glide, Enter's fill, dictation row, edge wave, words landing | Keep: feedback and state (AF, AK, AO) |
| Folded runs, `FoldSlot` lines, thread head, photo stack, raw key tray | Keep: drawn height changes (AI, BS, BF) |
| `new below ↓`, `@` list rise | Keep by decision BS; see the review's design items |
| AE's light, row nudge | Keep: rare, colour only / once |
| Voice edge and band, pairing breath, hold ring, working clock, download line and check | Keep: state indication, drawn |
| Camera shutter, picker bar, chevrons, `BlurOnChange`, `BlurIn` on a change | Keep: state indication |

### Part 2: Kept

- `design/motion.dart` AE's light. **Kept: rare, colour only, and the design keeps it under reduced motion.**
- `screens/conversation.dart` send fade and ink wipe. **Kept: feedback on a deliberate act (AK).**
- `screens/mention_list.dart:18` `@` list rise. **Kept: documented (BS), although typing opens it.**
- `screens/surface.dart:716` the first channel row's nudge. **Kept: once, teaches the swipe (BU).**
- `screens/connect.dart:445` pairing breath. **Kept: rare, the only sign of waiting, drawn.**

Kept but badly built, for `improve-animations` (all need Open Design): `conversation.dart:522` and `voice_glyph.dart:329, 344`, `voice_meter.dart:208, 457` use `ease-in`; `design/pane.dart:41`, `composer.dart:762, 827`, `goal_drop.dart:653`, `media_tiles.dart:335, 369`, `channel.dart:1279`, `fold_slot.dart:84` animate layout.

### Part 3: Cleanup and verdict

Removed with the deletions: the reveal's duration, curve and reduced-motion branch, and `design/motion.dart`'s token import. No dependency to drop: the app uses no motion library.

The app was not over-animated. What went was motion nobody drew: second entrances, a smooth scroll the design forbids and a crossfade on a key press. To check on a phone: menus opening (they now arrive sharp), and a workspace made from the phone appearing in view.

## 3. animation-performance

### Phase 1: inventory

L = layout, P = paint, C = composite only. State after this change; `s/` = `screens/`.

| Element | Driver | Properties | Plays during | Verdict |
|---|---|---|---|---|
| `AtPaneSeat` (`design/pane.dart`) | `AnimatedPadding` | L, a whole screen | pane open, close | F2, design |
| Docked pane route | `SlideTransition` | C | pane push, pop | fixed (F21) |
| Bottom sheets, `RouteFade` | framework, `FadeTransition` | C | open, close, push | pass (F19) |
| `Pressable`, `HoldName`, run tile | `AnimatedScale` | C | press | pass |
| `AtSwitch` | `AnimatedContainer`, `AnimatedSlide` | P, C | tap | fixed (F10) |
| `AtSegmented` | implicit colour | P | tap | pass |
| AE's light (`s/home.dart`, `s/channel.dart`) | controller, `AnimatedBuilder` | P, rebuilds a row | new row, join | F13, open |
| Channel route, Home carry, thread swipe, `PageTurn`, drop sheet | controller + translate | C, behind `RepaintBoundary` | finger, spring, push | fixed (F18) |
| Zen/raw slide and crossfade | controllers | C | finger, switch | pass (F19) |
| Raw key tray | `SizeTransition` | L; one PTY resize at the end | tray swipe | fixed (F1) |
| Folded run | `SizeTransition` | L; lines built only while shown | tap | partly (F5) |
| Pane switcher sheet | controller, static child | C | finger, spring | fixed (F11) |
| Composer row | listens to dictation and words landing | P | transcription | fixed (F12, F20) |
| Attach tray, listening slots | `SizeTransition`, `Align.widthFactor` | L | box swipe, mic | F8, design |
| `FoldSlot`, thread head, photo stack | `SizeTransition`, `AnimatedSize` | L in or above a log | typing, reply, tap | F3, F6, F7, design |
| Drop reorder | `AnimatedList(shrinkWrap)` | L | swipe left | F4, open |
| `BlurIn`, `BlurOnChange`, `FoldSlot` words | `ImageFiltered(enabled:)` | P, 2px | level or line change | fixed (F15–F17) |
| Download line | `Transform` scale | C | download | fixed (F9) |
| Camera shutter | `AnimatedScale` | C, P radius | record | fixed (F10) |
| Voice models section | `AnimatedSize` | L | toggle | leave (F10) |
| Slide to confirm | controller, static knob | C, P | drag | fixed (F14) |
| Goal drop and terms card curves | route and controller | n/a | lifecycle | fixed (F22, F23) |
| Edge wave, voice bars, pairing breath | `Ticker`, repaint boundaries | P, C | loops | pass |

### Phase 3: findings, ordered by cost

| # | Element: location | Cause | Before | After | Status | Verified |
|---|---|---|---|---|---|---|
| F1 | Raw key tray: `s/terminal.dart:1414` | Layout animation resizing a live terminal | A PTY resize per row while the tray moved | Resizes held until the tray lands, then one | Applied | Widget test |
| F2 | Pane seat: `design/pane.dart:41` | Layout animation of a screen | Every row rewraps each frame | Apply the width once, slide the pane | Needs OD (BD) | Needs a tablet recording |
| F3 | Foot and hold slots: `s/fold_slot.dart:84`, `s/channel.dart:2395-2540` | Layout animation by a streaming log | Log relaid out each frame | Reserve once, move with transform | Needs OD (AI, BS) | Needs a recording |
| F4 | Drop reorder: `s/goal_drop.dart:653` | Layout animation, non-lazy list | Every row laid out each frame; a board change swaps the list key | Translate siblings; insert and remove | Open: a list rework | From code |
| F5 | Folded run: `s/terminal.dart:1950` | Hidden children built in a log | All lines built while folded | Built only while open or moving | Applied (height animation stays, AI) | Widget test |
| F6 | Photo stack: `s/media_tiles.dart:335` | Layout animation in a log row | Two `SizeTransition`s | One layout, then reveal | Needs OD (BF) | Needs a recording |
| F7 | Thread head: `s/channel.dart:1279` | Layout animation above a log | Log resized each frame | Snap or overlay | Needs OD (BS) | Needs a recording |
| F8 | Tray and listening row: `s/composer.dart:762` | Text field width animated | Field rewraps | Slide over a fixed box | Needs OD (AF, AY) | Needs a recording |
| F19 | Route and view switches | Motion starts with the heaviest build | Open builds run past 16.7ms | Measure, then defer | Open | Needs a phone recording |
| F11 | Switcher: `s/switcher_layer.dart:399` | No static child | Switcher rebuilt per frame | `child` behind a `RepaintBoundary` | Applied | From code |
| F12 | Composer row: `s/composer.dart:428` | Listened to an unread animation | Row and `TextField` rebuilt per tray frame | Tray dropped from the merge | Applied | From code |
| F13 | AE's light: `design/motion.dart:67` | No static child | Row rebuilt for 1960ms | Light only the coloured layers | Open: rare, needs both callers reshaped | From code |
| F14 | Slide to confirm: `s/slide_to_confirm.dart:129` | Per-frame rebuild | Knob rebuilt each frame | Knob as `child` | Applied | From code |
| F15, F16 | `BlurIn`, `FoldSlot` | Tree shape changed when the blur ended | Child built twice | `ImageFiltered(enabled:)` always there | Applied | Widget test |
| F20 | Words landing: `s/composer.dart:439` | Nothing listened to `landed` | Words stayed muted | Row listens to it | Applied | Widget test |
| F17 | `show` / `hide`: `s/terminal.dart:1993` | Filter on at rest | Permanent layer | Enabled mid-way only | Applied | From code |
| F18 | Moving pages | No repaint boundary | Chrome repainted per frame | `RepaintBoundary` under the translation | Applied | From code; gain needs a recording |
| F9 | Download line: `s/settings.dart:721` | Layout property | `FractionallySizedBox` | Horizontal scale, `tFlip` | Applied | From code |
| F10 | Switch, shutter, voice models: `design/style.dart:707`, `s/camera_view.dart:372`, `s/settings.dart:302` | Layout property in a fixed box | `AnimatedAlign`, size tween | Transforms for switch and shutter; the section's height stays | Applied (two of three) | From code |
| F21–F23 | `design/pane.dart:143`, `s/goal_drop.dart:130`, `s/terms_line.dart:406` | Lifecycle | Curves and a controller never disposed | Owned and disposed | Applied | From code |

### Long-log benchmark

`scripts/perf.sh` on a private emulator (`at-claude-27`, swiftshader), `756ab49` against this change on the same device on a shared, loaded host. Build milliseconds, median (range) across runs: 9 of the base, 7 of the change.

| phase | base p90 | change p90 | base p99 | change p99 | budget p90 / p99 |
|---|---|---|---|---|---|
| zen open | 33.0 (23–38) | 39.7 (27–113) | 36.9 (27–63) | 48.6 (31–131) | 100 / 100 |
| zen fling | 1.4 (1.2–1.7) | 1.4 (1.2–3.3) | 3.5 (2.8–4.9) | 3.3 (3.2–15.7) | 8 / 25 |
| zen stream | 3.0 (2.7–4.2) | 3.0 (2.8–7.0) | 6.3 (5.4–10.6) | 6.6 (5.3–20.0) | 20 / 45 |
| channel open | 35.8 (25–62) | 41.9 (30–200) | 35.8 (25–62) | 41.9 (30–200) | 100 / 100 |
| channel fling | 1.5 (1.2–1.7) | 1.6 (1.3–2.4) | 4.0 (3.2–9.5) | 4.4 (3.9–11.7) | 8 / 25 |
| channel stream | 5.4 (5.0–5.7) | 5.2 (5.0–7.3) | 9.9 (7.3–11.9) | 10.6 (10.2–14.1) | 20 / 45 |

Every median is within budget, and fling and stream match the base. Open medians read 6–7ms higher; an open is 4 to 11 frames, so its p90 is close to its worst frame, and the ranges overlap. In the last three pairs, run after a warm-up with the change going first, the open p90 medians were 39.7 against 35.6 (zen) and 38.2 against 35.8 (channel). Two runs of the change went past the open budget: the first one, on a freshly booted emulator at a host load near 14 (p90 113 zen, 200 channel), and one frame of another (zen p99 131). Five further runs, of both builds, are not counted: the driver lost the emulator before they reported. A phone run would settle the open numbers.

## 4. review-animations

### Part 1: Findings

| # | Before | After | Why | Status |
|---|---|---|---|---|
| 1 | `s/surface.dart:485` channel pop `animateBack(curve: reverseEaseOut)` | `curve: easeOut` | Accidental ease-in on every Back | Fixed |
| 2 | `s/goal_drop.dart:633` leaving row on `easeOut` over 1 → 0 | `reverseEaseOut` when leaving | Collapsed ease-in | Fixed |
| 3 | `s/composer.dart:439` words never repaint | Row listens to `landed` | AF's settle never ran | Fixed |
| 4 | `design/motion.dart:41` default controller | `animationBehavior: preserve` | Reduced motion cut AE's light to 100ms | Fixed |
| 5 | `s/home.dart:836, 1406` hold clocks | `preserve` | The ring flashed on any tap under reduced motion | Fixed |
| 6 | `design/motion.dart:51` smooth reveal | At once | §7 "never smoothly" | Fixed |
| 7 | `s/surface.dart:116`, `s/goal_drop.dart:71, 110` stale flick velocity | A finger resting 100ms has none | A flick, hold and lift committed | Fixed |
| 8 | `s/goal_drop.dart:841` catching a row mid-spring jumps | Drag starts from where the row stands | Interruptibility | Fixed |
| 9 | `s/terminal.dart:1909` a run reversed mid-fold snaps | Each line goes on from its opacity | AI: "from where it is" | Fixed |
| 10 | `s/fold_slot.dart:96`, `s/menu_parts.dart:235` remount as blur ends | Filter stays, disabled | Fields lost element state, the caret among it | Fixed |
| 11 | Blur on first mount of menu levels and terms words | Only on a change | A second entrance | Fixed |
| 12 | `s/settings.dart:302` section closes on `easeOut` 260ms | `easeInOut`, `tClose` | A height closing is a morph | Fixed |
| 13 | `s/settings.dart:726` width tween, literal 240ms | `scaleX`, `tFlip` | GPU property | Fixed |
| 14 | `design/style.dart:707` `AnimatedAlign` thumb | `AnimatedSlide` | Transform, as drawn | Fixed |
| 15 | `s/camera_view.dart:372` shutter size tween | Scale 0.45 | Transform, as drawn | Fixed |
| 16 | `s/settings.dart:530` check from 0.6 | From 0.94 | Design and the standard | Fixed |
| 17 | `s/channel.dart:1251`, `s/goal_calm.dart:320` chevrons `tExit` | `tFade` | Token drift | Fixed |
| 18 | `s/terminal.dart:969` keyboard crossfade | At once | No motion from keys | Fixed |
| 19 | `s/terminal.dart:1995` filter at rest | Enabled mid-way only | Cost | Fixed |
| 20 | `s/composer.dart:428` tray rebuilds the row | Dropped from the merge | Cost | Fixed |
| 21 | `s/terms_line.dart:404` reduced motion drops the card's fade too | Keep the fade | `goal.css` keeps fades; DESIGN §7 turns every transition off | Open: the design says both |
| 22 | `s/media_sheet.dart:198` snap ignores reduced motion | Lands at once | Accessibility | Fixed |
| 23 | `s/switcher_layer.dart:187, 196` opens on `easeDrawer`, closes on `easeOut` | The reverse | Cohesion with other sheets | Open: confirm with Open Design |
| 24 | `design/pane.dart:67` scrim on `Curves.ease` | The sheet's curves | §7 | Open: needs a custom sheet route |
| 25 | `s/conversation.dart:522` `new below ↓` leaves on `easeIn` | `reverseEaseOut` | Ease-in on UI | Needs OD (BS) |
| 26 | Voice-off legs, bars and word on `easeIn`; about 560ms | Ease-out for word and bars | Ease-in on a tap | Needs OD (AT, AU, AV) |
| 27 | `@` list rises on typing | No entrance | Keyboard-initiated | Needs OD (BS) |
| 28 | Layout animations (pane column, tray and listen widths, key tray, drop list) | Transforms | GPU only; BT allows only transform and opacity | Needs OD (BD, AI, AF) |

One drift runs the other way: dictation's exit eases out in the app (`composer.dart:69`) while `composer.css .vrec.out` says `--ease-in`. The app is right; the design should record it.

### Part 2: Verdict

**Before (at `756ab49`): Block.**

1. **Feel-breaking regressions:** accidental ease-in (1, 2), an animation that never ran (3), gestures and reversals that committed or jumped against the finger (7–9).
2. **Missed simplifications:** 6, 11, 18.
3. **Performance:** 10, 13–15, 19, 20.
4. **Interruptibility and timing:** 7–9, 12.
5. **Origin, physicality and cohesion:** 16, 17, 23, 24.
6. **Accessibility:** 4 and 5 were real regressions; 21 and 22 smaller.

**After this change: no blocker is left that code alone can lift; against the bare standard it is still Block.**

1. **Feel-breaking regressions:** ease-in by decision (25, 26).
2. **Missed simplifications:** 27.
3. **Performance:** layout animations by decision (28).
4. **Origin, physicality and cohesion:** 23, 24.
5. **Accessibility:** 21.

25–28 and 23 are for Open Design. 24 is code, low impact.
