import 'package:redil/notify/actions.dart';
import 'package:redil/notify/background.dart';
import 'package:redil/notify/post.dart';
import 'package:redil/proto/messages.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';

AskedNote asked({
  required QuestionKind kind,
  String pane = 'w1:p1',
  int episode = 12,
  String text = 'Allow this command?',
  String harness = 'claude',
  String agent = 'claude 01',
  String place = 'screens › tab 1',
}) =>
    AskedNote(
      host: 'devbox',
      session: 'pi',
      at: 1,
      harness: Harness.fromJson({'name': harness}),
      agent: agent,
      place: place,
      question: Question(pane: pane, episode: episode, text: text, kind: kind),
    );

void main() {
  test('an approval carries Deny then Allow, and its command as a third line', () {
    final plan = planFor(
      asked(kind: const ApproveQuestion('git push origin feat/zen-notify')),
      answerWhileLocked: true,
    )!;
    expect(plan.actions.map((a) => a.label), ['Deny', 'Allow']);
    expect(plan.actions.map((a) => a.id), ['deny', 'allow']);
    expect(plan.title, 'claude needs you');
    expect(plan.subtitle, 'claude 01 · screens › tab 1');
    expect(plan.body, 'claude 01 · screens › tab 1\nAllow this command?', reason: 'the agent and place lead the message (goal #1488 redraw)');
    expect(plan.bigText, 'claude 01 · screens › tab 1\nAllow this command?\ngit push origin feat/zen-notify');
    expect(plan.channel.id, 'approvals');
    expect(plan.tile, 'claude');
  });

  test("Hermes's question text already holds the command, so the expanded shade shows it once", () {
    final plan = planFor(
      asked(
        kind: const ApproveQuestion('chmod -R 777\n/srv/datos'),
        text: 'Run this command?\n\nchmod -R 777 /srv/datos',
        harness: 'hermes',
        agent: 'hermes 01',
      ),
      answerWhileLocked: true,
    )!;
    expect(plan.bigText, plan.body);
    expect('/srv/datos'.allMatches(plan.bigText), hasLength(1));
  });

  test('without Answer while locked no button answers, and only openers remain', () {
    final approval = planFor(asked(kind: const ApproveQuestion('ls')), answerWhileLocked: false)!;
    expect(approval.actions, isEmpty);

    final text = planFor(asked(kind: const TextQuestion()), answerWhileLocked: false)!;
    expect(text.actions, isEmpty);

    final choose = planFor(
      asked(kind: const ChooseQuestion(['main', 'release'])),
      answerWhileLocked: false,
    )!;
    expect(choose.actions.map((a) => a.label), ['Choose…']);
    expect(choose.actions.single.opensApp, isTrue);

    final secret = planFor(
      asked(kind: const SecretQuestion(need: 'your sudo password', lines: ['[sudo] password for aguxez'])),
      answerWhileLocked: false,
    )!;
    expect(secret.actions.map((a) => a.label), ['Type it']);
    expect(secret.actions.single.answers, isFalse);
  });

  test('two short options leave room for Choose…; three fill the row; more go behind it', () {
    expect(
      planFor(asked(kind: const ChooseQuestion(['main', 'release'])), answerWhileLocked: true)!
          .actions
          .map((a) => a.label),
      ['main', 'release', 'Choose…'],
    );
    expect(
      planFor(asked(kind: const ChooseQuestion(['main', 'release', 'dev'])), answerWhileLocked: true)!
          .actions
          .map((a) => a.label),
      ['main', 'release', 'dev'],
    );
    expect(
      planFor(
        asked(kind: const ChooseQuestion(['main', 'release', 'dev', 'hotfix'])),
        answerWhileLocked: true,
      )!
          .actions
          .map((a) => a.label),
      ['Choose…'],
    );
  });

  test('an option longer than 20 characters goes behind Choose…', () {
    const long = 'the release branch but only for the web client';
    expect(
      planFor(asked(kind: const ChooseQuestion(['main', long])), answerWhileLocked: true)!
          .actions
          .map((a) => a.label),
      ['Choose…'],
    );
    // Exactly the cap still fits a button.
    const exact = 'abcdefghijklmnopqrst';
    expect(
      planFor(asked(kind: const ChooseQuestion([exact])), answerWhileLocked: true)!
          .actions
          .map((a) => a.label),
      ['abcdefghijklmnopqrst', 'Choose…'],
    );
  });

  test('a free text question is one inline reply action', () {
    final plan = planFor(asked(kind: const TextQuestion(), text: 'What should the new endpoint be called?'), answerWhileLocked: true)!;
    expect(plan.actions.single.collectText, isTrue);
    expect(plan.actions.single.verb, NotifyVerb.reply);
    expect(plan.channel.id, 'questions');
    expect(plan.body, 'claude 01 · screens › tab 1\nWhat should the new endpoint be called?');
  });

  test('a secret names its need without the harness\'s "your"', () {
    final plan = planFor(
      asked(
        kind: const SecretQuestion(need: 'your sudo password', lines: ['[sudo] password for aguxez']),
        text: '',
      ),
      answerWhileLocked: true,
    )!;
    expect(plan.title, 'claude needs a sudo password');
    expect(plan.body, 'claude 01 · screens › tab 1\n[sudo] password for aguxez');
    expect(plan.bigText, 'claude 01 · screens › tab 1\n[sudo] password for aguxez');
    expect(plan.channel.id, 'secrets');
    expect(plan.actions.single.label, 'Type it');
    expect(plan.actions.single.answers, isFalse);
  });

  test('an unreadable question says so and carries no buttons', () {
    final plan = planFor(
      asked(kind: const UnreadableQuestion(['some tail line']), text: ''),
      answerWhileLocked: true,
    )!;
    expect(plan.actions, isEmpty);
    expect(plan.body, "claude 01 · screens › tab 1\nIts question couldn't be read. Open it to see the pane.");
  });

  test('a failed turn has its own channel, its reason, and no buttons', () {
    final plan = planFor(
      FailedNote(
        host: 'devbox',
        session: 'pi',
        at: 1,
        harness: const HermesHarness(),
        agent: 'hermes 03',
        place: 'nails › tab 2',
        pane: 'w4:p1',
        text: 'No API key for provider zai.',
      ),
      answerWhileLocked: true,
    )!;
    expect(plan.title, 'hermes stopped with an error');
    expect(plan.body, 'hermes 03 · nails › tab 2\nNo API key for provider zai.');
    expect(plan.actions, isEmpty);
    expect(plan.channel.id, 'failed');
    expect(NotifyPayload.tryDecode(plan.payload)!.groupKey, groupKeyFor('devbox', 'pi'));
  });

  test('a resolved note posts nothing', () {
    expect(planFor(const ResolvedNote(host: 'devbox', session: 'pi', at: 1, pane: 'w1:p1', episode: 12), answerWhileLocked: true), isNull);
  });

  test('the notification id is stable per pane, host and session, and clear of the summary', () {
    int id(String pane, {String host = 'devbox', String session = 'pi'}) =>
        notificationIdFor(pane, host: host, session: session);
    final a = id('w1:p1');
    expect(id('w1:p1'), a);
    expect(id('w1:p2'), isNot(a));
    expect(id('w12:p1'), isNot(a));
    expect(id('w1:p1', host: 'otherbox'), isNot(a), reason: 'two hosts both have a w1:p1');
    expect(id('w1:p1', session: 'at-test'), isNot(a), reason: 'and two sessions of one host do too');
    // Android request codes are `id * 16`: above 2^27 they overflow an int32.
    for (final pane in ['w1:p1', 'w1:p2', 'w12:p1', 'w99:p999', 'anything']) {
      expect(id(pane), lessThan(1 << 27), reason: pane);
    }
    expect(groupSummaryId, greaterThanOrEqualTo(1 << 27), reason: 'the summary stays out of the pane range');
  });

  test('the payload answers with the right Answer, and gives nothing for openers', () {
    final plan = planFor(
      asked(kind: const ChooseQuestion(['main', 'release'])),
      answerWhileLocked: true,
    )!;
    final target = NotifyPayload.tryDecode(plan.payload)!;
    expect(target.pane, 'w1:p1');
    expect(target.episode, 12);
    expect(target.options, ['main', 'release']);
    expect(target.notifyChannel.id, 'questions');
    expect(target.title, 'claude needs you');
    expect(target.host, 'devbox');
    expect(target.agent, 'claude 01');

    expect(target.answerFor('pick:1', null), isA<PickAnswer>());
    expect((target.answerFor('pick:1', null)! as PickAnswer).index, 1);
    expect(target.answerFor('pick:9', null), isNull, reason: 'an option the note never had');
    expect(target.answerFor('choose', null), isNull);
    expect(target.answerFor(null, null), isNull);
    expect(target.answerFor('allow', null), isA<AllowAnswer>());
    expect((target.answerFor('reply', 'yes please')! as ReplyAnswer).text, 'yes please');
    expect(target.answerFor('reply', ''), isNull);
    expect(target.answerFor('reply', '   '), isNull);
  });

  test('a note about a password never answers, whatever button it names', () {
    final plan = planFor(
      asked(kind: const SecretQuestion(need: 'your sudo password', lines: ['[sudo] password'])),
      answerWhileLocked: true,
    )!;
    final target = NotifyPayload.tryDecode(plan.payload)!;
    expect(target.kind, NotifyKind.secrets);
    for (final id in ['allow', 'deny', 'reply', 'pick:0']) {
      expect(target.answerFor(id, 'hunter2'), isNull, reason: id);
    }
  });

  test('a tap payload names its pane, and a broken one names nothing', () {
    expect(NotifyPayload.tryDecode('{"pane":"w1:p1","episode":3}'), isNull, reason: 'no kind and title');
    expect(NotifyPayload.tryDecode('{"pane":"w1:p1","kind":"questions","title":"claude needs you"}')!.pane, 'w1:p1');
    expect(NotifyPayload.tryDecode('{"pane":"","kind":"questions","title":"x"}')!.pane, '');
    expect(NotifyPayload.tryDecode('not json'), isNull);
    expect(NotifyPayload.tryDecode(null), isNull);
  });

  test('a payload survives a trip through JSON, episode and options included', () {
    const payload = NotifyPayload(
      pane: 'w1:p1',
      kind: NotifyKind.questions,
      title: 'claude needs you',
      episode: 7,
      harness: 'claude',
      agent: 'claude 01',
      host: 'devbox',
      options: ['main', 'release'],
    );
    final back = NotifyPayload.tryDecode(payload.encode())!;
    expect(back.toJson(), payload.toJson());
  });

  test('two waiting agents of one host get a summary naming both', () {
    final one = planFor(asked(kind: const ApproveQuestion('ls')), answerWhileLocked: true)!;
    final two = planFor(
      asked(kind: const TextQuestion(), pane: 'w2:p1', agent: 'codex 01', harness: 'codex'),
      answerWhileLocked: true,
    )!;
    expect(summaryFor([one]), isNull);
    final summary = summaryFor([one, two])!;
    expect(summary.title, '2 agents need you');
    expect(summary.subtitle, 'claude 01 · codex 01');
    expect(summary.groupKey, groupKeyFor('devbox', 'pi'));
  });

  test('the summary rides the newest note\'s channel', () {
    final approval = planFor(asked(kind: const ApproveQuestion('ls')), answerWhileLocked: true)!;
    final question = planFor(
      asked(kind: const TextQuestion(), pane: 'w2:p1', agent: 'codex 01', harness: 'codex'),
      answerWhileLocked: true,
    )!;
    expect(summaryFor([approval, question])!.channel.id, 'questions');
    expect(summaryFor([question, approval])!.channel.id, 'approvals');
  });

  test('a summary counts only the agents of one host', () {
    final here = planFor(asked(kind: const ApproveQuestion('ls')), answerWhileLocked: true)!;
    final elsewhere = planFor(
      FailedNote(
        host: 'otherbox',
        session: 'pi',
        at: 1,
        harness: const HermesHarness(),
        agent: 'hermes 01',
        place: 'nails › tab 1',
        pane: 'w9:p1',
        text: 'stopped',
      ),
      answerWhileLocked: true,
    )!;
    expect(summaryFor([here, elsewhere]), isNull, reason: 'one per host, and each host has one');
    final third = planFor(
      asked(kind: const TextQuestion(), pane: 'w3:p1', agent: 'codex 01', harness: 'codex'),
      answerWhileLocked: true,
    )!;
    final summary = summaryFor([here, elsewhere, third])!;
    expect(summary.count, 2);
    expect(summary.subtitle, 'claude 01 · codex 01');
  });

  test('the lock screen shows no password, no command, and the rest as posted', () {
    expect(visibilityFor(NotifyKind.secrets), NotificationVisibility.secret);
    expect(visibilityFor(NotifyKind.approvals), NotificationVisibility.private);
    expect(visibilityFor(NotifyKind.questions), NotificationVisibility.public);
    expect(visibilityFor(NotifyKind.failed), NotificationVisibility.public);
  });

  test('an action id is its verb and, for a pick, its option', () {
    expect(const NotifyActionId(NotifyVerb.allow).id, 'allow');
    expect(const NotifyActionId(NotifyVerb.pick, option: 2).id, 'pick:2');
    expect(NotifyActionId.parse('pick:2')!.option, 2);
    expect(NotifyActionId.parse('pick:two'), isNull);
    expect(NotifyActionId.parse('nonsense'), isNull);
    expect(NotifyActionId.parse(null), isNull);
  });

  test('an answer says what was sent', () {
    expect(said('allow', const []), '"Allow"');
    expect(said('deny', const []), '"Deny"');
    expect(said('reply', const []), 'your reply');
    expect(said('pick:1', const ['main', 'release']), '"release"');
    expect(said('pick:9', const ['main']), 'your answer');
    expect(said('nonsense', const []), 'your answer');
  });

  group('goal #1488 redraw', () {
    const held = HeldNote(
      host: 'devbox',
      session: 'pi',
      at: 1,
      channel: 'nails',
      task: '6',
      goal: false,
      harness: HermesHarness(),
      agent: 'hermes-8',
      place: 'nails › #6',
      text: 'Ship it behind a flag, or straight to main?',
    );

    test('a channel hold is its own kind with Resume then Reply, under the host and session (R1)', () {
      final plan = planFor(held, answerWhileLocked: true)!;
      expect(plan.kind, NotifyKind.holds);
      expect(plan.channel.id, 'holds');
      expect(plan.title, 'hermes needs you');
      expect(plan.subtitle, 'hermes-8 · nails › #6');
      expect(plan.body, 'hermes-8 · nails › #6\nShip it behind a flag, or straight to main?');
      expect(plan.actions.map((a) => a.label), ['Resume', 'Reply']);
      expect(plan.actions.last.collectText, isTrue);
      expect(plan.groupName, 'devbox [ pi ]');
      expect(plan.tile, 'hermes');
      final target = NotifyPayload.tryDecode(plan.payload)!;
      expect((target.channel, target.task), ('nails', '6'));
      expect(target.answerFor('resume', null), isNull, reason: 'a hold answers no episode');
    });

    test("a hold's buttons stand for Resume and a Reply with words, nothing else", () {
      final target = NotifyPayload.tryDecode(planFor(held, answerWhileLocked: true)!.payload)!;
      final resume = target.holdActionFor('resume', null)!;
      expect((resume.channel, resume.task, resume.reply), ('nails', '6', null));
      expect(target.holdActionFor('reply', '  main  ')!.reply, 'main');
      expect(target.holdActionFor('reply', '   '), isNull);
      expect(target.holdActionFor('allow', null), isNull);
    });

    test('without Answer while locked a hold has no buttons; a tap opens the channel', () {
      expect(planFor(held, answerWhileLocked: false)!.actions, isEmpty);
    });

    test('a hold and its lift share one id, clear of the panes', () {
      final plan = planFor(held, answerWhileLocked: true)!;
      expect(plan.id, notificationIdFor(holdSubject('nails', '6'), host: 'devbox', session: 'pi'));
      expect(plan.id, isNot(notificationIdFor('w1:p1', host: 'devbox', session: 'pi')));
      expect(planFor(const HoldLiftedNote(host: 'devbox', session: 'pi', at: 2, channel: 'nails', task: '6'), answerWhileLocked: true), isNull);
    });

    test('a failed goal reads "#30 failed" with its lead, place and reason, under Failed turns (R2)', () {
      final plan = planFor(
        const GoalFailedNote(
          host: 'devbox',
          session: 'pi',
          at: 1,
          channel: 'redil',
          goal: '30',
          agent: 'hermes-3',
          place: 'redil › #30',
          reason: "gave up: the voice lab host isn't reachable.",
        ),
        answerWhileLocked: true,
      )!;
      expect(plan.kind, NotifyKind.failed);
      expect(plan.title, '#30 failed');
      expect(plan.body, "hermes-3 · redil › #30\ngave up: the voice lab host isn't reachable.");
      expect(plan.actions, isEmpty);
    });

    test('a goal whose lead never started names only its place', () {
      final plan = planFor(
        const GoalFailedNote(host: 'devbox', session: 'pi', at: 1, channel: 'nails', goal: '31', agent: null, place: 'nails › #31', reason: null),
        answerWhileLocked: true,
      )!;
      expect(plan.subtitle, 'nails › #31');
      expect(plan.body, 'nails › #31');
    });

    test('Antigravity reads as "antigravity needs you" (R4)', () {
      expect(planFor(asked(kind: const ApproveQuestion(null), harness: 'agy', agent: 'antigravity 01'), answerWhileLocked: true)!.title,
          'antigravity needs you');
    });

    test('two sessions of one host are two groups, each named as the rail names it (R3)', () {
      expect(groupKeyFor('devbox', 'pi'), isNot(groupKeyFor('devbox', 'at-test')));
      expect(groupNameFor('devbox', 'pi'), 'devbox [ pi ]');
    });

    test('Settings lists Channel holds after Questions, with the redraw\'s words', () {
      expect(settingsKindOrder, [NotifyKind.approvals, NotifyKind.questions, NotifyKind.holds, NotifyKind.secrets, NotifyKind.failed, NotifyKind.done]);
      expect(settingsKindOrder.toSet(), NotifyKind.values.toSet(), reason: 'every kind has its row');
      expect(settingsCopyFor(NotifyKind.holds), (name: 'Channel holds', help: 'Tasks an agent holds for you.'));
      expect(settingsCopyFor(NotifyKind.failed).help, 'An agent or a goal failed.');
      expect(settingsCopyFor(NotifyKind.done), (name: 'Finished goals', help: 'A goal its lead completed.'));
    });
  });
}
