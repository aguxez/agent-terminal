/// What is already on screen stays where it is (docs/UI_AUDIT.md section 2).
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:agent_terminal/design/tokens.dart';
import 'package:agent_terminal/native/fake_at_native.dart';
import 'package:agent_terminal/proto/json.dart';
import 'package:agent_terminal/proto/messages.dart';
import 'package:agent_terminal/screens/goal_view.dart';
import 'package:agent_terminal/screens/home_row.dart';
import 'package:agent_terminal/screens/media_tiles.dart';
import 'package:agent_terminal/screens/terminal.dart';
import 'package:agent_terminal/state/app_state.dart';
import 'package:agent_terminal/state/media.dart';
import 'package:agent_terminal/state/preview_cache.dart';
import 'package:agent_terminal/state/settings.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'support/screen_helpers.dart';

const _welcome = {'type': 'welcome', 'proto': 1, 'host': 'devbox', 'session': 'pi', 'mirror_argv': ['m', '{pane}']};
const _lead = {'kind': 'agent', 'pane': 'w1:p1', 'profile': 'hermes'};
const _you = {'kind': 'you'};

Map<String, Object?> _fleet() => {
      'type': 'fleet',
      'revision': 1,
      'workspaces': [
        {
          'id': 'w1',
          'label': 'nails',
          'repo': null,
          'linked_worktree': false,
          'panes': [
            {
              'id': 'w1:p1',
              'tab': 1,
              'kind': {'kind': 'agent', 'harness': {'name': 'hermes'}, 'status': 'working', 'completion_seq': 0, 'state_change_seq': 1},
              'title': 't',
              'size': {'cols': 80, 'rows': 24},
              'seen': false,
              'member': {'lead': true},
            },
          ],
          'channel': {
            'id': 'nails',
            'on_hold': 0,
            'in_play': 1,
            'goals': [
              {'id': '23', 'title': 'Reminders', 'state': 'working', 'lead': _lead, 'done': 0, 'tasks': 0, 'questions': <Object>[]},
            ],
          },
        },
      ],
    };

ServerEvent _event(Object line) => ServerEvent(ServerMsg.fromJson(jsonObject(jsonEncode(line))));

AppState _connected() {
  var state = reduce(const AppState(), _event(_welcome));
  state = reduce(state, _event(_fleet()));
  return reduce(state, const ConnectionEvent(Connection.live));
}

String _long(String tag) => [for (var i = 0; i < 40; i++) '$tag line $i'].join('\n\n');

List<Turn> _turns(int count) => [
      for (var i = 0; i < count; i++) ...[
        YouTurn(text: 'ask $i', at: 1, answered: true),
        AgentTurn(text: 'reply $i', complete: true),
      ],
    ];

AppState _zen(List<Turn> turns) => _connected().copyWith(turns: {'w1:p1': turns});

Widget _app(Widget screen) => MaterialApp(
      theme: ThemeData(useMaterial3: false, fontFamily: AtFonts.sans),
      home: Material(color: AtColors.bg, child: screen),
    );

Widget _terminal(AppState state) => _app(TerminalScreen(
      state: state,
      paneId: 'w1:p1',
      native: FakeAtNative(),
      initialView: TerminalView.zen,
      openRaw: (_) async => throw StateError('zen only'),
      onSend: (_) => true,
      onResend: (_) {},
      onDelete: (_) {},
      onAnswer: (_) {},
      onStop: () {},
      onBack: () {},
      onRetry: () {},
      onSwitch: (_) {},
    ));

AppState _goal(List<String> replies, {bool logged = true, bool task = false}) {
  var state = _connected();
  if (!logged) return state;
  return reduce(
    state,
    _event({
      'type': 'channel',
      'channel': 'nails',
      'from': 0,
      'start': true,
      'entries': [
        {'kind': 'goal', 'id': '23', 'by': _you, 'at': 100, 'text': 'Reminders', 'state': 'working', 'tasks': task ? 1 : 0, 'lead': _lead},
        if (task) {'kind': 'task', 'id': '5', 'goal': '23', 'by': _lead, 'at': 105, 'title': 'Write the email', 'state': 'working'},
        for (final (i, text) in replies.indexed)
          {'kind': 'message', 'id': '${30 + i}', 'by': _lead, 'at': 110 + i, 'text': text, 'thread': '23'},
      ],
    }),
  );
}

Widget _goalScreen(AppState state) => _app(GoalScreen(
      state: state,
      workspaceId: 'w1',
      goalId: '23',
      onBack: () {},
      onOpenAgent: (_) {},
      onOpenTerminal: (_) {},
      onWatch: (_) {},
      onUnwatch: (_) {},
      onPost: (channel, text, {required thread, mentions = const [], media = const [], resume = false, agrees, hardline}) => true,
      onResume: (_, _) => true,
      onRetryPost: (_) {},
      onDeletePost: (_) {},
      onRetry: () {},
    ));

/// The widths and text sizes the pass was asked to hold, keyboard down and up.
const _views = <({Size size, double text, double keyboard})>[
  (size: Size(320, 640), text: 1, keyboard: 0),
  (size: Size(320, 640), text: 2, keyboard: 260),
  (size: Size(412, 915), text: 1, keyboard: 320),
  (size: Size(412, 915), text: 2, keyboard: 0),
];

void _view(WidgetTester tester, ({Size size, double text, double keyboard}) view) {
  tester.view.physicalSize = view.size;
  tester.view.devicePixelRatio = 1;
  tester.view.viewInsets = FakeViewPadding(bottom: view.keyboard);
  tester.platformDispatcher.textScaleFactorTestValue = view.text;
  addTearDown(tester.view.reset);
  addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
}

String _named(({Size size, double text, double keyboard}) view) =>
    '${view.size.width.toInt()} x${view.text.toInt()}${view.keyboard > 0 ? ', keyboard up' : ''}';

Finder _line(String text) => find.text(text, findRichText: true);

bool _onScreen(WidgetTester tester, String text) => _line(text).hitTestable().evaluate().isNotEmpty;

ScrollPosition _position(WidgetTester tester) => tester
    .state<ScrollableState>(find.descendant(of: find.byType(CustomScrollView), matching: find.byType(Scrollable)).first)
    .position;

/// Where a log was left outlives its screen: a test that scrolled puts it back.
Future<void> _backToEnd(WidgetTester tester) async {
  await tester.tap(find.text('new below ↓'));
  await tester.pumpAndSettle();
}

/// Scrolls up from the end until [text] is in view, as a reader would.
Future<void> _scrollUpTo(WidgetTester tester, String text) async {
  for (var i = 0; i < 400 && !_onScreen(tester, text); i++) {
    await tester.drag(find.byType(CustomScrollView), const Offset(0, 60));
    await tester.pumpAndSettle();
  }
}

void main() {
  for (final view in _views) {
    testWidgets('${_named(view)}: zen: a newer reply leaves the one you scrolled up to read where it is', (tester) async {
      _view(tester, view);
      final first = [..._turns(3), const YouTurn(text: 'tell me', at: 1, answered: true), AgentTurn(text: _long('long'), complete: true)];
      await tester.pumpWidget(_terminal(_zen(first)));
      await tester.pumpAndSettle();
      await _scrollUpTo(tester, 'long line 5');
      final at = tester.getTopLeft(_line('long line 5'));

      await tester.pumpWidget(_terminal(_zen([...first, const AgentTurn(text: 'and one more thing', complete: true)])));
      await tester.pumpAndSettle();

      expect(tester.getTopLeft(_line('long line 5')), at);
      expect(find.textContaining('more lines'), findsNothing);
      await _backToEnd(tester);
    });
  }

  testWidgets('zen: at the end, a newer reply still folds the one before (decision O)', (tester) async {
    phone(tester);
    final first = [..._turns(3), const YouTurn(text: 'tell me', at: 1, answered: true), AgentTurn(text: _long('long'), complete: true)];
    await tester.pumpWidget(_terminal(_zen(first)));
    await tester.pumpAndSettle();

    await tester.pumpWidget(_terminal(_zen([...first, const AgentTurn(text: 'and one more thing', complete: true)])));
    await tester.pumpAndSettle();

    expect(find.textContaining('more lines'), findsOneWidget);
  });

  for (final view in _views) {
    testWidgets('${_named(view)}: goal: a newer reply leaves the one you scrolled up to read where it is', (tester) async {
      _view(tester, view);
      final long = _long('long');
      await tester.pumpWidget(_goalScreen(_goal([long])));
      await tester.pumpAndSettle();
      await _scrollUpTo(tester, 'long line 5');
      final at = tester.getTopLeft(_line('long line 5'));

      await tester.pumpWidget(_goalScreen(_goal([long, 'and one more thing'])));
      await tester.pumpAndSettle();

      expect(tester.getTopLeft(_line('long line 5')), at);
      expect(find.textContaining('more lines'), findsNothing);
      await _backToEnd(tester);
    });
  }

  for (final view in _views) {
    testWidgets('${_named(view)}: zen opens at its end in its first frame', (tester) async {
      _view(tester, view);
      await tester.pumpWidget(_terminal(_zen(_turns(60))));

      expect(_onScreen(tester, 'reply 59'), isTrue);
      expect(_position(tester).pixels, _position(tester).maxScrollExtent);
    });
  }

  for (final view in _views) {
    testWidgets('${_named(view)}: a goal opens at its end in its first frame', (tester) async {
      _view(tester, view);
      await tester.pumpWidget(_goalScreen(_goal([for (var i = 0; i < 60; i++) 'reply $i'])));

      expect(_onScreen(tester, 'reply 59'), isTrue);
      expect(_position(tester).pixels, _position(tester).maxScrollExtent);
    });
  }

  testWidgets('a goal whose log arrives late is at its end in the first frame that draws it', (tester) async {
    phone(tester);
    await tester.pumpWidget(_goalScreen(_goal(const [], logged: false)));
    await tester.pumpAndSettle();

    await tester.pumpWidget(_goalScreen(_goal([for (var i = 0; i < 60; i++) 'reply $i'])));

    expect(_onScreen(tester, 'reply 59'), isTrue);
  });

  testWidgets('zen: a subagent clock losing a digit leaves the words beside it', (tester) async {
    phone(tester);
    tester.view.physicalSize = const Size(320, 640);
    AppState at(int elapsed) => reduce(
          _zen(_turns(2)),
          _event({
            'type': 'subagents',
            'pane': 'w1:p1',
            'subagents': {
              'live': 1,
              'shown': [
                {'goal': 'Lint the repository and report every warning it prints', 'elapsed': elapsed, 'activity': 'terminal'},
              ],
            },
            'processes': {'live': 0, 'shown': <Object>[]},
          }),
        );
    // `1m 10s` is a character wider than the `2m 0s` that follows it.
    await tester.pumpWidget(_terminal(at(70)));
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('1 subagent running'));
    await tester.pumpAndSettle();
    final title = find.text('Lint the repository and report every warning it prints');
    final before = tester.getRect(title);

    await tester.pumpWidget(_terminal(at(120)));
    await tester.pumpAndSettle();

    expect(tester.getRect(title), before);
  });

  testWidgets('a Home row is as tall away from devbox as with its line, at large text', (tester) async {
    Future<double> height({required bool stale, required double text}) async {
      tester.platformDispatcher.textScaleFactorTestValue = text;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      await tester.pumpWidget(_app(SingleChildScrollView(
        child: HomeRow(
          row: HomeRowData(name: 'nails', agents: 2, working: 1, stale: stale),
          onOpen: () {},
          onHold: () {},
          onAnswerOldest: () {},
        ),
      )));
      return tester.getSize(find.byType(HomeRow)).height;
    }

    for (final text in [1.0, 2.0]) {
      expect(await height(stale: true, text: text), await height(stale: false, text: text), reason: 'x$text');
    }
    expect(await height(stale: true, text: 1), AtSizes.rowMin);
  });

  testWidgets('the plan takes the planning line’s place without moving what is under it', (tester) async {
    phone(tester);
    await tester.pumpWidget(_goalScreen(_goal(['on it'])));
    await tester.pumpAndSettle();
    final before = tester.getTopLeft(_line('on it'));

    await tester.pumpWidget(_goalScreen(_goal(['on it'], task: true)));
    await tester.pumpAndSettle();

    expect(tester.getTopLeft(_line('on it')).dy, moreOrLessEquals(before.dy, epsilon: 1));
  });

  testWidgets('a lone photo kept from before takes its shape before its picture is read', (tester) async {
    phone(tester);
    final id = 'ab' * 32;
    mediaPreviews.sized({id: (width: 400, height: 200)});
    addTearDown(mediaPreviews.clear);
    await tester.pumpWidget(_app(Align(
      alignment: Alignment.topLeft,
      child: SizedBox(width: 300, child: MessageMedia(media: [Media(id: id, kind: MediaKind.photo)])),
    )));
    final before = tester.getSize(find.byType(MessageMedia));

    mediaPreviews[id] = MediaPreview(bytes: Uint8List(0), width: 400, height: 200);
    await tester.pump();

    expect(before, const Size(300, 150));
    expect(tester.getSize(find.byType(MessageMedia)), before);
  });

  test('the sizes of kept previews are read from the disk', () async {
    final folder = await Directory.systemTemp.createTemp('previews');
    addTearDown(() => folder.delete(recursive: true));
    final cache = DiskPreviewCache(() async => folder);
    await cache.write('cd' * 32, MediaPreview(bytes: Uint8List.fromList([1]), width: 30, height: 40));
    await File('${folder.path}/${'ef' * 32}.json').writeAsString('not json');

    expect(await cache.sizes(), {'cd' * 32: (width: 30, height: 40)});
  });
}
