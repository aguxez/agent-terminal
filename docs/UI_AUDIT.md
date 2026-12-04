# UI audit (goal #10656)

Five UI skills run over the Flutter app in `app/`, in order: break-ui, fix-layout-shift, mobile-native, review-animations, emil-design-eng. Each step has its own section; section 6 is a later pass over motion only (goal #11238). The skills are written for the web; each rule is read as its Flutter equivalent (`min-width: 0` as `Flexible`/`Expanded`, 200% zoom as `textScaler` 2.0, 320px as 320dp). A fix is built only where it leaves what Open Design draws as it is, or brings the app back to it.

## 1. break-ui

`file:line` is at base `cd2f413`, under `app/lib/`. Every value a screen renders was traced to its source in `crates/proto` and the host; workspace, pane, session, harness and agent names, question text, commands, option labels, working words, model names, file names and error reasons have no length limit there.

**Verified how.** Layout findings are from widget tests at 320x640 and 412x915, `textScaler` 1.0 and 2.0, and from PNGs those tests draw in the light and dark palettes. The test fonts have no CJK, Arabic or emoji glyphs, so those draw as boxes: their wrapping is approximate and was not read on a device. The emulator was used only for the long-log benchmark. Rows marked *code only* have no test.

The benchmark (`scripts/perf.sh`, own emulator, base and branch runs interleaved after a first run right after boot, which is not counted) is inside the budgets of `docs/PERFORMANCE.md`. Build p90 / p99 in ms:

| phase | base `cd2f413`, two runs | this step, two runs |
| --- | --- | --- |
| zen open | 27 / 27, 48 / 48 | 17 / 27, 26 / 36 |
| zen fling | 2 / 8, 3 / 8 | 2 / 9, 3 / 10 |
| zen stream | 4 / 11, 4 / 9 | 3 / 4, 4 / 11 |
| goal open | 45 / 45, 50 / 50 | 58 / 58, 48 / 48 |
| goal fling | 2 / 7, 2 / 5 | 2 / 6, 2 / 9 |
| goal stream | 14 / 33, 19 / 30 | 15 / 24, 14 / 23 |

### Where the worst case is

No switch ships. The worst case is a test fixture at the data boundary, as the host's own JSON lines: `app/test/support/worst_case.dart`. `app/test/worst_case_test.dart` draws every screen against it (58 states at 4 phone and text sizes) and fails on any layout error; at the base 63 of those 232 cases fail, here none. `app/test/long_values_test.dart` holds the values that were cut without an error.

```
flutter test test/worst_case_test.dart
flutter test test/worst_case_test.dart --update-goldens --dart-define=WORST_SHOTS=<folder> [--dart-define=WORST_DARK=true]
```

States: Home (live, offline, menus, sessions), workspace and goal menus, settings, every connect state, the goal (open, offline, done, mention list), zen (working, the four kinds of question with and without the keyboard, slash list, files attached, offline with a countdown), the raw keys, the pane switcher, the agent peek, the canvas (each region, dock, shelf, pickers, sort, new goal, steer, brought in, gathered).

### Part 1: What broke

| # | Severity | Field | Worst-case value | What happened | Fix | Status |
| --- | --- | --- | --- | --- | --- | --- |
| 1 | Broken | a question's options, "more ways to allow", the unread tail | 9 options, long labels | Answers ran off the screen: 368px over at 320dp and 10px at 412dp, both at text x1.0 | The answers scroll under their question. `screens/question_controls.dart:99`, `:170` | Fixed |
| 2 | Broken | pane title (zen head) | 120 characters, text x2.0 | The head filled the screen and pushed the box off | At most 25% of the room above the keyboard, scrolling inside (BL's rule for a long head). `screens/terminal.dart:1029` | Fixed |
| 3 | Broken | goal foot | docked question, offline or mention list, x2.0 | The foot ran 25 to 94px past the screen | The foot gets at most the view under the rail, as zen's; the question or the list gives way. `screens/goal_view.dart:593` | Fixed |
| 4 | Broken | session name (Home rail) | `at-customer-onboarding-rehearsal` | Settings pushed off the rail; later `// offline` cut | The session is cut first; `// offline` keeps its width. `screens/home.dart:347` | Fixed |
| 5 | Broken | settings actions and Appearance | x2.0 | `Forget this machine` cut; the Appearance picker overflowed | Buttons stack when a label would be cut; the picker goes under its name. `screens/settings.dart:190`, `:218` | Fixed |
| 6 | Broken | working verb (zen) | 60-character verb | 505px over; the clock off screen | The verb takes half the line at most and never the clock's room. `screens/terminal.dart:1839` | Fixed |
| 7 | Broken | task result or reason (goal) | short result, x2.0 | Judged to fit at the drawn size, so cut with no way to unfold it; `result` wrapped | The fit is measured at the phone's text size. `screens/quiet_lines.dart:86` | Fixed |
| 8 | Broken | slash list, raw keys, background strip with the keyboard up | 300 skills | The foot overflowed under the keyboard; raw keys were sized for 412dp | The list gives way before the box, the strip is a share of the room above the keyboard, keys fit the width. `screens/terminal.dart:1439`, `:1543`, `:1736` | Fixed (see O1) |
| 9 | Broken | offline countdown | `next try 30s`, x2.0 | `Retry` 98px off screen | The countdown takes a second line. `screens/connection_line.dart:36` | Fixed |
| 10 | Broken | files attached to the box | 3 files, 320dp x2.0 | 126px over | The cells scroll past 20% of the room above the keyboard. `screens/composer.dart:1065` | Fixed |
| 11 | Broken | pane switcher head | x2.0 | `Close` 86px off screen | The controls go under the title. `screens/pane_switcher.dart:158` | Fixed |
| 12 | Broken | canvas lenses, shelf button | x2.0 | Choices off both edges (107px) | They wrap. `screens/canvas/canvas_surface.dart:1504`, `canvas_sheets.dart:116` | Fixed |
| 13 | Broken | gathered notes bar | 3 gathered at 320dp; x1.4 and up | The count cut at x1.0; keys clipped at large text | Keys go under the count, buttons stack. `screens/canvas/canvas_foot.dart:93` | Fixed |
| 14 | Broken | canvas head | `12 moved` beside a long name, 320dp x2.0 | The workspace's name squeezed to nothing | The keys take a second line. `screens/canvas/canvas_head.dart:12` | Fixed |
| 15 | Broken | paired buttons (`Pair again`, `Looks right`, dock and sort pairs) | 320dp x2.0 | Labels cut in their halves | One shared pair that stacks, the design's `.acts` wrap. `screens/home.dart:258`, `goal_calm.dart:157`, `canvas/attention_dock.dart:208`, `canvas/canvas_sheets.dart:422` | Fixed |
| 16 | Ugly | any label allowed several lines | long question header, dock and sheet cards | Clipped at the last line with no ellipsis | Ellipsis. `design/style.dart:106` | Fixed |
| 17 | Ugly | goal rail, zen breadcrumb | long workspace name | The goal number, or `› tab 2 › claude 01`, cut off | The name is cut, the end stays. `screens/goal_view.dart:634`, `terminal.dart:995` | Fixed |
| 18 | Ugly | canvas dock, steer sheet, brought-in targets | long titles | `stalled · quiet …`, `· in #goal`, `· stalled` lost | The title is cut, the end stays. `screens/canvas/attention_dock.dart:421`, `steer_sheet.dart:90`, `canvas_brought.dart:176` | Fixed |
| 19 | Ugly | task number and title (goal) | `#12846`, 120 characters | Number cut; title wrapped although DESIGN.md says it is cut with an ellipsis | The column grows (36 to 96dp); one line until opened. `screens/goal_view.dart:1075` | Fixed |
| 20 | Ugly | numbered list marker | 100 items, large text | `100.` wrapped | The marker column grows. `screens/markdown_view.dart:287` | Fixed |
| 21 | Ugly | long reply fold | x2.0 | The fold counted lines at x1.0; a folded reply reported an overflow in debug | Counted and cut at the phone's text size. `screens/conversation.dart:606`, `markdown_view.dart:228` | Fixed |
| 22 | Ugly | `since you left`, `context compacted` | x2.0 | The divider ran off screen | The words wrap between their rules. `screens/conversation.dart:641`, `terminal.dart:1942` | Fixed |
| 23 | Ugly | tool verb | `searched`, an unnamed tool | Broke as `searche/d` | One line; the column follows the text size. `screens/terminal.dart:1984` | Fixed |
| 24 | Ugly | skill name in the slash list | 70 characters | Clipped, its description gone | The name takes 70% at most. `screens/slash_list.dart:252` | Fixed |
| 25 | Ugly | commands in menus, last-seen line | long paths, long session | Clipped silently | Drawn whole, as the design wraps commands. `screens/workspace_menu.dart:814`, `home_menu.dart:245`, `connect.dart:285` | Fixed |
| 26 | Ugly | fixed boxes: closed-workspace row, question count, folder chip, option number, canvas answer field, loose pile, preview word, file tile | 3-digit counts, long folders, x2.0 | Content cut or wrapped inside the box | Boxes follow their content. `screens/workspace_menu.dart:300`, `home_row.dart:181`, `home_menu.dart:206`, `question_controls.dart:420`, `canvas/canvas_note.dart:598`, `:657`, `media_tiles.dart:53`, `:856` | Fixed |
| 27 | Ugly | media sheet's count | a video attached earlier, past the first page | Counted as a photo | The attachment says what it is. `screens/media_sheet.dart:330` | Fixed (code only) |
| 28 | Fragile | reply rows, goal dock | any | A `RegExp` built in `build`; a height that could go negative | Built once; floored at zero. `screens/conversation.dart:1069`, `goal_view.dart:1604` | Fixed |

### Needs Open Design

Each needs new copy, a new element or a changed look. None is built.

| # | Where | What happens | Proposal |
| --- | --- | --- | --- |
| O1 | zen, 320x640 x2.0, keyboard up, slash list | The working line and strip leave the list no room | While the list is open on a short view, the working line and the strip step aside |
| O2 | `screens/media_tiles.dart:872`, `:909` file names | An end ellipsis hides the version and extension | Middle ellipsis: `Q3 Board Deck — FIN…by legal].pdf` |
| O3 | `screens/media_sheet.dart:146` | A failed camera save shows the raw exception | `// couldn't save the photo` |
| O4 | `screens/media_sheet.dart:295` | A screen reader hears `Video, 1 seconds` | `Video, 1 second` |
| O5 | `screens/media_tiles.dart:894` | A file with no info shows its 64-character id | Say `file` |
| O6 | `state/derive.dart:402`, the sort sheet, the shelf | `1 goals run`, `sorted 1 notes`, `Put away the 1 shipped` | `1 goal runs`, `sorted 1 note`, `Put away the shipped one` |
| O7 | `screens/question_controls.dart:153` | `More ways to allow` is cut at x2.0 (`.btn` never wraps) | Let a button's label take two lines at large text |
| O8 | `screens/canvas/canvas_note.dart:304`, `:242` | A long choice is cut; an agent's note past 8 lines cannot be read | Two-line choices; `+ N more lines` on a note, as BL folds a head |
| O9 | `screens/term_dials.dart:343` | A model's name is cut in its dial at 320dp | Two-line dial values |
| O10 | `screens/home.dart:752` | A three-digit subagent count covers the harness logo on its tile | `99+` |
| O11 | zen working clock | 1,284 hours reads `1284h 0m` | Roll to days: `53d 12h` |
| O12 | `notify/actions.dart:577`, `:630` | A summary notification joins every agent's name | Three names, then `+N more` |
| O13 | canvas parked line, `screens/canvas/canvas_aside.dart:578` | The app says `· nothing lost` where `canvas-handoff.md` draws the tasks left | Decide which, and record it |

### Part 2: Decisions for you

Taken in this step, each keeping the drawn look at drawn sizes:

- A long zen title scrolls inside its share of the screen rather than clamping, so all of it stays readable. The goal's head is a row of its log and already scrolls with it.
- The Appearance picker goes under its name at large text rather than shrinking beside it.
- The task-number column grows with the longest number rather than cutting it.

Open:

- A long project name on Home is cut on one line. `app/sheet.html` lets a workspace name wrap, `specs/flow.md` says rows never change height: keep one line.
- Right-to-left names are drawn in a left-to-right paragraph, so they shape correctly and stay left-aligned: keep it, the app is read left to right.

### Left, with why

- Menus, the sessions sheet, the shelf and sort sheets, a goal's task list and a markdown table build every row at once. The counts that would hurt (hundreds) are far past real use; making them lazy is a performance change of its own.
- A very long first line makes a tall goal head: it is a log row and scrolls.
- A table's fold height is estimated from its rows, and a fold at x1.0 can cut mid-line across block gaps.
- A canvas note's label wraps as far as your own answer does: nothing is lost and its height is measured.
- Counts are not grouped (`1284 subagents`), and diff counts follow git.
- The canvas's two keyboard-only keys would overlap at x2.0; only the focused one is drawn.
- Failure reasons in menus have no height cap; their sheets scroll.
- The box stops growing at 120dp and scrolls, as drawn.

### Not applicable

- Hover states: touch only, and no style depends on hover.
- Initials and avatar fallbacks: the app draws harness logos in one ink colour, not people's avatars.
- Broken or distorted images: previews decode into fixed tiles with a word in their place.
- Escaping and `dangerouslySetInnerHTML`: `Text` draws markup literally; markdown is drawn only where the design draws it.
- 2560px wide: the app seats its columns (decision BD).
- Locale number formats: the app is English only.

### Part 3: What held up

- Long titles and names in rows already cut with an ellipsis; menu rows hold their actions.
- Plurals for agents, sessions, subagents, processes, tasks, note counts and notifications (the exceptions are O4 and O6).
- Empty states wrap; a pane with no title has a fallback.
- Sheets subtract the keyboard; the question's own text is capped and scrolls; tables and code scroll sideways.
- Your message stays within 78% of the width; long URLs wrap.
- Canvas note heights are measured with the text scaler, and region sizes scale with it.
- Both palettes: every screen draws from the tokens, the new pieces included.

## 2. fix-layout-shift

No `fix-layout-shift` skill is on the machine; the brief is goal #10656 step 2. A layout shift is content already on screen moving without the person moving it. `file:line` is at base `f8fc233`, under `app/lib/`.

**Verified how.** Every row marked *Fixed* has a test in `app/test/layout_shift_test.dart` or `attention_dock_test.dart` that fails without the fix. The tests for rows 1 and 4 run at 320x640 and 412x915, `textScaler` 1.0 and 2.0, keyboard down and up (the log that arrives late at one size); the others at the size their shift shows at. Rows under *Needs Open Design* and *Left* are read from code only, and how far or how often they move was not measured. Nothing here was judged by eye on a phone; the emulator was used only for the long-log benchmark.

### Findings

| # | Severity | Where (file:line) | What moves, and when | Cause | Fix | Status |
| --- | --- | --- | --- | --- | --- | --- |
| 1 | Jump | `screens/conversation.dart:607` (zen and a goal) | You scroll up to read a long reply; a newer one arrives and the one you are reading folds to 12 lines | Decision O's fold applied whatever you were looking at, against J's "stay put" | A reply that turns foldable while you are scrolled up stays whole until its row is built again. At the end it folds as before (see N10) | Fixed |
| 2 | Jump | `screens/canvas/attention_dock.dart:508`, `:558` | A card shows one **Done**; something starts to wait and the button becomes **Done for now** and **Next** under the thumb. The preview Next leads to could also change | The next item was read again on every update | What comes next is fixed as the card opens; if that item stops waiting, the queue's head stands in | Fixed |
| 3 | Jump | `screens/media_tiles.dart:402` | After a restart a lone photo is drawn square, then takes its shape when its picture is read: everything under it moves | The shape was known only with the picture's bytes | The sizes of kept previews are read at start. A photo this phone never held still reshapes (see Left) | Fixed |
| 4 | Twitch | `screens/conversation.dart:310`; zen and a goal | A log's first frame, or the first that has its rows, is drawn from the row the lazy list is centred on, then jumps to the end or to where you left it | The jump was asked for after the frame | The first layout with rows puts the offset there. A log that opens at `since you left` still settles over frames | Fixed |
| 5 | Twitch | `screens/home_row.dart:123` | At large text a row loses its line away from devbox and shrinks; the rows below climb (decision E: rows never change height) | The 44dp minimum holds both only at the drawn size | The row keeps the room of name and line at the phone's text size; nothing changes at x1.0 | Fixed |
| 6 | Twitch | `screens/terminal.dart:1834` | A subagent's clock goes `1m 10s` → `2m 0s` → `2m 10s` and its goal beside it rewraps back and forth | The clock took only its current width | A row's clock keeps the widest room it has taken. It still grows once at `1m 0s` and `1h 0m` (see Left) | Fixed |
| 7 | Twitch | `screens/goal_view.dart:1021` | The first tasks land: the plan's fold replaces `// … is planning the tasks` 2.5dp taller | Different padding and no minimum height | The planning line stands as tall as the fold. Where large text wraps it to two lines, it is still taller | Fixed |

### Needs Open Design

Each needs a reserved blank, a new place or a changed look. None is built.

| # | Severity | Where (file:line) | What moves, and when | Proposal |
| --- | --- | --- | --- | --- |
| N1 | Jump | `screens/home.dart:290` | Devbox drops: `last seen just now` is put above the rows and all of them move down, under a finger too | Draw it inside the 18dp above the first project, which stays that tall while live |
| N2 | Jump | `screens/goal_menu.dart:148`-`:161` | Close-goal sheet: a reconnect or refusal note appears under the slide, and the knob moves up under the thumb | Keep one note line's room under the slide; a refusal's code tile scrolls above it |
| N3 | Jump | `screens/agent_peek.dart:168`, `:182`; `screens/sessions_sheet.dart:116`; `screens/home_menu.dart:206`, `:247`; `screens/workspace_menu.dart:272`, `:310`; `screens/canvas/canvas_sheets.dart:216`, `:353`; `screens/workspace_menu.dart:407`, `:446` | A bottom sheet is as tall as its content, so a note, a question, sessions, folders, roles, effort rows or the sort answer arriving pushes everything above up | A sheet keeps the height it opened at and scrolls inside; the sort sheet and Workspace settings open at the height of their answered form |
| N4 | Jump | `screens/connect.dart:204` | A pairing note (or a camera error) is put above the viewfinder: the square, the paste field and **Pair** move down | Draw the note over the top of the viewfinder |
| N5 | Twitch | `screens/terminal.dart:1416`, `screens/goal_view.dart:1263`, `screens/conversation.dart:794` | The working line comes and goes with a turn, and the connection line (about 50dp) with the link: a log read at its end moves each time, and by about 25dp when one replaces the other | While the box is zen or a goal's, keep one line's room above it at the connection line's height. Today's look has none when idle, and `app/terminal.html` draws the two at different heights |
| N6 | Twitch | `screens/conversation.dart:838` | A short message of yours widens to the left as its label goes `you · 14:32` → `you · sending …` → `you · still sending · tap for options`, carrying its words | While on its way, the block is already as wide as `you · sending …`, or the label is right-aligned |
| N7 | Twitch | `screens/home_row.dart:127` | A workspace starts needing you: the yellow dot pushes its line 16dp right | Let the dot hang in the row's left margin |
| N8 | Twitch | `screens/terminal.dart:1908` | Hermes changes its working word and the clock beside it moves sideways | A fixed column for the word, or the clock first |
| N9 | Twitch | `screens/terminal.dart:1031` | The harness rewrites its title to one more or fewer lines while you read up the log: the log moves by a line | While scrolled up the head keeps its height until you return to the end |
| N10 | Twitch | `screens/conversation.dart:607` | At the end of a log, the previous long reply folds under your eyes as the next one arrives (decision O) | A reply that is on screen folds only once it has left it |
| N11 | Twitch | `screens/workspace_view.dart:899`, `screens/canvas/canvas_over.dart:133` | A line over the canvas appears: the Show lens drops about 52dp; a new line under the canvas lifts the older ones | Give the lens a place of its own; new lines join above the older ones |
| N12 | Twitch | `screens/media_sheet.dart:225` | The photo permission is refused after the sheet opened: the note pushes the camera tile down | Draw the note under the camera tile |

### Left, with why

- A photo this phone never held (an agent's reply, another device's message) is square until the host's preview lands. The message carries no size: it needs `width` and `height` on `Media` in `at-proto`, a protocol change for the orchestrator.
- Zen catching up (`screens/terminal.dart:1090`) folds tool lines that arrive while it is open, where AH says "never while you watch live". Nothing tells history that synced late from lines that just happened; it takes someone else restarting the agent while you read.
- A workspace with no lead draws its empty canvas and then the agent list when the log lands (`screens/workspace_view.dart:855`): until then the phone cannot know there are no notes.
- A canvas placed before its log snaps to the whole workspace when it arrives (`screens/canvas/canvas_surface.dart:596`), on a cold start. A flight there would be motion Open Design does not draw.
- A goal's tasks changing moves the regions and tiles under it (`state/canvas_layout.dart:238`): regions size to their rows and travel, as drawn.
- Live lists reorder or lose rows while open: the no-lead agent list (`state/derive.dart:176`), the switcher's **active** side (`screens/pane_switcher.dart:92`, and its sheet grows under **all**, `:136`), the shelf. Holding an old order would show states that are no longer true.
- `1 of 2` joining a question's header can wrap it a line (`screens/question_block.dart:165`); the answers are at the foot's bottom and stay put, a hard line's widen link under them does not.
- `hermes 01 was told` appears under your message, and a goal's head gains its result: each is the new line arriving.
- A strip clock still rewraps once when it gains a character: room for the longest clock cut goals that fit today (`docs/screens/terminal-zen-subagents.png`).
- A voice model's button changes width with its word (`screens/settings.dart:597`), and a long diagnostics line wraps (`:339`): both follow your own tap.
- Home's mic glyph moves when the foot swaps to **Pair again** / **Retry** (`screens/home.dart:251`): it is drawn 16px above whatever the foot holds.
- With the keyboard moving, a log at its end follows one frame behind (`screens/conversation.dart:353`).

### Not applicable

- CSS `aspect-ratio`, `width`/`height` attributes: read as `AspectRatio` and reserved boxes.
- Web font swaps: Geist ships in the app.
- `scrollbar-gutter`, `content-visibility`: no Flutter meaning.
- `tabular-nums`: the counters are set in GeistMono, whose digits are one width; the dictation clock and the download figures also ask for tabular figures.

### What held up

- The app draws nothing but its background until settings and paired hosts are read, so no screen flashes defaults; Home before its first fleet is empty rather than a placeholder.
- A log stays put when rows land above it (the centred lazy list, and BN's older page), follows its end when the keyboard or foot changes, and keeps your place while scrolled up.
- The foot is bottom-anchored: the box, a docked question's answers and the mic keep their place when lines appear above them.
- Retry keeps its place while an attempt runs (AN); Home's need line keeps its place when silent.
- Enter, stop, the tray and the dictation row sit in fixed slots; the working line's clock grows into empty room.
- Canvas notes reserve their media's height before any preview; photo grids, video badges, file rows and the media sheet's cells are fixed boxes.
- Markdown draws no images; links change only their colour and rule.
- A row's tile marks, subagent badges and the new-row light are overlays.

### Long-log benchmark

`scripts/perf.sh`'s driver and profile builds on a private emulator (swiftshader), base `f8fc233` and this step interleaved after a first run right after boot, which is not counted. Build p90 / p99 in ms:

| phase | base, three runs | this step, three runs |
| --- | --- | --- |
| zen open | 34 / 34, 36 / 40, 29 / 51 | 74 / 74, 57 / 57, 83 / 83 |
| zen fling | 2 / 8, 2 / 8, 2 / 8 | 2 / 8, 3 / 8, 2 / 9 |
| zen stream | 5 / 14, 4 / 11, 5 / 11 | 5 / 8, 6 / 13, 5 / 10 |
| goal open | 24 / 54, 40 / 40, 39 / 39 | 1 / 62, 1 / 56, 1 / 63 |
| goal fling | 2 / 7, 1 / 6, 1 / 6 | 2 / 5, 1 / 6, 1 / 5 |
| goal stream | 17 / 30, 16 / 29, 17 / 27 | 15 / 24, 17 / 25, 17 / 26 |

Everything is inside the budgets of `docs/PERFORMANCE.md`, and fling and stream match the base. **The worst frame of an open is longer** (zen up to 83 against up to 51, of a 100 budget): row 4 puts the offset at the end inside the first layout, so the walk from the centred row to the end that was spread over the first frames now falls in one (a zen open took 3 frames against 6 to 8). The time of a whole open was not measured. A goal's open p90 reads 1ms only because one long frame is now a smaller share of its frames.

## 3. mobile-native

The skill's symptom table, read for a native Flutter app on Android. `file:line` is at base `7b33b0c`, under `app/lib/` unless a path says otherwise.

**Verified how.** Fixes have tests in `app/test/native_feel_test.dart`; without them there are the `android/` themes and window ground, the canvas field's cursor, sentence capitals on the canvas's two fields, and the unselectable wrappers on the goal's fold and grant offer (the button's own is tested). *Held up* rows are read from code unless said otherwise. On a private headless emulator (Pixel 7 profile, Android 16 / API 36, swiftshader, driven by a throwaway build over a fake gateway) I saw: the blue glow at the base and the stretch after; the unreadable buttons of a three-button bar after a switch to dark, and readable ones after; three-button and gesture navigation; the goal's foot over the keyboard, sentence capitals after; a sheet's paper reaching the screen's edge; landscape, with and without the keyboard. The photo viewer, camera, sheet widths and selection were checked by tests only. **No real phone was used.**

### The symptom table

| Problem | Flutter/Android equivalent | Where (file:line) | Status | Why |
| --- | --- | --- | --- | --- |
| Hover state stuck after tap | `MouseRegion`, `hoverColor` styling on touch | `app.dart:331` | Held up | No hover styling anywhere; Material's splash and highlight are off |
| Gray/blue flash on tap | Ink splash and highlight; Material 2's overscroll glow | `app.dart:331` | Fixed | No tap flash, but every list and log glowed blue past its end (seen on the emulator). Lists now stretch (`design/theme.dart` `AtScrollBehavior`), as the design's `.scroll` does on Android |
| Layout has the wrong height | `100dvh`: `viewInsets`, `resizeToAvoidBottomInset` | `app.dart:345`, `:461`, `:582` | Held up | The app pads Home, routes and levels by the keyboard, sheets subtract it; seen on the emulator |
| Page zooms into the input | none | | Not applicable | A native field never zooms the screen. Text scale is never clamped |
| Tap feels laggy | Feedback on pointer-down | `design/style.dart:232` | Fixed | Inside a list a finger's landing is reported only as it lifts, so a quick tap showed no press at all. A lift now waits for the 120ms press to arrive; a scroll lets go at once, and reduced motion keeps the instant release |
| Pull-to-refresh hijacks scroll | `RefreshIndicator` | | Not applicable | The app has none |
| Content stops at the notch | `SafeArea`, `MediaQuery.paddingOf`, cutouts | `design/style.dart:728`, `screens/home.dart:256` | Fixed | Behind three buttons the last row of every sheet and **Pair again** / **Retry** on an offline Home drew 28dp under the bar. Status bar, side insets, switcher, peek, viewer, settings, connect and every foot already cleared theirs |
| Long-press selects button text | `SelectionArea` over controls | `design/style.dart:274`, `screens/goal_calm.dart:118`, `:205`, `screens/conversation.dart:903` | Fixed | Zen's and a goal's logs are selectable, so holding **retry**, **Looks right**, a grant or a fold selected its words |
| (the other half) content that should select | `SelectionArea` on what is copied | `design/style.dart:647`, `screens/home.dart:817`, `:844`, `:963` | Fixed | `app/sheet.html` keeps the empty state's command copyable and `.q-code` selects; no `CodeTile` could be held. On Home the command keeps its hold instead of opening Home's menu. Canvas tiles stay unselectable: a hold there is the canvas's |
| Carousel scrolls vertically | Gesture arena conflicts, Android back | | Held up | Sideways swipes (levels, switcher, tray, strip) are horizontal recognizers; Back goes through `PopScope` everywhere. Predictive back is on by default for `targetSdk` 36 on Android 16 and Back worked there |
| Status bar color doesn't match | `SystemUiOverlayStyle` per theme and surface; edge-to-edge on Android 15 | `design/theme.dart:99`, `screens/photo_viewer.dart:102`, `screens/camera_view.dart:30`, `:183` | Fixed | The photo viewer and camera are dark over a light app and kept dark status icons |
| Status bar color doesn't match | Three-button navigation bar | `design/theme.dart:99`, `app/android/app/src/main/res/values*/styles.xml` | Fixed | Android 15 laid a scrim in the colour of the theme the activity started with, and a window launched light forced dark buttons: after a switch to dark they were white on light grey, or dark grey on the dark ground. The scrim is off, the icons follow the palette, and the themes draw the bar's background themselves |
| Status bar color doesn't match | Window behind Flutter, launch screen | `app/android/app/src/main/res/values*/styles.xml:16` | Fixed (window), N2 (splash) | The window behind Flutter was white or black; it is now the app's ground |
| (theme) Material's own widgets | `ThemeData.brightness` | `app.dart:331`, `screens/canvas/canvas_note.dart:619` | Fixed | The theme stayed light in the dark palette, so the selection toolbar came up white; the canvas's own-words field drew a blue cursor |
| (keyboard) the keyboard to ask for | `keyboardType`, `textCapitalization`, input actions | `screens/composer.dart:458`, `screens/question_controls.dart:322`, `screens/canvas/canvas_note.dart:619`, `screens/canvas/new_goal_sheet.dart:165`, `screens/connect.dart:475` | Fixed | Every message started lowercase where the design's textareas keep sentence capitals; the pairing link got a text keyboard, not a link one. Raw input, secrets, folders and branch names already turn correction off |
| Right in Chrome, wrong on phone | Test on hardware | | Left | Emulator only: see *What needs a phone* |
| Narrow column floating on a tablet | Window size classes, a capped column | `screens/attach_menu.dart:18`, `screens/media_sheet.dart:29` | Fixed | Screens and sheets keep the 720 column (BD), but the **+** menu and the media picker spanned a medium window or a landscape phone, and an expanded window did not dock the menu |
| Rows stretch to 1200px | Cap the reading column | | Held up | `AtColumn` caps it at 720 |
| A sheet covers its content on a wide screen | Supporting pane at 840+ | | Held up | `atSheet` docks (BD); the **+** menu joins it above |
| (tablet) foldable hinge | `MediaQuery.displayFeatures` | | Left | Nothing reads the hinge and no foldable emulator was set up. A pane on a book-posture device may straddle it; what to do about it is a layout to draw (N5) |
| (gesture) haptics | `HapticFeedback` where drawn | | Held up | The holds, the view switch, level swipes, slide to confirm, dials and canvas holds fire them |
| (manifest) `windowSoftInputMode`, themed icon | `adjustResize`, adaptive icon with monochrome | `app/android/app/src/main/AndroidManifest.xml` | Held up | Both as decision 35 draws them; no orientation lock |

### Needs Open Design

None is built.

| # | Where (file:line) | What happens | Proposal |
| --- | --- | --- | --- |
| N1 | `screens/question_controls.dart:143`, `screens/question_block.dart:161`, `screens/terminal.dart:1455`, `screens/goal_view.dart:1260` | A phone on its side. In a throwaway sweep of the worst-case data at 915x412 with a 200dp keyboard: approve, choose and secret questions overflow by 16px, an unread one by 76, the slash list by 75, raw keys by 30, the goal's mention list by 80; without the keyboard a secret overflows by 32, attached files by 42, an approval by 6. On the emulator the goal's docked question shrank to a sliver over the keyboard | A compact-height arrangement (under 480dp): while the keyboard is up, the rail, head, working line and strip step aside and the question and box take the screen. Extends O1 of section 1 |
| N2 | `app/android/app/src/main/res/values-night/styles.xml:7` | A phone in dark mode launches on the paper splash, then cuts to the dark ground | Draw a dark splash (`--bg` #121211, light mark); decision 35 says both grounds are paper |
| N3 | `screens/photo_viewer.dart:102`, `screens/camera_view.dart:233` | In the dark palette `--ink` is light, so the viewer and the camera's bar turn light, though BZ says camera and media overlays do not change | Give them fixed dark tokens |
| N4 | `app.dart:331` | Selection handles and highlight are Material's blue | Draw `::selection` and the handles in ink |
| N5 | `design/pane.dart` | No rule for a fold | In book posture, put the docked pane on the far side of the hinge |

### Left, with why

- The canvas is drawn edge to edge, so with the three-button scrim off its tiles can pass under the buttons while you pan, as they pass under a gesture bar. Every list, foot and sheet stops above them.
- `screens/canvas/attention_dock.dart:173` clears the system inset but not decision 16's 28dp in gesture navigation. It is not under the bar; moving it changes where the dock sits.
- Predictive back on Android 13 to 15 needs `android:enableOnBackInvokedCallback`; it changes how Back is delivered on versions not run here. In-app predictive transitions would be motion Open Design does not draw.

### Not applicable

- `100dvh` / `100svh`, `viewport-fit=cover`, `theme-color`, `touch-action`, the 300ms delay, `@media (hover)`: no Flutter meaning beyond the rows above.
- `user-scalable=no`: the app never limits text scale.

### What was wrong, what changed, what needs a phone

- **Under the system's bars:** sheets and Home's offline foot ignored the bottom inset: `SheetSurface` adds it; `home.dart`'s offline foot adds it.
- **Bars unreadable:** `systemBarsOn` (`design/theme.dart`) turns the scrim off and sets icons per surface; the viewer and camera declare theirs; `styles.xml` draws the bar background with no colour.
- **Blue where nothing is drawn blue:** `AtScrollBehavior`, `atThemeData`, the canvas field's `cursorColor`.
- **Touch:** `Pressable` finishes a quick press; `AtButton` and the goal's folds are not selectable; `CodeTile` is.
- **Keyboard:** `textCapitalization: sentences` on prose, `TextInputType.url` on the pairing link.
- **Wider windows:** the **+** menu opens through `atSheet`; the picker takes the column on a medium window.

**What needs a phone:** the stretch and the press as they feel under a finger; haptics; selection handles over a log; the navigation bar on Android 14 and older and on a vendor skin; the keyboard's capitals on a keyboard other than Gboard; the camera and photo viewer bars; a foldable.

### Long-log benchmark

`scripts/perf.sh` on the private emulator, base `7b33b0c` then this step, one run each. Build p90 / p99 in ms:

| phase | base | this step |
| --- | --- | --- |
| zen open | 67 / 67 | 55 / 55 |
| zen fling | 2 / 8 | 2 / 8 |
| zen stream | 3 / 6 | 3 / 6 |
| goal open | 1 / 78 | 1 / 67 |
| goal fling | 2 / 6 | 1 / 5 |
| goal stream | 18 / 26 | 18 / 29 |

Inside the budgets of `docs/PERFORMANCE.md` and level with the base.

## 4. review-animations

`file:line` is at base `94c9cd1`, under `app/lib/`. Goal #7581's review (`docs/ANIMATION_AUDIT.md` section 4, at `756ab49`) is the starting point: what it fixed was not repeated, what it left open was checked again, and everything added or changed since (the canvas, goal and workspace views, Levels, holds, the term dials, the agent peek, media picks) was reviewed against the skill's ten standards. `s/` below is `screens/`.

**Verified how.** Rows 1 to 7 have widget tests that fail without the fix (`test/motion_review_test.dart`, `term_dials_test.dart`, `screens_test.dart`, `canvas_notes_test.dart`; row 4's home and workspace back keys share `MenuRow`'s `Pressable` and have no test of their own). On a private headless emulator (Pixel 7 profile, Android 16 / API 36, swiftshader, profile build of a throwaway walkthrough over a fake gateway) I recorded the screen and read it frame by frame at 5 frames a second: the brought-in ghost flying back and slowing into its place (animations slowed 6x); a level caught while coming in holding where it was, then following and returning (6x); a menu row going down under a held finger (real speed); the canvas hold ring coming up and going on release (6x), too faint in the frames to judge its curve. **Not watched:** the agent tile and dial presses, the back keys, the chevron's turn, the dial's hold line. How any of it feels under a finger was not judged, and **no real phone was used**. Every row below row 7 is from code only.

### Part 1: Findings

| # | Severity | Before | After | Why | Status |
| --- | --- | --- | --- | --- | --- |
| 1 | High | `s/level_route.dart:128`: a swipe catching a level still coming in reads it as at rest | It is taken from where it is drawn, then follows the finger | Interruptibility: it jumped up to 16px under the finger | Fixed |
| 2 | Medium | `s/canvas/canvas_hold_ring.dart:28`: the ring leaves on ease-out run backwards, which is ease-in | `reverseCurve: AtMotion.reverseEaseOut` | No ease-in on UI; `canvas.html` `.holdr` goes both ways on `--ease-out` | Fixed |
| 3 | Medium | `s/strip_tile.dart:216`, `s/term_dials.dart:404`: a quick tap on an agent tile or a term dial never visibly goes down | `Pressable`'s press, shared as `PressDip`: a lift waits for the 120ms to arrive | Feedback; the landing is reported only as the finger leaves | Fixed |
| 4 | Medium | `s/menu_parts.dart:74` (`MenuRow`), `:171` (`MenuBack`), `s/workspace_menu.dart:333`, `:642`, `:748`, `s/home_menu.dart:176`: no press | `Pressable`; a disabled row stays still | `sheet.html` draws `dir press` and `wm-back press`, scale .97 on `--t-press` | Fixed (was ANIMATION_AUDIT section 1 row 1) |
| 5 | Low | `s/terminal.dart:1740`: the background strip's chevron flips | `AnimatedRotation`, `tFade`, `easeOut`; at once under reduced motion | `terminal.html` `.subs-h .chev` turns in `--t-fade` | Fixed (the chevron half of ANIMATION_AUDIT section 1 row 3; the list still appears at once) |
| 6 | Low | `s/term_dials.dart:371`: the hold line grows by `widthFactor`, a layout each frame | Horizontal scale | Transforms only; `.dial::before` is `scaleX` | Fixed |
| 7 | Low | `s/canvas/canvas_brought.dart:247`: a brought-in thing let go off the canvas vanishes there | It returns to where it was pulled from on BB's spring; at once under reduced motion | `canvas.html` springs its ghost back; vanishing reads as if something took it | Fixed |
| 8 | Medium | `s/term_dials.dart:123`: the dial's list opened with ↑ or the context-menu key rises | At once, both ways | No motion on a keyboard action; CH and BF already say so for Levels and the photo stack, but `group.js` animates this one | Needs Open Design |
| 9 | Medium | `s/canvas/canvas_controller.dart:156`, `:160`: **fit** and the other flights asked from a key fly when the key was pressed on a keyboard | Land at once | As row 8; `canvas-handoff.md` lands flights at once only under reduced motion | Needs Open Design |
| 10 | Medium | `s/level_route.dart:216`, `s/agent_peek.dart:340`: a level or the peek let go returns or leaves on a fixed curve, dropping the finger's speed; past 40% (`s/surface.dart:22`) or a quarter (`agent_peek.dart:328`) it leaves even when flicked back | BB's spring (stiffness 500, mass 1) seeded with the finger's speed; a flick back of 0.5 px/ms returns | Gestures hand off velocity; the dock and the pane beside already do. CH and `group.css` draw the curves | Needs Open Design |
| 11 | Medium | `s/switcher_layer.dart:189`, `:198`: opens on `easeDrawer`, closes on `easeOut` | The reverse | Cohesion with the other sheets | Already in ANIMATION_AUDIT.md (#23), needs Open Design |
| 12 | Medium | `s/conversation.dart:571`: `new below ↓` leaves on ease-in | `reverseEaseOut` | No ease-in on UI | Already in ANIMATION_AUDIT.md (#25), needs Open Design (BS) |
| 13 | Medium | `s/voice_glyph.dart:329`, `:344`, `s/voice_meter.dart:208`, `:457`: voice off runs on ease-in, about 560ms | Ease-out for the words and bars | Ease-in on a tap, over 300ms | Already in ANIMATION_AUDIT.md (#26), needs Open Design (AT, AU, AV) |
| 14 | Low | `s/mention_list.dart:27`: the @ list rises on typing | No entrance | Keyboard-initiated | Already in ANIMATION_AUDIT.md (#27), needs Open Design (BS) |
| 15 | Low | `design/pane.dart:48`, `s/terminal.dart:1543` and the composer tray: padding, width and height animate | Transforms | Layout each frame | Already in ANIMATION_AUDIT.md (#28, F2, F8), needs Open Design |
| 16 | Low | `design/pane.dart:77`, `:96`: the sheet's scrim fades on Flutter's `Curves.ease` | The sheet's own curves | Cohesion (§7) | Already in ANIMATION_AUDIT.md (#24), left: needs a custom sheet route |
| 17 | Low | `design/motion.dart:69`: AE's light rebuilds what it falls on for its whole run, now a canvas goal's head too (`s/canvas/goal_region.dart:334`) | Repaint only the coloured layer | Cost | Already in ANIMATION_AUDIT.md (F13), left: rare, and every caller reshapes |

Also still as ANIMATION_AUDIT.md has them: its section 1 rows 3 (the list's height), 4 and 7, and F19 (route switches start with their heaviest build). Its section 1 row 2 and #21 are gone with the files they named, and so is F4's drop reorder.

### Needs Open Design

| Row | Proposal |
| --- | --- |
| 8 | CL: "A list opened from the keyboard is there at once, and closes at once," with `group.js` skipping the fold's transition when it is opened or shut from `keydown` |
| 9 | Canvas handoff, motion: "A flight asked from the keyboard lands at once, as under reduced motion," with `canvas.html` treating a click whose `detail` is 0 as `group.js` does |
| 10 | CH and CJ: "A level or peek let go goes on or returns on BB's critically damped spring (stiffness 500, mass 1) seeded with the finger's speed, and can be caught; a flick of 0.5 px/ms back returns it, however far it came," in place of `--t-flip` / `--t-enter` `--ease-out` |
| 11 | §7: "The pane switcher opens on `--ease-out` in `--t-enter` and closes on `--ease-drawer` in `--t-exit`, as every sheet," if the drawing's order was not meant |
| 12 to 15 | As ANIMATION_AUDIT.md rows #25 to #28 propose |

### Reviewed and kept

- **Docks and the pane beside** (`s/canvas/dock_panel.dart`, `goal_beside.dart`): enter ease-out, leave faster, release on a spring from the finger's speed, catchable, reduced motion at once.
- **Canvas** (`canvas_surface.dart`, `canvas_controller.dart`): one transform for the world, flights retarget from where they are and a finger catches them, settles and lens changes go on from the current value, used notes leave and return as the handoff times them. The prototype flies on stiffness 260; the spec says BB's 500, which the app has.
- **Holds** (`hold.dart`, `hold_ring.dart`, `hold_to_terminate.dart`): linear fills, quick ease-out releases, as `group.css`.
- **State changes** (`strip_tile.dart` fill, `question_block.dart` arrival, `goal_view.dart` folds, `term_dials.dart` turn and rise, `page_turn.dart`, `media_tiles.dart` picks and stack): the design's tokens, reversible from where they are, reduced motion honoured.
- **Voice's tray** leaves on ease-out where `composer.css` says ease-in. The app is right by the skill; the drawing should follow when #26 is settled.

Left, with why: catching a level's entrance brings its opacity to full at once (one value drives both; the position is what the finger holds). Canvas arrivals that happened off screen play when first panned to. `s/goal_calm.dart:107`'s offer comes in over `tEnter` and goes at once (an exit may be quicker).

Not applicable: hover gating (touch app, no hover motion); CSS `transition: all`, keyframes and `@starting-style` (Flutter's controllers retarget from their current value); `transform-origin` on popovers (the app has sheets and in-place lists, no anchored popover).

### Part 2: Verdict

1. **Feel-breaking regressions:** the level jumping when caught (1) and the ring's ease-in exit (2), both fixed. Ease-in on `new below ↓` and voice off (12, 13) stay as drawn.
2. **Missed simplifications:** keyboard actions that still animate (8, 9, 14).
3. **Performance:** the hold line is fixed (6). Layout animations (15) and AE's light (17) stay.
4. **Interruptibility and timing:** releases that drop the finger's speed (10); otherwise gestures and reversible folds retarget.
5. **Origin, physicality and cohesion:** missing presses, the chevron and the ghost's return are fixed (3, 4, 5, 7). The switcher's curves and the scrim's (11, 16) stay.
6. **Accessibility:** every motion added or changed since `756ab49` honours reduced motion; no new finding.

**Block** by the skill's rule at the base. After this step, what still blocks is ease-in and keyboard-started motion that Open Design draws (8, 9, 12, 13, 14); everything fixable without changing the drawing is fixed.

### Long-log benchmark

`PressDip` is what every `Pressable` in a log now draws through. `scripts/perf.sh`'s run, own emulator, base and this step interleaved after a first run right after boot (not counted). Build p90 / p99 in ms:

| phase | base `94c9cd1`, two runs | this step, two runs |
| --- | --- | --- |
| zen open | 58 / 58, 79 / 79 | 55 / 55, 53 / 53 |
| zen fling | 2 / 7, 5 / 15 | 3 / 10, 2 / 13 |
| zen stream | 3 / 8, 11 / 27 | 8 / 25, 7 / 18 |
| goal open | 1 / 72, 1 / 137 | 90 / 90, 14 / 78 |
| goal fling | 2 / 12, 2 / 9 | 2 / 12, 2 / 7 |
| goal stream | 23 / 41, 20 / 39 | 20 / 42, 23 / 39 |

Level with the base. Goal stream's p90 is 23 against a budget of 20 in one run on each side, and one base run's goal open p99 was over 100; the host was short of memory during these runs.

## 5. emil-design-eng

The skill's polish rules (press feedback, popovers and sheets, tooltips and holds, gestures, blur, origin, perceived performance, focus, reduced motion) and Open Design's tokens, read over what steps 1 to 4 did not cover. `file:line` is at base `bbe3ccb`, under `app/lib/`.

**Verified how.** Widget tests: `test/ui_polish_test.dart` (rows 3, 6 and 9 to 13) and `test/screens_test.dart` (rows 1, 2 and the panes of row 4). The tests of rows 1, 2, 10, 11 (the 1.5px ring) and 13 were seen failing without the fix; the others were written with the fix and not run against the base. No test of their own: the workspace headings of row 4, rows 5, 7 and 8, most of the folded-away controls in row 3 (only Enter's is tested), most of row 10's controls (the switch and Stop stand for them; a source sweep found them all) and the 2px and 1px rings of row 11. Two older tests changed with the fixes: `voice_test.dart` pumps once more as the closed tray gives up focus, and `attach_test.dart` reads the tray's absence from the live semantics tree, where a widget finder still saw the node it last had. The emulator ran only the long-log benchmark. Nothing here was judged on a phone or with a hardware keyboard on a device, and how the new rings look beside full-width rows was not looked at.

### Findings

| # | Severity | Where (file:line) | Before | After | Why | Status |
| --- | --- | --- | --- | --- | --- | --- |
| 1 | High | `screens/switcher_layer.dart:453` | A second finger on the open switcher's head throws the sheet by the gap between the fingers | The pull is summed from movement | Multi-touch protection: Flutter hands a drag to the latest finger, and its position was measured from the first one's start | Fixed |
| 2 | Medium | `screens/terminal.dart:1602` | A second finger resting on the raw box can open or shut the key tray | As row 1; the slop before the drag still counts | As row 1 | Fixed |
| 3 | High | `design/style.dart:233` (`Pressable`), `:318` (`AtButton`) and their users | About 45 controls, Allow, Deny, Send, menu rows, switches and segments among them, answer a finger only: a keyboard cannot reach them | `Pressable` is a keyboard stop with the design's 2px ink ring, unless a `FocusRing` over it already is. What is drawn but folded away (Enter with nothing to send, the composer's and raw box's trays, the closing switcher, a folding row) takes no stop | DESIGN §7: focus on every interactive element | Fixed |
| 4 | Medium | `screens/pane_switcher.dart:247`, `:364` | The switcher's agent rows and workspace headings take no keyboard | Ringed; Enter picks, the context-menu key opens what a hold opens | As row 3 | Fixed |
| 5 | Low | `screens/switcher_layer.dart:313` | The docked switcher's button took focus and drew nothing | Ringed | DESIGN §7 | Fixed |
| 6 | Medium | `screens/photo_viewer.dart:263` | The viewer's buttons answer with a Material ripple and a grey focus fill | The press, and a 2px paper ring drawn inside | `composer.css` draws `photo-control press` and `.photo-viewer button:focus-visible` in `currentColor`, inset | Fixed |
| 7 | Medium | `screens/settings.dart:334`, `:630`, `screens/composer.dart:1041`, `screens/canvas/canvas_over.dart:77` | The capture line, a voice model's details, **download in Settings** and the canvas's voice note take no keyboard | Ringed; no press added, as drawn | DESIGN §7 | Fixed |
| 8 | Medium | `screens/camera_view.dart:212`, `:263`, `:318`, `:338` | (row 3's ink ring would not show on the camera's black) | A paper ring | The viewer's rule, `currentColor`. The drawing has no camera rule (E2) | Fixed |
| 9 | Medium | `screens/quiet_lines.dart:125` | A goal's `result` / `reason` line that unfolds shows no press | `Pressable`; keyboard and reader can open it | `goalflow.js` draws `button.result press` | Fixed |
| 10 | High | `design/style.dart:829` (`AtSwitch`), `screens/composer.dart:488` and on (cancel, Stop, tray, done, attached strip), `screens/camera_view.dart`, `media_sheet.dart:275`, `attach_menu.dart:55`, `settings.dart:445`, `home.dart`, `home_menu.dart:273`, `workspace_menu.dart`, `pane_switcher.dart`, `goal_calm.dart`, `terminal.dart:1694`, `slash_list.dart` | A `Semantics` that excludes its subtree drops the control's tap: TalkBack and Switch Access cannot flip a Settings switch, press Stop, send a dictation, attach or take a photo (24 controls) | Each names its own tap | Feedback and flow for whoever is not using a finger | Fixed |
| 11 | Low | `design/style.dart:408` | Every hollow ring is 2px | 1.5px on connection lines and heads (`.sdot.reconn`, `.cdot.off`), 2px on Home, in sheets and at pairing (`.ring`), 1px on a canvas task that waits (`.sdot.shell`) | A drifted value brought back, screen by screen (E3) | Fixed |
| 12 | Low | `screens/canvas/dock_panel.dart:249` | The canvas dock's grab bar is 36px wide | 32px | `components.css` `.grab::before`, DESIGN §6 | Fixed |
| 13 | Low | `screens/question_controls.dart:442` | An option's number is 12.5px mono | 12px | `sheet.html` and `terminal.html` `.opt .n` | Fixed |
| 14 | Low | `design/style.dart:263` (`PressDip`) | Under reduced motion a press still scales to 0.97, at once | Unchanged | The drawing disagrees with itself (E1); following one page would break another | Needs Open Design |
| 15 | Low | `screens/camera_view.dart:218` | In the dark palette the camera's close mark is `--paper`, dark, on a dim square over black (code only) | Unchanged: the app is as `.cambtn` draws it | Extends section 3's N3 (E2) | Needs Open Design |
| 16 | Low | `screens/terminal.dart:1505` (the raw foot) | A raw key or a hidden secret gets no `sent …` line; `app/terminal.html` flashes one for 1.4s (code only) | Unchanged | The prototype draws it, `flow.md` and DESIGN.md do not name it, and a live terminal echoes all but a secret (E4) | Needs Open Design |
| 17 | Low | `screens/hold.dart:174` | A very short tap on a held name (Home, switcher) lifts before the 0.97 is reached; `Pressable` waits for it | Unchanged | The press starts as the finger lands, so ease-out has covered most of the way by a normal tap's end; waiting means rebuilding the hold's recognizers | Left |

### Needs Open Design

None is built. E ids are this section's.

| # | Where | What happens | Proposal |
| --- | --- | --- | --- |
| E1 | `design/style.dart:263`; `app/sheet.html`, `shared/composer.css`, `connect.html`, `settings.html`, `shared/goal.css` against `shared/group.css`, `sheet.html` `.wsr-h`, `.vo-g` and `canvas.html` | Under reduced motion some pages draw no press (`.press:active { transform: none }`), others keep the 0.97, instant. The app keeps it everywhere | One rule in `base.css`. Keep the instant 0.97 everywhere (drop the five `transform: none`): on a touch screen it is the only answer to a finger, and nothing travels |
| E2 | `screens/camera_view.dart:218`; `shared/composer.css` `.cambtn`, `.cam-bot` | `--paper` and `--ink` flip in dark, and the base focus ring is ink on black | With section 3's N3 (fixed dark tokens for the camera), add `.cam button:focus-visible { outline-color: currentColor; outline-offset: -2px; }`, as the viewer's |
| E3 | `app/sheet.html` and `connect.html` `.ring`, `shared/components.css` `.sdot.reconn` | DESIGN §7 says one `.sdot` draws every hollow ring, at 1.5px; two pages draw their own at 2px | Replace both `.ring` with `.sdot.reconn` (pairing keeps its 12px size) |
| E4 | raw foot, `app/terminal.html` `.kfb` | Whether `sent Esc`, `sent Enter`, `sent, hidden` is part of the app | Name it in `flow.md` (most useful for a hidden secret), or remove it from the drawing |

### Held up

- **Sheets and menus:** every sheet takes the same scrim and entrance and exit (`sheetMotion`); the one anchored list, a dial's, rises from its own key; no entrance starts from scale 0.
- **Gestures:** the peek, the dock, the pane beside, slide to confirm and the canvas follow movement or their own pointer, so a second finger does not jump them; the switcher's pull from the box measures positions, but its scrim covers the box once the pull starts. Boundaries give (switcher past open, peek and dock upward); releases that drop the finger's speed are section 4's row 10.
- **Blur:** `BlurSwap` and `BlurIn` already mask words that change in place.
- **Perceived performance:** a press shows as the finger lands, a message draws as sent from the tap (decision 75), and answers, holds and settings draw before the host answers (`state/mutations.dart`).
- **Suggestion rows** (slash and @ lists) take no keyboard stop of their own: the box keeps it and its arrows walk them.
- **No press where none is drawn:** the goal row in the peek, a dial's list rows, a goal's task folds, the canvas lenses, holds and the slide, the capture line, a voice model's details, a workspace's agents with no lead.

### Not applicable

- `clip-path`: `ClipRect` and `SweepClip` where it is drawn. `@starting-style`: a first-frame entrance (`BlurIn`). WAAPI and CSS variables: Flutter's controllers and tokens.
- Tooltips and their delay: neither the app nor the design has one; a hold's ring is its affordance.
- Hover, `(hover: hover)`: touch app. Popover `transform-origin`: no floating popover beyond the dial's list above.

### Long-log benchmark

Every `Pressable` in a log now draws through a focus stop. `scripts/perf.sh`, own emulator, this step only (the base was not run beside it), the run right after boot not counted (it was over on zen open, 118ms, and goal stream, 32 / 53). Taken before the last two code commits, which add semantic taps and a ring's width and change nothing a log row builds or lays out. Build p90 / p99 in ms:

| phase | this step, two runs | budget |
| --- | --- | --- |
| zen open | 56 / 56, 60 / 60 | 100 / 100 |
| zen fling | 2 / 9, 3 / 12 | 8 / 25 |
| zen stream | 5 / 12, 3 / 6 | 20 / 45 |
| goal open | 13 / 61, 1 / 63 | 100 / 100 |
| goal fling | 2 / 7, 2 / 5 | 8 / 25 |
| goal stream | 15 / 34, 17 / 33 | 20 / 45 |

Inside the budgets of `docs/PERFORMANCE.md`.

## 6. review-animations, since step 4 (goal #11238)

`file:line` is at base `546c302`, under `app/lib/`. Since step 4's base `94c9cd1`, only steps 4 and 5's own changes (#251, #252) touched motion; #250, #253 and #254 change nothing under `app/lib/`. The canvas note work and the next question's blur-in (#242 to #246) are older than that base. The blur-in was read and watched again.

**Verified how.** Row 1 has two widget tests in `test/motion_review_test.dart`; the first was seen failing without the fix, the second holds a quick tap's dip against it. On a private headless emulator (Pixel 7 profile, Android 16 / API 36, swiftshader, profile build of a throwaway walkthrough that draws the real widgets over fixed state) I recorded the screen and read the frames or measured the controls in them:

| Watched | Speed | Seen |
| --- | --- | --- |
| An agent tile, held and tapped | real | Goes to 0.97 and back, the quick tap too |
| A back key (`MenuBack`), held and tapped | real | Goes down while held and is at rest afterwards; at 18 by 33px the 1px dip is at the edge of what the frames resolve |
| A term dial, held and tapped | real | Held: goes down, the line fills left to right, the key lifts as the list opens and the line drains. Tapped: dips, and the new word comes up out of the blur. Row 2 |
| The background strip's chevron | 8x slower | Turns half a turn on the way open and back on the way shut. The row's own press slides it 14px sideways and back meanwhile |
| The next question's blur-in (`QuestionBlock`, as zen and the goal's dock use it) | 8x slower | The frame stays; the new words, code and buttons come out of the blur together |
| A `result` line, held | real | Goes to 0.97, then unfolds |
| The photo viewer's close and a thumbnail, held | 8x slower | Both go down; close then fades the viewer out |

**Not watched:** the Home and workspace menus' own back keys (the same `Pressable`), the goal screen itself (its question block and result line were drawn alone), the switcher's and the raw tray's second finger, focus rings, the camera, and anything under reduced motion. Step 4's level catch, brought-in ghost, menu row and canvas ring were not recorded again. How any of it feels under a finger was not judged, and **no real phone was used**.

### Findings

| # | Severity | Where (file:line) | Before | After | Why | Status |
| --- | --- | --- | --- | --- | --- | --- |
| 1 | Low | `design/style.dart:262` (`Pressable`) | A control turned off under a held finger is cancelled in the middle of its own build: the `setState` throws and it stays at 0.97. Seen in a widget test. A release build has no such assert and, from the framework's source, rebuilds; not run | It is let go as it is turned off; a quick tap that turns its own control off is still seen going down | Interruptibility. Step 4 put menu rows and back keys, which turn off while something is in flight, on this press | Fixed |
| 2 | Low | `screens/term_dials.dart:320`, `:347` | A dial's words change colour at once while its ground takes `--t-fade`: as the list opens they are light on light, and as it shuts ink on ink, for the first part of the fade | Unchanged: `group.css` transitions only the ground | A state change should never lose the word it is about | Needs Open Design (M1) |
| 3 | Low | `design/style.dart:301` (`PressDip.pressUp`) | Under reduced motion a quick tap in a list or beside another gesture draws no press: down and up arrive together (code only) | Unchanged | Whether there is a press at all under reduced motion is E1, open | Needs Open Design (M2) |

### Needs Open Design

| Id | Proposal |
| --- | --- |
| M1 | `group.css` `.dial`: drop `background-color var(--t-fade) var(--ease-colour)` from the transition, so a dial turns ink, and back, at once with its words (`transition: transform var(--t-press) var(--ease-out)`). Fading the words too would not do: the two colours would cross halfway |
| M2 | With E1, if the instant 0.97 stays under reduced motion: a press is drawn for at least `--t-press` (120ms), then let go at once |

### Reviewed and kept

- **Presses** (`PressDip`): 120ms `--ease-out`, from a trigger's own centre, retargeting from where they are; none starts from a key.
- **Dial hold line:** linear over `tHold` as a timer, back in `tPress` on ease-out, a scale and no layout. The key lifting as the hold fires matches `HoldName`.
- **Chevron:** `tFade`, ease-out, reversible mid-turn, at once under reduced motion.
- **Next question:** `tFade`, 2px, ease-out, the height snapping, deaf for `tEnter`, at once under reduced motion; one piece for zen and the goal.
- **#252's other changes:** focus rings and `ExcludeFocus` add no motion; the switcher's and raw tray's drags now sum movement.

Step 4's open rows (8 to 17) stand as written.

**Verdict:** no new blocker. By the skill's rule the app still blocks only on what step 4 listed as drawn by Open Design (4/8, 4/9, 4/12 to 4/14).

**Long-log benchmark:** not run. The change is a check as a `Pressable` is rebuilt; no row builds, lays out or scrolls differently. `test/long_log_guard_test.dart` passes in the full suite.

## Needs Open Design: the index

Every open proposal of the six steps, by `section/id`. None is built. The section holds the detail.

| Id | Section | Proposal |
| --- | --- | --- |
| 1/O1 | break-ui | Slash list on a short view: the working line and strip step aside |
| 1/O2 | break-ui | File names cut in the middle, keeping version and extension |
| 1/O3 | break-ui | A failed camera save says `// couldn't save the photo` |
| 1/O4 | break-ui | A reader hears `Video, 1 second` |
| 1/O5 | break-ui | A file with no info says `file`, not its id |
| 1/O6 | break-ui | Singulars: `1 goal runs`, `sorted 1 note`, `Put away the shipped one` |
| 1/O7 | break-ui | A button's label may take two lines at large text |
| 1/O8 | break-ui | Canvas: two-line choices; `+ N more lines` on a long agent note |
| 1/O9 | break-ui | Two-line dial values |
| 1/O10 | break-ui | A tile's subagent count tops out at `99+` |
| 1/O11 | break-ui | The working clock rolls to days |
| 1/O12 | break-ui | A summary notification names three agents, then `+N more` |
| 1/O13 | break-ui | Canvas parked line: `· nothing lost` or the tasks left; record which |
| 2/N1 | layout shift | `last seen` drawn in the space above Home's rows |
| 2/N2 | layout shift | Close-goal sheet keeps a note line's room under the slide |
| 2/N3 | layout shift | Bottom sheets keep the height they opened at |
| 2/N4 | layout shift | Pairing and camera notes drawn over the viewfinder |
| 2/N5 | layout shift | One line's room above the box for the working and connection lines |
| 2/N6 | layout shift | Your message does not widen as its sending label grows |
| 2/N7 | layout shift | The needs-you dot hangs in the row's margin |
| 2/N8 | layout shift | A fixed column for the working word, or the clock first |
| 2/N9 | layout shift | A zen head keeps its height while you are scrolled up |
| 2/N10 | layout shift | A long reply folds only once off screen |
| 2/N11 | layout shift | The canvas's Show lens and new lines move nothing |
| 2/N12 | layout shift | A refused photo permission's note goes under the camera tile |
| 3/N1 | mobile-native | A compact-height arrangement for a phone on its side |
| 3/N2 | mobile-native | A dark splash |
| 3/N3 | mobile-native | Fixed dark tokens for the photo viewer and camera |
| 3/N4 | mobile-native | Selection handles and highlight in ink |
| 3/N5 | mobile-native | In book posture the docked pane sits past the hinge |
| 4/8 | review-animations | A dial list opened from the keyboard is there at once |
| 4/9 | review-animations | A canvas flight asked from the keyboard lands at once |
| 4/10 | review-animations | A level or peek let go springs with the finger's speed; a flick back returns it |
| 4/11 | review-animations | The switcher opens on ease-out and closes on the drawer curve |
| 4/12 | review-animations | `new below ↓` leaves without ease-in (ANIMATION_AUDIT #25) |
| 4/13 | review-animations | Voice off on ease-out and shorter (ANIMATION_AUDIT #26) |
| 4/14 | review-animations | The @ list has no entrance (ANIMATION_AUDIT #27) |
| 4/15 | review-animations | Pane padding, the key tray and composer tray move by transforms (ANIMATION_AUDIT #28, F2, F8) |
| 5/E1 | emil-design-eng | One rule for a press under reduced motion |
| 5/E2 | emil-design-eng | Camera: fixed tokens in dark (with 3/N3) and a ring in its own colour |
| 5/E3 | emil-design-eng | One hollow ring: replace both `.ring` with `.sdot.reconn` |
| 5/E4 | emil-design-eng | Decide whether the raw foot's `sent …` line is part of the app |
| 6/M1 | review-animations, since step 4 | A dial turns ink at once with its words |
| 6/M2 | review-animations, since step 4 | With 5/E1: under reduced motion a press is drawn for at least 120ms |
