import 'package:agent_terminal/proto/json.dart';
import 'package:agent_terminal/proto/messages.dart';
import 'package:agent_terminal/screens/home.dart';
import 'package:agent_terminal/screens/home_row.dart';
import 'package:agent_terminal/state/app_state.dart';
import 'package:agent_terminal/state/derive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'support/frame.dart';
import 'support/screen_helpers.dart';
import 'support/theme_switch.dart';

const _welcome =
    r'{"type":"welcome","proto":1,"host":"devbox","session":"pi","mirror_argv":["redil","mirror","{pane}"]}';

String _pane(String id, {String status = 'working', String? hold}) =>
    '{"id":"$id","tab":1,"kind":{"kind":"agent","harness":{"name":"codex"},"status":"$status",'
    '"completion_seq":1,"state_change_seq":1},"title":"","size":null,"seen":true'
    '${hold == null ? '' : ',"member":{"hold":"$hold"}'}}';

String _question(String task, String text, {int? at}) =>
    '{"task":"$task","by":{"kind":"agent","profile":"codex-2"},"text":"$text"${at == null ? '' : ',"at":$at'}}';

String _goal(String id, {String state = 'working', List<String> questions = const []}) =>
    '{"id":"$id","title":"Goal $id","state":"$state","done":0,"tasks":2,"questions":[${questions.join(',')}]}';

String _channel(String id, List<String> goals) => '{"id":"$id","on_hold":0,"in_play":0,"goals":[${goals.join(',')}]}';

String _workspace(
  String id,
  String label, {
  List<String> panes = const [],
  String? channel,
  String? repo,
  bool linked = false,
}) =>
    '{"id":"$id","label":"$label","repo":${repo == null ? 'null' : '"$repo"'},"linked_worktree":$linked,'
    '"panes":[${panes.join(',')}]${channel == null ? '' : ',"channel":$channel'}}';

AppState _state(List<String> workspaces, {Connection connection = Connection.live}) {
  var state = reduce(const AppState(), ServerEvent(ServerMsg.fromJson(jsonObject(_welcome))));
  state = reduce(
    state,
    ServerEvent(ServerMsg.fromJson(jsonObject('{"type":"fleet","revision":3,"workspaces":[${workspaces.join(',')}]}'))),
  );
  return reduce(state, ConnectionEvent(connection));
}

const _asked = 'Can I apply the pending migrations on staging?';

/// nails asks twice, redil works two goals, datfit rests.
List<String> _many() => [
      _workspace(
        'w1',
        'nails',
        panes: [for (var i = 1; i <= 4; i++) _pane('w1:p$i')],
        channel: _channel('nails', [
          _goal('24', state: 'blocked', questions: [_question('9', 'Ship it?', at: 200)]),
          _goal('23', state: 'blocked', questions: [_question('6', _asked, at: 100)]),
        ]),
      ),
      _workspace(
        'w2',
        'redil',
        panes: [_pane('w2:p1'), _pane('w2:p2')],
        channel: _channel('redil', [_goal('31'), _goal('32', state: 'ready')]),
      ),
      _workspace('w3', 'datfit', panes: [_pane('w3:p1', status: 'idle')], channel: _channel('datfit', [])),
    ];

/// What the screen asked of the app, in order.
final class _Did {
  final events = <String>[];
}

Widget _home(AppState state, [_Did? did]) {
  final to = did ?? _Did();
  return HomeScreen(
    state: state,
    onOpenWorkspace: (w) => to.events.add('open ${w.id}'),
    onWorkspaceMenu: (w) => to.events.add('menu ${w.id}'),
    onOpenQuestion: (w, task) => to.events.add('question ${w.id} #$task'),
    onOpenAgent: (pane) => to.events.add('agent ${pane.id}'),
    onHomeMenu: () => to.events.add('home menu'),
    onSettings: () {},
    onRetry: () {},
    onPairAgain: () {},
  );
}

Finder _row(String name) => find.ancestor(of: find.text(name), matching: find.byType(HomeRow));

Finder _in(String name, Finder matching) => find.descendant(of: _row(name), matching: matching);

Finder _square(String name) => _in(name, find.byKey(const ValueKey('waiting')));

void main() {
  testWidgets('an empty fleet shows the empty state, and nothing needs you', (tester) async {
    phone(tester);
    await tester.pumpWidget(frame(_home(AppState(
      connection: Connection.live,
      host: 'devbox',
      session: 'pi',
      fleetKnown: true,
    ))));
    expect(find.text('No workspaces in [ pi ]'), findsOneWidget);
    expect(find.text('// nothing needs you'), findsOneWidget);
    expect(find.byType(HomeRow), findsNothing);
  });

  testWidgets('one workspace: its name, goals working, agents as a count, no tiles', (tester) async {
    phone(tester);
    await tester.pumpWidget(frame(_home(_state([
      _workspace('w1', 'redil', panes: [_pane('w1:p1'), _pane('w1:p2')], channel: _channel('redil', [_goal('31')])),
    ]))));
    expect(find.byType(HomeRow), findsOneWidget);
    expect(find.text('1 goal working'), findsOneWidget);
    expect(find.text('2 agents'), findsOneWidget);
    expect(find.byType(AgentTile), findsNothing);
    expect(find.text('// nothing needs you'), findsOneWidget);
  });

  testWidgets('many workspaces: each in the goal\'s words, the oldest question first', (tester) async {
    phone(tester);
    final did = _Did();
    await tester.pumpWidget(frame(_home(_state(_many()), did)));

    expect(_in('nails', find.text('#23 · $_asked')), findsOneWidget, reason: 'asked before #24');
    expect(_in('nails', find.text('+1')), findsOneWidget);
    expect(_in('nails', find.text('4 agents')), findsNothing, reason: 'the square takes the count\'s place');
    expect(_in('redil', find.text('2 goals working')), findsOneWidget);
    expect(_in('datfit', find.text('resting')), findsOneWidget);
    expect(_in('datfit', find.text('1 agent')), findsOneWidget);
    expect(find.text('2 goals need you'), findsOneWidget);
    await expectLater(find.byType(MaterialApp), matchesGoldenFile('../docs/screens/home-goals.png'));

    await tester.tap(_square('nails'));
    await tester.tap(find.text('nails'));
    await tester.tap(find.text('redil'));
    await tester.longPress(find.text('datfit'));
    await tester.pumpAndSettle();
    expect(did.events, ['question w1 #6', 'open w1', 'open w2', 'menu w3']);
  });

  testWidgets('a question the host gives no time counts as the oldest', (tester) async {
    phone(tester);
    final did = _Did();
    await tester.pumpWidget(frame(_home(
      _state([
        _workspace('w1', 'nails', channel: _channel('nails', [
          _goal('23', state: 'blocked', questions: [_question('6', 'Dated?', at: 100)]),
          _goal('24', state: 'blocked', questions: [_question('9', 'Undated?')]),
        ])),
      ]),
      did,
    )));
    expect(find.text('#24 · Undated?'), findsOneWidget);
    await tester.tap(_square('nails'));
    expect(did.events, ['question w1 #9']);
  });

  testWidgets('a mention in a question reads as the agent\'s name', (tester) async {
    phone(tester);
    await tester.pumpWidget(frame(_home(_state([
      _workspace('w1', 'nails', panes: [_pane('w1:p1')], channel: _channel('nails', [
        _goal('23', state: 'blocked', questions: [_question('6', 'Can @[w1:p1] push?')]),
      ])),
    ]))));
    expect(find.text('#23 · Can @codex 01 push?'), findsOneWidget);
  });

  testWidgets('worktrees nest under their project and count its goals once', (tester) async {
    phone(tester);
    final channel = _channel('nails', [_goal('23', state: 'blocked', questions: [_question('6', _asked)])]);
    await tester.pumpWidget(frame(_home(_state([
      _workspace('w1', 'nails', repo: 'nails', panes: [_pane('w1:p1')], channel: channel),
      _workspace('w2', 'sms', repo: 'nails', linked: true, panes: [_pane('w2:p1')], channel: channel),
    ]))));
    expect(find.textContaining('#23'), findsOneWidget);
    expect(_in('sms', find.text('1 agent')), findsOneWidget);
    expect(_in('sms', find.text('resting')), findsNothing, reason: 'the project\'s row speaks for the goals');
    expect(_square('sms'), findsNothing);
    expect(find.text('1 goal needs you'), findsOneWidget);
    expect(tester.getTopLeft(find.text('sms')).dx, greaterThan(tester.getTopLeft(find.text('nails')).dx));
  });

  testWidgets('an agent asking on its own screen raises the square, which opens that agent', (tester) async {
    phone(tester);
    final handle = tester.ensureSemantics();
    final did = _Did();
    await tester.pumpWidget(frame(_home(
      _state([
        _workspace('w1', 'nails', panes: [_pane('w1:p1', status: 'blocked'), _pane('w1:p2')], channel: _channel('nails', [])),
      ]),
      did,
    )));
    expect(_in('nails', find.text('needs you')), findsOneWidget);
    expect(find.bySemanticsLabel('nails, needs you. Open workspace'), findsOneWidget);
    expect(find.textContaining('nothing needs you'), findsNothing, reason: 'it would be untrue');
    expect(find.textContaining('need you'), findsNothing, reason: 'no goal waits');
    await tester.tap(_square('nails'));
    expect(did.events, ['agent w1:p1']);
    handle.dispose();
  });

  testWidgets("a hold on a task of no goal opens its holder's peek", (tester) async {
    phone(tester);
    final did = _Did();
    await tester.pumpWidget(frame(_home(
      _state([_workspace('w1', 'nails', panes: [_pane('w1:p1', hold: '45')], channel: _channel('nails', []))]),
      did,
    )));
    await tester.tap(_square('nails'));
    expect(did.events, ['agent w1:p1']);
  });

  testWidgets('a goal\'s own hold is one question, not the holder\'s too', (tester) async {
    phone(tester);
    await tester.pumpWidget(frame(_home(_state([
      _workspace('w1', 'nails', panes: [_pane('w1:p1', hold: '6')], channel: _channel('nails', [
        _goal('23', state: 'blocked', questions: [_question('6', _asked)]),
      ])),
    ]))));
    expect(find.descendant(of: _square('nails'), matching: find.text('1')), findsOneWidget);
    expect(find.textContaining('+'), findsNothing);
  });

  testWidgets('away from devbox nothing claims to wait or work', (tester) async {
    phone(tester);
    for (final connection in [Connection.offline, Connection.reconnecting]) {
      await tester.pumpWidget(frame(_home(_state(_many(), connection: connection))));
      expect(find.text('last seen just now'), findsOneWidget);
      expect(find.byKey(const ValueKey('waiting')), findsNothing);
      expect(find.textContaining('#23'), findsNothing);
      expect(find.textContaining('working'), findsNothing);
      expect(find.textContaining('need'), findsNothing);
      expect(_in('nails', find.text('4 agents')), findsOneWidget);
    }
  });

  testWidgets('nothing on Home moves when a question arrives', (tester) async {
    phone(tester);
    await tester.pumpWidget(frame(_home(_state([_many()[1]]))));
    await tester.pumpWidget(frame(_home(_state([_many().first]))));
    expect(tester.hasRunningAnimations, isFalse);
  });

  testWidgets('dark, switched while open: rows, squares and the foot repaint', (tester) async {
    await switchesWhileOpen(tester, () => frame(_home(_state(_many()))), darkPath: '../docs/screens/home-goals-dark.png');
  });

  test('a goal counts once however many rows share its channel', () {
    final channel = _channel('nails', [_goal('23', state: 'blocked', questions: [_question('6', _asked)])]);
    final state = _state([
      _workspace('w1', 'nails', repo: 'nails', channel: channel),
      _workspace('w2', 'sms', repo: 'nails', linked: true, channel: channel),
    ]);
    expect(goalsNeedingYou(state.workspaces), 1);
    final facts = workspaceFacts(projectsOf(state));
    expect((facts['w1']?.questions, facts['w2']?.questions), (1, 0));
    expect((facts['w1']?.carriesGoals, facts['w2']?.carriesGoals), (true, false));
  });

  test('a workspace on a host with no board speaks for itself', () {
    final facts = workspaceFacts(projectsOf(_state([_workspace('w1', 'nails')])));
    expect(facts['w1']?.carriesGoals, isTrue);
  });
}
