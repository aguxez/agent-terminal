import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:agent_terminal/design/tokens.dart';
import 'package:agent_terminal/native/fake_at_native.dart';
import 'package:agent_terminal/pairing/saved_pairing.dart';
import 'package:agent_terminal/proto/json.dart';
import 'package:agent_terminal/proto/messages.dart';
import 'package:agent_terminal/screens/agent_menu.dart';
import 'package:agent_terminal/screens/agent_sheet.dart';
import 'package:agent_terminal/pairing/pairing_service.dart';
import 'package:agent_terminal/screens/composer.dart' show SweepClip;
import 'package:agent_terminal/screens/connect.dart';
import 'package:agent_terminal/screens/home.dart';
import 'package:agent_terminal/screens/pane_switcher.dart';
import 'package:agent_terminal/screens/settings.dart';
import 'package:agent_terminal/screens/terminal.dart';
import 'package:agent_terminal/screens/workspace_drawer.dart';
import 'package:agent_terminal/state/app_state.dart';
import 'package:agent_terminal/state/settings.dart';
import 'package:agent_terminal/voice/model_shelf.dart';
import 'package:agent_terminal/voice/voice_model.dart';
import 'package:at_native/at_native.dart';
import 'package:flutter/rendering.dart' show CustomSemanticsAction;
import 'package:flutter/services.dart' show LogicalKeyboardKey, SystemChannels;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'support/theme_switch.dart';

const _welcome =
    r'{"type":"welcome","proto":1,"host":"devbox","session":"pi","mirror_argv":["redil","mirror","{pane}"]}';

const _turns =
    r'{"type":"turns","pane":"w1:p1","from":0,"turns":[{"kind":"you","text":"build it","at":1762880000,"answered":false},{"kind":"tool","verb":"ran","title":"cargo build"},{"kind":"agent","text":"## Done\n- built\n\n```sh\ncargo test\n```","complete":true}]}';

/// A fleet with a project, its worktree and a workspace outside a repo.
const _fleet = r'''{"type":"fleet","revision":3,"workspaces":[
 {"id":"w1","label":"datfit","repo":"datfit","linked_worktree":false,"panes":[
   {"id":"w1:p1","tab":1,"kind":{"kind":"agent","harness":{"name":"hermes"},"status":"blocked","completion_seq":12,"state_change_seq":40},"title":"Fix the build","size":{"cols":120,"rows":40},"seen":false},
   {"id":"w1:p2","tab":1,"kind":{"kind":"agent","harness":{"name":"claude"},"status":"working","completion_seq":0,"state_change_seq":2},"title":"Store screenshots","size":{"cols":120,"rows":40},"seen":false},
   {"id":"w1:p3","tab":2,"kind":{"kind":"shell"},"title":"","size":null,"seen":false}]},
 {"id":"w2","label":"screens","repo":"datfit","linked_worktree":true,"panes":[
   {"id":"w2:p1","tab":1,"kind":{"kind":"agent","harness":{"name":"codex"},"status":"idle","completion_seq":4,"state_change_seq":9},"title":"Devices","size":{"cols":100,"rows":32},"seen":false}]},
 {"id":"w3","label":"workspace","repo":null,"linked_worktree":false,"panes":[
   {"id":"w3:p1","tab":1,"kind":{"kind":"agent","harness":{"name":"other","raw":"opencode"},"status":"done","completion_seq":7,"state_change_seq":11},"title":"Nails","size":{"cols":100,"rows":32},"seen":false}]}]}''';

const _hermesWorking = r'''{"type":"changed","revision":4,"workspace":"w1","pane":{"id":"w1:p1","tab":1,"kind":{"kind":"agent","harness":{"name":"hermes"},"status":"working","completion_seq":12,"state_change_seq":41},"title":"Fix the build","size":{"cols":120,"rows":40},"seen":false}}''';

const _hermesIdle = r'''{"type":"changed","revision":4,"workspace":"w1","pane":{"id":"w1:p1","tab":1,"kind":{"kind":"agent","harness":{"name":"hermes"},"status":"idle","completion_seq":12,"state_change_seq":41},"title":"Fix the build","size":{"cols":120,"rows":40},"seen":false}}''';

const _workingBar = r'''{"type":"working","pane":"w1:p1","busy":{"verb":"contemplating…","elapsed":601,"extras":["opus 5.5","22% context"]}}''';

const _askedApprove = r'''{"type":"asked","pane":"w1:p1","episode":40,"text":"Run this command?","kind":{"kind":"approve","command":"git push origin main"}}''';

const _askedChoose = r'''{"type":"asked","pane":"w1:p2","episode":2,"text":"The workout screen has no log-set button. How should I continue?","kind":{"kind":"choose","options":["Rebuild the debug APK and rerun the suite","Skip the workout session test for now","Stop here and wait for me"]}}''';

const _askedSecret = r'''{"type":"asked","pane":"w1:p1","episode":40,"text":"sudo password required","kind":{"kind":"secret","need":"your sudo password","lines":["🔐 sudo password required"]}}''';

const _hermesIdleWithSubagents = r'''{"type":"changed","revision":4,"workspace":"w1","pane":{"id":"w1:p1","tab":1,"kind":{"kind":"agent","harness":{"name":"hermes"},"status":"idle","completion_seq":12,"state_change_seq":41},"title":"Fix the build","size":{"cols":120,"rows":40},"seen":false,"subagents":2}}''';

const _subagentsAndProcesses = r'''{"type":"subagents","pane":"w1:p1","subagents":{"live":1,"shown":[{"goal":"Lint the repo","elapsed":41,"activity":"read_file"}]},"processes":{"live":2,"shown":[{"command":"npm run dev -- --port 5173","elapsed":312,"activity":"ready in 412 ms"},{"command":"sleep 240","elapsed":95,"activity":null}]}}''';

const _subagents = r'''{"type":"subagents","pane":"w1:p1","subagents":{"live":2,"shown":[{"goal":"Run the shell command 'sleep 45 && echo A' using the terminal tool and report its exact output.","elapsed":27,"activity":"terminal"},{"goal":"Lint the repo","elapsed":null,"activity":null}]}}''';

AppState _state({List<String> extra = const [], Connection connection = Connection.live}) {
  var state = reduce(
    const AppState(),
    ServerEvent(ServerMsg.fromJson(jsonObject(_welcome))),
  );
  state = reduce(state, ServerEvent(ServerMsg.fromJson(jsonObject(_fleet))));
  for (final line in extra) {
    state = reduce(state, ServerEvent(ServerMsg.fromJson(jsonObject(line))));
  }
  return reduce(state, ConnectionEvent(connection));
}

Widget _frame(Widget child) => MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: ThemeData(fontFamily: AtFonts.sans, useMaterial3: false),
      home: Material(color: AtColors.bg, child: child),
    );

Future<void> _screenshot(WidgetTester tester, Widget child, String path) async {
  tester.view.physicalSize = const Size(412, 915);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(_frame(child));
  await tester.pumpAndSettle();
  await expectLater(find.byType(MaterialApp), matchesGoldenFile(path));
}

/// A screen switched light, dark and back while open (decision BZ), its dark
/// state written to [darkPath].
Future<void> _darkWhileOpen(WidgetTester tester, Widget child, String darkPath) =>
    switchesWhileOpen(tester, () => _frame(child), darkPath: darkPath);

Widget _switchable(
  AppState state,
  void Function(Pane) onSwitch, {
  ValueChanged<Workspace>? onWorkspaceMenu,
  ValueChanged<Pane>? onAgentMenu,
  String paneId = 'w1:p1',
  TerminalView initialView = TerminalView.zen,
  Future<RawSession> Function(Pane)? openRaw,
  ValueChanged<bool>? onSwitcherActive,
  TerminalZoom Function(String)? zoomFor,
}) =>
    TerminalScreen(
      state: state,
      paneId: paneId,
      native: FakeAtNative(),
      initialView: initialView,
      openRaw: openRaw ?? (_) async => throw StateError('the zen view never opens a session'),
      onSend: (_) => true,
      onResend: (_) {},
      onDelete: (_) {},
      onAnswer: (_) {},
      onStop: () {},
      onBack: () {},
      onRetry: () {},
      onSwitch: onSwitch,
      onSwitcherActive: onSwitcherActive ?? (_) {},
      onWorkspaceMenu: onWorkspaceMenu,
      onAgentMenu: onAgentMenu,
      zoomFor: zoomFor,
    );

/// One finger from the zen message box moving [up] over [over], 3 px a step at
/// first like a phone's moves, so the drag claims it at the 8 px slop.
Future<TestGesture> _swipeUp(
  WidgetTester tester, {
  required double up,
  Duration over = const Duration(milliseconds: 250),
  bool lift = true,
}) async {
  const steps = 10;
  final finger = await tester.startGesture(tester.getCenter(find.byType(TextField)), pointer: 41);
  final step = over ~/ steps;
  for (var i = 0; i < steps; i++) {
    await finger.moveBy(Offset(0, -up / steps), timeStamp: step * (i + 1));
    await tester.pump(step);
  }
  if (lift) await finger.up(timeStamp: step * steps);
  return finger;
}

/// Two fingers on the conversation moving [up] together over [over].
Future<_TwoFingers> _twoFingers(
  WidgetTester tester, {
  required double up,
  Duration over = const Duration(milliseconds: 250),
  bool lift = true,
}) async {
  const steps = 10;
  final a = await tester.createGesture(pointer: 11);
  final b = await tester.createGesture(pointer: 12);
  await a.down(const Offset(150, 500), timeStamp: Duration.zero);
  await b.down(const Offset(250, 500), timeStamp: Duration.zero);
  final step = over ~/ steps;
  var t = Duration.zero;
  for (var i = 0; i < steps; i++) {
    t += step;
    await a.moveBy(Offset(0, -up / steps), timeStamp: t);
    await b.moveBy(Offset(0, -up / steps), timeStamp: t);
    await tester.pump(step);
  }
  final fingers = _TwoFingers(a, b, t);
  if (lift) await fingers.lift();
  return fingers;
}

/// A phone's 8 dp touch slop at dpr 1, so the race with the scroll is real.
void _phoneSlop(WidgetTester tester) {
  tester.view.physicalSize = const Size(412, 915);
  tester.view.devicePixelRatio = 1;
  tester.view.gestureSettings = const ui.GestureSettings(physicalTouchSlop: 8);
  addTearDown(tester.view.reset);
}

/// [paneId] on a terminal whose raw sessions never open; [opened] records each ask.
Widget _twoViews(
  AppState state,
  List<String> opened, {
  String paneId = 'w1:p1',
  TerminalView initial = TerminalView.zen,
}) =>
    _switchable(
      state,
      (_) {},
      paneId: paneId,
      initialView: initial,
      openRaw: (pane) {
        opened.add(pane.id);
        return Completer<RawSession>().future;
      },
    );

/// Two fingers 200 px apart either side of (200, 500), moving 2 px a step until
/// they are [to] apart over [over].
Future<_TwoFingers> _pinch(
  WidgetTester tester, {
  required double to,
  Duration over = const Duration(milliseconds: 300),
  bool lift = true,
}) async {
  const from = 200.0;
  final steps = ((from - to).abs() / 4).ceil();
  final a = await tester.createGesture(pointer: 31);
  final b = await tester.createGesture(pointer: 32);
  await a.down(const Offset(100, 500), timeStamp: Duration.zero);
  await b.down(const Offset(300, 500), timeStamp: Duration.zero);
  final step = over ~/ steps;
  final each = (from - to) / 2 / steps;
  var t = Duration.zero;
  for (var i = 0; i < steps; i++) {
    t += step;
    await a.moveBy(Offset(each, 0), timeStamp: t);
    await b.moveBy(Offset(-each, 0), timeStamp: t);
    await tester.pump(step);
  }
  final fingers = _TwoFingers(a, b, t);
  if (lift) await fingers.lift();
  return fingers;
}

/// Two fingers 100 px apart around (200, 500), moving sideways together 4 px
/// a step until they moved [by] (negative: left) over [over].
Future<_TwoFingers> _slide(
  WidgetTester tester, {
  required double by,
  Duration over = const Duration(milliseconds: 300),
  bool lift = true,
}) async {
  final steps = (by.abs() / 4).ceil();
  final a = await tester.createGesture(pointer: 51);
  final b = await tester.createGesture(pointer: 52);
  await a.down(const Offset(150, 500), timeStamp: Duration.zero);
  await b.down(const Offset(250, 500), timeStamp: Duration.zero);
  final step = over ~/ steps;
  final each = by / steps;
  var t = Duration.zero;
  for (var i = 0; i < steps; i++) {
    t += step;
    await a.moveBy(Offset(each, 0), timeStamp: t);
    await b.moveBy(Offset(each, 0), timeStamp: t);
    await tester.pump(step);
  }
  final fingers = _TwoFingers(a, b, t);
  if (lift) await fingers.lift();
  return fingers;
}

/// Records the pinches the screen hands to the raw view.
final class _PinchLog extends TerminalZoom {
  final calls = <String>[];

  @override
  void pinchStart() => calls.add('start');

  @override
  void pinchUpdate(double ratio, Offset focal) => calls.add('update ${ratio > 1 ? 'out' : 'in'}');

  @override
  void pinchEnd() => calls.add('end');
}

/// The view's opacity: the one around the log and the foot (decision BB),
/// under the old view's image while they crossfade.
double _viewOpacity(WidgetTester tester) =>
    tester.widget<Opacity>(find.byKey(TerminalScreen.viewFadeKey)).opacity;

class _TwoFingers {
  _TwoFingers(this.a, this.b, this.at);

  final TestGesture a;
  final TestGesture b;
  final Duration at;

  Future<void> lift() async {
    await a.up(timeStamp: at);
    await b.up(timeStamp: at);
  }
}

SavedPairing _pairing() => SavedPairing(
      host: 'devbox',
      addr: '100.89.161.105:7322',
      serverKey: 'k4qDUOVAGX3xoOykwJQ2+Jc+kOuvNuCK+obw4QIrpMA=',
      session: 'pi',
      gatewayPort: 7461,
      deviceKeyPkcs8: Uint8List.fromList(List<int>.filled(32, 7)),
      devicePublicKey: 'ZmFrZQ==',
      clientId: 'client',
      deviceName: 'Pixel',
      pairedAt: DateTime.now().subtract(const Duration(days: 2)),
    );

void main() {
  testWidgets('home', (tester) async {
    final state = _state(extra: const [_askedApprove]);
    await _screenshot(
      tester,
      HomeScreen(
        state: state,
        settings: const Settings(),
        onOpenAgent: (_) {},
        onOpenWorkspace: (_) {},
        onAgentMenu: (_) {},
        onHomeMenu: () {},
        onSettings: () {},
        onRetry: () {},
        onPairAgain: () {},
      ),
      '../docs/screens/home.png',
    );
  });

  testWidgets('home with labels on', (tester) async {
    final state = _state();
    await _screenshot(
      tester,
      HomeScreen(
        state: state,
        settings: const Settings(labelsOn: true),
        onOpenAgent: (_) {},
        onOpenWorkspace: (_) {},
        onAgentMenu: (_) {},
        onHomeMenu: () {},
        onSettings: () {},
        onRetry: () {},
        onPairAgain: () {},
      ),
      '../docs/screens/home-labels.png',
    );
  });

  testWidgets('labels stay inside their own row, folded or not', (tester) async {
    // three more agents in the screens worktree fold its tiles into +N
    final crowd = [
      for (final n in [2, 3, 4])
        '{"type":"changed","revision":${3 + n},"workspace":"w2","pane":{"id":"w2:p$n","tab":$n,'
            '"kind":{"kind":"agent","harness":{"name":"hermes"},"status":"working","completion_seq":0,"state_change_seq":1},'
            '"title":"","size":null,"seen":false}}',
    ];
    tester.view.physicalSize = const Size(412, 915);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(_frame(HomeScreen(
      state: _state(extra: crowd),
      settings: const Settings(labelsOn: true),
      onOpenAgent: (_) {},
      onOpenWorkspace: (_) {},
      onAgentMenu: (_) {},
      onHomeMenu: () {},
      onSettings: () {},
      onRetry: () {},
      onPairAgain: () {},
    )));
    await tester.pumpAndSettle();

    final rows = find.byType(HoldRow);
    final labels = find.byWidgetPredicate(
      (w) => w is Text && (w.data == 'hermes' || w.data == 'codex' || w.data == 'claude' || w.data == '1 sh' || w.data == 'more'),
    );
    expect(labels, findsNWidgets(6));
    for (final label in labels.evaluate()) {
      final row = find.ancestor(of: find.byWidget(label.widget), matching: rows).first;
      final inner = tester.getRect(find.byWidget(label.widget));
      final outer = tester.getRect(row);
      expect(inner.top >= outer.top && inner.bottom <= outer.bottom, isTrue,
          reason: '${(label.widget as Text).data} at $inner spills out of its row at $outer');
    }
  });

  testWidgets('home offline', (tester) async {
    final state = _state(connection: Connection.offline).copyWith(
      nextTry: const Duration(seconds: 8),
    );
    await _screenshot(
      tester,
      HomeScreen(
        state: state,
        settings: const Settings(),
        onOpenAgent: (_) {},
        onOpenWorkspace: (_) {},
        onAgentMenu: (_) {},
        onHomeMenu: () {},
        onSettings: () {},
        onRetry: () {},
        onPairAgain: () {},
      ),
      '../docs/screens/home-offline.png',
    );
  });

  testWidgets('agent sheet, approve', (tester) async {
    final state = _state(extra: const [_askedApprove]);
    final pane = state.paneById('w1:p1')!;
    await _screenshot(
      tester,
      AgentSheetScaffold(
        background: HomeScreen(
          state: state,
          settings: const Settings(),
          onOpenAgent: (_) {},
          onOpenWorkspace: (_) {},
          onAgentMenu: (_) {},
          onHomeMenu: () {},
          onSettings: () {},
          onRetry: () {},
          onPairAgain: () {},
        ),
        sheet: AgentSheet(
          state: state,
          pane: pane,
          onAnswer: (_) {},
          onOpenTerminal: () {},
        ),
      ),
      '../docs/screens/sheet-approve.png',
    );
  });

  testWidgets('agent sheet, choose', (tester) async {
    final state = _state(extra: const [_askedChoose]);
    final pane = state.paneById('w1:p2')!;
    await _screenshot(
      tester,
      AgentSheetScaffold(
        background: HomeScreen(
          state: state,
          settings: const Settings(),
          onOpenAgent: (_) {},
          onOpenWorkspace: (_) {},
          onAgentMenu: (_) {},
          onHomeMenu: () {},
          onSettings: () {},
          onRetry: () {},
          onPairAgain: () {},
        ),
        sheet: AgentSheet(
          state: state,
          pane: pane,
          onAnswer: (_) {},
          onOpenTerminal: () {},
        ),
      ),
      '../docs/screens/sheet-choose.png',
    );
  });

  Widget homeBehind(AppState state) => HomeScreen(
        state: state,
        settings: const Settings(),
        onOpenAgent: (_) {},
        onOpenWorkspace: (_) {},
        onAgentMenu: (_) {},
        onHomeMenu: () {},
        onSettings: () {},
        onRetry: () {},
        onPairAgain: () {},
      );

  Widget agentMenu(AppState state) => AgentSheetScaffold(
        background: homeBehind(state),
        sheet: AgentMenu(
          state: state,
          pane: state.paneById('w1:p2')!,
          name: 'claude 01',
          path: 'datfit › tab 1 › claude 01',
          onTerminate: () {},
        ),
      );

  testWidgets('agent menu', (tester) async {
    await _screenshot(tester, agentMenu(_state()), '../docs/screens/agent-menu.png');
  });

  testWidgets('agent menu, sliding to terminate', (tester) async {
    tester.view.physicalSize = const Size(412, 915);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(_frame(agentMenu(_state())));
    await tester.tap(find.text('Terminate'));
    await tester.pumpAndSettle();
    final gesture = await tester.startGesture(tester.getCenter(find.bySemanticsLabel('Terminate claude 01').last));
    await gesture.moveBy(const Offset(20, 0));
    await gesture.moveBy(const Offset(130, 0));
    await tester.pump();
    await expectLater(find.byType(MaterialApp), matchesGoldenFile('../docs/screens/agent-menu-slide.png'));
    await gesture.up();
    await tester.pumpAndSettle();
  });

  testWidgets('agent sheet, secret: says what it needs and sends you to type it', (tester) async {
    final state = _state(extra: const [_askedSecret]);
    var opened = 0;
    await _screenshot(
      tester,
      AgentSheetScaffold(
        background: homeBehind(state),
        sheet: AgentSheet(
          state: state,
          pane: state.paneById('w1:p1')!,
          onAnswer: (_) => fail('a secret is never answered from the sheet'),
          onOpenTerminal: () => opened++,
        ),
      ),
      '../docs/screens/sheet-secret.png',
    );
    expect(find.text('hermes needs your sudo password.'), findsOneWidget);
    expect(find.text('🔐 sudo password required'), findsOneWidget);
    expect(find.byType(TextField), findsNothing);
    await tester.tap(find.text('Type it'));
    expect(opened, 1);
  });

  testWidgets('zen, secret: typed hidden and sent exactly as typed', (tester) async {
    final answers = <Answer>[];
    final state = _state(extra: const [_turns, _askedSecret]);
    tester.view.physicalSize = const Size(412, 915);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(_frame(TerminalScreen(
      state: state,
      paneId: 'w1:p1',
      native: FakeAtNative(),
      initialView: TerminalView.zen,
      openRaw: (_) async => throw StateError('the zen view never opens a session'),
      onSend: (_) => true,
      onResend: (_) {},
      onDelete: (_) {},
      onAnswer: answers.add,
      onStop: () {},
      onBack: () {},
      onRetry: () {},
      onSwitch: (_) {},
    )));
    await tester.pumpAndSettle();
    final field = find.byType(TextField);
    expect(tester.widget<TextField>(field).obscureText, isTrue);
    await tester.enterText(field, ' hunter 2 ');
    await tester.pump();
    await expectLater(find.byType(MaterialApp), matchesGoldenFile('../docs/screens/terminal-zen-secret.png'));
    await tester.tap(find.text('Send'));
    expect(answers.single, isA<ReplyAnswer>().having((a) => a.text, 'text', ' hunter 2 '));
  });

  testWidgets('raw, secret: the input line turns hidden', (tester) async {
    final native = FakeAtNative();
    final link = native.openLink(LinkOptions(
      addr: '127.0.0.1:7322',
      serverKey: 'k',
      deviceKey: DeviceKey(pkcs8: Uint8List(32), publicKey: 'p'),
      clientId: 'c',
      deviceName: 'Pixel',
    ));
    tester.view.physicalSize = const Size(412, 915);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(_frame(TerminalScreen(
      state: _state(extra: const [_askedSecret]),
      paneId: 'w1:p1',
      native: native,
      initialView: TerminalView.raw,
      openRaw: (_) async => link.openSession(argv: const ['mirror'], tag: 'pane:w1:p1', cols: 100, rows: 40),
      onSend: (_) => true,
      onResend: (_) {},
      onDelete: (_) {},
      onAnswer: (_) => fail('raw types straight into the pane'),
      onStop: () {},
      onBack: () {},
      onRetry: () {},
      onSwitch: (_) {},
    )));
    await tester.pumpAndSettle();
    expect(find.text('// your sudo password · hidden'), findsOneWidget);
    expect(tester.widget<TextField>(find.byType(TextField)).obscureText, isTrue);

    await tester.enterText(find.byType(TextField), 'half typ');
    final resolved = reduce(
      _state(extra: const [_askedSecret]),
      ServerEvent(ServerMsg.fromJson(jsonObject(r'{"type":"resolved","pane":"w1:p1","episode":40}'))),
    );
    await tester.pumpWidget(_frame(TerminalScreen(
      state: resolved,
      paneId: 'w1:p1',
      native: native,
      initialView: TerminalView.raw,
      openRaw: (_) async => link.openSession(argv: const ['mirror'], tag: 'pane:w1:p1', cols: 100, rows: 40),
      onSend: (_) => true,
      onResend: (_) {},
      onDelete: (_) {},
      onAnswer: (_) {},
      onStop: () {},
      onBack: () {},
      onRetry: () {},
      onSwitch: (_) {},
    )));
    final field = tester.widget<TextField>(find.byType(TextField));
    expect(field.obscureText, isFalse);
    expect(field.controller!.text, isEmpty, reason: 'a half-typed secret never shows in clear');
  });

  testWidgets('zen, subagents: folded to the count, open shows each one', (tester) async {
    final state = _state(extra: const [_turns, _hermesIdleWithSubagents, _subagents]);
    tester.view.physicalSize = const Size(412, 915);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(_frame(_switchable(state, (_) {})));
    await tester.pumpAndSettle();
    expect(find.text('2 subagents'), findsOneWidget);
    expect(find.text('Lint the repo'), findsNothing);
    expect(find.text('↳ terminal'), findsNothing, reason: 'folded, one activity could not say whose it is');
    await tester.tap(find.bySemanticsLabel('2 subagents running'));
    await tester.pumpAndSettle();
    expect(find.text('Lint the repo'), findsOneWidget);
    expect(find.text('↳ terminal'), findsOneWidget);
    expect(find.text('27s'), findsOneWidget);
    await expectLater(find.byType(MaterialApp), matchesGoldenFile('../docs/screens/terminal-zen-subagents.png'));
  });

  testWidgets('zen, background processes: counted beside the subagents, listed after them', (tester) async {
    final state = _state(extra: const [_turns, _hermesIdleWithSubagents, _subagentsAndProcesses]);
    tester.view.physicalSize = const Size(412, 915);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(_frame(_switchable(state, (_) {})));
    await tester.pumpAndSettle();
    expect(find.text('1 subagent · 2 processes'), findsOneWidget);
    expect(find.text('npm run dev -- --port 5173'), findsNothing);
    await tester.tap(find.bySemanticsLabel('1 subagent and 2 processes running'));
    await tester.pumpAndSettle();
    final lint = tester.getTopLeft(find.text('Lint the repo'));
    final dev = tester.getTopLeft(find.text('npm run dev -- --port 5173'));
    expect(lint.dy, lessThan(dev.dy), reason: 'subagents first, then processes');
    expect(find.text('↳ ready in 412 ms'), findsOneWidget);
    expect(find.text('5m 12s'), findsOneWidget);
    expect(find.text('sleep 240'), findsOneWidget);
    await expectLater(find.byType(MaterialApp), matchesGoldenFile('../docs/screens/terminal-zen-processes.png'));
  });

  testWidgets('home and the sheet count an agent\'s subagents', (tester) async {
    final state = _state(extra: const [_hermesIdleWithSubagents]);
    await _screenshot(
      tester,
      AgentSheetScaffold(
        background: homeBehind(state),
        sheet: AgentSheet(
          state: state,
          pane: state.paneById('w1:p1')!,
          onAnswer: (_) {},
          onOpenTerminal: () {},
        ),
      ),
      '../docs/screens/sheet-subagents.png',
    );
    expect(find.bySemanticsLabel('hermes 01, working, 2 subagents'), findsOneWidget);
    expect(find.text('WORKING · 2 SUBAGENTS RUNNING'), findsOneWidget);
  });

  testWidgets('workspace drawer', (tester) async {
    final state = _state(extra: const [_askedApprove]);
    await _screenshot(
      tester,
      AgentSheetScaffold(
        background: homeBehind(state),
        sheet: WorkspaceDrawer(
          state: state,
          workspace: state.workspaceById('w1')!,
          onOpenTerminal: (_) {},
        ),
      ),
      '../docs/screens/workspace-drawer.png',
    );
  });

  testWidgets('home with more than three tiles in a row', (tester) async {
    final state = _state();
    final extra = [
      for (final id in ['w1:p4', 'w1:p5', 'w1:p6'])
        Pane(
          id: id,
          tab: 2,
          kind: const AgentKind(
            harness: CodexHarness(),
            status: AgentStatus.idle,
            completionSeq: 0,
            stateChangeSeq: 0,
          ),
          title: '',
          size: null,
          seen: true,
        ),
    ];
    final crowded = state.copyWith(workspaces: [
      for (final w in state.workspaces)
        w.id == 'w1'
            ? Workspace(
                id: w.id,
                label: w.label,
                repo: w.repo,
                linkedWorktree: w.linkedWorktree,
                path: w.path,
                panes: [...w.panes, ...extra],
              )
            : w,
    ]);
    await _screenshot(tester, homeBehind(crowded), '../docs/screens/home-many.png');
  });

  testWidgets('terminal zen', (tester) async {
    var state = _state();
    state = reduce(state, ServerEvent(ServerMsg.fromJson(jsonObject(_turns))));
    await _screenshot(
      tester,
      TerminalScreen(
        state: state,
        paneId: 'w1:p1',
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
        onSwitch: (_) {},
      ),
      '../docs/screens/terminal-zen.png',
    );
  });

  testWidgets('terminal offline: the draft stays, the line above it says so', (tester) async {
    var state = _state();
    state = reduce(state, ServerEvent(ServerMsg.fromJson(jsonObject(_turns))));
    state = reduce(state, const ConnectionEvent(Connection.offline, nextTry: Duration(seconds: 8)));
    tester.view.physicalSize = const Size(412, 915);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(_frame(TerminalScreen(
      state: state,
      paneId: 'w1:p1',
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
      onSwitch: (_) {},
    )));
    await tester.enterText(find.byType(TextField), 'check the onboarding screens too');
    await tester.pumpAndSettle();
    await expectLater(find.byType(MaterialApp), matchesGoldenFile('../docs/screens/terminal-offline.png'));
  });

  testWidgets('zen says it is syncing until the turns arrive', (tester) async {
    tester.view.physicalSize = const Size(412, 915);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(_frame(_switchable(_state(), (_) {})));
    expect(find.text('// syncing …'), findsOneWidget);
    expect(find.text('// devbox [ pi ]'), findsNothing);
    expect(find.text('// fetching the conversation …'), findsNothing);
    expect(find.text('// no turns in this snapshot'), findsNothing);

    final synced = reduce(_state(), ServerEvent(ServerMsg.fromJson(jsonObject(_turns))));
    await tester.pumpWidget(_frame(_switchable(synced, (_) {})));
    expect(find.text('// syncing …'), findsNothing);
    expect(find.text('// devbox [ pi ]'), findsOneWidget);
  });

  testWidgets('zen while working: the bar, and stop until you type', (tester) async {
    tester.view.physicalSize = const Size(412, 915);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    var stops = 0;
    final state = _state(extra: const [_turns, _hermesWorking, _workingBar]);
    await tester.pumpWidget(_frame(TerminalScreen(
      state: state,
      paneId: 'w1:p1',
      native: FakeAtNative(),
      initialView: TerminalView.zen,
      openRaw: (_) async => throw StateError('the zen view never opens a session'),
      onSend: (_) => true,
      onResend: (_) {},
      onDelete: (_) {},
      onAnswer: (_) {},
      onStop: () => stops++,
      onBack: () {},
      onRetry: () {},
      onSwitch: (_) {},
    )));
    await tester.pumpAndSettle();
    await expectLater(find.byType(MaterialApp), matchesGoldenFile('../docs/screens/terminal-zen-working.png'));
    expect(find.text('contemplating…'), findsOneWidget);
    expect(find.text('10m 1s'), findsOneWidget);
    expect(find.text('opus 5.5 · 22% context'), findsOneWidget);
    expect(find.text('↵'), findsNothing);

    await tester.tap(find.bySemanticsLabel('Stop hermes 01'));
    expect(stops, 1);

    await tester.enterText(find.byType(TextField), 'also export a 15 s cut');
    await tester.pump();
    expect(find.text('↵'), findsOneWidget);
    expect(find.bySemanticsLabel('Stop hermes 01'), findsNothing);

    await tester.enterText(find.byType(TextField), '');
    await tester.pump();
    expect(find.bySemanticsLabel('Stop hermes 01'), findsOneWidget);
  });

  testWidgets('Enter sweeps in from the box side and draws back, reversing mid-way (decision AO)', (tester) async {
    tester.view.physicalSize = const Size(412, 915);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    var stops = 0;
    final sent = <String>[];
    final state = _state(extra: const [_turns, _hermesWorking, _workingBar]);
    Widget screen({bool still = false}) => _frame(Builder(
          builder: (context) => MediaQuery(
            data: MediaQuery.of(context).copyWith(disableAnimations: still),
            child: TerminalScreen(
              state: state,
              paneId: 'w1:p1',
              native: FakeAtNative(),
              initialView: TerminalView.zen,
              openRaw: (_) async => throw StateError('the zen view never opens a session'),
              onSend: (text) {
                sent.add(text);
                return true;
              },
              onResend: (_) {},
              onDelete: (_) {},
              onAnswer: (_) {},
              onStop: () => stops++,
              onBack: () {},
              onRetry: () {},
              onSwitch: (_) {},
            ),
          ),
        ));
    // How much of the slot the ↵ fill covers, 0 (stop) to 1.
    double fill() {
      final clip = find.byType(SweepClip);
      return clip.evaluate().isEmpty ? 0 : tester.widget<SweepClip>(clip).part;
    }

    await tester.pumpWidget(screen());
    await tester.pumpAndSettle();
    expect(fill(), 0);

    await tester.enterText(find.byType(TextField), 'a');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 40));
    final mid = fill();
    expect(mid, inExclusiveRange(0, 1), reason: 'the fill is on its way in');

    await tester.enterText(find.byType(TextField), '');
    await tester.pump();
    expect(fill(), closeTo(mid, 0.05), reason: 'deleting at once turns it back from where it is');
    await tester.pump(const Duration(milliseconds: 20));
    expect(fill(), inExclusiveRange(0, mid));
    await tester.tapAt(tester.getCenter(find.bySemanticsLabel('Stop hermes 01')));
    expect(stops, 1, reason: 'while it draws back, the slot is already stop');

    await tester.pump(const Duration(milliseconds: 200));
    expect(fill(), 0);
    expect(find.text('↵'), findsNothing);

    await tester.enterText(find.byType(TextField), 'go');
    await tester.pump();
    await tester.tapAt(tester.getCenter(find.text('↵')));
    expect(sent, ['go'], reason: '↵ takes a tap from the first frame of its sweep');
    await tester.pumpAndSettle();

    await tester.pumpWidget(screen(still: true));
    await tester.enterText(find.byType(TextField), 'a');
    await tester.pump();
    expect(fill(), 1, reason: 'reduced motion swaps in one frame');
  });

  testWidgets('Enter in zen\'s box adds a line and sends nothing; only ↵ sends', (tester) async {
    tester.view.physicalSize = const Size(412, 915);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final sent = <String>[];
    await tester.pumpWidget(_frame(TerminalScreen(
      state: _state(extra: const [_turns, _hermesIdle]),
      paneId: 'w1:p1',
      native: FakeAtNative(),
      initialView: TerminalView.zen,
      openRaw: (_) async => throw StateError('the zen view never opens a session'),
      onSend: (text) {
        sent.add(text);
        return true;
      },
      onResend: (_) {},
      onDelete: (_) {},
      onAnswer: (_) {},
      onStop: () {},
      onBack: () {},
      onRetry: () {},
      onSwitch: (_) {},
    )));
    final box = tester.widget<EditableText>(find.byType(EditableText));
    expect(box.keyboardType, TextInputType.multiline);
    expect(box.textInputAction, TextInputAction.newline);

    await tester.tap(find.byType(TextField));
    await tester.enterText(find.byType(TextField), 'one');
    await tester.pump();
    await tester.testTextInput.receiveAction(TextInputAction.newline);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    expect(sent, isEmpty);
    expect(tester.widget<TextField>(find.byType(TextField)).controller?.text, startsWith('one'));

    await tester.tap(find.text('↵'));
    await tester.pump();
    expect(sent, ['one']);
  });

  testWidgets('with nothing running ↵ sweeps between the outline and the fill (decision AO)', (tester) async {
    tester.view.physicalSize = const Size(412, 915);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    Widget screen({bool still = false}) => _frame(Builder(
          builder: (context) => MediaQuery(
            data: MediaQuery.of(context).copyWith(disableAnimations: still),
            child: _switchable(_state(extra: const [_turns, _hermesIdle]), (_) {}),
          ),
        ));
    double fill() => tester.widget<SweepClip>(find.byType(SweepClip)).part;

    await tester.pumpWidget(screen());
    await tester.pumpAndSettle();
    expect(fill(), 0);
    await tester.enterText(find.byType(TextField), 'a');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 40));
    expect(fill(), inExclusiveRange(0, 1));
    await tester.pumpAndSettle();
    expect(fill(), 1);

    await tester.pumpWidget(screen(still: true));
    await tester.enterText(find.byType(TextField), '');
    await tester.pump();
    expect(fill(), 0, reason: 'reduced motion draws back at once');
    await tester.enterText(find.byType(TextField), 'a');
    await tester.pump();
    expect(fill(), 1);
  });

  testWidgets('zen with nothing running has no bar and no stop', (tester) async {
    tester.view.physicalSize = const Size(412, 915);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final state = _state(extra: const [_turns, _hermesIdle, _workingBar]);
    await tester.pumpWidget(_frame(_switchable(state, (_) {})));
    expect(find.text('contemplating…'), findsNothing);
    expect(find.bySemanticsLabel('Stop hermes 01'), findsNothing);
    expect(find.text('↵'), findsOneWidget);
  });

  testWidgets('terminal zen, compacted and queued', (tester) async {
    final state = _state().copyWith(synced: {'w1:p1'}, turns: {
      'w1:p1': const [
        YouTurn(text: 'build it', at: 1762880000, answered: true),
        AgentTurn(text: 'Built. The tests pass.', complete: true),
        CompactedTurn(at: 1762883600),
        NoteTurn(text: 'Background Process Finished: cargo test --workspace'),
        YouTurn(text: 'now ship the release', at: 1762883700, answered: true),
        ToolTurn(verb: 'ran', title: 'cargo build --release'),
        AgentTurn(text: 'Building the release binary.', complete: false),
        YouTurn(text: 'then send me the APK', at: null, answered: false, queued: true),
      ],
    });
    await _screenshot(
      tester,
      TerminalScreen(
        state: state,
        paneId: 'w1:p1',
        native: FakeAtNative(),
        initialView: TerminalView.zen,
        openRaw: (_) async =>
            throw StateError('the zen view never opens a session'),
        onSend: (_) => true,
        onResend: (_) {},
        onDelete: (_) {},
        onAnswer: (_) {},
        onStop: () {},
        onBack: () {},
        onRetry: () {},
        onSwitch: (_) {},
      ),
      '../docs/screens/terminal-zen-queue.png',
    );
  });

  testWidgets('terminal raw', (tester) async {
    final state = _state();
    final native = FakeAtNative();
    final link = native.openLink(LinkOptions(
      addr: '127.0.0.1:7322',
      serverKey: 'k',
      deviceKey: DeviceKey(pkcs8: Uint8List(32), publicKey: 'p'),
      clientId: 'c',
      deviceName: 'Pixel',
    ));
    await _screenshot(
      tester,
      TerminalScreen(
        state: state,
        paneId: 'w1:p2',
        native: native,
        initialView: TerminalView.raw,
        openRaw: (_) async =>
            link.openSession(argv: const ['mirror'], tag: 'pane:w1:p2', cols: 100, rows: 40),
        onSend: (_) => true,
        onResend: (_) {},
        onDelete: (_) {},
        onAnswer: (_) {},
        onStop: () {},
        onBack: () {},
        onRetry: () {},
        onSwitch: (_) {},
      ),
      '../docs/screens/terminal-raw.png',
    );
  });

  testWidgets('connect, scan', (tester) async {
    await _screenshot(
      tester,
      ConnectScreen(
        pair: (_) async => const PairFailed(PairProblemKind.notACode),
        initial: ConnectState.scan,
      ),
      '../docs/screens/connect-scan.png',
    );
  });

  testWidgets('terminal, pane switcher', (tester) async {
    tester.view.physicalSize = const Size(412, 915);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(_frame(_switchable(_state(), (_) {})));
    await _swipeUp(tester, up: 500);
    await tester.pumpAndSettle();
    await expectLater(
      find.byType(MaterialApp),
      matchesGoldenFile('../docs/screens/terminal-switcher.png'),
    );
  });

  testWidgets('tapping the breadcrumb does not open the switcher (decision Z)', (tester) async {
    await tester.pumpWidget(_frame(_switchable(_state(), (_) {})));
    await tester.tap(find.bySemanticsLabel(RegExp('^Switch pane')));
    await tester.pumpAndSettle();
    expect(find.text('Switch pane'), findsNothing);
  });

  testWidgets('a swipe up from the message box opens the switcher and a pick switches', (tester) async {
    _phoneSlop(tester);
    final picked = <String>[];
    await tester.pumpWidget(_frame(_switchable(_state(), (pane) => picked.add(pane.id))));
    await _swipeUp(tester, up: 500);
    await tester.pumpAndSettle();

    expect(find.text('Switch pane'), findsOneWidget);
    expect(find.text('worktree · 02'), findsOneWidget);
    expect(find.bySemanticsLabel(RegExp(r'^hermes 01, datfit, main checkout, tab 1, .*, current$')), findsOneWidget);

    await tester.tap(find.bySemanticsLabel(RegExp('^codex 01, screens worktree of datfit')));
    await tester.pumpAndSettle();
    expect(picked, ['w2:p1']);
    expect(find.text('Switch pane'), findsNothing);
  });

  testWidgets('the switcher follows the finger, then drops back from a slow short pull', (tester) async {
    _phoneSlop(tester);
    await tester.pumpWidget(_frame(_switchable(_state(), (_) {})));
    final finger = await _swipeUp(tester, up: 120, over: const Duration(seconds: 1), lift: false);
    final sheet = tester.getRect(find.byType(PaneSwitcher));
    final screen = tester.getRect(find.byType(TerminalScreen));
    // 1:1 with the finger from the move that claimed the gesture (the first 12 px step).
    expect(screen.bottom - sheet.top, closeTo(120 - 120 / 10, 1));

    await finger.up();
    await tester.pumpAndSettle();
    expect(find.text('Switch pane'), findsNothing);
  });

  testWidgets('two fingers win over the scroll at a phone\'s touch slop in raw', (tester) async {
    // Android reports an 8 dp slop and moves arrive a few px at a time; the
    // scroll counts both fingers, so it used to claim them first.
    _phoneSlop(tester);
    await tester.pumpWidget(_frame(_twoViews(_state(), [], initial: TerminalView.raw)));
    await tester.pumpAndSettle();
    final a = await tester.createGesture(pointer: 21);
    final b = await tester.createGesture(pointer: 22);
    var t = Duration.zero;
    await a.down(const Offset(150, 500), timeStamp: t);
    await b.down(const Offset(250, 500), timeStamp: t);
    for (var i = 0; i < 60; i++) {
      t += const Duration(milliseconds: 4);
      await a.moveBy(const Offset(0, -3), timeStamp: t);
      await b.moveBy(const Offset(0, -3), timeStamp: t);
      await tester.pump(const Duration(milliseconds: 4));
    }
    await a.up(timeStamp: t);
    await b.up(timeStamp: t);
    await tester.pumpAndSettle();
    expect(find.text('Switch pane'), findsOneWidget);
  });

  testWidgets('a short flick up from the message box opens the switcher', (tester) async {
    _phoneSlop(tester);
    await tester.pumpWidget(_frame(_switchable(_state(), (_) {})));
    await _swipeUp(tester, up: 80, over: const Duration(milliseconds: 60));
    await tester.pumpAndSettle();
    expect(find.text('Switch pane'), findsOneWidget);
  });

  testWidgets('two fingers swiped up leave zen alone while the message box shows (decision AR)', (tester) async {
    _phoneSlop(tester);
    await tester.pumpWidget(_frame(_switchable(_state(), (_) {})));
    await _twoFingers(tester, up: 500);
    await tester.pumpAndSettle();
    expect(find.text('Switch pane'), findsNothing);
  });

  testWidgets('a swipe down or sideways on the message box leaves the switcher shut', (tester) async {
    _phoneSlop(tester);
    await tester.pumpWidget(_frame(_switchable(_state(), (_) {})));
    await _swipeUp(tester, up: -200);
    await tester.pumpAndSettle();
    expect(find.text('Switch pane'), findsNothing);

    await tester.timedDragFrom(
      tester.getCenter(find.byType(TextField)),
      const Offset(-150, -40),
      const Duration(milliseconds: 250),
    );
    await tester.pumpAndSettle();
    expect(find.text('Switch pane'), findsNothing);
  });

  testWidgets('two fingers moved sideways switch zen to raw and back (decision BB)', (tester) async {
    _phoneSlop(tester);
    final opened = <String>[];
    await tester.pumpWidget(_frame(_twoViews(_state(extra: [_turns]), opened)));
    final before = tester.getRect(find.text('cargo build')).left;

    final fingers = await _slide(tester, by: -120, lift: false);
    // 1:1 with the fingers from the move that claimed them, faded with it.
    expect(tester.getRect(find.text('cargo build')).left - before, closeTo(-112, 1));
    expect(_viewOpacity(tester), closeTo(1 - 112 / 412, 0.02));
    expect(find.text('Switch pane'), findsNothing);
    await fingers.a.moveBy(const Offset(-80, 0), timeStamp: fingers.at);
    await fingers.b.moveBy(const Offset(-80, 0), timeStamp: fingers.at);
    await fingers.lift();
    await tester.pumpAndSettle();
    expect(opened, ['w1:p1']);
    expect(find.text('// opening the pane'), findsOneWidget);
    expect(find.text('cargo build'), findsNothing);
    expect(_viewOpacity(tester), 1);

    await _slide(tester, by: 200);
    await tester.pumpAndSettle();
    expect(find.text('cargo build'), findsOneWidget);
    expect(find.text('// opening the pane'), findsNothing);
  });

  testWidgets('one haptic tick where letting go starts to switch, again only after backing off', (tester) async {
    _phoneSlop(tester);
    final haptics = <Object?>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'HapticFeedback.vibrate') haptics.add(call.arguments);
      return null;
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));
    await tester.pumpWidget(_frame(_twoViews(_state(extra: [_turns]), [])));

    // 40% of 412 px is about 165: 152 moved after the claim is short of it.
    final fingers = await _slide(tester, by: -160, lift: false);
    expect(haptics, isEmpty);
    Future<void> move(double dx) async {
      await fingers.a.moveBy(Offset(dx, 0));
      await fingers.b.moveBy(Offset(dx, 0));
      await tester.pump();
    }

    await move(-20);
    expect(haptics, ['HapticFeedbackType.selectionClick']);
    await move(-5);
    expect(haptics, hasLength(1));
    await move(30);
    await move(-25);
    expect(haptics, hasLength(2));
    await fingers.lift();
    await tester.pumpAndSettle();
  });

  testWidgets('the switch crossfades: the old view fades where the fingers left it', (tester) async {
    _phoneSlop(tester);
    await tester.pumpWidget(_frame(_twoViews(_state(extra: [_turns]), [])));
    await _slide(tester, by: -200);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 16));

    expect(find.byType(RawImage), findsOneWidget);
    final moved = find.byWidgetPredicate((w) => w is Transform && w.child is RawImage);
    expect(tester.widget<Transform>(moved).transform.getTranslation().x, closeTo(-192, 1));
    double oldOpacity() => tester.widget<Opacity>(find.byKey(TerminalScreen.ghostFadeKey)).opacity;
    final first = (oldOpacity(), _viewOpacity(tester));
    expect(first.$1, closeTo(1 - 192 / 412, 0.1));
    expect(first.$2, lessThan(0.3));

    await tester.pump(const Duration(milliseconds: 90));
    expect(oldOpacity(), lessThan(first.$1));
    expect(_viewOpacity(tester), greaterThan(first.$2));
    expect(find.text('// opening the pane'), findsOneWidget);

    await tester.pumpAndSettle();
    expect(find.byType(RawImage), findsNothing);
    expect(_viewOpacity(tester), 1);
  });

  testWidgets('two fingers caught while the views crossfade jump nowhere', (tester) async {
    _phoneSlop(tester);
    await tester.pumpWidget(_frame(_twoViews(_state(extra: [_turns]), [])));
    await _slide(tester, by: -200);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 16));
    await tester.pump(const Duration(milliseconds: 30));
    final before = _viewOpacity(tester);
    expect(before, inExclusiveRange(0.2, 0.8));

    // fingers land and move sideways past the slop, then hold still
    final a = await tester.createGesture(pointer: 41);
    final b = await tester.createGesture(pointer: 42);
    await a.down(const Offset(150, 500));
    await b.down(const Offset(250, 500));
    for (var i = 0; i < 3; i++) {
      await a.moveBy(const Offset(3, 0));
      await b.moveBy(const Offset(3, 0));
    }
    final held = <double>[];
    for (var i = 0; i < 5; i++) {
      await tester.pump(const Duration(milliseconds: 16));
      held.add(_viewOpacity(tester));
    }
    await a.up();
    await b.up();
    await tester.pumpAndSettle();

    // no jump to full when caught, and the fade-in carries on under the fingers
    expect(held.first - before, lessThan(0.3), reason: '$before then $held');
    for (var i = 1; i < held.length; i++) {
      expect(held[i], greaterThan(held[i - 1]), reason: '$held');
    }
    expect(find.text('// opening the pane'), findsOneWidget);
  });

  testWidgets('fingers the system takes past the switch point switch nothing', (tester) async {
    _phoneSlop(tester);
    final opened = <String>[];
    await tester.pumpWidget(_frame(_twoViews(_state(extra: [_turns]), opened)));
    final fingers = await _slide(tester, by: -220, lift: false);
    await fingers.a.cancel();
    await fingers.b.cancel();
    await tester.pumpAndSettle();
    expect(opened, isEmpty);
    expect(find.text('cargo build'), findsOneWidget);
    expect(_viewOpacity(tester), 1);
  });

  testWidgets('a slow short slide springs back and switches nothing', (tester) async {
    _phoneSlop(tester);
    final opened = <String>[];
    await tester.pumpWidget(_frame(_twoViews(_state(extra: [_turns]), opened)));
    await _slide(tester, by: -80, over: const Duration(seconds: 1));
    await tester.pumpAndSettle();
    expect(opened, isEmpty);
    expect(find.text('cargo build'), findsOneWidget);
    expect(_viewOpacity(tester), 1);
  });

  testWidgets('a slow slide past 40% of the width switches', (tester) async {
    _phoneSlop(tester);
    final opened = <String>[];
    await tester.pumpWidget(_frame(_twoViews(_state(extra: [_turns]), opened)));
    await _slide(tester, by: -200, over: const Duration(seconds: 2));
    await tester.pumpAndSettle();
    expect(opened, ['w1:p1']);
  });

  testWidgets('a quick short flick switches', (tester) async {
    _phoneSlop(tester);
    final opened = <String>[];
    await tester.pumpWidget(_frame(_twoViews(_state(extra: [_turns]), opened)));
    await _slide(tester, by: 60, over: const Duration(milliseconds: 40));
    await tester.pumpAndSettle();
    expect(opened, ['w1:p1']);
  });

  testWidgets('a pinch in zen does nothing: there is nothing to zoom', (tester) async {
    _phoneSlop(tester);
    final opened = <String>[];
    await tester.pumpWidget(_frame(_twoViews(_state(extra: [_turns]), opened)));
    await _pinch(tester, to: 120);
    await tester.pumpAndSettle();
    await _pinch(tester, to: 320);
    await tester.pumpAndSettle();
    expect(opened, isEmpty);
    expect(find.text('cargo build'), findsOneWidget);
    expect(find.text('Switch pane'), findsNothing);
  });

  testWidgets('a pinch in raw zooms the terminal and switches nothing', (tester) async {
    _phoneSlop(tester);
    final zoom = _PinchLog();
    await tester.pumpWidget(_frame(_switchable(
      _state(extra: [_turns]),
      (_) {},
      initialView: TerminalView.raw,
      openRaw: (pane) async => FakeRawSession(cols: 80, rows: 24, text: const ['\$ '], tag: pane.id),
      zoomFor: (_) => zoom,
    )));
    await tester.pumpAndSettle();

    await _pinch(tester, to: 320);
    await tester.pumpAndSettle();
    await _pinch(tester, to: 120);
    await tester.pumpAndSettle();

    expect(zoom.calls.first, 'start');
    expect(zoom.calls, containsAllInOrder(['update out', 'end', 'start', 'update in', 'end']));
    expect(find.text('cargo build'), findsNothing);
    expect(find.text('Switch pane'), findsNothing);
  });

  testWidgets('two fingers sideways on a shell do nothing: it has one view', (tester) async {
    _phoneSlop(tester);
    final opened = <String>[];
    await tester.pumpWidget(_frame(_twoViews(_state(), opened, paneId: 'w1:p3', initial: TerminalView.raw)));
    await tester.pumpAndSettle();
    expect(opened, ['w1:p3']);
    await _slide(tester, by: -200);
    await tester.pumpAndSettle();
    expect(opened, ['w1:p3']);
    expect(find.text('// opening the pane'), findsOneWidget);
    expect(_viewOpacity(tester), 1);
  });

  testWidgets('reduced motion: the view still follows, the switch is instant', (tester) async {
    _phoneSlop(tester);
    final opened = <String>[];
    await tester.pumpWidget(MediaQuery(
      data: const MediaQueryData(disableAnimations: true),
      child: _frame(_twoViews(_state(extra: [_turns]), opened)),
    ));
    await _slide(tester, by: -200);
    await tester.pump();
    expect(opened, ['w1:p1']);
    expect(_viewOpacity(tester), 1);
  });

  testWidgets('keyboards switch the view from a control that draws nothing', (tester) async {
    final opened = <String>[];
    await tester.pumpWidget(_frame(_twoViews(_state(extra: [_turns]), opened)));
    expect(tester.getSize(find.byKey(TerminalScreen.viewSwitchKey)), Size.zero);
    final focus = tester
        .widget<Focus>(find.descendant(of: find.byKey(TerminalScreen.viewSwitchKey), matching: find.byType(Focus)).first)
        .focusNode;
    focus?.requestFocus();
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(opened, ['w1:p1']);
  });

  testWidgets('the zen fallback\'s Show raw crossfades like the sideways swipe', (tester) async {
    final opened = <String>[];
    const noTurns = r'{"type":"turns","pane":"w1:p1","from":0,"turns":[]}';
    await tester.pumpWidget(_frame(_twoViews(_state(extra: [noTurns]), opened)));
    await tester.tap(find.text('Show raw'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 16));
    expect(find.byKey(TerminalScreen.ghostFadeKey), findsOneWidget);
    await tester.pumpAndSettle();
    expect(opened, ['w1:p1']);
    expect(find.byKey(TerminalScreen.ghostFadeKey), findsNothing);
  });

  testWidgets('screen readers switch the view from the breadcrumb', (tester) async {
    final semantics = tester.ensureSemantics();
    final opened = <String>[];
    await tester.pumpWidget(_frame(_twoViews(_state(extra: [_turns]), opened)));
    tester.semantics.customAction(
      find.semantics.byLabel(RegExp('^Switch pane')),
      const CustomSemanticsAction(label: 'Show the raw terminal'),
    );
    await tester.pumpAndSettle();
    expect(opened, ['w1:p1']);
    semantics.dispose();
  });

  testWidgets('one finger on the conversation, or two going down, leave the switcher shut', (tester) async {
    await tester.pumpWidget(_frame(_twoViews(_state(), [], initial: TerminalView.raw)));
    await tester.pumpAndSettle();
    await tester.dragFrom(const Offset(200, 500), const Offset(0, -400));
    await tester.pumpAndSettle();
    expect(find.text('Switch pane'), findsNothing);

    await _twoFingers(tester, up: -400);
    await tester.pumpAndSettle();
    expect(find.text('Switch pane'), findsNothing);
  });

  testWidgets('screen readers open it from the breadcrumb; Back and Close shut it', (tester) async {
    final semantics = tester.ensureSemantics();
    final picked = <String>[];
    await tester.pumpWidget(_frame(_switchable(_state(), (pane) => picked.add(pane.id))));

    tester.semantics.tap(find.semantics.byLabel(RegExp('^Switch pane')));
    await tester.pumpAndSettle();
    expect(find.text('Switch pane'), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('Switch pane'), findsNothing);

    await _swipeUp(tester, up: 500);
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel(RegExp(r', current$')));
    await tester.pumpAndSettle();
    expect(find.text('Switch pane'), findsNothing);

    await _swipeUp(tester, up: 500);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Close'));
    await tester.pumpAndSettle();
    expect(find.text('Switch pane'), findsNothing);
    expect(picked, isEmpty);
    semantics.dispose();
  });

  testWidgets('holding in the switcher opens the same menus as Home', (tester) async {
    final picked = <String>[];
    final workspaces = <String>[];
    final agents = <String>[];
    await tester.pumpWidget(_frame(_switchable(
      _state(),
      (pane) => picked.add(pane.id),
      onWorkspaceMenu: (w) => workspaces.add(w.id),
      onAgentMenu: (p) => agents.add(p.id),
    )));
    await _swipeUp(tester, up: 500);
    await tester.pumpAndSettle();

    Future<void> hold(Finder target) async {
      final gesture = await tester.startGesture(tester.getCenter(target));
      await tester.pump(const Duration(milliseconds: 500));
      await gesture.up();
      await tester.pumpAndSettle();
    }

    await hold(find.text('screens'));
    await hold(find.text('datfit'));
    expect(workspaces, ['w2', 'w1']);

    await hold(find.bySemanticsLabel(RegExp('^codex 01, screens worktree of datfit')));
    expect(agents, ['w2:p1']);
    expect(picked, isEmpty, reason: 'holding an agent never switches');
    expect(find.text('Switch pane'), findsOneWidget);

    await tester.tap(find.bySemanticsLabel(RegExp('^codex 01, screens worktree of datfit')));
    await tester.pumpAndSettle();
    expect(picked, ['w2:p1']);

    await _swipeUp(tester, up: 500);
    await tester.pumpAndSettle();
    await hold(find.bySemanticsLabel(RegExp('^shell, ')));
    expect(agents, ['w2:p1'], reason: 'a shell has no agent menu');
  });

  testWidgets('connect, expired', (tester) async {
    await _screenshot(
      tester,
      ConnectScreen(
        pair: (_) async => const PairFailed(PairProblemKind.notACode),
        initial: ConnectState.expired,
      ),
      '../docs/screens/connect-expired.png',
    );
  });

  testWidgets('settings', (tester) async {
    await _screenshot(
      tester,
      SettingsScreen(
        pairing: _pairing(),
        connection: Connection.live,
        settings: const Settings(),
        buildInfo: 'osewa 0.1.2 · libghostty-vt 1.2.3',
        onBack: () {},
        onPairAgain: () {},
        onForget: () {},
        onLabels: (_) {},
        onTerminalView: (_) {},
        onTheme: (_) {},
        onKeepAwake: (_) {},
        onNotifyKind: (_, _) {},
        onAnswerWhileLocked: (_) {},
        onDictation: (_) {},
        models: ModelShelf(root: () async => Directory.systemTemp, models: voiceModels),
      ),
      '../docs/screens/settings.png',
    );
  });

  group('dark (BZ), switched while open', () {
    testWidgets('home', (tester) async {
      await _darkWhileOpen(
        tester,
        HomeScreen(
          state: _state(extra: const [_askedApprove]),
          settings: const Settings(),
          onOpenAgent: (_) {},
          onOpenWorkspace: (_) {},
          onAgentMenu: (_) {},
          onHomeMenu: () {},
          onSettings: () {},
          onRetry: () {},
          onPairAgain: () {},
        ),
        '../docs/screens/home-dark.png',
      );
    });

    testWidgets('agent sheet, approve', (tester) async {
      final state = _state(extra: const [_askedApprove]);
      await _darkWhileOpen(
        tester,
        AgentSheetScaffold(
          background: HomeScreen(
            state: state,
            settings: const Settings(),
            onOpenAgent: (_) {},
            onOpenWorkspace: (_) {},
            onAgentMenu: (_) {},
            onHomeMenu: () {},
            onSettings: () {},
            onRetry: () {},
            onPairAgain: () {},
          ),
          sheet: AgentSheet(
            state: state,
            pane: state.paneById('w1:p1')!,
            onAnswer: (_) {},
            onOpenTerminal: () {},
          ),
        ),
        '../docs/screens/sheet-approve-dark.png',
      );
    });

    testWidgets('connect, scan', (tester) async {
      await _darkWhileOpen(
        tester,
        ConnectScreen(
          pair: (_) async => const PairFailed(PairProblemKind.notACode),
          initial: ConnectState.scan,
        ),
        '../docs/screens/connect-scan-dark.png',
      );
    });

    testWidgets('settings', (tester) async {
      await _darkWhileOpen(
        tester,
        SettingsScreen(
          pairing: _pairing(),
          connection: Connection.live,
          settings: const Settings(theme: ThemeChoice.dark),
          buildInfo: 'osewa 0.1.2 · libghostty-vt 1.2.3',
          onBack: () {},
          onPairAgain: () {},
          onForget: () {},
          onLabels: (_) {},
          onTerminalView: (_) {},
          onTheme: (_) {},
          onKeepAwake: (_) {},
          onNotifyKind: (_, _) {},
          onAnswerWhileLocked: (_) {},
          onDictation: (_) {},
          models: ModelShelf(root: () async => Directory.systemTemp, models: voiceModels),
        ),
        '../docs/screens/settings-dark.png',
      );
    });
  });
}
