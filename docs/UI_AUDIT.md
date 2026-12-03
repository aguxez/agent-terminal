# UI audit (goal #10656)

Five UI skills run over the Flutter app in `app/`, in order: break-ui, fix-layout-shift, mobile-native, review-animations, emil-design-eng. Each step has its own section. The skills are written for the web; each rule is read as its Flutter equivalent (`min-width: 0` as `Flexible`/`Expanded`, 200% zoom as `textScaler` 2.0, 320px as 320dp). A fix is built only where it leaves what Open Design draws as it is, or brings the app back to it.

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
