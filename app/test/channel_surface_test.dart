import 'package:agent_terminal/design/tokens.dart';
import 'package:agent_terminal/proto/json.dart';
import 'package:agent_terminal/proto/messages.dart';
import 'package:agent_terminal/screens/channel.dart';
import 'package:agent_terminal/screens/surface.dart';
import 'package:agent_terminal/state/app_state.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

const _welcome =
    r'{"type":"welcome","proto":1,"host":"devbox","session":"pi","mirror_argv":["redil","mirror","{pane}"]}';

const _fleet =
    '{"type":"fleet","revision":3,"workspaces":[{"id":"w17","label":"nails","repo":"nails",'
    '"linked_worktree":false,"path":"/home/aguxez/workspace/nails-development","panes":['
    '{"id":"w17:p38","tab":1,"kind":{"kind":"agent","harness":{"name":"hermes"},"status":"working",'
    '"completion_seq":1,"state_change_seq":1},"title":"","size":{"cols":120,"rows":40},"seen":false,'
    '"member":{"lead":true}}],"channel":{"id":"nails","on_hold":0,"in_play":1}}]}';

const _agent = '{"kind":"agent","pane":"w17:p38","profile":"hermes"}';

/// A goal with a thread, and an agent's message holding a code block wider than the screen.
const _entries = [
  '{"kind":"goal","id":"23","by":{"kind":"you"},"at":1795340120,"text":"Reminder email before each booking",'
      '"state":"working","lead":$_agent,"tasks":0}',
  '{"kind":"message","id":"40","by":$_agent,"at":1795340200,'
      r'"text":"The job:\n\n```sh\nredil serve --agents-config /home/aguxez/.config/redil/agents.toml --device-name-prefix at-dev- --listen 127.0.0.1:7461\n```"}',
];

AppState _state() {
  var state = reduce(const AppState(), ServerEvent(ServerMsg.fromJson(jsonObject(_welcome))));
  state = reduce(state, ServerEvent(ServerMsg.fromJson(jsonObject(_fleet))));
  state = reduce(
    state,
    ServerEvent(
      ServerMsg.fromJson(jsonObject('{"type":"channel","channel":"nails","from":0,"entries":[${_entries.join(',')}]}')),
    ),
  );
  return reduce(state, const ConnectionEvent(Connection.live));
}

/// Home, and the channel as the app puts it on the surface.
class _App {
  final navigator = GlobalKey<NavigatorState>();

  Widget build() => MaterialApp(
    navigatorKey: navigator,
    theme: ThemeData(useMaterial3: false, fontFamily: AtFonts.sans),
    home: SurfaceBeside(
      child: Material(
        color: AtColors.bg,
        child: SurfaceZone(
          dir: -1,
          begin: () => SurfacePeek.enter(navigator.currentState!, _route(), onGone: () {}),
          child: const Center(child: Text('home')),
        ),
      ),
    ),
  );

  SurfaceRoute _route() {
    final key = GlobalKey();
    return SurfaceRoute(
      docked: false,
      width: 412,
      still: false,
      page: (context) => KeyedSubtree(
        key: key,
        child: Material(
          color: AtColors.bg,
          child: ChannelScreen(
            state: _state(),
            workspaceId: 'w17',
            onBack: () => navigator.currentState?.maybePop(),
            onOpenAgent: (_) {},
            onWatch: () {},
            onUnwatch: () {},
            onPost: (_, {thread, mentions = const [], media = const [], resume = false, terms, agrees}) => true,
            onResume: (_) => true,
            onRetryPost: (_) {},
            onDeletePost: (_) {},
            onRetry: () {},
            pickFiles: () async => null,
            pickMedia: (_, _) async => null,
          ),
        ),
      ),
    );
  }

  bool get inChannel => navigator.currentState?.canPop() ?? false;
}

void _phone(WidgetTester tester) {
  tester.view.physicalSize = const Size(412, 915);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
}

Future<_App> _inChannel(WidgetTester tester) async {
  _phone(tester);
  final app = _App();
  await tester.pumpWidget(app.build());
  await tester.fling(find.text('home'), const Offset(-200, 0), 1200);
  await tester.pumpAndSettle();
  expect(app.inChannel, isTrue);
  expect(find.text('Reminder email before each booking'), findsOneWidget);
  return app;
}

void main() {
  testWidgets('a swipe left on Home brings the real channel in, and one right in its log returns Home', (tester) async {
    final app = await _inChannel(tester);

    await tester.fling(find.text('Reminder email before each booking'), const Offset(150, 0), 1500);
    await tester.pumpAndSettle();
    expect(app.inChannel, isFalse);
    expect(find.text('home'), findsOneWidget);
    expect(find.text('Reminder email before each booking'), findsNothing);
  });

  testWidgets('in a thread, a swipe right is back to the channel, one level, never straight to Home', (tester) async {
    final semantics = tester.ensureSemantics();
    final app = await _inChannel(tester);
    await tester.tap(find.bySemanticsLabel(RegExp('^goal 23')));
    await tester.pumpAndSettle();
    expect(find.text('The job:'), findsNothing, reason: 'the thread, not the channel');

    await tester.dragFrom(const Offset(200, 500), const Offset(260, 0));
    await tester.pumpAndSettle();
    expect(app.inChannel, isTrue, reason: 'the channel, still');
    expect(find.text('The job:'), findsOneWidget);

    await tester.dragFrom(const Offset(200, 500), const Offset(260, 0));
    await tester.pumpAndSettle();
    expect(app.inChannel, isFalse, reason: 'the second swipe is Home\'s');
    semantics.dispose();
  });

  testWidgets('a code block scrolls instead of swiping while it can, and the swipe is Home\'s at its start', (
    tester,
  ) async {
    final app = await _inChannel(tester);
    final code = find.byType(SwipeScroll);
    expect(code, findsOneWidget);

    await tester.drag(code, const Offset(-250, 0));
    await tester.pumpAndSettle();
    await tester.drag(code, const Offset(120, 0));
    await tester.pumpAndSettle();
    expect(app.inChannel, isTrue, reason: 'it scrolled back 120 instead');

    await tester.drag(code, const Offset(400, 0));
    await tester.pumpAndSettle();
    expect(app.inChannel, isTrue, reason: 'this one scrolled it to its start');

    await tester.fling(code, const Offset(150, 0), 1500);
    await tester.pumpAndSettle();
    expect(app.inChannel, isFalse);
  });

  testWidgets('the box takes no swipe', (tester) async {
    final app = await _inChannel(tester);
    final box = tester.getCenter(find.byType(TextField));

    await tester.dragFrom(Offset(40, box.dy), const Offset(300, 0));
    await tester.pumpAndSettle();
    expect(app.inChannel, isTrue);
  });
}
