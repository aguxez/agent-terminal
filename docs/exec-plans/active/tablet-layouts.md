# Tablets and wide windows

Last verified: 2026-11-14

Status: drafting
Owner: unassigned
Final outcome:

## Objective

- Task: give the app proper layouts on tablets, foldables, landscape and
  split-screen windows, built only from the components and rules the design
  system already has. Design in Open Design first, then the app.
- Why now: Miguel asked during the 14 Nov review of the Open Design project
  ("in case we design for tablets we need to properly support that") and then
  set it aside for its own session.
- Non-goals: a separate tablet look, new components, the horizontal-hinge
  (tabletop) posture.

## What a wide window gets today (measured 14 Nov)

Open Design screens, `.device` forced full-bleed:

| Window | Zen text per line | Agent sheet | Home row |
| --- | --- | --- | --- |
| 412 × 915 (reference) | 43 ch | 412 px | name 84 px, tiles 284 px |
| 673 × 841 (Fold inner) | the 915 px phone frame overflows the window | — | — |
| 800 × 1280 | 87 ch | 800 px, Deny/Allow 376 px each | tiles 672 px |
| 1280 × 800 | 142 ch | 1280 px, Deny/Allow 616 px each | ~1000 px empty between name and tiles |

- The only responsive rule is `@media (max-width: 500px)` (`app/shared/base.css`).
  `tokens.css` has no breakpoint, measure or width token.
- App: rotation and split-screen are allowed (no `screenOrientation`,
  `resizeableActivity` default, `configChanges` handles resizes) but there is no
  width class anywhere. `MediaQuery.sizeOf` only sizes sheet heights. The seven
  `showModalBottomSheet` calls have no `constraints`, and `useMaterial3: false`
  drops Material's cap, so sheets span the window. `home.dart` copies the 84 px
  column, the zen log has no measure, raw grows its font to 14 px and then
  leaves an empty strip. There are no hover handlers, and the insets cover the bottom only.

## Proposal to draw

Width classes (Material's): compact < 600, medium 600–839, expanded ≥ 840 and at
least 480 tall (a phone in landscape stays one column).

- **Compact:** unchanged.
- **Medium:** Home rows capped at `--row-max` 720 and centred; sheets
  bottom-anchored, capped at `--sheet-max` 640 and centred; terminal head, log and
  foot capped at `--measure` 72ch; raw uncapped.
- **Expanded:** a list beside the detail. The list is the pane switcher's rows
  (decision Z's content, always visible: workspaces, worktrees, agent names,
  titles, status dots), 376 px wide; the detail is the terminal as built inside
  `--measure`; nothing open shows Home's foot (`N ready` + Next, decision AG).
- Keyboard (Tab between list and detail, arrows and Enter on rows) and hover for
  fine pointers (`FocusableActionDetector`), which DESIGN.md §7 asks for and the
  app does not do today.
- A vertical hinge is a real gap between list and detail
  (`MediaQuery.displayFeaturesOf`).
- Open Design: a `// device` row in every demo bar (phone · fold · tablet ·
  landscape · fit) that resizes `.device`, shared through `app/shared/`.

New tokens (into `tokens.css`, then `AtLayout` through `tool/gen_tokens.dart`,
whose list must grow): `--bp-medium` 600, `--bp-expanded` 840, `--bp-short` 480,
`--measure` 72ch, `--sheet-max` 640, `--side-sheet-w` 400, `--pane-list-w` 376,
`--row-max` 720, `--name-col` 84. No phone value changes.

## Questions for Miguel (recommendation first)

1. **Agent sheet at expanded (extends decision E).** A 400 px panel on the right,
   no scrim, so you answer while watching the terminal (recommended: two-handed
   thumbs are at the sides), or a bottom sheet capped at 640 and centred.
2. **Left column at expanded.** Switcher rows with names and titles
   (recommended), or Home's icon tiles.
3. **Two-finger switcher (Z) at expanded.** Keep it (recommended: redundant, not
   wrong), or turn it off while the list shows.
4. **Next (AG) at expanded.** Unchanged: the next row heads the foot, `N ready` +
   Next sit at the bottom of the list (recommended).
5. **Raw view.** No measure cap, so a tablet shows more columns (recommended;
   write it in DESIGN.md §5 so it isn't "fixed" later).
6. **Tabletop posture.** Park (recommended).

## Steps

1. Ask the questions above in one form.
2. Open Design: tokens, the device row, medium caps, the expanded shell in
   `sheet.html`/`terminal.html` (or a new `app/tablet.html` if the shell needs
   its own page), `components.html` and DESIGN.md §5 "Widths"; review frames per
   `open-design-runtime-inspection` §5, sent to Telegram; lettered decision rows
   once answered.
3. App, in this order, each a PR: tokens + width class helper; medium caps
   (sheet `constraints`, Home row cap, terminal measure); expanded list-detail
   shell; keyboard and hover; hinge.

## Acceptance

- Each answered question has a lettered decision in `specs/flow.md`.
- Widget tests at 412, 673, 800 and 1280 dp wide (and 915 × 412) assert the class,
  the caps and the expanded shell; existing phone goldens unchanged.
- Checked on an emulator AVD with a tablet profile and on a resizable window.

## Evidence

Measurements and screenshots from the audit:
`~/.hermes/cache/scratch/od-review/tablet/` (REPORT.md, `shots/`,
`measure_*.json`); scratch, so it may be pruned.
