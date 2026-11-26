import 'dart:convert';
import 'dart:io';

import 'package:agent_terminal/app.dart';
import 'package:agent_terminal/native/fake_at_native.dart';
import 'package:agent_terminal/pairing/pair_store.dart';
import 'package:agent_terminal/pairing/saved_pairing.dart';
import 'package:agent_terminal/proto/messages.dart';
import 'package:agent_terminal/screen_awake.dart';
import 'package:agent_terminal/state/settings.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'support/fake_gateway.dart';

const _welcome =
    r'{"type":"welcome","proto":1,"host":"devbox","session":"pi","mirror_argv":["redil","mirror","{pane}"]}';

const _fleet =
    '{"type":"fleet","revision":3,"workspaces":[{"id":"w17","label":"nails","repo":"nails",'
    '"linked_worktree":false,"path":"/home/aguxez/workspace/nails","panes":['
    '{"id":"w17:p38","tab":1,"kind":{"kind":"agent","harness":{"name":"hermes"},"status":"working",'
    '"completion_seq":1,"state_change_seq":1},"title":"","size":{"cols":120,"rows":40},"seen":true,'
    '"member":{"lead":true}}],"channel":{"id":"nails","on_hold":0,"in_play":1}}]}';

/// Forty messages, so the log scrolls and where it is read is something to keep.
final _channel = jsonEncode({
  'type': 'channel',
  'channel': 'nails',
  'from': 0,
  'entries': [
    for (var n = 1; n <= 40; n++)
      {
        'kind': 'message',
        'id': '$n',
        'by': {'kind': 'agent', 'pane': 'w17:p38', 'profile': 'hermes'},
        'at': 1795340000 + n * 60,
        'text': 'Update $n from the lead.',
      },
  ],
});

final class _Light implements ScreenLight {
  @override
  Future<void> keepOn({required bool on}) async {}
}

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

/// Plugins the app asks at start, which a test host does not have.
void _stubPlugins(WidgetTester tester) {
  final messenger = tester.binding.defaultBinaryMessenger;
  final folder = Directory.systemTemp.createTempSync('channel-land-');
  const channels = ['com.llfbandit.app_links/messages', 'plugins.flutter.io/path_provider'];
  for (final channel in channels) {
    messenger.setMockMethodCallHandler(MethodChannel(channel), (_) async => folder.path);
  }
  final links = EventChannel('com.llfbandit.app_links/events');
  messenger.setMockStreamHandler(links, MockStreamHandler.inline(onListen: (_, _) {}));
  addTearDown(() {
    messenger.setMockStreamHandler(links, null);
    for (final channel in channels) {
      messenger.setMockMethodCallHandler(MethodChannel(channel), null);
    }
    folder.deleteSync(recursive: true);
  });
}

/// The shade's platform side, absent in a test: every call the app makes
/// through the plugin resolves to nothing, as on a platform with no shade.
final class _NoShade extends FlutterLocalNotificationsPlatform {}

void main() {
  setUp(() => FlutterLocalNotificationsPlatform.instance = _NoShade());

  testWidgets('the channel keeps its draft, its scroll and its watch when the swipe lands it on its route', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(412, 915);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    _stubPlugins(tester);

    final gw = await tester.runAsync(() => FakeGateway.start(welcomeLine: _welcome, fleetLine: _fleet));
    gw!.channelFor = (_) => [_channel];
    final native = FakeAtNative(forwardTarget: ('127.0.0.1', gw.port));
    addTearDown(() async {
      native.dispose();
      await gw.stop();
    });
    await tester.pumpWidget(
      AgentTerminalApp(
        native: native,
        pairStore: MemoryPairStore(_pairing(gw.port)),
        settingsStore: MemorySettingsStore(),
        screenLight: _Light(),
      ),
    );
    Future<void> until(bool Function() done) async {
      for (var i = 0; i < 100 && !done(); i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
        await tester.pump();
      }
    }

    await until(() => find.text('nails').evaluate().isNotEmpty);
    expect(find.text('nails'), findsOneWidget, reason: 'Home lists the workspace with a channel');

    final row = tester.getCenter(find.text('nails'));
    final finger = await tester.startGesture(Offset(380, row.dy));
    for (var i = 0; i < 10; i++) {
      await finger.moveBy(const Offset(-20, 0));
      await tester.pump(const Duration(milliseconds: 16));
    }
    await until(() => find.textContaining('Update').evaluate().isNotEmpty);
    expect(find.byType(TextField), findsOneWidget, reason: 'the channel is in the overlay under the finger');

    await tester.enterText(find.byType(TextField), 'half a thought');
    // The log is the longest scroller on screen; ask again after landing, not the position held from before.
    ScrollPosition log() => tester
        .stateList<ScrollableState>(find.byType(Scrollable))
        .map((s) => s.position)
        .reduce((a, b) => a.maxScrollExtent >= b.maxScrollExtent ? a : b);
    await tester.dragFrom(const Offset(350, 400), const Offset(0, 300));
    await tester.pump();
    final read = log().pixels;
    expect(read, greaterThan(0));
    // The link's first redial re-sends the watch; let it finish so only landing can add one.
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 400)));
    final watching = gw.received.whereType<WatchChannel>().length;

    await finger.up();
    await tester.pumpAndSettle();

    expect(find.byType(TextField), findsOneWidget, reason: 'one channel, on its route now');
    expect(tester.widget<TextField>(find.byType(TextField)).controller!.text, 'half a thought');
    expect(log().pixels, read, reason: 'the log is where it was read');
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 200)));
    expect(gw.received.whereType<WatchChannel>(), hasLength(watching), reason: 'no second watch');
    expect(gw.received.whereType<UnwatchChannel>(), isEmpty, reason: 'and none let go in between');
  });
}
