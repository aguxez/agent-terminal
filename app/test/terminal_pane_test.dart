import 'dart:async';
import 'dart:ui' as ui;

import 'package:redil/design/layout.dart';
import 'package:redil/design/tokens.dart';
import 'package:redil/native/fake_at_native.dart';
import 'package:redil/proto/json.dart';
import 'package:redil/proto/messages.dart';
import 'package:redil/screens/pane_switcher.dart';
import 'package:redil/screens/switcher_layer.dart';
import 'package:redil/screens/terminal.dart';
import 'package:redil/state/app_state.dart';
import 'package:redil/state/settings.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'support/frame.dart';
import 'support/haptics.dart';

const _welcome =
    r'{"type":"welcome","proto":1,"host":"devbox","session":"pi","mirror_argv":["redil","mirror","{pane}"]}';

/// Two panes in one project: the current one, and one to switch to.
const _fleet = r'''{"type":"fleet","revision":3,"workspaces":[
 {"id":"w1","label":"nails","repo":"nails","linked_worktree":false,"path":"/home/aguxez/workspace/nails","panes":[
   {"id":"w1:p1","tab":1,"kind":{"kind":"agent","harness":{"name":"codex"},"status":"blocked","completion_seq":2,"state_change_seq":30},"title":"Fix the build","size":null,"seen":true},
   {"id":"w1:p2","tab":2,"kind":{"kind":"agent","harness":{"name":"claude"},"status":"idle","completion_seq":0,"state_change_seq":2},"title":"Devices","size":null,"seen":true}]}]}''';

const _turns =
    r'{"type":"turns","pane":"w1:p1","from":0,"turns":[{"kind":"you","text":"build it","at":1762880000,"answered":false},{"kind":"agent","text":"Done.","complete":true}]}';

const _otherTurns =
    r'{"type":"turns","pane":"w1:p2","from":0,"turns":[{"kind":"you","text":"check devices","at":1762880000,"answered":false}]}';

AppState _state() {
  var state = reduce(const AppState(), ServerEvent(ServerMsg.fromJson(jsonObject(_welcome))));
  state = reduce(state, ServerEvent(ServerMsg.fromJson(jsonObject(_fleet))));
  state = reduce(state, ServerEvent(ServerMsg.fromJson(jsonObject(_turns))));
  state = reduce(state, ServerEvent(ServerMsg.fromJson(jsonObject(_otherTurns))));
  return reduce(state, ConnectionEvent(Connection.live));
}

Widget _terminal({String paneId = 'w1:p1', ValueChanged<Pane>? onSwitch}) => TerminalScreen(
      state: _state(),
      paneId: paneId,
      native: FakeAtNative(),
      initialView: TerminalView.zen,
      openRaw: (_) async => throw StateError('the zen view never opens a session'),
      onSend: (_) => true,
      onResend: (_) {},
      onDelete: (_) {},
      onAnswer: (_) {},
      onStop: () {},
      onBack: () {},
      onRetry: () {},
      onSwitch: onSwitch ?? (_) {},
    );

Future<void> _open(WidgetTester tester, Size size, {Widget? screen}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  // The phone's own slop, so the two-finger gesture wins its race for real.
  tester.view.gestureSettings = const ui.GestureSettings(physicalTouchSlop: 8);
  addTearDown(tester.view.reset);
  await tester.pumpWidget(frame(screen ?? _terminal()));
  await tester.pumpAndSettle();
}

/// One finger from the zen message box moving [up], 3 px a step at first, like
/// a phone's moves, so the row claims the drag at its 8 px slop (decision AR).
Future<void> _pullUp(WidgetTester tester, {required double up}) async {
  const steps = 10;
  const over = Duration(milliseconds: 250);
  final finger = await tester.startGesture(tester.getCenter(find.byType(TextField)), pointer: 41);
  final step = over ~/ steps;
  for (var i = 0; i < steps; i++) {
    await finger.moveBy(Offset(0, -up / steps), timeStamp: step * (i + 1));
    await tester.pump(step);
  }
  await finger.up(timeStamp: step * steps);
}

/// The 32x3 grab bar a sheet wears and a pane does not.
bool _grab(Widget w) =>
    w is Container && w.constraints == BoxConstraints.tightFor(width: 32, height: 3);

/// The scrim only a sheet puts over the log.
Finder get _scrim => find.byWidgetPredicate((w) => w is ColoredBox && w.color == AtColors.scrim);

void main() {
  setUp(() => TestWidgetsFlutterBinding.ensureInitialized());

  group('an expanded window holds the switcher beside the log (decision BD)', () {
    testWidgets('it is a full-height pane 480 wide, open with no tap', (tester) async {
      await _open(tester, const Size(1203, 752));

      expect(find.byType(PaneSwitcher), findsOneWidget, reason: 'open with the screen');
      final pane = tester.getRect(find.byType(PaneSwitcher));
      expect(pane.width, atPaneWidth(1203));
      expect(pane.width, AtSizes.paneW, reason: '1203 x 40% is past the 480 cap');
      expect(pane.right, 1203, reason: 'it sits on the window edge');
      expect(pane.left, 1203 - AtSizes.paneW);
      expect(pane.height, 752, reason: "a pane takes the height, not a sheet's 85%");
      expect(
        tester.getRect(find.byType(CustomScrollView)).width,
        723,
        reason: 'the log gives the pane its column',
      );
    });

    testWidgets('it is not modal: no scrim, no grab bar, no Close', (tester) async {
      await _open(tester, const Size(1203, 752));

      expect(_scrim, findsNothing, reason: 'nothing is covered, so nothing dims');
      expect(
        find.descendant(of: find.byType(PaneSwitcher), matching: find.byWidgetPredicate(_grab)),
        findsNothing,
        reason: 'a pane is not pulled up from the foot',
      );
      expect(
        find.descendant(of: find.byType(PaneSwitcher), matching: find.text('Close')),
        findsNothing,
        reason: 'not modal, so it has nothing to close',
      );
      final edges = tester
          .widgetList<DecoratedBox>(
            find.ancestor(of: find.byType(PaneSwitcher), matching: find.byType(DecoratedBox)),
          )
          .map((b) => b.decoration)
          .whereType<BoxDecoration>()
          .where((d) => d.color == AtColors.paper && (d.border as Border?)?.left.color == AtColors.line);
      expect(edges, isNotEmpty, reason: 'one 1px line on its left edge is the only separation');
    });

    testWidgets('the header glyph shuts it and gives the log the window back', (tester) async {
      await _open(tester, const Size(1203, 752));

      final glyph = find.byKey(paneSwitcherGlyphKey);
      expect(glyph, findsOneWidget, reason: 'a keyboard needs its own way to the pane');
      expect(tester.widget<Semantics>(glyph).properties.expanded, isTrue);
      expect(tester.widget<Semantics>(glyph).properties.label, 'Show or hide the pane switcher');

      await tester.tap(glyph);
      await tester.pumpAndSettle();

      expect(find.byType(PaneSwitcher), findsNothing);
      expect(tester.getRect(find.byType(CustomScrollView)).width, 1203, reason: 'the log takes it all back');
      expect(tester.widget<Semantics>(glyph).properties.expanded, isFalse);

      await tester.tap(glyph);
      await tester.pumpAndSettle();

      expect(find.byType(PaneSwitcher), findsOneWidget, reason: 'and tapping again reopens it');
      expect(tester.getRect(find.byType(CustomScrollView)).width, 723);
    });

    testWidgets('the dock follows right and left swipes, and can be caught', (tester) async {
      const size = Size(1203, 752);
      await _open(tester, size);
      final panel = find.byType(PaneSwitcher);
      final seam = tester.getTopLeft(panel).dx;
      const y = 350.0;

      var finger = await tester.startGesture(Offset(seam + 10, y));
      await finger.moveBy(const Offset(9, 0));
      await tester.pump();
      expect(tester.getTopLeft(panel).dx, closeTo(seam + 9, 0.01), reason: 'it moves at the 8px lock, losing none of it');
      await finger.moveBy(const Offset(81, 0));
      await tester.pump(const Duration(milliseconds: 400));
      expect(tester.getTopLeft(panel).dx, closeTo(seam + 90, 0.01));
      await finger.cancel();
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(panel).dx, seam);

      await tester.timedDragFrom(Offset(seam + 10, y), const Offset(180, 0), const Duration(seconds: 1));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 16));
      final movingSeam = tester.getTopLeft(panel).dx;
      expect(movingSeam, greaterThan(seam + 140));
      finger = await tester.startGesture(Offset(movingSeam + 10, y));
      await finger.moveBy(const Offset(-20, 0));
      await tester.pump();
      await finger.moveBy(const Offset(-180, 0));
      await tester.pump();
      await finger.up();
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(panel).dx, seam);

      await tester.timedDragFrom(Offset(seam + 10, y), const Offset(180, 0), const Duration(seconds: 1));
      await tester.pumpAndSettle();
      expect(panel, findsNothing);
      expect(tester.getRect(find.byType(CustomScrollView)).width, size.width);

      await tester.timedDragFrom(const Offset(1180, y), const Offset(-180, 0), const Duration(seconds: 1));
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(panel).dx, seam);
      expect(tester.getRect(find.byType(CustomScrollView)).width, seam);
    });

    testWidgets('a dock drag ticks where letting go would move it, again only after backing off', (tester) async {
      final haptics = recordHaptics(tester);
      await _open(tester, const Size(1203, 752));
      final panel = find.byType(PaneSwitcher);
      final seam = tester.getTopLeft(panel).dx;
      var at = Duration.zero;
      late TestGesture finger;
      Future<void> move(double dx) async {
        at += const Duration(milliseconds: 500);
        await finger.moveBy(Offset(dx, 0), timeStamp: at);
        await tester.pump();
      }

      Future<void> drag(double from, double towards) async {
        haptics.clear();
        finger = await tester.startGesture(Offset(from, 350));
        await move(20 * towards);
        // The pane's travel from where this drag found it, 140 px to count.
        await move(110 * towards);
        expect(haptics, isEmpty);
        await move(20 * towards);
        expect(haptics, [tick]);
        await move(20 * towards);
        expect(haptics, [tick]);
        await move(-50 * towards);
        await move(50 * towards);
        expect(haptics, [tick, tick]);
        await finger.up(timeStamp: at + const Duration(milliseconds: 500));
        await tester.pumpAndSettle();
        expect(haptics, [tick, tick]);
      }

      await drag(seam + 10, 1);
      expect(panel, findsNothing);
      await drag(1180, -1);
      expect(tester.getTopLeft(panel).dx, seam);
    });

    testWidgets('a flung dock leaves at the finger\'s speed and the log takes the column at once', (tester) async {
      const size = Size(1203, 752);
      // The same 100px, short of 140, so only the speed differs.
      Future<double> travelled(int msPerStep) async {
        await _open(tester, size);
        final panel = find.byType(PaneSwitcher);
        final seam = tester.getTopLeft(panel).dx;
        var at = Duration.zero;
        final finger = await tester.startGesture(Offset(seam + 10, 350));
        for (var i = 0; i < 5; i++) {
          at += Duration(milliseconds: msPerStep);
          await finger.moveBy(const Offset(20, 0), timeStamp: at);
          await tester.pump();
        }
        final from = tester.getTopLeft(panel).dx;
        await finger.up(timeStamp: at);
        await tester.pump();
        expect(tester.getRect(find.byType(CustomScrollView)).width, size.width, reason: 'no relayout per frame');
        await tester.pump(const Duration(milliseconds: 32));
        final moved = tester.getTopLeft(panel).dx - from;
        await tester.pumpAndSettle();
        expect(panel, findsNothing);
        await tester.pumpWidget(const SizedBox());
        return moved;
      }

      final slow = await travelled(25);
      final fast = await travelled(5);
      expect(fast, greaterThan(slow + 20));
    });

    testWidgets('a short flick opens the dock inside the system Back inset', (tester) async {
      const size = Size(1003, 627);
      await _open(tester, size);
      tester.view.systemGestureInsets = const FakeViewPadding(right: 24);
      await tester.pumpAndSettle();
      final panel = find.byType(PaneSwitcher);
      final seam = tester.getTopLeft(panel).dx;

      await tester.timedDragFrom(Offset(seam + 10, 350), const Offset(70, 0), const Duration(seconds: 1));
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(panel).dx, seam);

      await tester.flingFrom(Offset(seam + 10, 350), const Offset(70, 0), 1000);
      await tester.pumpAndSettle();
      expect(panel, findsNothing);

      await tester.flingFrom(const Offset(995, 350), const Offset(-70, 0), 1000);
      await tester.pumpAndSettle();
      expect(panel, findsNothing);

      await tester.flingFrom(const Offset(970, 350), const Offset(-70, 0), 1000);
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(panel).dx, seam);
    });

    testWidgets('switching conversations keeps the new log and composer beside the pane', (tester) async {
      await _open(tester, const Size(1003, 627), screen: Builder(builder: (context) {
        return _terminal(onSwitch: (pane) {
          unawaited(Navigator.of(context).pushReplacement(PageRouteBuilder<void>(
            transitionDuration: AtMotion.tExit,
            pageBuilder: (_, _, _) => Material(child: _terminal(paneId: pane.id)),
            transitionsBuilder: (_, animation, _, child) =>
                FadeTransition(opacity: animation, child: child),
          )));
        });
      }));

      await tester.tap(find.text('claude 01'));
      await tester.pumpAndSettle();

      expect(find.text('check devices'), findsOneWidget);
      final seam = tester.getRect(find.byType(PaneSwitcher)).left;
      expect(tester.getRect(find.byType(CustomScrollView)).right, closeTo(seam, 0.01));
      expect(tester.getRect(find.text('check devices')).right, lessThan(seam));
      expect(tester.getRect(find.byType(TextField)).right, lessThan(seam));
    });

    testWidgets('Back shuts it too', (tester) async {
      await _open(tester, const Size(1203, 752));

      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();

      expect(find.byType(PaneSwitcher), findsNothing);
      expect(tester.getRect(find.byType(CustomScrollView)).width, 1203);
    });
  });

  group('a phone keeps the sheet (decision BD)', () {
    testWidgets('no glyph, and the pull still opens a sheet with a Close', (tester) async {
      await _open(tester, const Size(412, 915));

      expect(find.byKey(paneSwitcherGlyphKey), findsNothing);
      expect(find.byType(PaneSwitcher), findsNothing, reason: 'a phone starts with it shut');

      await _pullUp(tester, up: 500);
      await tester.pumpAndSettle();

      final sheet = tester.getRect(find.byType(PaneSwitcher));
      expect(sheet.width, 412);
      expect(sheet.bottom, 915);
      expect(sheet.height, lessThan(915), reason: 'it grows from the foot, it is not a pane');
      expect(
        find.descendant(of: find.byType(PaneSwitcher), matching: find.byWidgetPredicate(_grab)),
        findsOneWidget,
      );
      expect(find.text('Close'), findsOneWidget);
      expect(_scrim, findsOneWidget, reason: 'a sheet covers the log, so it dims it');
      expect(tester.getRect(find.byType(CustomScrollView)).width, 412);
    });

    testWidgets('Back still shuts the sheet', (tester) async {
      await _open(tester, const Size(412, 915));
      await _pullUp(tester, up: 500);
      await tester.pumpAndSettle();

      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();

      expect(find.byType(PaneSwitcher), findsNothing);
    });
  });

  group('a phone in landscape is wide but not tall (decision BD)', () {
    testWidgets('1040 x 480 keeps the sheet: no glyph, nothing docked', (tester) async {
      await _open(tester, const Size(1040, 480));
      expect(find.byKey(paneSwitcherGlyphKey), findsNothing,
          reason: 'a pull gesture is enough where the pane never stays out');
      expect(find.byType(PaneSwitcher), findsNothing, reason: 'the sheet is shut');
      expect(tester.getRect(find.byType(CustomScrollView)).width, AtSizes.colMax,
          reason: 'one column: expanded width, compact height');
    });
  });
}
