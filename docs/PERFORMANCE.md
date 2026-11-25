# Performance

A long conversation must scroll and take new output as a short one does. This is what keeps it so in zen and in a channel, and how to check a change to either.

## Rules

1. **Logs are lazy.** A log draws its rows through `LazyLog` (`screens/conversation.dart`), never a `Column` in a `SingleChildScrollView`. Zen and the channel share it, so a change to how one scrolls is made in both (decision BI).
2. **No parsing in `build`.** A source is parsed once (`MarkdownView` keeps its parse by source, bounded), and a regular expression is a top-level `final`, never built inside a method that runs per row.
3. **No whole-log rebuilds.** A state change that does not touch the log leaves its rows as they are: zen hands an unchanged turn back as the same widget, the channel keeps its rows while what they read (`_Reads`: its log, the fleet, the connection, the posts on their way) is the same object. A new row costs that row.
4. **Open at the end without walking the log.** A lazy list lays out every row between its first and where it is put, so a log is centered `logTail` rows before its end (`centerAnchor`, kept with the saved position) and the rows before the center are built only as they are scrolled to. A jump to a row (the divider, the hold Next named) aims at its place in the log (`seekRow`) and `settle` finishes it.
5. **One settle at a time.** `settle` runs a chain of jumps over several frames; a newer one replaces it, and the metrics listener asks for the end once per frame, not once per report.

## Guards

`flutter test test/long_log_guard_test.dart` counts what a long log costs, not how long it takes, so it holds on any machine:

- a 1,000-entry channel and a 600-turn zen log build about a screenful (under 30 `MarkdownView`s in the tree, a bounded element count; main built 66,576 elements for the channel);
- another slice of the state, or typing in the box, hands every row back as the same widget and parses nothing;
- one new entry, or a reply growing in place, parses its own text and little else;
- opening a log at its end parses its tail, not the log, and a row built again comes from the kept parse.
- a reply streaming at the end of zen is not measured for the fold on each update, and a selection in either log survives its row scrolling out of view and back (rows keep their keep-alive for it).

## Benchmark

`scripts/perf.sh <adb serial>` builds `app/integration_test/long_log_perf_test.dart` in profile mode on a device and runs it with `flutter drive`: a 600-turn zen log and a 1,000-entry channel log (markdown, code tiles, tables, tool and task lines, your messages) each open, are flung through to their start and back, and then take 40 streamed updates at their end. It prints build and raster p50/p90/p99 per phase and the frames that missed 16.7 ms; the raw numbers are in `app/build/perf/long_log.json`. The fixtures are `app/test/support/long_log.dart`, shared with the guards.

Run it on your own emulator (`at-<profile>`, started under `systemd-run -p MemoryMax=9G` with `-gpu swiftshader_indirect -memory 3072`) or a phone. Compare a run only with another on the same device, and repeat it: three runs on one emulator differed by 20 to 30% in the tails.

Budgets, in build milliseconds on the emulator, for that run (the medians of 12 interleaved runs and the run before the lazy log are in decision 68):

| phase | p90 | p99 |
| --- | --- | --- |
| open (both logs) | 100 | 100 |
| fling (both logs) | 8 | 25 |
| stream (both logs) | 20 | 45 |

Measured against them (12 runs, p90 / p99): zen open 67 / 74, zen fling 4 / 19, zen stream 6 / 18, channel open 28 / 28, channel fling 2 / 9, channel stream 14 / 29. Past a budget, find out why before raising it. Raster is not budgeted: the emulator draws in software, and its raster time moves with whatever else the host is doing. The emulator is killed by the worker's memory limit when it runs beside gradle, so `scripts/perf.sh` builds first and the device is started after it, or the run uses a phone.

## When a change touches a log

Anything in `conversation.dart`, `channel.dart`, `terminal.dart`'s zen, `markdown_view.dart`, `composer.dart` or `next_row.dart` that a log's rows go through: run `flutter test test/long_log_guard_test.dart` with the screens' tests, and `scripts/perf.sh` when it changes what a row does while it is built, laid out or scrolled. Put the numbers in the change's description.
