import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:redil/design/tokens.dart';
import 'package:redil/screens/canvas/goal_beside.dart';
import 'package:redil/screens/surface.dart';

const _window = Size(1200, 800);

/// The canvas with a goal docked beside it, closed by the goal's own swipe.
class _Rig extends StatefulWidget {
  const _Rig();

  @override
  State<_Rig> createState() => _RigState();
}

class _RigState extends State<_Rig> {
  bool _open = true;

  @override
  Widget build(BuildContext context) => GoalBeside(
    onClose: () => setState(() => _open = false),
    canvas: const ColoredBox(color: Color(0xff000000), child: SizedBox.expand()),
    goal: _open
        ? Builder(
            builder: (context) => SurfaceZone(
              dir: 1,
              begin: () => SurfaceHandle.of(context)?.swipeAway(),
              child: const SizedBox.expand(child: Text('goal')),
            ),
          )
        : null,
  );
}

final _goal = find.text('goal');

Future<double> _open(WidgetTester tester) async {
  tester.view.physicalSize = _window;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(MaterialApp(theme: ThemeData(scaffoldBackgroundColor: AtColors.bg), home: const _Rig()));
  await tester.pumpAndSettle();
  return tester.getTopLeft(_goal).dx;
}

void main() {
  testWidgets('the pane follows the finger from the lock, with none of its travel lost', (tester) async {
    final left = await _open(tester);
    final finger = await tester.startGesture(Offset(left + 20, 400));
    await finger.moveBy(const Offset(9, 0));
    await tester.pump();
    expect(tester.getTopLeft(_goal).dx, closeTo(left + 9, 0.01));
    await finger.moveBy(const Offset(40, 0));
    await tester.pump();
    expect(tester.getTopLeft(_goal).dx, closeTo(left + 49, 0.01));
    await finger.cancel();
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(_goal).dx, left);
  });

  testWidgets('a flung pane is already moving on the frame after release, faster for a faster fling', (tester) async {
    // The same 80px, short of 40%, so only the speed differs.
    Future<double> travelled(int msPerStep) async {
      final left = await _open(tester);
      var at = Duration.zero;
      final finger = await tester.startGesture(Offset(left + 20, 400));
      for (var i = 0; i < 4; i++) {
        at += Duration(milliseconds: msPerStep);
        await finger.moveBy(const Offset(20, 0), timeStamp: at);
        await tester.pump();
      }
      final from = tester.getTopLeft(_goal).dx;
      await finger.up(timeStamp: at);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 16));
      final moved = tester.getTopLeft(_goal).dx - from;
      await tester.pumpAndSettle();
      expect(_goal, findsNothing);
      await tester.pumpWidget(const SizedBox());
      return moved;
    }

    final slow = await travelled(25);
    final fast = await travelled(5);
    expect(slow, greaterThan(0));
    expect(fast, greaterThan(slow + 20));
  });

  testWidgets('a pane caught past the point does not tick for crossing it', (tester) async {
    final ticks = <Object?>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'HapticFeedback.vibrate') ticks.add(call.arguments);
      return null;
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));
    final left = await _open(tester);
    var at = Duration.zero;
    final finger = await tester.startGesture(Offset(left + 20, 400));
    // Held still before letting go, so the 40% decides.
    await finger.moveBy(const Offset(180, 0), timeStamp: at += const Duration(milliseconds: 500));
    await tester.pump();
    await finger.up(timeStamp: at += const Duration(milliseconds: 500));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 16));
    final x = tester.getTopLeft(_goal).dx;
    expect(x, greaterThan(left));
    ticks.clear();
    final again = await tester.startGesture(Offset(x + 20, 400));
    await again.moveBy(const Offset(10, 0));
    await tester.pump();
    expect(tester.getTopLeft(_goal).dx, greaterThan(x), reason: 'caught where it was, and carried on');
    expect(ticks, isEmpty);
    await again.cancel();
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(_goal).dx, left);
  });
}
