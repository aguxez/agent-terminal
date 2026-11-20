# Tablets and wide windows

Last verified: 2026-11-20

Status: shipped (decision BD, #104 `bd3e16b`)
Owner: unassigned
Final outcome: the app reads a window class and lays itself out to it; on an
expanded window a sheet sits beside the content instead of over it.

## Objective

- Task: give the app proper layouts on tablets, foldables, landscape and
  split-screen windows, built only from the components and rules the design
  system already has.
- Why now: Miguel reviewed it on his Xiaomi Pad Mini (20 Nov 2026) and settled
  the open questions below; the design is written into Open Design as **decision
  BD** (`specs/flow.md`, `design-system/DESIGN.md` §4, §5, §6, §9). This plan is
  the app side of that decision.
- Non-goals: a separate tablet look, new components, the horizontal-hinge
  (tabletop) posture.

## What a wide window gets today (measured 14 Nov, still true of the app)

| Window | Zen text per line | Agent sheet | Home row |
| --- | --- | --- | --- |
| 412 × 915 (reference) | 43 ch | 412 px | name 84 px, tiles 284 px |
| 800 × 1280 | 87 ch | 800 px, Deny/Allow 376 px each | tiles 672 px |
| 1280 × 800 | 142 ch | 1280 px, Deny/Allow 616 px each | ~1000 px empty between name and tiles |

- App: rotation and split-screen are allowed (no `screenOrientation`,
  `resizeableActivity` default, `configChanges` handles resizes) but there is no
  width class anywhere. `MediaQuery.sizeOf` only sizes sheet heights. The seven
  `showModalBottomSheet` calls have no `constraints`, and `useMaterial3: false`
  drops Material's cap, so sheets span the window. `home.dart` copies the 84 px
  column, the zen log has no measure, raw grows its font to 14 px and then
  leaves an empty strip. There are no hover handlers, and the insets cover the
  bottom only.
- Open Design is no longer part of this gap: decision BD gives every screen the
  window model, so the screens fill the window at 360, 390, 412, 752, 820, 1003
  and 1203 wide with no sideways scroll.

## What decision BD settled

Breakpoints are Material 3's. The Xiaomi Pad Mini (8.8 in, 3008 × 1880, 403 ppi)
is 627–752 dp wide in portrait and about 1003–1146 in landscape, so the device
itself lives in medium and expanded.

| Window | Layout |
| --- | --- |
| compact < 600 | unchanged phone layout |
| medium 600–839 | one column capped at 720 and centred; sheets stay bottom sheets **on that column** |
| expanded ≥ 840 | a sheet docks right at 480; the screen gives up that column (`padding-right`); no scrim |

Per surface at expanded:

- **Home** — the agent sheet, workspace menu, sessions and agent options dock right; the rows keep the left.
- **Settings** — the Forget confirm docks right.
- **Terminal** — the pane switcher is a **supporting pane**: open with the screen, no Close button, a 44 px panel glyph in the header toggles it, width `clamp(320px, 40%, 480px)`. The log keeps a 720 measure and takes the whole window back when the pane is shut.
- **Photo picker** — stays a bottom sheet at every size: it is a picker, not navigation.
- **Your message** — an ink block that hugs its text, capped at `min(78%, 480px)`, at every size. It used to be a fixed 86 % band, a full-width stripe for one line.
- **Seam** — 12 px on each side of the divider between a docked pane and its content, not 20 + 20.
- **Dismissal** — the docked pane has no scrim: drag its left edge right past 140 px, Back, or (terminal) the header glyph. Same gesture in both orientations; orientation changes what is already open, never what a gesture means.

## What this supersedes in the 14 Nov draft

| Draft (14 Nov) | Now |
| --- | --- |
| Expanded: the switcher's rows as a permanent **left** list (376 px), the terminal as the detail | A sheet docks **right** at 480 and the existing screen keeps the left; no new shell, no new page. A permanent left list would have moved navigation somewhere the phone never had it |
| Question 1 (agent sheet at expanded: 400 px right panel, no scrim) | **Settled: yes**, at 480 (`--pane-w`) |
| Question 2 (left column: switcher rows or Home tiles) | **Moot** — nothing sits on the left but the screen that was already there |
| Question 3 (two-finger switcher at expanded) | **Settled: it stays** — the pane is open by default, so the gesture only has to shut it |
| Medium: sheets capped at 640 and centred | One column capped at 720; sheets stay on that column |
| Tokens `--row-max`, `--sheet-max`, `--measure`, `--side-sheet-w`, `--pane-list-w` | `--col-max` 720, `--pane-w` 480, `--pane-w-min` 320, `--pane-frac` 40%, `--edge-seam` 12, `--msg-you-max` 480 (written into `tokens.css` with BD) |
| Question 4 (Next at expanded) | Unchanged, as recommended: no separate decision |
| Question 5 (raw view keeps no measure cap) | Unchanged, as recommended; state it in `DESIGN.md` §5 when the build lands |

Still open, and none of them blocks step 1: the hinge, keyboard and hover for
fine pointers, tabletop posture.

## Steps

1. Tokens and a window-class helper: `AtLayout.of(width)` → compact / medium /
   expanded, one place. Add the BD tokens through `tool/gen_tokens.dart` and
   `app/lib/design/tokens.dart`, then prove them equal by generating into a
   scratch file and diffing.
2. Medium: cap Home's rows and the terminal's log at 720 and centre them; give
   every `showModalBottomSheet` a `constraints` that follows the same column.
3. Expanded, Home and Settings: the agent sheet, workspace menu, sessions,
   options and the Forget confirm become a right-hand pane 480 wide, with the
   body padded by it, no scrim and no drag handle.
4. Expanded, terminal: the pane switcher opens with the screen, drops Close, and
   gets the header toggle. Reuse `AtSegmented` for the filter as today.
5. The message block: hug + cap, one widget change, phone included.
6. Then the leftovers (hinge, keyboard/hover, tabletop) as their own PRs.

## Acceptance

- Widget tests at 412, 627, 752, 820, 1003 and 1203 dp wide (and 915 × 412)
  assert the class, the 720 cap, the docked pane's width, and that a docked pane
  is not modal (no scrim, Back closes it).
- Existing phone goldens are unchanged except your message, which is one
  deliberate golden update.
- Checked on an AVD with a tablet profile and on the Pad Mini itself: the pane at
  1003 leaves the log 602, which is the tightest real case.

## Final outcome

Shipped in #104 (`bd3e16b`), five commits, each verified before the next.

- **Window model.** `atWindowOf` (Material's 600 / 840), `atPaneWidth` (40%,
  clamped 320–480), `atColumnMax` (720) in `app/lib/design/layout.dart`; the
  tokens from `tokens.css` in the generator and `tokens.dart`, parity proved by
  generating into `/tmp` and diffing.
- **Medium.** `AtColumn` caps Home and the terminal at 720 and centres them:
  measured 820 → 720 at x=50, 752 → 720 at x=16, 412 and 1203 untouched.
- **Expanded.** One `atSheet` route turns all six navigation sheets and
  Settings' Forget into a right-hand pane (480 at 1203, 401 at 1003, full
  height, 1px left edge, no scrim, no grab); `AtPaneSeat` makes the screen give
  up that column so nothing is hidden.
- **The terminal's switcher** opens with the screen at ≥840, has no Close, and a
  44×44 header glyph (semantics label, expanded state, Enter/Space) toggles it.
  Rotation settles it without animating. Portrait is the pull-up sheet, as
  before.
- **Your message** hugs its text at `min(78%, 480)` at every size; the ink wipe
  is preserved inside the cap.

Evidence: `flutter analyze` clean; per-file `flutter test --no-pub` runs,
`terminal_pane` 7, `tablet` 9, `pane` 5, `screens` 53, `switcher_filter` 5,
`two_fingers` 4, `zen_scroll` 9, `question_controls` 12, `home_menu` 27,
`sessions` 9, `workspace_*` 33, `agent_menu` 15, `return` 8, `next` 11,
`settings_*` 7, `offline_foot` 6, `attach` 24, `motion` 10. Regression proofs:
disabling the column cap fails 3 tests, not settling the switcher fails 3,
dropping `atPaneDocked` on open fails the reopen assertion.
`docs/screens/terminal-*.png` regenerated (they are written, never diffed).

What was kept out and why: the OD edge-drag dismissal (OD defers it: "the drag
lands with the app"), the hinge, keyboard and hover for fine pointers, and the
tabletop posture. The APK was not rebuilt, so the phone in Miguel's hand still
draws the old single-width layout until he asks for one.

## Evidence

- Open Design decision BD: `specs/flow.md` (row BD and "Tablet windows"),
  `design-system/DESIGN.md` §4/§5/§6/§9, and the `// 11 window` section of
  `design-system/components.html`, in the `agent-terminal` OD project.
- Review sheets went to Telegram on 20 Nov 2026. The review workspace was
  scratch and may be pruned; the decision does not depend on it.
