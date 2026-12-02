import 'dart:async';

import 'package:agent_terminal/design/motion.dart';
import 'package:agent_terminal/native/fake_at_native.dart';
import 'package:agent_terminal/native/phone_sized_session.dart';
import 'package:agent_terminal/proto/json.dart';
import 'package:agent_terminal/proto/messages.dart';
import 'package:agent_terminal/screens/fold_slot.dart';
import 'package:agent_terminal/screens/menu_parts.dart';
import 'package:agent_terminal/screens/surface.dart';
import 'package:agent_terminal/screens/terminal.dart';
import 'package:agent_terminal/state/app_state.dart';
import 'package:agent_terminal/state/settings.dart' show TerminalView;
import 'package:at_native/at_native.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

const _welcome =
    r'{"type":"welcome","proto":1,"host":"devbox","session":"pi","mirror_argv":["redil","mirror","{pane}"]}';
const _fleet =
    '{"type":"fleet","revision":1,"workspaces":[{"id":"w1","label":"datfit","repo":"datfit","linked_worktree":false,"panes":['
    '{"id":"w1:p1","tab":1,"kind":{"kind":"agent","harness":{"name":"hermes"},"status":"done","completion_seq":1,"state_change_seq":1},"title":"Fix","size":{"cols":120,"rows":40},"seen":false}]}]}';
const _turns =
    '{"type":"turns","pane":"w1:p1","from":0,"turns":[{"kind":"you","text":"build it","at":1762880000,"answered":true},'
    '{"kind":"tool","verb":"ran","title":"cargo build"},{"kind":"tool","verb":"ran","title":"cargo test"},'
    '{"kind":"agent","text":"Done.","complete":true}]}';

AppState _state() {
  var state = const AppState();
  for (final line in [_welcome, _fleet, _turns]) {
    state = reduce(state, ServerEvent(ServerMsg.fromJson(jsonObject(line))));
  }
  return reduce(state, const ConnectionEvent(Connection.live));
}

/// A native whose raw view reports a grid only when the test says so.
final class _Native implements AtNative {
  void Function(int cols, int rows)? resize;

  @override
  Widget terminalView(
    RawTerminal terminal, {
    Key? key,
    ValueChanged<Uint8List>? onSend,
    TerminalZoom? zoom,
    void Function(int cols, int rows)? onResize,
  }) {
    resize = onResize;
    return const SizedBox.expand();
  }

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _Sized implements RawSession {
  _Sized(this._inner);

  final FakeRawSession _inner;
  final written = <String>[];

  @override
  RawTerminal get terminal => _inner.terminal;

  @override
  Stream<LinkState> get states => _inner.states;

  @override
  Future<void> get sized => _inner.sized;

  @override
  void send(Uint8List bytes) => written.add(String.fromCharCodes(bytes));

  @override
  void paste(String text) {}

  @override
  void resize(int cols, int rows) {}

  @override
  void kill() => _inner.kill();

  @override
  void close() => _inner.close();

  List<String> get resizes => [for (final line in written) if (line.contains('"resize"')) line];
}

Widget _terminal({required AtNative native, TerminalView view = TerminalView.zen, Future<RawSession> Function(Pane)? openRaw}) =>
    MaterialApp(
      home: Material(
        child: TerminalScreen(
          state: _state(),
          paneId: 'w1:p1',
          native: native,
          initialView: view,
          sinceLeft: true,
          openRaw: openRaw ?? (_) => Completer<RawSession>().future,
          onSend: (_) => true,
          onResend: (_) {},
          onDelete: (_) {},
          onAnswer: (_) {},
          onStop: () {},
          onBack: () {},
          onRetry: () {},
          onSwitch: (_) {},
        ),
      ),
    );

class _Mounts extends StatefulWidget {
  const _Mounts(this.onMount);

  final VoidCallback onMount;

  @override
  State<_Mounts> createState() => _MountsState();
}

class _MountsState extends State<_Mounts> {
  @override
  void initState() {
    super.initState();
    widget.onMount();
  }

  @override
  Widget build(BuildContext context) => const SizedBox(width: 100, height: 40);
}

bool _blurred(WidgetTester tester) =>
    tester.widgetList<ImageFiltered>(find.byType(ImageFiltered)).any((f) => f.enabled);

void main() {
  testWidgets('a blur that ends keeps its child as it was', (tester) async {
    var mounts = 0;
    await tester.pumpWidget(MaterialApp(home: BlurIn(child: _Mounts(() => mounts++))));
    await tester.pumpAndSettle();
    expect(mounts, 1);

    Widget slot(Widget? row) => MaterialApp(home: Align(child: FoldSlot(row: row)));
    mounts = 0;
    await tester.pumpWidget(const SizedBox());
    await tester.pumpWidget(slot(null));
    await tester.pumpWidget(slot(_Mounts(() => mounts++)));
    await tester.pumpAndSettle();
    expect(mounts, 1);
  });

  testWidgets('a sheet coming in holds its first level plain, and a later level blurs in', (tester) async {
    var level = 1;
    late StateSetter set;
    await tester.pumpWidget(MaterialApp(
      home: Builder(
        builder: (context) => TextButton(
          onPressed: () => showModalBottomSheet<void>(
            context: context,
            builder: (_) => StatefulBuilder(builder: (_, setState) {
              set = setState;
              return BlurIn(key: ValueKey(level), child: Text('level $level'));
            }),
          ),
          child: const Text('open'),
        ),
      ),
    ));
    await tester.tap(find.text('open'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(_blurred(tester), isFalse);
    await tester.pumpAndSettle();
    set(() => level = 2);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(_blurred(tester), isTrue);
    await tester.pumpAndSettle();
    expect(_blurred(tester), isFalse);
  });

  testWidgets('reduced motion keeps the new row\'s light', (tester) async {
    var light = 0.0;
    await tester.pumpWidget(MaterialApp(
      home: MediaQuery(
        data: const MediaQueryData(disableAnimations: true),
        child: LightOnce(builder: (value) {
          light = value;
          return const SizedBox();
        }),
      ),
    ));
    tester.binding.platformDispatcher.accessibilityFeaturesTestValue =
        const FakeAccessibilityFeatures(disableAnimations: true);
    addTearDown(tester.binding.platformDispatcher.clearAccessibilityFeaturesTestValue);
    await tester.pump(const Duration(milliseconds: 600));
    expect(light, 1);
    await tester.pumpAndSettle();
  });

  testWidgets('a finger that rests before lifting is no flick', (tester) async {
    final moved = _Surface();
    await tester.pumpWidget(Directionality(
      textDirection: TextDirection.ltr,
      child: SurfaceZone(dir: 1, begin: () => moved, width: (_) => 800, child: const SizedBox.expand()),
    ));
    final finger = await tester.createGesture();
    await finger.down(const Offset(10, 300), timeStamp: Duration.zero);
    await finger.moveBy(const Offset(30, 0), timeStamp: const Duration(milliseconds: 16));
    await finger.moveBy(const Offset(40, 0), timeStamp: const Duration(milliseconds: 32));
    await finger.up(timeStamp: const Duration(milliseconds: 700));
    expect(moved.velocity, 0);
    expect(moved.lands, isFalse);
  });

  testWidgets('a folded run builds no lines, and one caught folding opens from where it is', (tester) async {
    await tester.pumpWidget(_terminal(native: FakeAtNative()));
    await tester.pumpAndSettle();
    final line = find.textContaining('cargo build', findRichText: true);
    expect(line, findsNothing);
    double opacity() => tester.widget<Opacity>(find.ancestor(of: line, matching: find.byType(Opacity)).first).opacity;

    await tester.tap(find.text('did'));
    await tester.pumpAndSettle();
    expect(opacity(), 1);

    await tester.tap(find.text('did'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 60));
    final caught = opacity();
    expect(caught, inExclusiveRange(0, 1));
    await tester.tap(find.text('did'));
    await tester.pump();
    expect(opacity(), closeTo(caught, 0.05));
    await tester.pumpAndSettle();
    expect(opacity(), 1);

    await tester.tap(find.text('did'));
    await tester.pumpAndSettle();
    expect(line, findsNothing);
  });

  testWidgets('the raw view resizes the program once when the key tray lands', (tester) async {
    final native = _Native();
    final inner = _Sized(FakeRawSession(cols: 80, rows: 24, text: const [], tag: 'raw'));
    final session = PhoneSizedSession(inner);
    await tester.pumpWidget(_terminal(native: native, view: TerminalView.raw, openRaw: (_) async => session));
    await tester.pumpAndSettle();
    final resize = native.resize;
    expect(resize, isNotNull);

    await tester.fling(find.byType(TextField), const Offset(0, -60), 800);
    await tester.pump();
    for (var rows = 23; rows > 19; rows--) {
      await tester.pump(const Duration(milliseconds: 30));
      native.resize?.call(80, rows);
    }
    expect(inner.resizes, isEmpty);
    await tester.pumpAndSettle();
    expect(inner.resizes, hasLength(1));
    expect(inner.resizes.single, contains('"rows":20'));
    session.kill();
  });
}

final class _Surface implements SurfaceGesture {
  double? velocity;
  bool? lands;

  @override
  double get carried => 0;

  @override
  void update(double travel) {}

  @override
  void settle({required bool lands, required double velocity}) {
    this.lands = lands;
    this.velocity = velocity;
  }

  @override
  void cancel() {}
}
