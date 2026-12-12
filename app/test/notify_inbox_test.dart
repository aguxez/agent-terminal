/// The consumer every push receiver hands a sealed note to: it posts what the
/// note says, replaces it when it moves on, and clears it when it is done.
library;

import 'package:redil/notify/actions.dart';
import 'package:redil/notify/inbox.dart';
import 'package:redil/notify/key.dart';
import 'package:redil/proto/messages.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/notifications.dart';
import 'support/sealed.dart';

void main() {
  late NotificationKeyPair phone;
  late FakePoster poster;
  late bool answerWhileLocked;
  late NotifyInbox inbox;

  setUp(() async {
    phone = await newNotificationKeyPair();
    poster = FakePoster();
    answerWhileLocked = true;
    inbox = NotifyInbox(
      keys: MemoryNotificationKeyStore(phone),
      poster: poster,
      answerWhileLocked: () => answerWhileLocked,
    );
  });

  test('a sealed question is posted on its pane, with its buttons', () async {
    await inbox.receive(await sealNote(askedNoteJson(), phone));

    final plan = poster.plans.single;
    expect(plan.id, notificationIdFor('w1:p1', host: 'devbox', session: 'pi'));
    expect(plan.channel.id, 'approvals');
    expect(plan.actions.map((a) => a.id), ['deny', 'allow']);
    expect(NotifyPayload.tryDecode(plan.payload)!.episode, 40);
    expect(inbox.waiting.single.question.pane, 'w1:p1');
  });

  test('a note that does not open posts nothing at all', () async {
    final other = await newNotificationKeyPair();
    await inbox.receive(await sealNote(askedNoteJson(), other));
    expect(poster.plans, isEmpty);
    expect(inbox.waiting, isEmpty);
  });

  test('a resolution clears the note the pane shows', () async {
    await inbox.receive(await sealNote(askedNoteJson(), phone));
    await inbox.receive(await sealNote(resolvedNoteJson(), phone));

    expect(poster.cancelled, [notificationIdFor('w1:p1', host: 'devbox', session: 'pi')]);
    expect(inbox.waiting, isEmpty);
  });

  test('a resolution of an older episode leaves a newer question on the shade', () async {
    await inbox.receive(await sealNote(askedNoteJson(episode: 41), phone));
    await inbox.receive(await sealNote(resolvedNoteJson(episode: 40), phone));

    expect(poster.cancelled, isEmpty);
    expect(inbox.waiting.single.question.episode, 41);
  });

  test('flipping Answer while locked posts the waiting notes again', () async {
    await inbox.receive(await sealNote(askedNoteJson(), phone));
    expect(poster.plans.single.actions, isNotEmpty);

    answerWhileLocked = false;
    await inbox.answerWhileLockedChanged();

    expect(poster.plans, hasLength(2));
    expect(poster.plans.last.id, notificationIdFor('w1:p1', host: 'devbox', session: 'pi'));
    expect(poster.plans.last.actions, isEmpty, reason: 'no button answers once it is off');
  });

  test('forgetting the pairing drops every note', () async {
    await inbox.receive(await sealNote(askedNoteJson(), phone));
    await inbox.forget();

    expect(poster.cancelAlls, 1);
    expect(inbox.waiting, isEmpty);
  });

  test('a failed turn is posted and leaves no question behind', () async {
    await inbox.receive(await sealNote(askedNoteJson(), phone));
    await inbox.receive(await sealNote({
      'note': 'failed',
      'host': 'devbox',
      'session': 'pi',
      'at': DateTime.now().millisecondsSinceEpoch ~/ 1000,
      'harness': {'name': 'hermes'},
      'agent': 'hermes 03',
      'place': 'nails › tab 2',
      'pane': 'w1:p1',
      'text': 'No API key for provider zai.',
    }, phone));

    expect(poster.plans.last.kind, NotifyKind.failed);
    expect(inbox.waiting, isEmpty);
  });

  test('the same pane id on two hosts is two notes, and resolving one leaves the other', () async {
    await inbox.receive(await sealNote(askedNoteJson(), phone));
    await inbox.receive(await sealNote(askedNoteJson(host: 'otherbox'), phone));
    expect(poster.plans.map((plan) => plan.id).toSet(), hasLength(2), reason: 'neither replaced the other');
    expect(inbox.waiting, hasLength(2));

    await inbox.receive(await sealNote(resolvedNoteJson(host: 'otherbox'), phone));

    expect(poster.cancelled, [notificationIdFor('w1:p1', host: 'otherbox', session: 'pi')]);
    expect(inbox.waiting.single.host, 'devbox');
  });

  test('a host that leaves takes its notes and no other host\'s', () async {
    await inbox.receive(await sealNote(askedNoteJson(), phone));
    await inbox.receive(await sealNote(askedNoteJson(host: 'otherbox'), phone));

    await inbox.forgetHost('otherbox');

    expect(poster.cancelled, [notificationIdFor('w1:p1', host: 'otherbox', session: 'pi')]);
    expect(inbox.waiting.single.host, 'devbox');
  });

  test('a note sealed long ago is a replay and posts nothing', () async {
    final old = DateTime.now().subtract(noteMaxAge + const Duration(minutes: 1)).millisecondsSinceEpoch ~/ 1000;
    await inbox.receive(await sealNote(askedNoteJson(at: old), phone));

    expect(poster.plans, isEmpty);
    expect(inbox.waiting, isEmpty);
  });

  test('a note sealed in the future is not news either', () async {
    final ahead = DateTime.now().add(noteMaxAhead + const Duration(minutes: 1)).millisecondsSinceEpoch ~/ 1000;
    await inbox.receive(await sealNote(askedNoteJson(at: ahead), phone));

    expect(poster.plans, isEmpty);
  });

  test('the same envelope handed over twice posts once', () async {
    final envelope = await sealNote(askedNoteJson(), phone);
    await inbox.receive(envelope);
    await inbox.receive(envelope);

    expect(poster.plans, hasLength(1));
  });

  test('a stale resolution does not clear a note', () async {
    await inbox.receive(await sealNote(askedNoteJson(), phone));
    final old = DateTime.now().subtract(noteMaxAge + const Duration(minutes: 1)).millisecondsSinceEpoch ~/ 1000;
    await inbox.receive(await sealNote(resolvedNoteJson(at: old), phone));

    expect(poster.cancelled, isEmpty);
    expect(inbox.waiting, hasLength(1));
  });

  group('channel holds and failed goals (goal #1488 redraw)', () {
    final at = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    HeldNote held({int at0 = 0}) => HeldNote(
          host: 'devbox',
          session: 'pi',
          at: at + at0,
          channel: 'nails',
          task: '6',
          goal: false,
          harness: const HermesHarness(),
          agent: 'hermes-8',
          place: 'nails › #6',
          text: 'commit it?',
        );
    final id = notificationIdFor(holdSubject('nails', '6'), host: 'devbox', session: 'pi');

    test('a hold posts, and its lift clears it', () async {
      await inbox.apply(held());
      expect(poster.plans.single.id, id);
      await inbox.apply(HoldLiftedNote(host: 'devbox', session: 'pi', at: at, channel: 'nails', task: '6'));
      expect(poster.cancelled, [id]);
    });

    test('flipping Answer while locked posts a hold again with the buttons it allows now', () async {
      await inbox.apply(held());
      answerWhileLocked = false;
      await inbox.answerWhileLockedChanged();
      expect(poster.plans.last.id, id);
      expect(poster.plans.last.actions, isEmpty);
    });

    test("forgetting a host takes its holds off the shade", () async {
      await inbox.apply(held());
      await inbox.forgetHost('devbox');
      expect(poster.cancelled, [id]);
    });

    test('a failed goal posts under Failed turns', () async {
      await inbox.apply(GoalFailedNote(host: 'devbox', session: 'pi', at: at, channel: 'nails', goal: '30', agent: 'hermes-3', place: 'nails › #30', reason: 'tests failed'));
      expect(poster.plans.single.title, '#30 failed');
      expect(poster.plans.single.channel.id, 'failed');
    });

    test('a done goal posts under Finished goals', () async {
      await inbox.apply(GoalDoneNote(host: 'devbox', session: 'pi', at: at, channel: 'nails', goal: '31', agent: null, place: 'nails › #31', result: null));
      expect(poster.plans.single.title, '#31 done');
      expect(poster.plans.single.body, 'nails › #31');
      expect(poster.plans.single.channel.id, 'done');
    });
  });
}
