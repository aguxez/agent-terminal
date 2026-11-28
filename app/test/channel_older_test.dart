import 'dart:convert';
import 'dart:typed_data';

import 'package:agent_terminal/app_controller.dart';
import 'package:agent_terminal/design/tokens.dart';
import 'package:agent_terminal/native/fake_at_native.dart';
import 'package:agent_terminal/pairing/pair_store.dart';
import 'package:agent_terminal/pairing/saved_pairing.dart';
import 'package:agent_terminal/proto/json.dart';
import 'package:agent_terminal/proto/messages.dart';
import 'package:agent_terminal/screens/channel.dart';
import 'package:agent_terminal/state/app_state.dart';
import 'package:agent_terminal/state/settings.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'support/fake_gateway.dart';

const _welcome =
    r'{"type":"welcome","proto":1,"host":"devbox","session":"pi","mirror_argv":["redil","mirror","{pane}"]}';

/// nails: hermes 01 leads.
const _fleet = '{"type":"fleet","revision":3,"workspaces":[{"id":"w17","label":"nails","repo":"nails",'
    '"linked_worktree":false,"path":"/home/aguxez/workspace/nails","panes":['
    '{"id":"w17:p38","tab":1,"kind":{"kind":"agent","harness":{"name":"hermes"},"status":"working",'
    '"completion_seq":2,"state_change_seq":4},"title":"Lead","size":{"cols":120,"rows":40},"seen":true,"member":{"lead":true}}'
    '],"channel":{"id":"nails","on_hold":0,"in_play":0}}]}';

/// 21 Nov 2026, 10:00 local time.
final _day = DateTime(2026, 11, 21, 10).millisecondsSinceEpoch ~/ 1000;

Map<String, Object?> _lead(int n) => {
      'kind': 'message',
      'id': '$n',
      'by': {'kind': 'agent', 'pane': 'w17:p38', 'profile': 'hermes'},
      'at': _day + n * 60,
      'text': 'Update $n from the lead.',
    };

List<Map<String, Object?>> _leads(int from, int to) => [for (var n = from; n <= to; n++) _lead(n)];

String _channel(List<Map<String, Object?>> entries, {int from = 0, bool start = false}) => jsonEncode({
      'type': 'channel',
      'channel': 'nails',
      'from': from,
      'entries': entries,
      if (start) 'start': true,
    });

String _older(String before, List<Map<String, Object?>> entries, {bool start = false}) => jsonEncode({
      'type': 'channel_older',
      'channel': 'nails',
      'before': before,
      'entries': entries,
      if (start) 'start': true,
    });

String _olderFailed(String before) => jsonEncode({
      'type': 'channel_older_failed',
      'channel': 'nails',
      'before': before,
      'reason': 'the board did not answer',
    });

AppState _apply(AppState state, String line) => reduce(state, ServerEvent(ServerMsg.fromJson(jsonObject(line))));

AppState _state(String channel) {
  var state = _apply(const AppState(), _welcome);
  state = _apply(state, _fleet);
  state = _apply(state, channel);
  return reduce(state, ConnectionEvent(Connection.live));
}

List<String> _ids(AppState state) => [
      for (final entry in state.channelById('nails')!.held)
        switch (entry) {
          ChannelMessage(:final id) => id,
          ChannelTask(:final id) => id,
          ChannelGoal(:final id) => id,
          ChannelHost() || ChannelUnknown() => 'host',
        },
    ];

Widget _screen(AppState state, {VoidCallback? onReadOlder, VoidCallback? onRetryOlder}) => MaterialApp(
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
          onResume: (_) => true,
          onRetryPost: (_) {},
          onDeletePost: (_) {},
          onRetry: () {},
          pickFiles: () async => null,
          pickMedia: (_, _) async => null,
          onReadOlder: onReadOlder,
          onRetryOlder: onRetryOlder,
        ),
      ),
    );

void _phone(WidgetTester tester) {
  tester.view.physicalSize = const Size(412, 915);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
}

ScrollPosition _log(WidgetTester tester) =>
    tester.state<ScrollableState>(find.byType(Scrollable).first).position;

SavedPairing _pairing(int port) => SavedPairing(
      host: 'devbox',
      addr: '127.0.0.1:7322',
      serverKey: 'k4qDUOVAGX3xoOykwJQ2+Jc+kOuvNuCK+obw4QIrpMA=',
      session: 'pi',
      gatewayPort: port,
      deviceKeyPkcs8: Uint8List.fromList(List<int>.filled(32, 7)),
      devicePublicKey: 'ZmFrZQ==',
      clientId: 'client',
      deviceName: 'Pixel',
      pairedAt: DateTime.now(),
    );

Future<void> _until(bool Function() done, {int ms = 3000}) async {
  final end = DateTime.now().add(Duration(milliseconds: ms));
  while (!done()) {
    if (DateTime.now().isAfter(end)) throw StateError('condition not met in ${ms}ms');
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

void main() {
  group('the log keeps older pages (decision BN)', () {
    test('an older page goes above what is held, and the next one comes before it', () {
      var state = _state(_channel(_leads(501, 503)));
      expect(state.channelById('nails')!.oldestId, '501');
      state = _apply(state, _older('501', _leads(1, 500)));
      expect(_ids(state).first, '1');
      expect(_ids(state).last, '503');
      expect(state.channelById('nails')!.oldestId, '1');
      expect(state.channelById('nails')!.start, isFalse);
    });

    test('an answer for a page the log no longer starts at changes nothing', () {
      final state = _state(_channel(_leads(501, 503)));
      expect(_apply(state, _older('400', _leads(1, 3))), same(state));
      expect(_apply(state, _olderFailed('400')), same(state));
    });

    test('a host batch keeps its own indexes: from counts in the newest page only', () {
      var state = _state(_channel(_leads(501, 503)));
      state = _apply(state, _older('501', _leads(498, 500)));
      state = _apply(state, _channel([_lead(504)], from: 3));
      expect(_ids(state), ['498', '499', '500', '501', '502', '503', '504']);
    });

    test('the newest window slides: what fell out of it joins the older pages', () {
      var state = _state(_channel(_leads(3, 5)));
      state = _apply(state, _older('3', _leads(1, 2), start: true));
      state = _apply(state, _channel(_leads(4, 6)));
      expect(_ids(state), ['1', '2', '3', '4', '5', '6']);
      expect(state.channelById('nails')!.start, isTrue);
    });

    test('a window that no longer meets what was held drops the older pages', () {
      var state = _state(_channel(_leads(3, 5)));
      state = _apply(state, _older('3', _leads(1, 2), start: true));
      state = _apply(state, _channel(_leads(900, 902)));
      expect(_ids(state), ['900', '901', '902']);
      expect(state.channelById('nails')!.start, isFalse, reason: 'a gap lies between, so the start is not held');
    });

    test('a failure holds until the page is asked for again', () {
      var state = _state(_channel(_leads(501, 503)));
      state = _apply(state, _olderFailed('501'));
      expect(state.channelById('nails')!.olderFailure, isNotNull);
      state = olderRetried(state, 'nails');
      expect(state.channelById('nails')!.olderFailure, isNull);
    });
  });

  group('the top of a channel (decision BN)', () {
    testWidgets('reading to the top asks for the page before, and it lands without moving what you read',
        (tester) async {
      _phone(tester);
      var asked = 0;
      var state = _state(_channel(_leads(501, 540)));
      await tester.pumpWidget(_screen(state, onReadOlder: () => asked += 1));
      await tester.pumpAndSettle();
      expect(asked, 0, reason: 'the log opens at its end, far from the top');

      // A reader's scroll: one the code makes keeps following the end.
      await tester.fling(find.byType(CustomScrollView).first, const Offset(0, 8000), 6000);
      await tester.pumpAndSettle();
      expect(_log(tester).pixels, 0);
      expect(asked, greaterThan(0), reason: 'the controller asks once per oldest message');
      final askedAtTop = asked;
      final reading = find.text('Update 501 from the lead.');
      final top = tester.getTopLeft(reading).dy;

      state = _apply(state, _older('501', _leads(461, 500)));
      await tester.pumpWidget(_screen(state, onReadOlder: () => asked += 1));
      await tester.pump();
      expect(tester.getTopLeft(reading).dy, top, reason: 'the page landed above the message you were reading');
      expect(_log(tester).pixels - _log(tester).minScrollExtent, greaterThan(1000));
      expect(asked, askedAtTop, reason: 'far from the new top, nothing more is asked');
      expect(find.textContaining('the channel starts here'), findsNothing);
    });

    testWidgets('a channel shorter than a page draws where it starts, and asks for nothing', (tester) async {
      _phone(tester);
      var asked = 0;
      await tester.pumpWidget(_screen(_state(_channel(_leads(1, 3), start: true)), onReadOlder: () => asked += 1));
      await tester.pumpAndSettle();
      expect(find.text('the channel starts here · 21 Nov'), findsOneWidget);
      expect(asked, 1, reason: 'the screen asks; the controller knows the start is held');
    });

    testWidgets('a page that did not load says so, and retry asks again', (tester) async {
      _phone(tester);
      var retried = 0;
      var state = _state(_channel(_leads(501, 503)));
      state = _apply(state, _olderFailed('501'));
      await tester.pumpWidget(_screen(state, onRetryOlder: () => retried += 1));
      await tester.pumpAndSettle();
      expect(find.text("earlier messages didn't load · "), findsOneWidget);
      await tester.tap(find.text('retry'));
      expect(retried, 1);
      expect(find.textContaining('the channel starts here'), findsNothing);
    });
  });

  group('the controller asks the host (decision BN)', () {
    test('once per oldest message, never past the start, and again on retry', () async {
      final gw = await FakeGateway.start(welcomeLine: _welcome, fleetLine: _fleet);
      final native = FakeAtNative(forwardTarget: ('127.0.0.1', gw.port));
      final controller = AppController(
        native: native,
        pairStore: MemoryPairStore(_pairing(gw.port)),
        settingsStore: MemorySettingsStore(),
      );
      gw.channelFor = (_) => [_channel(_leads(501, 503))];
      var answer = (ReadOlder read) => [_olderFailed(read.before)];
      gw.olderFor = (read) => answer(read);
      await controller.boot();
      await _until(() => controller.state.connection == Connection.live && controller.state.hasFleet);
      await Future<void>.delayed(const Duration(milliseconds: 200));
      await _until(() => controller.state.connection == Connection.live);
      controller.watchChannel('nails');
      await _until(() => controller.state.channelById('nails')?.entries.isNotEmpty ?? false);

      controller.readOlder('nails');
      controller.readOlder('nails');
      await _until(() => controller.state.channelById('nails')?.olderFailure != null);
      controller.readOlder('nails');
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(gw.received.whereType<ReadOlder>().map((r) => r.before), ['501'], reason: 'a failed page waits for retry');

      answer = (read) => [_older(read.before, _leads(1, 500), start: true)];
      controller.retryOlder('nails');
      await _until(() => controller.state.channelById('nails')?.start ?? false);
      controller.readOlder('nails');
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(gw.received.whereType<ReadOlder>().map((r) => r.before), ['501', '501']);

      controller.dispose();
      native.dispose();
      await gw.stop();
    });
  });
}

