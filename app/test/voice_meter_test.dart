import 'dart:math' as math;

import 'package:agent_terminal/design/tokens.dart';
import 'package:agent_terminal/screens/voice_meter.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

const _bars = VoiceMeter.bars;

/// 27 steps and one fall: when a hand-over into [VoiceBandState.working] has
/// put every bar down.
const _settle = Duration(milliseconds: 27 * 8 + 140);

/// The band as Home lays it out: full width, 80 tall, the word then 14px then
/// the meter.
Widget _band(VoiceBandState state, ValueNotifier<double> level, {bool reduce = false}) => MediaQuery(
      data: MediaQueryData(disableAnimations: reduce, size: const Size(412, 80)),
      child: Directionality(
        textDirection: TextDirection.ltr,
        child: DefaultTextStyle(
          style: const TextStyle(fontFamily: AtFonts.sans),
          child: Align(
            alignment: Alignment.topLeft,
            child: SizedBox(
              width: 412,
              height: 80,
              child: VoiceBandContent(state: state, level: level),
            ),
          ),
        ),
      ),
    );

final _paint = find.descendant(of: find.byType(VoiceBandContent), matching: find.byType(CustomPaint));

List<double> _heights(WidgetTester tester) =>
    (tester.widget<CustomPaint>(_paint).painter! as VoiceMeterPainter).levels.value;

/// How visible [word] is; a word that is not on screen at all counts as 0.
double _opacity(WidgetTester tester, String word) {
  final found = find.text(word);
  if (found.evaluate().isEmpty) return 0;
  final faded = find.ancestor(of: found, matching: find.byType(Opacity));
  return tester.widget<Opacity>(faded.first).opacity;
}

/// Pumps [d] of the band's own clock. A change starts the ticker on the next
/// frame and its first tick carries no time, so a zero frame comes first.
Future<void> _advance(WidgetTester tester, Duration d) async {
  await tester.pump(Duration.zero);
  await tester.pump(d);
}

/// The node that reads [word], or null when the word is not read out at all.
SemanticsNode? _wordNode(WidgetTester tester, String word) {
  final found = find.semantics.byLabel(word).evaluate();
  return found.isEmpty ? null : found.first;
}

/// Whether [word] is in the semantics tree at all, live region or not.
bool _announced(WidgetTester tester, String word) => _wordNode(tester, word) != null;

/// Whether [word] is in the semantics tree as a live region.
bool _live(WidgetTester tester, String word) =>
    _wordNode(tester, word)?.getSemanticsData().flagsCollection.isLiveRegion ?? false;

/// How many bars stand above both of their neighbours.
int _peaks(List<double> heights) {
  var peaks = 0;
  for (var k = 1; k < heights.length - 1; k++) {
    if (heights[k] > heights[k - 1] && heights[k] > heights[k + 1]) peaks++;
  }
  return peaks;
}

void main() {
  testWidgets('working: the bars lie down left to right, then a crest runs through them', (tester) async {
    final level = ValueNotifier<double>(0.9);
    addTearDown(level.dispose);
    await tester.pumpWidget(_band(VoiceBandState.listening, level));
    await tester.pump();
    final heard = _heights(tester);
    expect(heard[0], greaterThan(0.3), reason: 'the level is up');

    await tester.pumpWidget(_band(VoiceBandState.working, level));
    await _advance(tester, const Duration(milliseconds: 100));
    final falling = _heights(tester);
    expect(falling[0], lessThan(heard[0]), reason: 'the leftmost bar goes into the glyph first');
    expect(falling[_bars - 1], closeTo(heard[_bars - 1], 1e-9), reason: 'the rightmost has not started');

    await _advance(tester, _settle - const Duration(milliseconds: 100));
    expect(_heights(tester).every((h) => h == 0.1), isTrue, reason: 'all down by 27·step + fall');

    await _advance(tester, const Duration(milliseconds: 500));
    final early = _heights(tester);
    await _advance(tester, const Duration(milliseconds: 150));
    final later = _heights(tester);
    expect(listEquals(early, later), isFalse, reason: 'the crest keeps moving');
    expect(_peaks(early), 1, reason: 'one crest, not two');
    expect(_peaks(later), 1);
    expect(early.reduce(math.max), greaterThan(0.4), reason: 'the crest stands at 0.1 + 0.55');
  });

  testWidgets('speaking: the bars come out of the glyph right to left', (tester) async {
    final level = ValueNotifier<double>(0.9);
    addTearDown(level.dispose);
    await tester.pumpWidget(_band(VoiceBandState.working, level));
    await tester.pump();
    final down = _heights(tester);
    expect(down.every((h) => h == 0.1), isTrue);

    await tester.pumpWidget(_band(VoiceBandState.speaking, level));
    await _advance(tester, const Duration(milliseconds: 40));
    final rising = _heights(tester);
    expect(rising[_bars - 1], greaterThan(down[_bars - 1] + 0.05), reason: 'the rightmost bar comes out first');
    expect(rising[0], closeTo(down[0], 1e-9), reason: 'the leftmost waits its turn');
  });

  testWidgets('the meter never shifts while the word swaps', (tester) async {
    final level = ValueNotifier<double>(0.9);
    addTearDown(level.dispose);
    await tester.pumpWidget(_band(VoiceBandState.listening, level));
    await tester.pump();
    final before = tester.getRect(_paint);

    await tester.pumpWidget(_band(VoiceBandState.speaking, level));
    await _advance(tester, const Duration(milliseconds: 100));
    expect(tester.getRect(_paint), before, reason: 'the two words share one cell');
    await _advance(tester, const Duration(milliseconds: 400));
    expect(tester.getRect(_paint), before, reason: 'and the bars stay put once the swap is done');
  });

  testWidgets('the old word is gone before the new one arrives', (tester) async {
    final level = ValueNotifier<double>(0.9);
    addTearDown(level.dispose);
    await tester.pumpWidget(_band(VoiceBandState.listening, level));
    await tester.pump();
    await tester.pumpWidget(_band(VoiceBandState.working, level));

    var blur = false;
    for (var frame = 0; frame <= 25; frame++) {
      await _advance(tester, const Duration(milliseconds: 16));
      final old = _opacity(tester, 'listening…');
      final next = _opacity(tester, 'working…');
      expect(old > 0.05 && next > 0.05, isFalse, reason: 'both words at ${frame * 16}ms');
      blur = blur || find.byType(ImageFiltered).evaluate().isNotEmpty;
    }
    expect(blur, isTrue, reason: 'the new word comes in out of a blur');
    expect(_opacity(tester, 'working…'), 1);
    expect(_opacity(tester, 'listening…'), 0);
  });

  testWidgets('off: every bar lies down at once and the word leaves', (tester) async {
    final level = ValueNotifier<double>(0.9);
    addTearDown(level.dispose);
    await tester.pumpWidget(_band(VoiceBandState.listening, level));
    await tester.pump();
    final up = _heights(tester);

    await tester.pumpWidget(_band(VoiceBandState.off, level));
    await _advance(tester, const Duration(milliseconds: 100));
    final lying = _heights(tester);
    for (var k = 0; k < _bars; k++) {
      if (up[k] - 0.1 < 1e-6) continue;
      expect((up[k] - lying[k]) / (up[k] - 0.1), closeTo((up[0] - lying[0]) / (up[0] - 0.1), 1e-9),
          reason: 'bar $k lies down with the rest, not in turn');
    }

    await _advance(tester, const Duration(milliseconds: 120));
    expect(_heights(tester).every((h) => h == 0.1), isTrue, reason: 'all down by tClose');
    expect(_opacity(tester, 'listening…'), 0, reason: 'the word leaves');

    await _advance(tester, const Duration(milliseconds: 400));
    expect(_heights(tester).every((h) => h == 0.1), isTrue, reason: 'nothing moves once it is off');
  });

  testWidgets('reduced motion: everything at once, no crest', (tester) async {
    final level = ValueNotifier<double>(0.9);
    addTearDown(level.dispose);
    await tester.pumpWidget(_band(VoiceBandState.listening, level, reduce: true));
    expect(listEquals(_heights(tester), VoiceMeter.stillHeights), isTrue, reason: 'a still silhouette');

    await tester.pumpWidget(_band(VoiceBandState.working, level, reduce: true));
    expect(_heights(tester).every((h) => h == 0.1), isTrue, reason: 'flat at once, no crest');
    expect(_opacity(tester, 'working…'), 1);
    expect(find.text('listening…'), findsNothing, reason: 'the old word never waits its press out');

    await tester.pump(const Duration(milliseconds: 600));
    expect(_heights(tester).every((h) => h == 0.1), isTrue, reason: 'still flat');

    await tester.pumpWidget(_band(VoiceBandState.listening, level, reduce: true));
    expect(listEquals(_heights(tester), VoiceMeter.stillHeights), isTrue);
    expect(_opacity(tester, 'listening…'), 1);
    expect(find.text('working…'), findsNothing);
  });

  testWidgets('nothing ticks once the level has settled', (tester) async {
    final level = ValueNotifier<double>(0.9);
    addTearDown(level.dispose);
    await tester.pumpWidget(_band(VoiceBandState.listening, level));
    await tester.pump();

    level.value = 0.2;
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
    expect(_heights(tester).every((h) => h <= 0.2 + 1e-9), isTrue, reason: 'the bars followed the level');
    // a running ticker would keep this from ever settling
    await tester.pumpAndSettle();
  });

  testWidgets('only the word on screen is announced', (tester) async {
    final semantics = tester.ensureSemantics();
    final level = ValueNotifier<double>(0.9);
    addTearDown(level.dispose);
    await tester.pumpWidget(_band(VoiceBandState.listening, level));
    await tester.pump();
    expect(_live(tester, 'listening…'), isTrue);

    await tester.pumpWidget(_band(VoiceBandState.working, level));
    await _advance(tester, const Duration(milliseconds: 60));
    expect(find.text('listening…'), findsOneWidget, reason: 'the old word is still on screen');
    expect(_announced(tester, 'listening…'), isFalse, reason: 'but it is not read out again');
    expect(_live(tester, 'working…'), isTrue);

    await _advance(tester, const Duration(milliseconds: 400));
    expect(_announced(tester, 'listening…'), isFalse);
    expect(_live(tester, 'working…'), isTrue, reason: 'the word on screen is a live region');
    semantics.dispose();
  });

  testWidgets('a change mid-hand-over carries on from the heights drawn', (tester) async {
    final level = ValueNotifier<double>(0.9);
    addTearDown(level.dispose);
    await tester.pumpWidget(_band(VoiceBandState.listening, level));
    await tester.pump();
    await tester.pumpWidget(_band(VoiceBandState.working, level));
    await _advance(tester, const Duration(milliseconds: 120));
    final caught = _heights(tester);

    await tester.pumpWidget(_band(VoiceBandState.speaking, level));
    final turned = _heights(tester);
    for (var k = 0; k < _bars; k++) {
      expect(turned[k], closeTo(caught[k], 1e-9), reason: 'bar $k jumped at the change');
    }

    var previous = turned;
    for (var frame = 0; frame < 20; frame++) {
      await _advance(tester, const Duration(milliseconds: 16));
      final now = _heights(tester);
      for (var k = 0; k < _bars; k++) {
        expect((now[k] - previous[k]).abs(), lessThan(0.3), reason: 'bar $k jumped at frame $frame');
      }
      previous = now;
    }
    expect(listEquals(previous, turned), isFalse, reason: 'and it does go on to speaking');
  });
}
