import 'dart:ui';

import 'package:agent_terminal/proto/messages.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import '../test/support/long_log.dart';

/// Long conversations in profile mode (`scripts/perf.sh`): each log opens, is
/// flung through from its end to its start and back, then takes new output at
/// its end. The frames of each phase are summarised as build and raster times.

const _zenTurns = 600;
const _channelEntries = 1000;
const _budget = Duration(microseconds: 16667);

/// The log's scroll view, the one the screen drives with its controller: a
/// lazy list here, a column in a scroll view on a build from before it, so
/// the same benchmark measures both.
final _log = find.byWidgetPredicate(
  (w) => switch (w) {
    ScrollView(:final controller) || SingleChildScrollView(:final controller) => controller != null,
    _ => false,
  },
).first;

final class _Frames {
  final build = <Duration>[];
  final raster = <Duration>[];

  void add(List<FrameTiming> timings) {
    for (final t in timings) {
      build.add(t.buildDuration);
      raster.add(t.rasterDuration);
    }
  }

  Map<String, Object?> summary() {
    double pct(List<Duration> xs, double p) {
      if (xs.isEmpty) return 0;
      final sorted = [...xs]..sort();
      return sorted[((sorted.length - 1) * p).round()].inMicroseconds / 1000;
    }

    var missed = 0;
    for (var i = 0; i < build.length; i++) {
      if (build[i] > _budget || raster[i] > _budget) missed += 1;
    }
    return {
      'frames': build.length,
      'build_p50_ms': pct(build, 0.5),
      'build_p90_ms': pct(build, 0.9),
      'build_p99_ms': pct(build, 0.99),
      'raster_p50_ms': pct(raster, 0.5),
      'raster_p90_ms': pct(raster, 0.9),
      'raster_p99_ms': pct(raster, 0.99),
      'missed': missed,
    };
  }
}

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;
  final results = <String, Object?>{};

  Future<void> phase(String name, Future<void> Function() body) async {
    final frames = _Frames();
    void collect(List<FrameTiming> timings) => frames.add(timings);
    SchedulerBinding.instance.addTimingsCallback(collect);
    await body();
    // Timings reach the callback a little after their frame.
    await Future<void>.delayed(const Duration(milliseconds: 500));
    SchedulerBinding.instance.removeTimingsCallback(collect);
    results[name] = frames.summary();
  }

  Future<void> flingThrough(WidgetTester tester, Finder scrollable, {int rounds = 6}) async {
    for (var i = 0; i < rounds; i++) {
      await tester.fling(scrollable, const Offset(0, 1200), 4000);
      await tester.pump(const Duration(milliseconds: 600));
    }
    for (var i = 0; i < rounds; i++) {
      await tester.fling(scrollable, const Offset(0, -1200), 4000);
      await tester.pump(const Duration(milliseconds: 600));
    }
  }

  testWidgets('zen: open, fling, stream', (tester) async {
    var turns = zenTurns(_zenTurns);
    var state = zenState(turns);
    await phase('zen.open', () async {
      await tester.pumpWidget(zenScreen(state));
      await tester.pumpAndSettle();
    });
    await phase('zen.fling', () => flingThrough(tester, _log));
    await phase('zen.stream', () async {
      for (var i = 0; i < 40; i++) {
        turns = [...turns.take(turns.length - 1), AgentTurn(text: '${reply(i)}\n\n${'more output ' * i}', complete: false)];
        state = zenState(turns);
        await tester.pumpWidget(zenScreen(state));
        await tester.pump(const Duration(milliseconds: 80));
      }
    });
  });

  testWidgets('channel: open, fling, stream', (tester) async {
    var state = channelState(_channelEntries);
    await phase('channel.open', () async {
      await tester.pumpWidget(channelScreen(state));
      await tester.pumpAndSettle();
    });
    await phase('channel.fling', () => flingThrough(tester, _log));
    await phase('channel.stream', () async {
      for (var i = 0; i < 40; i++) {
        state = channelGrew(state, 1);
        await tester.pumpWidget(channelScreen(state));
        await tester.pump(const Duration(milliseconds: 80));
      }
    });
  });

  tearDownAll(() {
    binding.reportData = results;
  });
}
