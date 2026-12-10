import 'package:flutter/scheduler.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:redil/app.dart';
import 'package:redil/app_controller.dart';
import 'package:redil/design/theme.dart';
import 'package:redil/diag/desk_diag.dart';
import 'package:redil/diag/diag_file.dart';
import 'package:redil/native/fake_at_native.dart';
import 'package:redil/pairing/pair_store.dart';
import 'package:redil/screens/frame_safe.dart';
import 'package:redil/state/settings.dart';

import 'support/app_harness.dart';
import 'support/fake_gateway.dart';
import 'support/screen_helpers.dart';

const _welcome = '{"type":"welcome","proto":1,"host":"devbox","session":"pi","mirror_argv":["redil","mirror","{pane}"]}';

const _fleet = '{"type":"fleet","revision":1,"workspaces":[{"id":"w17","label":"nails","repo":"nails",'
    '"linked_worktree":false,"path":"/home/aguxez/workspace/nails","panes":[]}]}';

final class _NoShade extends FlutterLocalNotificationsPlatform {}

final class _Lines implements DiagSink {
  final all = <String>[];

  @override
  void add(String line) => all.add(line);

  @override
  Future<void> close() async {}
}

/// Runs [onLayout] once from inside layout, where a ScrollPosition listener or
/// a LayoutBuilder's build would.
class _LayoutProbe extends LeafRenderObjectWidget {
  const _LayoutProbe(this.probe);

  final _Probe probe;

  @override
  RenderObject createRenderObject(BuildContext context) => probe.render = _RenderProbe(probe);
}

final class _Probe {
  _RenderProbe? render;
  VoidCallback? onLayout;

  void run(VoidCallback then) {
    onLayout = then;
    render?.markNeedsLayout();
  }
}

class _RenderProbe extends RenderBox {
  _RenderProbe(this.probe);

  final _Probe probe;

  @override
  void performLayout() {
    size = constraints.smallest;
    final then = probe.onLayout;
    probe.onLayout = null;
    then?.call();
  }
}

/// A screen that listens to a notifier of its own, as the desk's shell does.
class _Counter extends StatefulWidget {
  const _Counter(this.count);

  final ValueNotifier<int> count;

  @override
  State<_Counter> createState() => _CounterState();
}

class _CounterState extends State<_Counter> with FrameSafeState<_Counter> {
  @override
  void initState() {
    super.initState();
    widget.count.addListener(redraw);
  }

  @override
  void dispose() {
    widget.count.removeListener(redraw);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Text('${widget.count.value}', textDirection: TextDirection.ltr);
}

void main() {
  setUp(() => FlutterLocalNotificationsPlatform.instance = _NoShade());

  testWidgets('a change notified mid-layout is still drawn', (tester) async {
    tester.view.physicalSize = const Size(412, 915);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    stubPlugins(tester);
    final gateway = (await tester.runAsync(() => FakeGateway.start(welcomeLine: _welcome, fleetLine: _fleet)))!;
    final native = FakeAtNative(forwardTarget: ('127.0.0.1', gateway.port));
    addTearDown(() async {
      native.dispose();
      await gateway.stop();
    });
    final lines = _Lines();
    final diag = DeskDiag(lines);
    addTearDown(diag.close);
    final probe = _Probe();
    await tester.pumpWidget(Stack(
      textDirection: TextDirection.ltr,
      children: [
        RedilApp(
          native: native,
          pairStore: MemoryPairStore(pairing(gateway.port)),
          settingsStore: MemorySettingsStore(),
          screenLight: TestLight(),
          diag: diag,
        ),
        _LayoutProbe(probe),
      ],
    ));
    Future<void> settle() async {
      for (var i = 0; i < 6; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 30)));
        await tester.pump(const Duration(milliseconds: 120));
      }
      await tester.pump(const Duration(seconds: 1));
    }

    for (var i = 0; i < 100 && find.text('nails').evaluate().isEmpty; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      await tester.pump();
    }
    await settle();
    await tester.longPress(find.text('nails').first);
    await settle();
    final controller = tester
        .widgetList<ListenableBuilder>(find.byType(ListenableBuilder))
        .map((builder) => builder.listenable)
        .whereType<AppController>()
        .first;
    tester.takeException();
    ThemeChoice drawn() => tester.widget<AtTheme>(find.byType(AtTheme)).choice;
    final other = drawn() == ThemeChoice.light ? ThemeChoice.dark : ThemeChoice.light;

    probe.run(() => controller.setTheme(other));
    await tester.pump();

    expect(SchedulerBinding.instance.hasScheduledFrame, isTrue, reason: 'the rebuild is owed a frame');
    await tester.pump();
    expect(drawn(), other);
    expect(lines.all.where((line) => line.contains('notified mid-frame')), isNotEmpty);
  });

  testWidgets('a listener told mid-layout redraws after the frame', (tester) async {
    final probe = _Probe();
    final count = ValueNotifier(0);
    addTearDown(count.dispose);
    await tester.pumpWidget(Stack(
      textDirection: TextDirection.ltr,
      children: [_Counter(count), _LayoutProbe(probe)],
    ));

    probe.run(() => count.value = 1);
    await tester.pump();

    expect(SchedulerBinding.instance.hasScheduledFrame, isTrue);
    await tester.pump();
    expect(find.text('1'), findsOneWidget);
  });
}
