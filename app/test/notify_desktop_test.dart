import 'dart:io';

import 'package:redil/app.dart';
import 'package:redil/native/fake_at_native.dart';
import 'package:redil/notify/actions.dart';
import 'package:redil/notify/key.dart';
import 'package:redil/notify/permission.dart';
import 'package:redil/notify/post.dart';
import 'package:redil/notify/registrar.dart';
import 'package:redil/pairing/pair_store.dart';
import 'package:redil/proto/messages.dart';
import 'package:redil/state/settings.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/app_harness.dart';
import 'support/fake_gateway.dart';
import 'support/notifications.dart';
import 'support/screen_helpers.dart';
import 'support/sealed.dart';

const _channel = MethodChannel('dexterous.com/flutter/local_notifications');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('only a phone has a push service', () {
    expect(pushPlatformFor(TargetPlatform.android), PushPlatform.android);
    expect(pushPlatformFor(TargetPlatform.iOS), PushPlatform.ios);
    for (final desktop in [TargetPlatform.macOS, TargetPlatform.linux, TargetPlatform.windows]) {
      expect(pushPlatformFor(desktop), PushPlatform.desktop);
    }
  });

  testWidgets('a note the host sends down the link is posted like a pushed one', (tester) async {
    phone(tester);
    stubPlugins(tester);
    final keys = MemoryNotificationKeyStore();
    final envelope = await tester.runAsync(() async => sealNote(askedNoteJson(), await keys.read()));
    final gw = await tester.runAsync(FakeGateway.start);
    gw!.registerFor = (register) => [
          '{"type":"push_registered","request":${register.request}}',
          '{"type":"push","envelope":$envelope}',
        ];
    final native = FakeAtNative(forwardTarget: ('127.0.0.1', gw.port));
    addTearDown(() async {
      native.dispose();
      await gw.stop();
    });
    final shade = FakePoster();
    await tester.pumpWidget(RedilApp(
      native: native,
      pairStore: MemoryPairStore(pairing(gw.port)),
      settingsStore: MemorySettingsStore(),
      screenLight: TestLight(),
      notificationKeys: keys,
      pushTokens: const LinkPushTokens(),
      poster: shade,
    ));
    for (var i = 0; i < 100 && shade.plans.isEmpty; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      await tester.pump();
    }
    expect(tester.takeException(), anyOf(isNull, isA<SocketException>()));
    expect(shade.plans.map((plan) => plan.title), ['claude needs you']);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 30));
  });

  group('on a Mac', () {
    late List<MethodCall> calls;
    late List<Map<String, Object?>> delivered;
    late bool allowed;

    setUp(() {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      MacOSFlutterLocalNotificationsPlugin.registerWith();
      calls = [];
      delivered = [];
      allowed = false;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(_channel, (call) async {
        calls.add(call);
        return switch (call.method) {
          'getActiveNotifications' => delivered,
          'getNotificationAppLaunchDetails' => <String, Object?>{'notificationLaunchedApp': false},
          'initialize' => true,
          'checkPermissions' => <String, Object?>{'isEnabled': allowed},
          'requestPermissions' => allowed,
          _ => null,
        };
      });
    });

    tearDown(() {
      debugDefaultTargetPlatformOverride = null;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(_channel, null);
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

    Iterable<MethodCall> of(String method) => calls.where((call) => call.method == method);

    test('a posted note is known by its episode and cancelled by its id', () async {
      final poster = PluginPoster();
      final note = plan(7);
      await poster.show(note);
      expect(await poster.shownEpisode(note.id), 7);
      await poster.cancel(note.id);
      expect(of('cancel').single.arguments, note.id);
      expect(await poster.shownEpisode(note.id), isNull);
    });

    test('a note from an earlier run is read off what the Mac still shows', () async {
      final note = plan(7);
      delivered = [{'id': note.id, 'payload': note.payload}];
      expect(await PluginPoster().shownEpisode(note.id), 7);
    });

    test('a note that replaces one already posted does not alert again', () async {
      final poster = PluginPoster();
      await poster.show(plan(7));
      await poster.show(plan(8));
      final sounds = [for (final call in of('show')) ((call.arguments as Map)['platformSpecifics'] as Map)['presentSound']];
      expect(sounds, [isNot(false), false]);
    });

    test('a tap opens the agent the note is about', () async {
      final poster = PluginPoster();
      final tapped = expectLater(poster.taps, emits(isA<NotifyPayload>().having((p) => p.pane, 'pane', 'w1:p1')));
      await poster.init();
      await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.handlePlatformMessage(
        _channel.name,
        const StandardMethodCodec().encodeMethodCall(
          MethodCall('didReceiveNotificationResponse', {'notificationId': 1, 'notificationResponseType': 0, 'payload': plan(7).payload}),
        ),
        (_) {},
      );
      await tapped;
    });

    test('permission is read and asked through the Mac plugin', () async {
      final permission = AppNotifications();
      expect(await permission.refresh(), NotificationPermissionStatus.blocked);
      allowed = true;
      expect(await permission.request(), NotificationPermissionStatus.allowed);
      expect(of('requestPermissions').single.arguments, containsPair('alert', true));
    });

    test('the blocked row asks before it opens the system page, which only a refusal needs', () async {
      final permission = AppNotifications();
      await permission.openSettings();
      expect(of('openAppNotificationSettings'), hasLength(1));
      calls.clear();
      allowed = true;
      await permission.openSettings();
      expect(of('requestPermissions'), hasLength(1));
      expect(of('openAppNotificationSettings'), isEmpty);
    });
  });
}
