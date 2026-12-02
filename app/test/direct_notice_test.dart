import 'dart:io';

import 'package:agent_terminal/proto/json.dart';
import 'package:agent_terminal/proto/messages.dart';
import 'package:agent_terminal/state/app_state.dart';
import 'package:agent_terminal/state/derive.dart';
import 'package:flutter_test/flutter_test.dart';

/// Decision CN: a message to a worker is told to its goal's lead.
void main() {
  Map<String, Object?> pane(String id, String harness, Map<String, Object?> member) => {
        'id': id,
        'tab': 1,
        'kind': {'kind': 'agent', 'harness': {'name': harness}, 'status': 'idle', 'completion_seq': 0, 'state_change_seq': 1},
        'title': '',
        'size': null,
        'seen': true,
        'member': member,
      };

  AppState on(AppState state, ServerMsg msg) => reduce(state, ServerEvent(msg));

  AppState team() => on(
        const AppState(),
        ServerMsg.fromJson({
          'type': 'fleet',
          'revision': 1,
          'workspaces': [
            {
              'id': 'w1',
              'label': 'nails',
              'repo': 'nails',
              'linked_worktree': false,
              'panes': [
                pane('t2', 'hermes', {'lead': true, 'goal': '23'}),
                pane('t4', 'codex', {'worker_of': 't2', 'goal': '23', 'tells': 't2'}),
              ],
            },
          ],
        }),
      );

  LeadNoticeMsg notice(String id, String text, int at, [Map<String, Object?> state = const {'kind': 'telling'}]) =>
      ServerMsg.fromJson({
        'type': 'lead_notice',
        'id': id,
        'pane': 't4',
        'at': at,
        'text': text,
        'goal': '23',
        'task': '25',
        'lead': 't2',
        'lead_name': 'hermes 01',
        'state': state,
      }) as LeadNoticeMsg;

  YouTurn you(String text, int at, {bool queued = false}) =>
      YouTurn(text: text, at: queued ? null : at, answered: false, queued: queued);

  AppState turns(AppState state, List<Turn> list) => on(state, TurnsMsg(pane: 't4', from: 0, turns: list));

  test('the fixtures decode a notice in each state, the goal line and the retry', () {
    final lines = [
      for (final line in File('../fixtures/proto/messages.jsonl').readAsLinesSync())
        if (line.trim().isNotEmpty) jsonObject(line),
    ];
    final notices = [
      for (final line in lines)
        if (line['type'] == 'lead_notice') (ServerMsg.fromJson(line) as LeadNoticeMsg).notice,
    ];
    expect(notices.map((n) => n.state.runtimeType), [NoticeTelling, NoticeTold, NoticeFailed]);
    expect(notices.first.lead, isNull);
    expect(notices.last.text, 'Send it at 09:00,\nnot 24 h before.');
    final logs = [
      for (final line in lines)
        if (line['type'] == 'channel') ...(ServerMsg.fromJson(line) as ChannelMsg).entries,
    ];
    final wrote = logs.whereType<ChannelHost>().map((entry) => entry.did).whereType<HostWrote>().single;
    expect((wrote.goal, wrote.task, wrote.worker, wrote.name), ('23', '25', 't4', 'codex 01'));
    expect(goalEntries(logs, '23').whereType<ChannelHost>(), isEmpty);
    expect(goalEntries(logs, '23', writes: true).whereType<ChannelHost>().single.did, same(wrote));
    expect(goalEntries(logs, '22', writes: true).whereType<ChannelHost>(), isEmpty);
    final retry = ClientMsg.fromJson(lines.firstWhere((l) => l['type'] == 'tell_lead')) as TellLeadMsg;
    expect(retry.notice, '18c2-0');
  });

  test('a pane says its goal and who is told, and a lead tells nobody', () {
    final state = team();
    final ear = leadToTell(state, 't4')!;
    expect((ear.goal, ear.lead, ear.name), ('23', 't2', 'hermes 01'));
    expect(leadToTell(state, 't2'), isNull);
    expect(state.paneById('t2')!.member!.goal, '23');
  });

  test('a notice is about your message, waiting or stored, and its later state replaces it', () {
    var state = promptSent(team(), 't4', 'use sqlite', 1000, id: 7);
    state = on(state, notice('a', 'use sqlite', 1003));
    var marks = directNotices(state, 't4');
    expect(marks.pending[7]?.state, isA<NoticeTelling>());
    expect(marks.turns, isEmpty);

    state = turns(state, [you('use sqlite', 400), const AgentTurn(text: 'ok', complete: true), you('use sqlite', 1003)]);
    expect(state.pending, isEmpty);
    state = on(state, notice('a', 'use sqlite', 1003, {'kind': 'told'}));
    marks = directNotices(state, 't4');
    expect(marks.turns.keys, [2], reason: 'not the same words said long before');
    expect(marks.turns[2]?.state, isA<NoticeTold>());
    expect(noticeLead(state, marks.turns[2]!), 'hermes 01');
    expect(state.notices, hasLength(1));
  });

  test('identical messages take their notices in order, a queued one by its head', () {
    var state = turns(team(), [you('continue', 1000), you('continue', 1060), you('and then run the whole…', 0, queued: true)]);
    state = on(state, notice('b', 'continue', 1060, {'kind': 'failed', 'reason': 'no lead'}));
    state = on(state, notice('a', 'continue', 1000, {'kind': 'told'}));
    state = on(state, notice('c', 'and then run the whole suite', 1070));
    final marks = directNotices(state, 't4');
    expect({for (final MapEntry(:key, :value) in marks.turns.entries) key: value.id}, {0: 'a', 1: 'b', 2: 'c'});
  });

  test('a prompt that failed to send takes no notice', () {
    var state = promptSent(team(), 't4', 'stop', 1000, id: 7);
    state = sendFailed(state, 7, 'blocked');
    state = on(state, notice('a', 'stop', 1000));
    expect(directNotices(state, 't4').pending, isEmpty);
  });

  test('a closed pane takes its notices with it', () {
    var state = on(team(), notice('a', 'x', 1000));
    state = on(state, const GoneMsg(revision: 2, pane: 't4'));
    expect(state.notices, isEmpty);
  });
}
