import 'package:agent_terminal/design/tokens.dart';
import 'package:agent_terminal/native/fake_at_native.dart';
import 'package:agent_terminal/pairing/pairing_service.dart';
import 'package:agent_terminal/proto/messages.dart';
import 'package:agent_terminal/pairing/saved_pairing.dart';
import 'package:agent_terminal/screens/agent_peek.dart';
import 'package:agent_terminal/screens/agent_peek_of.dart';
import 'package:agent_terminal/screens/box_attach.dart';
import 'package:agent_terminal/screens/canvas/canvas_over.dart';
import 'package:agent_terminal/screens/canvas/canvas_desk.dart';
import 'package:agent_terminal/screens/canvas/steer_sheet.dart';
import 'package:agent_terminal/screens/pane_switcher.dart';
import 'package:agent_terminal/screens/question_block.dart';
import 'package:agent_terminal/state/canvas_model.dart';
import 'package:agent_terminal/screens/canvas/canvas_sheets.dart';
import 'package:agent_terminal/screens/canvas/canvas_surface.dart';
import 'package:agent_terminal/screens/canvas/new_goal_sheet.dart';
import 'package:agent_terminal/screens/workspace_view.dart';
import 'package:agent_terminal/state/canvas_aside.dart';
import 'package:agent_terminal/state/canvas_camera.dart';
import 'package:agent_terminal/state/goal_terms.dart';
import 'package:agent_terminal/state/media.dart';
import 'package:agent_terminal/screens/connect.dart';
import 'package:agent_terminal/screens/goal_menu.dart';
import 'package:agent_terminal/screens/goal_view.dart';
import 'package:agent_terminal/screens/home.dart';
import 'package:agent_terminal/screens/home_menu.dart';
import 'package:agent_terminal/screens/sessions_sheet.dart';
import 'package:agent_terminal/screens/settings.dart';
import 'package:agent_terminal/screens/terminal.dart';
import 'package:agent_terminal/screens/workspace_menu.dart';
import 'package:agent_terminal/state/app_state.dart';
import 'package:agent_terminal/state/settings.dart';
import 'package:agent_terminal/state/workspace_goals.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'support/frame.dart';
import 'support/worst_case.dart';

Widget _home(AppState state) => HomeScreen(
      state: state,
      onOpenWorkspace: (_) {},
      onWorkspaceMenu: (_) {},
      onOpenQuestion: (_, _) {},
      onOpenAgent: (_) {},
      onHomeMenu: () {},
      onSettings: () {},
      onRetry: () {},
      onPairAgain: () {},
    );

Widget _sheet(Widget child) => Align(alignment: Alignment.bottomCenter, child: child);

SavedPairing _pairing() => SavedPairing(
      host: 'bartholomews-workstation.northwind-industries-holdings',
      addr: '[fd7a:115c:a1e0:ab12:4843:cd96:626b:430b]:7322',
      serverKey: 'k4qDUOVAGX3xoOykwJQ2+Jc+kOuvNuCK+obw4QIrpMA=',
      session: 'at-customer-onboarding-rehearsal',
      gatewayPort: 7461,
      deviceKeyPkcs8: Uint8List.fromList(List<int>.filled(32, 7)),
      devicePublicKey: 'ZmFrZQ==',
      clientId: 'client',
      deviceName: 'Aleksandra Wiśniewska-Kowalczyk’s Pixel 9 Pro XL · 4f2a9c1e',
      pairedAt: DateTime(2023, 1, 1),
    );

Widget _settings() => SettingsScreen(
      pairing: _pairing(),
      connection: Connection.live,
      settings: const Settings(),
      buildInfo: 'redil 1.284.1284+2000 · osewa 0.1.2 · libghostty-vt 9f8e7d6c5b4a4c3d8e2f',
      onBack: () {},
      onPairAgain: () {},
      onForget: () {},
      onLabels: (_) {},
      onTerminalView: (_) {},
      onTheme: (_) {},
      onKeepAwake: (_) {},
      onNotifyKind: (_, _) {},
      onAnswerWhileLocked: (_) {},
    );

Widget _goal(AppState state, {String goal = '1284'}) => GoalScreen(
      state: state,
      workspaceId: 'w1',
      goalId: goal,
      onBack: () {},
      onOpenAgent: (_) {},
      onOpenTerminal: (_) {},
      onWatch: (_) {},
      onUnwatch: (_) {},
      onPost: (_, _, {required thread, mentions = const [], media = const [], resume = false, agrees, hardline}) => true,
      onResume: (_, _) => true,
      onRetryPost: (_) {},
      onDeletePost: (_) {},
      onRetry: () {},
      readAt: (_, _) => null,
      onRead: (_, _, _) {},
      onReadOlder: (_) {},
    );

Widget _terminal(AppState state, {String pane = 'w1:p1'}) => TerminalScreen(
      state: state,
      paneId: pane,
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
      onSwitcherActive: (_) {},
      onWorkspaceMenu: (_) {},
      onAgentPeek: (_) async => false,
    );

Widget _peek(AppState state, String paneId) {
  final workspace = state.workspaceOf(paneId)!;
  return _sheet(AgentPeek(
    agent: peekAgent(state, workspace, workspaceModel(state, workspace.id), state.paneById(paneId)!),
    onOpenGoal: () {},
    onOpenTerminal: () {},
    onTerminate: () {},
    onResume: () {},
    onAnswer: (_) {},
    refused: 'the pane is not an agent: $longPath',
  ));
}

Map<String, Object?> _turns() => {'type': 'turns', 'pane': 'w1:p1', 'from': 0, 'turns': worstTurns()};

AppState _zen(Map<String, Object?>? asked) => worstState(
      extra: [_turns(), worstWorking(), worstSubagents(), worstCommands(), ?asked],
    );

/// Where `--dart-define=WORST_SHOTS=<folder>` has every case drawn to a PNG to
/// read by eye; `--dart-define=WORST_DARK=true` draws them in the dark palette.
const _shots = String.fromEnvironment('WORST_SHOTS');
const _dark = bool.fromEnvironment('WORST_DARK');

Future<void> _shoot(WidgetTester tester, String name) async {
  if (_shots.isEmpty) return;
  await expectLater(find.byType(MaterialApp), matchesGoldenFile(Uri.file('$_shots/$name.png')));
}

/// [screen] drawn on every worst-case phone; [after] drives it further.
void _holds(String name, Widget Function() screen, {Future<void> Function(WidgetTester)? after, double keyboard = 0}) {
  for (final (:size, :scale) in worstSizes) {
    testWidgets('$name holds at ${size.width.toInt()}dp, text x$scale', (tester) async {
      final found = await breaksAt(tester, size, scale, () async {
        await tester.pumpWidget(frame(screen()));
        await tester.pump(const Duration(seconds: 1));
        await tester.pump(const Duration(seconds: 1));
        if (after != null) await after(tester);
        await _shoot(tester, '${name.replaceAll(RegExp(r'\W+'), '-')}-${size.width.toInt()}-x${scale.toInt()}');
        await tester.pumpWidget(const SizedBox());
        await tester.pump(const Duration(seconds: 10));
      }, keyboard: keyboard);
      expect(found, isEmpty, reason: found.join('\n'));
    });
  }
}

Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 8; i++) {
    await tester.pump(const Duration(milliseconds: 250));
  }
}

final class _Asks implements CanvasAsks {
  @override
  String? addNote(String text, {List<Attachment> media = const [], BroughtIn? brought, String? fileInto}) => null;

  @override
  void noteAct(List<String> notes, NoteAct act, {List<CanvasNote> kept = const []}) {}

  @override
  void forgetNote(String note) {}

  @override
  String? editNote(String note, String text, {List<Media> keep = const [], List<Attachment> media = const []}) => null;

  @override
  void retryNote(String note, {String? text, List<Attachment> more = const [], Set<int> without = const {}}) {}

  @override
  String? think(ThinkKind kind, List<String> notes) => null;

  @override
  String? retryThought(String thought, ThinkKind kind, List<String> notes) => null;

  @override
  void replyThought(String thought, String text) {}

  @override
  void goalAct(String goal, GoalAct act) {}

  @override
  void dismissRefusal(int request) {}
}

AppState _canvasState({Connection connection = Connection.live}) =>
    worstState(extra: [worstCanvas()], connection: connection);

Widget _workspace(AppState state, {CanvasMemory? memory}) => WorkspaceScreen(
      memory: memory,
      state: state,
      workspaceId: 'w1',
      asks: (_) => _Asks(),
      onBack: () {},
      onOpenGoal: (_) {},
      onDecide: (_) => true,
      onCorrect: (_, _, _) => true,
      onSettings: () {},
      onOpenAgent: (_) {},
      onOpenTerminal: (_) {},
      openLink: (_) async {},
      onWatch: (_) {},
      onUnwatch: (_) {},
      onPost: (_, _, {mentions = const [], terms, notes = const []}) => true,
      onRetryPost: (_) {},
      onDeletePost: (_) {},
      onRetry: () {},
      onReadOlder: (_) {},
      onRetryOlder: (_) {},
    );

AppState _away(AppState state) => reduce(state, const ConnectionEvent(Connection.offline, nextTry: Duration(seconds: 30)));

Attachment _file(String id, String name) => Attachment(
      id: id * 64,
      ext: 'pdf',
      kind: MediaKind.file,
      size: 25000000,
      read: () async => Uint8List(1),
      file: FileInfo(name: name, bytes: 25000000),
      assetId: 'asset-$id',
    );

Widget _raw(AppState state) => TerminalScreen(
      state: state,
      paneId: 'w1:p1',
      native: FakeAtNative(),
      initialView: TerminalView.raw,
      openRaw: (pane) async => FakeRawSession(cols: 40, rows: 20, text: const [longPath], tag: pane.id),
      onSend: (_) => true,
      onResend: (_) {},
      onDelete: (_) {},
      onAnswer: (_) {},
      onStop: () {},
      onBack: () {},
      onRetry: () {},
      onSwitch: (_) {},
      onWorkspaceMenu: (_) {},
    );

/// The case is only worth its name while the question is up.
Future<void> _asking(WidgetTester tester) async => expect(find.byType(QuestionBlock), findsOneWidget);

/// Brings [goal]'s region under the finger at full size.
Future<void> _zoom(WidgetTester tester, String goal) async {
  final surface = tester.widget<CanvasSurface>(find.byType(CanvasSurface));
  final region = surface.controller.layout.regions[goal]!;
  surface.controller.jump(Camera.placing(region.topLeft, const Offset(8, 8), 1));
  await _settle(tester);
}

/// A button that opens a sheet, as the screen does.
Widget _opener(void Function(BuildContext) open) => Builder(
      builder: (context) => Center(
        child: TextButton(onPressed: () => open(context), child: const Text('open')),
      ),
    );

Future<void> _tapOpen(WidgetTester tester) async {
  await tester.tap(find.text('open'));
  await _settle(tester);
}

void main() {
  // The scanner has no platform side here.
  setUp(() => TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('dev.steenbakker.mobile_scanner/scanner/method'),
        (_) async => null,
      ));
  if (_dark) {
    setUp(() => AtColors.current = AtPalette.dark);
    tearDown(() => AtColors.current = AtPalette.light);
  }

  _holds('home', () => _home(worstState()), after: (tester) async {
    await tester.drag(find.byType(HomeScreen), const Offset(0, -600));
    await _settle(tester);
  });
  _holds('home offline', () => _home(worstState(connection: Connection.offline)));
  _holds('home menu', () => _sheet(HomeMenu(state: worstState(), folders: const [longPath, '~/src', cjk], onCreate: (_, _) {})));
  _holds(
    'new workspace form',
    () => _sheet(HomeMenu(state: worstState(), folders: const [longPath, '~/src', cjk], onCreate: (_, _) {}, startAt: 2)),
  );
  _holds('sessions', () => _sheet(SessionsSheet(state: worstState(extra: [worstSessions()]), onSwitch: (_) => true)));
  for (final level in [1, 2, 3, 4, 5]) {
    _holds('workspace menu level $level', () {
      final state = worstState();
      return _sheet(WorkspaceMenu(
        state: state,
        workspace: state.workspaces.first,
        onStart: (_) {},
        onClose: () {},
        startAt: level,
      ));
    });
  }
  for (final level in [1, 2]) {
    _holds('goal menu level $level', () {
      final state = worstState();
      return _sheet(GoalMenu(
        state: state,
        goal: state.channels['northwind']!.entries.whereType<ChannelGoal>().first,
        onClose: () {},
        onTerminal: () {},
        startAt: level,
      ));
    });
  }
  _holds('settings', _settings, after: (tester) async {
    for (var i = 0; i < 6; i++) {
      await tester.drag(find.byType(SettingsScreen), const Offset(0, -500));
      await _settle(tester);
    }
  });
  for (final initial in ConnectState.values) {
    _holds(
      'connect ${initial.name}',
      () => ConnectScreen(
        pair: (_) async => const PairFailed(PairProblemKind.notACode),
        initial: initial,
        lastHost: 'bartholomews-workstation.northwind-industries-holdings',
        lastSession: 'at-customer-onboarding-rehearsal',
        fromSettings: true,
        onBack: () {},
      ),
    );
  }
  _holds('goal', () => _goal(worstState()));
  _holds('goal offline', () => _goal(worstState(connection: Connection.offline)));
  _holds('goal done', () => _goal(worstState(), goal: '1200'));
  _holds('zen working', () => _terminal(_zen(null)));
  for (final (name, asked) in [
    ('approve', worstApprove),
    ('choose', worstChoose),
    ('secret', worstSecret),
    ('unreadable', worstUnreadable),
  ]) {
    _holds('zen $name', () => _terminal(_zen(asked()), pane: 'w1:p2'), after: _asking);
    _holds('zen $name, keyboard up', () => _terminal(_zen(asked()), pane: 'w1:p2'), keyboard: 290, after: _asking);
  }
  _holds('zen approve, more ways', () => _terminal(_zen(worstApprove()), pane: 'w1:p2'), after: (tester) async {
    await tester.ensureVisible(find.text('More ways to allow'));
    await tester.tap(find.text('More ways to allow'));
    await _settle(tester);
  });
  _holds('zen slash list', () => _terminal(_zen(null)), after: (tester) async {
    await tester.enterText(find.byType(TextField).last, '/');
    await _settle(tester);
  });
  _holds('zen slash list, keyboard up', () => _terminal(_zen(null)), keyboard: 290, after: (tester) async {
    await tester.enterText(find.byType(TextField).last, '/');
    await _settle(tester);
  });
  _holds('goal mention, keyboard up', () => _goal(worstState()), keyboard: 290, after: (tester) async {
    await tester.enterText(find.byType(TextField).last, '@');
    await _settle(tester);
  });
  _holds('zen offline, counting down', () {
    return _terminal(_away(_zen(null)));
  });
  _holds('goal offline, counting down', () => _goal(_away(worstState())));
  _holds('raw keys', () => _raw(_zen(null)), after: (tester) async {
    await tester.drag(find.byType(TextField).last, const Offset(0, -120), warnIfMissed: false);
    await _settle(tester);
  });
  _holds('raw keys, keyboard up', () => _raw(_zen(null)), keyboard: 290);
  _holds(
    'switcher',
    () => _sheet(PaneSwitcher(
      state: worstState(),
      currentPaneId: 'w1:p1',
      onPick: (_) {},
      onClose: () {},
      activeOnly: false,
      onActiveOnly: (_) {},
    )),
  );
  _holds('zen with files attached', () => _terminal(_zen(null)), after: (tester) async {
    (tester.state(find.byType(TerminalScreen)) as BoxAttach).attached = [_file('1', longFile), _file('2', germanWord), _file('3', cjk)];
    tester.element(find.byType(TerminalScreen)).markNeedsBuild();
    await tester.enterText(find.byType(TextField).last, 'x');
    await _settle(tester);
  });
  _holds('canvas gathered', () => _workspace(_canvasState()), after: (tester) async {
    await _settle(tester);
    tester.widget<CanvasSurface>(find.byType(CanvasSurface)).desk.gather(['61', '62', '63', for (var i = 64; i < 124; i++) '$i']);
    await _settle(tester);
  });
  _holds('brought in', () => _workspace(_canvasState()), after: (tester) async {
    await _settle(tester);
    await tester.tap(find.byType(BroughtButton));
    await _settle(tester);
  });
  _holds('steer sheet', () {
    final state = _canvasState();
    final goal = canvasModel(state, 'w1', workspaceModel(state, 'w1')).goal('1284')!;
    return _opener((context) => showSteerSheet(context: context, goal: goal, task: goal.tasks.first, onSend: (_) => false));
  }, after: _tapOpen);
  _holds('peek blocked', () => _peek(_zen(null), 'w1:p2'));
  _holds('peek approving', () => _peek(_zen(worstApprove()), 'w1:p2'));
  _holds('peek choosing', () => _peek(_zen(worstChoose()), 'w1:p2'));
  _holds('peek working', () => _peek(worstState(), 'w1:p1'));
  _holds('canvas', () => _workspace(_canvasState()), after: _settle);
  _holds('canvas offline', () => _workspace(_canvasState(connection: Connection.offline)), after: _settle);
  for (final goal in ['1284', '1285', '1286']) {
    _holds('canvas at #$goal', () => _workspace(_canvasState()), after: (tester) async {
      await _settle(tester);
      await _zoom(tester, goal);
    });
  }
  _holds('canvas dock', () => _workspace(_canvasState()), after: (tester) async {
    await _settle(tester);
    await tester.tap(find.bySemanticsLabel(RegExp(r'Go through them, questions first\.$')), warnIfMissed: false);
    await _settle(tester);
  });
  _holds('shelf', () {
    final state = _canvasState();
    final aside = ValueNotifier(canvasAside(state, 'w1', workspaceModel(state, 'w1')));
    return _opener((context) => showShelfSheet(
          context: context,
          aside: aside,
          onOpen: (_) {},
          onReview: (_) {},
          onBringBack: (_) {},
          onPutAway: (_) {},
        ));
  }, after: _tapOpen);
  _holds('pick a goal', () {
    final state = _canvasState();
    final aside = canvasAside(state, 'w1', workspaceModel(state, 'w1'));
    return _opener((context) => showPickSheet(context: context, homes: aside.homes, count: 1284));
  }, after: _tapOpen);
  _holds('sort', () {
    final state = _canvasState();
    final aside = ValueNotifier(canvasAside(state, 'w1', workspaceModel(state, 'w1')));
    return _opener((context) => showSortSheet(
          context: context,
          aside: aside,
          find: (a) => a.sorts.where((t) => t.id == '701').firstOrNull,
          name: (_) => 'antigravity-experimental-nightly 1284',
          notes: 1284,
          onRetry: (_) {},
        ));
  }, after: _tapOpen);
  _holds('new goal sheet', () {
    final facts = ValueNotifier<NewGoalFacts>(
      (workspace: longLabel, hasLead: false, canStart: true, remembered: const TermsChoice(), carried: '1284 files · $longFile'),
    );
    return _opener((context) => showNewGoalSheet(
          context: context,
          facts: facts,
          text: '$longTitle\n$longQuestion',
          picked: null,
          onPicked: (_) {},
          onStart: (_) => true,
        ));
  }, after: _tapOpen);
}
