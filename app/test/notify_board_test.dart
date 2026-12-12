/// Every board event that needs the person reaching the phone (goal #5061):
/// the Android channels the notes land in, what the lock screen shows of each
/// kind, and notes from several channels and hosts that must not replace one
/// another.
library;

import 'package:redil/notify/actions.dart';
import 'package:redil/notify/inbox.dart';
import 'package:redil/notify/key.dart';
import 'package:redil/notify/post.dart';
import 'package:redil/proto/messages.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/notifications.dart';

HeldNote _held({String host = 'devbox', String channel = 'nails', String task = '6', bool goal = false}) => HeldNote(
      host: host,
      session: 'pi',
      at: 1,
      channel: channel,
      task: task,
      goal: goal,
      harness: const HermesHarness(),
      agent: 'hermes-8',
      place: '$channel › #$task',
      text: 'commit it?',
    );

HoldLiftedNote _lift({String host = 'devbox', String channel = 'nails', String task = '6'}) =>
    HoldLiftedNote(host: host, session: 'pi', at: 2, channel: channel, task: task);

GoalFailedNote _goalFailed({String host = 'devbox', String channel = 'nails', String goal = '30'}) => GoalFailedNote(
      host: host,
      session: 'pi',
      at: 3,
      channel: channel,
      goal: goal,
      agent: 'hermes-3',
      place: '$channel › #$goal',
      reason: 'tests failed',
    );

GoalDoneNote _goalDone({String channel = 'nails', String goal = '31'}) => GoalDoneNote(
      host: 'devbox',
      session: 'pi',
      at: 4,
      channel: channel,
      goal: goal,
      agent: 'claude-4',
      place: '$channel › #$goal',
      result: 'merged: a note when a goal is done.',
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const plugin = MethodChannel('dexterous.com/flutter/local_notifications');

  group('the Android channels', () {
    late List<MethodCall> calls;

    setUp(() {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      AndroidFlutterLocalNotificationsPlugin.registerWith();
      calls = [];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(plugin, (call) async {
        calls.add(call);
        return switch (call.method) {
          'getActiveNotifications' => <Object?>[],
          'getNotificationAppLaunchDetails' => <String, Object?>{'notificationLaunchedApp': false},
          'initialize' => true,
          _ => null,
        };
      });
    });

    tearDown(() {
      debugDefaultTargetPlatformOverride = null;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(plugin, null);
    });

    test("each kind has a channel named as the host names it on the wire, so a note lands in its own", () {
      expect(notifyChannels.keys.toSet(), NotifyKind.values.toSet());
      // `NotifyKind::as_str` in crates/proto: the word on the wire is the channel's id
      const wire = {
        NotifyKind.approvals: 'approvals',
        NotifyKind.questions: 'questions',
        NotifyKind.secrets: 'secrets',
        NotifyKind.failed: 'failed',
        NotifyKind.holds: 'holds',
        NotifyKind.done: 'done',
      };
      expect(wire.keys.toSet(), NotifyKind.values.toSet());
      for (final kind in NotifyKind.values) {
        expect(notifyChannels[kind]!.id, wire[kind], reason: '$kind');
        expect(kind.name, wire[kind], reason: 'the registration carries the name');
      }
      expect(notifyChannels.values.map((channel) => channel.id).toSet(), hasLength(NotifyKind.values.length));
    });

    test('startup creates one channel per kind, heads-up, holds included', () async {
      await PluginPoster().ensureChannels();
      final made = {
        for (final call in calls.where((call) => call.method == 'createNotificationChannel'))
          (call.arguments as Map)['id']: (call.arguments as Map)['importance'],
      };
      expect(made.keys.toSet(), NotifyKind.values.map((kind) => notifyChannels[kind]!.id).toSet());
      expect(made.values.toSet(), {Importance.high.value}, reason: 'a need that waits on a person is heads-up');
    });

    test('the lock screen hides a password, holds a command back, and shows the rest (AL)', () async {
      final poster = PluginPoster();
      final secret = planForAsked(
        AskedNote(
          host: 'devbox',
          session: 'pi',
          at: 1,
          harness: const HermesHarness(),
          agent: 'hermes 01',
          place: 'nails › tab 1',
          question: const Question(pane: 'w1:p1', episode: 1, text: 'Password:', kind: SecretQuestion(need: 'your sudo password', lines: [])),
        ),
        answerWhileLocked: true,
      );
      await poster.show(secret);
      await poster.show(planFor(_held(), answerWhileLocked: true)!);
      await poster.show(planFor(_goalFailed(), answerWhileLocked: true)!);
      final shown = calls.where((call) => call.method == 'show').map((call) => ((call.arguments as Map)['platformSpecifics'] as Map)).toList();
      Object? visibility(String channel) => shown.firstWhere((details) => details['channelId'] == channel)['visibility'];
      expect(visibility('secrets'), NotificationVisibility.secret.index);
      expect(visibility('holds'), NotificationVisibility.public.index);
      expect(visibility('failed'), NotificationVisibility.public.index);
      expect(visibilityFor(NotifyKind.approvals), NotificationVisibility.private);
    });
  });

  group('several channels and hosts', () {
    late FakePoster poster;
    late NotifyInbox inbox;

    setUp(() async {
      poster = FakePoster();
      inbox = NotifyInbox(keys: MemoryNotificationKeyStore(await newNotificationKeyPair()), poster: poster, answerWhileLocked: () => true);
    });

    int idOf(NotificationPlan? plan) => plan!.id;

    test('one task number in two channels is two notes, and clearing one leaves the other', () async {
      await inbox.apply(_held(channel: 'nails'));
      await inbox.apply(_held(channel: 'screens'));
      expect(poster.plans.map(idOf).toSet(), hasLength(2));
      await inbox.apply(_lift(channel: 'nails'));
      expect(poster.cancelled, [poster.plans.first.id]);
    });

    test('one channel on two hosts is two notes, each in its own group', () async {
      await inbox.apply(_held(host: 'devbox'));
      await inbox.apply(_held(host: 'laptop'));
      expect(poster.plans.map(idOf).toSet(), hasLength(2));
      expect(poster.plans.map((plan) => plan.groupKey).toSet(), hasLength(2));
      await inbox.apply(_lift(host: 'laptop'));
      expect(poster.cancelled, [poster.plans.last.id]);
    });

    test('a hold, a failed goal and a question that share a number never share an id', () async {
      await inbox.apply(_held(channel: 'nails', task: '30'));
      await inbox.apply(_goalFailed(channel: 'nails', goal: '30'));
      await inbox.apply(_goalFailed(channel: 'screens', goal: '30'));
      await inbox.apply(_goalFailed(host: 'laptop', channel: 'nails', goal: '30'));
      expect(poster.plans.map(idOf).toSet(), hasLength(4));
    });

    test('a goal that fails while on hold keeps its failure when the lift arrives after it', () async {
      await inbox.apply(_held(channel: 'nails', task: '30', goal: true));
      await inbox.apply(_goalFailed(channel: 'nails', goal: '30'));
      await inbox.apply(_lift(channel: 'nails', task: '30'));
      final failed = poster.plans.last;
      expect(poster.cancelled, isNot(contains(failed.id)), reason: 'the lift clears the hold, not the failure');
      expect(poster.cancelled, [poster.plans.first.id]);
    });

    test('a done goal reads as the design draws it, under its own kind and id', () {
      final plan = planFor(_goalDone(), answerWhileLocked: true)!;
      expect((plan.title, plan.body), ('#31 done', 'claude-4 · nails › #31\nmerged: a note when a goal is done.'));
      expect((plan.kind, plan.channel.id), (NotifyKind.done, 'done'));
      expect(plan.actions, isEmpty);
      expect(plan.tile, isNull);
      final ids = {
        plan.id,
        planFor(_goalFailed(goal: '31'), answerWhileLocked: true)!.id,
        planFor(_held(task: '31'), answerWhileLocked: true)!.id,
      };
      expect(ids, hasLength(3));
      final tapped = NotifyPayload.tryDecode(plan.payload)!;
      expect((tapped.kind, tapped.channel, tapped.task), (NotifyKind.done, 'nails', '31'));
    });

    test('a tap on a hold or a failed goal opens that channel at that task', () async {
      for (final plan in [planFor(_held(task: '6'), answerWhileLocked: false)!, planFor(_goalFailed(goal: '30'), answerWhileLocked: false)!]) {
        final tapped = NotifyPayload.tryDecode(plan.payload)!;
        expect((tapped.host, tapped.session, tapped.channel), ('devbox', 'pi', 'nails'));
        expect(tapped.task, plan.kind == NotifyKind.holds ? '6' : '30');
      }
    });
  });
}
