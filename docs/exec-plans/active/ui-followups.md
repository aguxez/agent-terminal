# UI follow-ups left by the audits

Last verified: 2026-12-05

Status: drafting
Owner: unassigned
Final outcome:

What the UI and animation audits (goals #7581, #10656, #11238) found and did
not fix, checked against the code at `d95165d2`. Paths are under `app/lib/`.
Anything that changes what the app shows goes through Open Design first
(AGENTS.md, Design).

## Large text and long values

- `screens/terminal.dart`: on a short view with the keyboard up, the working line and background strip should step aside while the slash list is open.
- `screens/media_tiles.dart`: cut file names in the middle, so version and extension stay.
- `screens/media_sheet.dart`: a failed camera save shows the raw exception; say `// couldn't save the photo`.
- `screens/media_sheet.dart`: a screen reader hears `Video, 1 seconds`.
- `screens/media_tiles.dart`: a file with no info shows its 64-character id; say `file`.
- `state/derive.dart`, `screens/canvas/canvas_sheets.dart`: singulars for `1 goals run`, `sorted 1 notes`, `Put away the 1 shipped`.
- `screens/question_controls.dart`: `More ways to allow` is cut at large text; let a button's label take two lines.
- `screens/canvas/canvas_note.dart`: two-line choices, and `+ N more lines` on a long agent note.
- `screens/term_dials.dart`: a model's name is cut in its dial at 320dp; let values take two lines.
- `screens/home.dart`: a three-digit subagent count covers the harness logo; stop at `99+`.
- `screens/terminal.dart` (`workingClock`): roll long runs to days.
- `notify/actions.dart`: a summary notification joins every agent's name; three, then `+N more`.
- `state/canvas_aside.dart`: the parked line says `nothing lost` where `canvas-handoff.md` also draws the tasks left; pick one and record it.

## Things that move on their own

- `screens/home.dart`: `last seen just now` pushes every row down; draw it in the space above the first project.
- `screens/goal_menu.dart`: a note under the close-goal slide moves the knob under the thumb; keep its room.
- Bottom sheets (`screens/agent_peek.dart`, `sessions_sheet.dart`, `home_menu.dart`, `workspace_menu.dart`, `canvas/canvas_sheets.dart`): keep the height they opened at.
- `screens/connect.dart`: a pairing or camera note pushes the viewfinder down; draw it over the viewfinder.
- `screens/terminal.dart`, `goal_view.dart`: keep one line's room above the box for the working and connection lines.
- `screens/conversation.dart`: your message widens as its label becomes `sending …`; hold the width or right-align the label.
- `screens/home_row.dart`: the needs-you dot pushes its line right; hang it in the margin.
- `screens/terminal.dart`: the clock moves when the working word changes; fix the word's column or put the clock first.
- `screens/terminal.dart`: a retitled zen head moves the log while you read up it; keep its height until you return to the end.
- `screens/conversation.dart`: at the end of a log a long reply folds while on screen; fold it once it has left.
- `screens/workspace_view.dart`, `screens/canvas/canvas_over.dart`: a line over or under the canvas moves the Show lens and older lines.
- `screens/media_sheet.dart`: the refused-permission note pushes the camera tile down; draw it under the tile.
- `crates/proto` `Media`: carries no `width` and `height`, so a photo this phone never held reshapes when its preview lands.

## Narrow, dark and other windows

- `screens/question_controls.dart`, `terminal.dart`, `goal_view.dart`: a phone on its side overflows with questions, lists and the keyboard; a compact-height arrangement under 480dp.
- `app/android/app/src/main/res/drawable*/launch_background.xml`: dark mode launches on the paper splash; draw a dark one.
- `screens/photo_viewer.dart`, `camera_view.dart`: they turn light in the dark palette; give them fixed dark tokens and a focus ring in their own colour.
- `design/theme.dart`: selection handles and highlight are Material's blue; draw them in ink.
- `design/pane.dart`: nothing reads the hinge; in book posture seat the docked pane past it.
- Not yet judged on a real phone: the overscroll stretch and press, haptics, selection handles, the navigation bar on Android 14 and older and on vendor skins, keyboard capitals outside Gboard, camera and viewer bars, a foldable.

## Motion: from the keyboard and the finger

- `screens/term_dials.dart`: a dial list opened from the keyboard should open and close at once.
- `screens/canvas/canvas_controller.dart`: a flight asked from a key should land at once.
- `screens/level_route.dart`, `agent_peek.dart`: a release drops the finger's speed; spring it (stiffness 500, mass 1) and let a flick back return.
- `screens/mention_list.dart`: the `@` list rises on typing; no entrance (decision BS draws one).

## Motion: curves, cost and missing transitions

- `screens/switcher_layer.dart`: opens on `easeDrawer` and closes on `easeOut`; confirm or reverse to match the other sheets.
- `screens/conversation.dart`: `new below ↓` leaves on ease-in.
- `screens/voice_glyph.dart`, `voice_meter.dart`: voice off runs on ease-in for about 560ms; ease the words and bars out.
- `design/pane.dart`: the sheet's scrim fades on Flutter's `Curves.ease`; needs a custom sheet route.
- `design/pane.dart`, `screens/composer.dart`, `terminal.dart`, `fold_slot.dart`, `media_tiles.dart`: pane padding, attach and key trays, foot slots and the photo stack animate layout; move them by transforms.
- `design/motion.dart` (`LightOnce`): rebuilds what it lights on every frame; repaint only the coloured layer.
- `screens/level_route.dart` and the zen/raw switch: motion starts with the heaviest build; measure on a phone, then defer.
- `screens/goal_menu.dart`, `workspace_menu.dart`: a sheet's top edge jumps between levels; animate the height.
- `screens/composer.dart` (`AttachedStrip`): the foot and log jump as it comes and goes; fold it.
- `app.dart`: Home and Settings swap instantly; fade as other routes.
- `screens/question_controls.dart`: `More ways to allow` rows appear at once and move Deny and Allow.
- `screens/terminal.dart`: the background strip's list appears at once while its chevron turns.

## Open Design drawings that disagree

- Press under reduced motion: some pages draw none, others keep an instant 0.97 (the app keeps it). Pick one rule, and if it stays, draw a quick tap's press for at least `--t-press` (`design/style.dart`, `PressDip`).
- `screens/term_dials.dart`: a dial's words change colour at once while its ground fades; drop the ground's transition in `group.css`.
- `app/sheet.html` and `connect.html` draw their own `.ring` at 2px; use `.sdot.reconn`.
- The raw foot's `sent Esc` / `sent, hidden` line is drawn in `app/terminal.html` and not built; name it in `flow.md` or remove it.
- `shared/composer.css` `.vrec.out` says ease-in; the app eases dictation's exit out and the drawing should too.
