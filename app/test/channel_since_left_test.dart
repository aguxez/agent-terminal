import 'dart:async';
import 'dart:convert';

import 'package:agent_terminal/app_controller.dart';
import 'package:agent_terminal/design/style.dart';
import 'package:agent_terminal/design/tokens.dart';
import 'package:agent_terminal/native/fake_at_native.dart';
import 'package:agent_terminal/pairing/pair_store.dart';
import 'package:agent_terminal/proto/json.dart';
import 'package:agent_terminal/proto/messages.dart';
import 'package:agent_terminal/screens/channel.dart';
import 'package:agent_terminal/screens/conversation.dart';
import 'package:agent_terminal/state/app_state.dart';
import 'package:agent_terminal/state/channel_reads.dart';
import 'package:agent_terminal/state/settings.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

const _welcome =
    r'{"type":"welcome","proto":1,"host":"devbox","session":"pi","mirror_argv":["redil","mirror","{pane}"]}';

/// nails: hermes 01 leads, claude 01 works #8.
const _fleet = '{"type":"fleet","revision":3,"workspaces":[{"id":"w17","label":"nails","repo":"nails",'
    '"linked_worktree":false,"path":"/home/aguxez/workspace/nails","panes":['
    '{"id":"w17:p38","tab":1,"kind":{"kind":"agent","harness":{"name":"hermes"},"status":"working",'
    '"completion_seq":2,"state_change_seq":4},"title":"Lead","size":{"cols":120,"rows":40},"seen":true,"member":{"lead":true}},'
    '{"id":"w17:pZ2","tab":2,"kind":{"kind":"agent","harness":{"name":"claude"},"status":"working",'
    '"completion_seq":1,"state_change_seq":3},"title":"Job","size":{"cols":120,"rows":40},"seen":true,'
    '"member":{"worker_of":"w17:p38"}}],"channel":{"id":"nails","on_hold":0,"in_play":1}}]}';

/// When you last left the channel, 52 minutes before the test runs.
final _left = DateTime.now().subtract(const Duration(minutes: 52));
int get _leftAt => _left.millisecondsSinceEpoch ~/ 1000;

String _lead(String id, int at, String text, {String? thread}) => jsonEncode({
      'kind': 'message',
      'id': id,
      'by': {'kind': 'agent', 'pane': 'w17:p38', 'profile': 'hermes'},
      'at': at,
      'text': text,
      'thread': ?thread,
    });

String _claude(String id, int at, String text, {String? thread}) => jsonEncode({
      'kind': 'message',
      'id': id,
      'by': {'kind': 'agent', 'pane': 'w17:pZ2', 'profile': 'claude'},
      'at': at,
      'text': text,
      'thread': ?thread,
    });

String _you(String id, int at, String text, {String? thread}) => jsonEncode({
      'kind': 'message',
      'id': id,
      'by': {'kind': 'you'},
      'at': at,
      'text': text,
      'thread': ?thread,
    });

String _task8(int at) => jsonEncode({
      'kind': 'task',
      'id': '8',
      'by': {'kind': 'agent', 'pane': 'w17:p38', 'profile': 'hermes'},
      'at': at,
      'title': 'Send the reminder 24 h before',
      'state': 'working',
      'holder': {'kind': 'agent', 'pane': 'w17:pZ2', 'profile': 'claude'},
    });

/// What the channel held when you left it: your goal, the lead's plan, #8, and
/// your note in #8's thread with claude's first reply.
List<String> _before() => [
      _you('2', _leftAt - 3000, 'Add a reminder email 24 h before each booking.'),
      _lead('3', _leftAt - 2900, 'Planned four tasks.'),
      _task8(_leftAt - 2800),
      _you('5', _leftAt - 2700, 'Queue it from the job runner.', thread: '8'),
      _claude('6', _leftAt - 2600, 'Job scheduled with the existing queue.', thread: '8'),
    ];

/// What came while you were away: [count] posts from the lead, and two replies
/// in #8's thread.
List<String> _since({int count = 30}) => [
      for (var i = 0; i < count; i++) _lead('l$i', _leftAt + 60 + i, 'Update $i from the lead while you were away.'),
      _claude('r1', _leftAt + 200, 'Template saved in the queue folder.', thread: '8'),
      _claude('r2', _leftAt + 210, 'The job reads reminder_at once a minute.', thread: '8'),
    ];

AppState _state(List<String> entries) {
  var state = reduce(const AppState(), ServerEvent(ServerMsg.fromJson(jsonObject(_welcome))));
  state = reduce(state, ServerEvent(ServerMsg.fromJson(jsonObject(_fleet))));
  state = reduce(
    state,
    ServerEvent(ServerMsg.fromJson(jsonObject('{"type":"channel","channel":"nails","from":0,"entries":[${entries.join(',')}]}'))),
  );
  return reduce(state, ConnectionEvent(Connection.live));
}

const _nails = (host: 'devbox', session: 'pi', channel: 'nails');

typedef _Read = ({String? thread, DateTime at});

Widget _screen(
  AppState state, {
  Map<String?, DateTime> reads = const {},
  List<_Read>? read,
  ValueChanged<String>? onResume,
}) =>
    MaterialApp(
      theme: ThemeData(useMaterial3: false, fontFamily: AtFonts.sans),
      home: Material(
        color: AtColors.bg,
        child: ChannelScreen(
          state: state,
          workspaceId: 'w17',
          onBack: () {},
          onOpenAgent: (_) {},
          onWatch: () {},
          onUnwatch: () {},
          onPost: (_, {thread, mentions = const [], media = const [], resume = false, terms, agrees}) => true,
          onResume: (task) {
            onResume?.call(task);
            return true;
          },
          onRetryPost: (_) {},
          onDeletePost: (_) {},
          onRetry: () {},
          pickFiles: () async => null,
          pickMedia: (_, _) async => null,
          readAt: (thread) => reads[thread],
          onRead: (thread, at) => read?.add((thread: thread, at: at)),
        ),
      ),
    );

void _phone(WidgetTester tester) {
  tester.view.physicalSize = const Size(412, 915);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
}

final _divider = find.byType(SinceLine);

/// The log's viewport on screen.
Rect _logRect(WidgetTester tester) => tester.getRect(find.byType(CustomScrollView));

void main() {
  group('a channel opened after it moved on (decision BK)', () {
    testWidgets('opens at since you left, above the first post since, with new below', (tester) async {
      _phone(tester);
      await tester.pumpWidget(_screen(_state([..._before(), ..._since()]), reads: {null: _left}));
      await tester.pumpAndSettle();

      expect(find.text('since you left · 52 min'), findsOneWidget);
      expect(find.bySemanticsLabel('Since you left, 52 min ago'), findsOneWidget);
      final divider = tester.getRect(_divider);
      // Right above the first post since; what you had already read sits above it.
      expect(tester.getRect(find.text('Update 0 from the lead while you were away.')).top, greaterThan(divider.bottom));
      expect(find.text('Planned four tasks.').hitTestable(), findsNothing, reason: 'what you had read is above the screen');
      // The log opened at the divider, not at its end, and says more lies below.
      final log = _logRect(tester);
      expect(divider.top - log.top, inInclusiveRange(0, 40));
      expect(find.text('new below ↓'), findsOneWidget);
    });

    testWidgets('nothing new, or never opened before: no divider, the log opens at its end', (tester) async {
      _phone(tester);
      await tester.pumpWidget(_screen(
        _state(_before()),
        reads: {null: _left},
      ));
      await tester.pumpAndSettle();
      expect(_divider, findsNothing);

      await tester.pumpWidget(const SizedBox());
      await tester.pumpWidget(_screen(_state([..._before(), ..._since()])));
      await tester.pumpAndSettle();
      expect(_divider, findsNothing);
      expect(find.textContaining(' new'), findsNothing);
    });

    testWidgets('opened with nothing new, what comes while you watch draws no divider', (tester) async {
      _phone(tester);
      await tester.pumpWidget(_screen(_state(_before()), reads: {null: _left}));
      await tester.pumpAndSettle();
      expect(_divider, findsNothing);

      await tester.pumpWidget(_screen(_state([..._before(), ..._since(count: 1)]), reads: {null: _left}));
      await tester.pumpAndSettle();
      expect(_divider, findsNothing, reason: 'you were watching when it came');
    });

    testWidgets('a thread opened with nothing new draws no divider for a reply while you watch', (tester) async {
      _phone(tester);
      final now = DateTime.now();
      final reads = {null: _left, '8': now};
      await tester.pumpWidget(_screen(_state(_before()), reads: reads));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Send the reminder 24 h before'));
      await tester.pumpAndSettle();
      expect(_divider, findsNothing);

      final live = now.millisecondsSinceEpoch ~/ 1000 + 5;
      await tester.pumpWidget(_screen(
        _state([..._before(), _claude('r9', live, 'Arrived while you read the thread.', thread: '8')]),
        reads: reads,
      ));
      await tester.pumpAndSettle();
      expect(find.text('Arrived while you read the thread.'), findsOneWidget);
      expect(_divider, findsNothing, reason: 'you were in the thread when it came');
    });

    testWidgets('your own posts since then are not new', (tester) async {
      _phone(tester);
      await tester.pumpWidget(_screen(
        _state([..._before(), _you('y1', _leftAt + 30, 'Posted from the laptop.')]),
        reads: {null: _left},
      ));
      await tester.pumpAndSettle();
      expect(_divider, findsNothing);

      await tester.pumpWidget(const SizedBox());
      await tester.pumpWidget(_screen(
        _state([..._before(), _you('y1', _leftAt + 30, 'Posted from the laptop.'), ..._since(count: 1)]),
        reads: {null: _left},
      ));
      await tester.pumpAndSettle();
      expect(_divider, findsOneWidget);
      expect(tester.getRect(find.text('Posted from the laptop.')).bottom, lessThanOrEqualTo(tester.getRect(_divider).top),
          reason: 'the divider sits above the first post that is not yours');
    });

    testWidgets('posting ends the catch-up: the divider goes and the log follows you', (tester) async {
      _phone(tester);
      await tester.pumpWidget(_screen(_state([..._before(), ..._since()]), reads: {null: _left}));
      await tester.pumpAndSettle();
      expect(_divider, findsOneWidget);

      await tester.enterText(find.byType(TextField), 'thanks, carry on');
      await tester.pump();
      await tester.tap(find.widgetWithText(AtButton, '↵'));
      await tester.pumpAndSettle();
      expect(_divider, findsNothing);
      expect(find.text('new below ↓'), findsNothing);
      final position = tester.widget<CustomScrollView>(find.byType(CustomScrollView)).controller!.position;
      expect(position.pixels, position.maxScrollExtent, reason: 'the log follows your message to its end');
    });

    testWidgets('a task line counts its new replies at the end of its title', (tester) async {
      _phone(tester);
      final semantics = tester.ensureSemantics();
      await tester.pumpWidget(_screen(_state([..._before(), ..._since(count: 1)]), reads: {null: _left}));
      await tester.pumpAndSettle();

      expect(find.text('2 new'), findsOneWidget);
      expect(
        find.bySemanticsLabel('#8 Send the reminder 24 h before, working · claude 01, 2 new replies'),
        findsOneWidget,
      );
      final title = tester.getRect(find.text('Send the reminder 24 h before'));
      final count = tester.getRect(find.text('2 new'));
      final state = tester.getRect(find.text('working · claude 01'));
      expect(count.left - title.right, closeTo(8, 0.5), reason: '8px after the title');
      expect(state.left - count.right, greaterThanOrEqualTo(8), reason: 'and 8px or more before the state column');
      semantics.dispose();
    });

    testWidgets('the count leaves the state column where it was; the title is cut first', (tester) async {
      _phone(tester);
      final long = _task8(_leftAt - 2800).replaceFirst(
        'Send the reminder 24 h before',
        'Send the reminder 24 h before every booking, with the link to change it',
      );
      final before = [..._before()]..[2] = long;
      await tester.pumpWidget(_screen(_state(before), reads: {null: _left}));
      await tester.pumpAndSettle();
      final resting = tester.getRect(find.text('working · claude 01'));

      await tester.pumpWidget(const SizedBox());
      await tester.pumpWidget(_screen(_state([...before, ..._since(count: 1)]), reads: {null: _left}));
      await tester.pumpAndSettle();
      expect(find.text('2 new'), findsOneWidget);
      expect(tester.getRect(find.text('working · claude 01')), resting);
      expect(tester.getRect(find.text('2 new')).right, lessThanOrEqualTo(resting.left - 8));
    });

    testWidgets('opening the thread clears its count; it opens at its own divider', (tester) async {
      _phone(tester);
      final read = <_Read>[];
      await tester.pumpWidget(_screen(
        _state([..._before(), ..._since(count: 1)]),
        reads: {null: _left, '8': _left.add(const Duration(seconds: 205))},
        read: read,
      ));
      await tester.pumpAndSettle();
      expect(find.text('1 new'), findsOneWidget, reason: 'one reply came after you last opened #8');

      await tester.tap(find.text('Send the reminder 24 h before'));
      await tester.pumpAndSettle();
      expect(find.text('nails › #8'), findsOneWidget);
      final divider = tester.getRect(_divider);
      expect(tester.getRect(find.text('Template saved in the queue folder.')).bottom, lessThanOrEqualTo(divider.top));
      expect(tester.getRect(find.text('The job reads reminder_at once a minute.')).top, greaterThan(divider.bottom));

      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.text('nails › channel'), findsOneWidget);
      expect(find.textContaining(RegExp(r'^\d+ new$')), findsNothing);
      expect(read.map((r) => r.thread), ['8'], reason: 'leaving the thread records it');
    });

    testWidgets('a thread never opened counts from when you last had the channel', (tester) async {
      _phone(tester);
      await tester.pumpWidget(_screen(_state([..._before(), ..._since(count: 1)]), reads: {null: _left}));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Send the reminder 24 h before'));
      await tester.pumpAndSettle();
      final divider = tester.getRect(_divider);
      expect(tester.getRect(find.text('Job scheduled with the existing queue.')).bottom, lessThanOrEqualTo(divider.top));
      expect(tester.getRect(find.text('Template saved in the queue folder.')).top, greaterThan(divider.bottom));
    });

    testWidgets('leaving records the newest moment on screen, in the board\'s time', (tester) async {
      _phone(tester);
      final read = <_Read>[];
      await tester.pumpWidget(_screen(_state(_before()), read: read));
      await tester.pumpAndSettle();
      await tester.pumpWidget(const SizedBox());
      expect(read.map((r) => r.thread), [null]);
      // The phone's clock never meets the board's: a phone a few minutes fast
      // would otherwise mark posts that came after you left as read.
      expect(read.single.at.millisecondsSinceEpoch ~/ 1000, _leftAt - 2600);
    });

    testWidgets('leaving before the log came records nothing', (tester) async {
      _phone(tester);
      final read = <_Read>[];
      await tester.pumpWidget(_screen(_state(const []), read: read));
      await tester.pumpAndSettle();
      await tester.pumpWidget(const SizedBox());
      expect(read, isEmpty, reason: 'nothing was on screen to read');
    });

    testWidgets('putting the phone away records only while the channel is on top', (tester) async {
      _phone(tester);
      final read = <_Read>[];
      await tester.pumpWidget(_screen(_state(_before()), read: read));
      await tester.pumpAndSettle();
      unawaited(tester.state<NavigatorState>(find.byType(Navigator))
          .push(MaterialPageRoute<void>(builder: (_) => const SizedBox())));
      await tester.pumpAndSettle();
      for (final s in [AppLifecycleState.inactive, AppLifecycleState.hidden, AppLifecycleState.paused]) {
        tester.binding.handleAppLifecycleStateChanged(s);
      }
      await tester.pump();
      expect(read, isEmpty, reason: 'a terminal over the channel was what you were reading');
      for (final s in [AppLifecycleState.hidden, AppLifecycleState.inactive, AppLifecycleState.resumed]) {
        tester.binding.handleAppLifecycleStateChanged(s);
      }
      tester.state<NavigatorState>(find.byType(Navigator)).pop();
      await tester.pumpAndSettle();
      for (final s in [AppLifecycleState.inactive, AppLifecycleState.hidden, AppLifecycleState.paused]) {
        tester.binding.handleAppLifecycleStateChanged(s);
      }
      await tester.pump();
      expect(read.map((r) => r.thread), [null]);
      for (final s in [AppLifecycleState.hidden, AppLifecycleState.inactive, AppLifecycleState.resumed]) {
        tester.binding.handleAppLifecycleStateChanged(s);
      }
    });
  });

  group('what was read is kept (decision BK)', () {
    test('a new store reads the last-open times the old one wrote', () async {
      FlutterSecureStorage.setMockInitialValues({});
      const nails = (host: 'devbox', session: 'pi', channel: 'nails');
      final key = channelReadKey(nails);
      final thread = channelReadKey(nails, thread: '8');
      expect(thread, isNot(key));
      await SecureSettingsStore().write(
        Settings(channelReads: withChannelRead(withChannelRead(const {}, key, 1795340000), thread, 1795340100)),
      );
      final again = await SecureSettingsStore().read();
      expect(again.channelReads, {key: 1795340000, thread: 1795340100});
    });

    test('the app reads back what it recorded, after a restart', () async {
      final store = MemorySettingsStore();
      AppController boot() => AppController(native: FakeAtNative(), pairStore: MemoryPairStore(), settingsStore: store);
      final first = boot();
      await first.boot();
      final left = DateTime.fromMillisecondsSinceEpoch(1795340000 * 1000);
      await first.markChannelRead(_nails, at: left);
      await first.markChannelRead(_nails, thread: '8', at: left.add(const Duration(minutes: 5)));
      first.dispose();

      final again = boot();
      await again.boot();
      expect(again.channelReadAt(_nails), left);
      expect(again.channelReadAt(_nails, thread: '8'), left.add(const Duration(minutes: 5)));
      expect(again.channelReadAt((host: 'devbox', session: 'pi', channel: 'other')), isNull);
      expect(again.channelReadAt((host: 'devbox', session: 'work', channel: 'nails')), isNull,
          reason: 'the same board name on another session is another channel');
      again.dispose();
    });

    test('the oldest times go past what the phone keeps', () {
      var reads = const <String, int>{};
      for (var i = 0; i < channelReadsKept + 5; i++) {
        reads = withChannelRead(reads, 'k$i', 1000 + i);
      }
      expect(reads, hasLength(channelReadsKept));
      expect(reads.containsKey('k0'), isFalse);
      expect(reads['k${channelReadsKept + 4}'], 1000 + channelReadsKept + 4);
    });
  });
}
