import 'package:agent_terminal/notify/actions.dart';
import 'package:agent_terminal/notify/background.dart';
import 'package:agent_terminal/notify/post.dart';
import 'package:agent_terminal/proto/messages.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';

/// The real poster over a stand-in for the plugin's platform channel: the
/// plugin hands back no payload for a posted note, which a fake poster hid.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('dexterous.com/flutter/local_notifications');
  late List<MethodCall> calls;
  late List<Map<String, Object?>> shade;

  setUp(() {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    AndroidFlutterLocalNotificationsPlugin.registerWith();
    calls = [];
    shade = [];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      switch (call.method) {
        case 'getActiveNotifications':
          return shade;
        case 'getNotificationAppLaunchDetails':
          return <String, Object?>{'notificationLaunchedApp': false};
        case 'initialize':
          return true;
        default:
          return null;
      }
    });
  });

  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, null);
  });

  NotificationPlan plan(int episode) => planForAsked(
        AskedNote(
          host: 'devbox',
          session: 'pi',
          at: 1,
          harness: Harness.fromJson({'name': 'hermes'}),
          agent: 'hermes 01',
          place: 'scratch › tab 1',
          question: Question(pane: 'w1:p1', episode: episode, text: 'Run this command?', kind: const ApproveQuestion('ls')),
        ),
        answerWhileLocked: true,
      );

  Object? tagOf(MethodCall call) => ((call.arguments as Map)['platformSpecifics'] as Map)['tag'];

  test("a note carries its episode in its tag, since the shade gives back no payload", () async {
    final poster = PluginPoster(answerHandler: notifyActionMain);
    await poster.show(plan(7));
    expect(tagOf(calls.firstWhere((call) => call.method == 'show')), 'episode:7');
  });

  test('a process that posted nothing reads the episode on the shade from the tag', () async {
    final poster = PluginPoster(answerHandler: notifyActionMain);
    final id = plan(7).id;
    shade = [{'id': id, 'tag': 'episode:7'}];
    expect(await poster.shownEpisode(id), 7);
    expect(await poster.shownEpisode(id + 1), isNull);
  });

  test('clearing a note cancels it under the tag it was posted with', () async {
    final poster = PluginPoster(answerHandler: notifyActionMain);
    final id = plan(7).id;
    shade = [{'id': id, 'tag': 'episode:7'}];
    await poster.cancel(id);
    final cancel = calls.firstWhere((call) => call.method == 'cancel');
    expect((cancel.arguments as Map)['id'], id);
    expect((cancel.arguments as Map)['tag'], 'episode:7');
  });

  test('a question under a new episode replaces the old note quietly instead of sitting beside it', () async {
    final poster = PluginPoster(answerHandler: notifyActionMain);
    final next = plan(8);
    shade = [{'id': next.id, 'tag': 'episode:7'}];
    await poster.show(next);
    final shown = calls.firstWhere((call) => call.method == 'show');
    expect(tagOf(shown), 'episode:8');
    expect(((shown.arguments as Map)['platformSpecifics'] as Map)['silent'], isTrue);
    expect(calls.where((call) => call.method == 'cancel' && (call.arguments as Map)['tag'] == 'episode:7'), hasLength(1));
  });
}
