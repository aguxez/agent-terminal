/// What a push from Firebase becomes: the data message's one string is the
/// sealed envelope, and the inbox does the rest. Firebase itself is not
/// reachable from a test, so the seam is the data map a message carries.
library;

import 'package:agent_terminal/notify/actions.dart';
import 'package:agent_terminal/notify/fcm.dart';
import 'package:agent_terminal/notify/inbox.dart';
import 'package:agent_terminal/notify/key.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/notifications.dart';
import 'support/sealed.dart';

void main() {
  late NotificationKeyPair phone;
  late FakePoster poster;

  NotifyInbox newInbox() => NotifyInbox(
        keys: MemoryNotificationKeyStore(phone),
        poster: poster,
        answerWhileLocked: () => true,
      );

  setUp(() async {
    phone = await newNotificationKeyPair();
    poster = FakePoster();
  });

  test('a build with no Firebase project has no options, so no token and no registration', () {
    expect(firebaseOptions(), isNull);
  });

  test('the envelope is the data message\'s one string, and nothing else counts', () {
    expect(envelopeOf({'envelope': '{"v":1}'}), '{"v":1}');
    expect(envelopeOf({'envelope': ''}), isNull);
    expect(envelopeOf({'envelope': 3}), isNull);
    expect(envelopeOf({'title': 'x', 'body': 'y'}), isNull);
  });

  test('a sealed payload fed as a data message posts the note', () async {
    final inbox = newInbox();
    await receiveFcm(inbox, {'envelope': await sealNote(askedNoteJson(), phone)});

    final plan = poster.plans.single;
    expect(plan.channel.id, 'approvals');
    expect(plan.actions.map((a) => a.id), ['deny', 'allow']);
    expect(NotifyPayload.tryDecode(plan.payload)!.host, 'devbox');
    expect(NotifyPayload.tryDecode(plan.payload)!.session, 'pi');
  });

  test('a message with no envelope posts nothing', () async {
    await receiveFcm(newInbox(), {'note': 'asked'});
    expect(poster.plans, isEmpty);
  });

  test('a message sealed for another phone posts nothing', () async {
    final other = await newNotificationKeyPair();
    await receiveFcm(newInbox(), {'envelope': await sealNote(askedNoteJson(), other)});
    expect(poster.plans, isEmpty);
  });

  test('a resolution reaching a process that posted nothing clears the note the shade holds', () async {
    final id = notificationIdFor('w1:p1', host: 'devbox', session: 'pi');
    // The ask was posted by an earlier isolate: this inbox has never heard of it.
    poster.shown[id] = 40;

    await receiveFcm(newInbox(), {'envelope': await sealNote(resolvedNoteJson(), phone)});

    expect(poster.cancelled, [id]);
  });

  test('a resolution of an older episode leaves the newer question the shade holds', () async {
    final id = notificationIdFor('w1:p1', host: 'devbox', session: 'pi');
    poster.shown[id] = 41;

    await receiveFcm(newInbox(), {'envelope': await sealNote(resolvedNoteJson(), phone)});

    expect(poster.cancelled, isEmpty);
  });

  test('a resolution for a pane the shade does not show clears nothing', () async {
    await receiveFcm(newInbox(), {'envelope': await sealNote(resolvedNoteJson(), phone)});
    expect(poster.cancelled, isEmpty);
  });
}
