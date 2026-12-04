import 'package:agent_terminal/proto/messages.dart';
import 'package:agent_terminal/state/app_state.dart';
import 'package:agent_terminal/state/derive.dart';
import 'package:flutter_test/flutter_test.dart';

AppState _say(AppState state, ServerMsg msg) => reduce(state, ServerEvent(msg));

const _hold = Hold(
  by: AgentAuthor(pane: 'w1:p1', profile: 'claude-1'),
  text: 'which db?',
);

const _task = ChannelTask(
  id: '30',
  by: YouAuthor(),
  at: 1762880000,
  title: 'migrate',
  state: TaskState.blocked,
  hold: _hold,
);

const _goal = ChannelGoal(
  id: '23',
  by: YouAuthor(),
  at: 1762880000,
  text: 'ship the digest',
  state: TaskState.working,
  tasks: 1,
);

AppState _channel() => _say(
  const AppState(connection: Connection.live),
  const ChannelMsg(channel: 'nails', from: 0, entries: [_goal, _task]),
);

ChannelEntry _entry(AppState state, String id) => state.channels['nails']!.entries.firstWhere(
  (e) => e is ChannelTask && e.id == id || e is ChannelGoal && e.id == id,
);

Hold? _holdOf(AppState state) => (_entry(state, '30') as ChannelTask).hold;

Iterable<HoldResume> _pending(AppState state) => state.mutations.of<HoldResume>().where((resume) => !resume.acked);

ChannelGoal _goalOf(AppState state) => _entry(state, '23') as ChannelGoal;

FleetMsg _fleet(int revision, String status) => ServerMsg.fromJson({
  'type': 'fleet',
  'revision': revision,
  'workspaces': [
    {
      'id': 'w1',
      'label': 'nails',
      'repo': 'nails',
      'linked_worktree': false,
      'panes': [
        {
          'id': 'p',
          'tab': 1,
          'kind': {'kind': 'agent', 'harness': {'name': 'hermes'}, 'status': status, 'completion_seq': 0, 'state_change_seq': 1},
          'title': '',
          'size': null,
          'seen': true,
        },
      ],
    },
  ],
}) as FleetMsg;

LeadNoticeMsg _notice(String id, Map<String, Object?> state) => ServerMsg.fromJson({
  'type': 'lead_notice',
  'id': id,
  'pane': 'p',
  'at': 1762880000,
  'text': 'use sqlite',
  'goal': '23',
  'task': '25',
  'lead': 't2',
  'lead_name': 'hermes 01',
  'state': state,
}) as LeadNoticeMsg;

const _failed = {'kind': 'failed', 'reason': 'no lead'};

void main() {
  group('a stop', () {
    final working = _say(const AppState(connection: Connection.live), _fleet(1, 'working'));
    AppState sent() => stopSent(working, 'p', id: 1);

    test('reads the agent not working at once; the host state keeps it', () {
      final state = sent();
      expect(state.paneById('p')?.status, AgentStatus.working);
      final view = viewOf(state);
      expect(view.paneById('p')?.status, AgentStatus.idle);
      expect(viewOf(state.copyWith(refused: 'x')).workspaces, same(view.workspaces));
    });

    test('settled once the host shows it not working, or the pane gone', () {
      expect(_say(sent(), _fleet(2, 'working')).mutations.isEmpty, isFalse);
      expect(_say(sent(), _fleet(2, 'idle')).mutations.isEmpty, isTrue);
      expect(_say(sent(), _fleet(2, 'blocked')).mutations.isEmpty, isTrue);
      expect(_say(sent(), const GoneMsg(revision: 2, pane: 'p')).mutations.isEmpty, isTrue);
    });

    test('a dropped link or its patience running out reads it working again', () {
      final dropped = reduce(sent(), const ConnectionEvent(Connection.reconnecting));
      expect(viewOf(dropped).paneById('p')?.status, AgentStatus.working);
      expect(viewOf(patienceLapsed(sent(), 1)).paneById('p')?.status, AgentStatus.working);
    });

    test('a refusal of something else leaves it drawn', () {
      expect(viewOf(_say(sent(), const RefusedMsg('no'))).paneById('p')?.status, AgentStatus.idle);
    });
  });

  group('telling the lead again', () {
    final failed = _say(const AppState(connection: Connection.live), _notice('a', _failed));
    AppState sent() => tellSent(failed, 'a', id: 1);

    test('draws the notice as being told at once; the host state keeps the failure', () {
      final state = sent();
      expect(state.notices['a']?.state, isA<NoticeFailed>());
      final view = viewOf(state);
      expect(view.notices['a']?.state, isA<NoticeTelling>());
      expect(leadHeard(view, view.notices['a']), isNull);
      expect(viewOf(state.copyWith(refused: 'x')).notices, same(view.notices));
    });

    test('settled once the host shows the notice no longer failed', () {
      expect(_say(sent(), _notice('a', _failed)).mutations.isEmpty, isFalse);
      expect(_say(sent(), _notice('a', {'kind': 'telling'})).mutations.isEmpty, isTrue);
      expect(_say(sent(), _notice('a', {'kind': 'told'})).mutations.isEmpty, isTrue);
    });

    test('a refusal, a dropped link or its patience running out brings the failed line back', () {
      for (final back in [
        _say(sent(), const RefusedMsg('that notice did not fail')),
        reduce(sent(), const ConnectionEvent(Connection.reconnecting)),
        patienceLapsed(sent(), 1),
      ]) {
        expect(viewOf(back).notices['a']?.state, isA<NoticeFailed>());
      }
    });

    test('a bare refusal with two tells in flight rolls back neither', () {
      final two = tellSent(_say(sent(), _notice('b', _failed)), 'b', id: 2);
      expect(_say(two, const RefusedMsg('no')).mutations.of<TellSent>(), hasLength(2));
    });
  });

  group('an answer', () {
    const question = Question(pane: 'p', episode: 4, text: 'run it?', kind: ApproveQuestion('ls'));
    final asked = _say(const AppState(connection: Connection.live), const AskedMsg(question));
    AppState sent() => answerSent(asked, const AnswerMsg(pane: 'p', episode: 4, answer: AllowAnswer()), id: 1);

    test('hides its question in the view at once; the host state keeps it', () {
      expect(sent().questions['p'], isNotNull);
      expect(viewOf(sent()).questions['p'], isNull);
    });

    test('resolved settles it', () {
      expect(_say(sent(), const ResolvedMsg(pane: 'p', episode: 4)).mutations.isEmpty, isTrue);
    });

    test('a refusal, a dropped link or its patience running out shows the question again', () {
      expect(viewOf(_say(sent(), const RefusedMsg('stale episode'))).questions['p'], isNotNull);
      expect(viewOf(reduce(sent(), const ConnectionEvent(Connection.reconnecting))).questions['p'], isNotNull);
      expect(viewOf(patienceLapsed(sent(), 1)).questions['p'], isNotNull);
    });
  });

  group('a hold lifted with no words', () {
    AppState sent() => resumeSent(_channel(), const HoldResume(request: 2, channel: 'nails', task: '30'));

    test('reads answered at once; the log the host sent does not', () {
      expect(_holdOf(sent())?.answered, isFalse);
      expect(_holdOf(viewOf(sent()))?.answered, isTrue);
      expect(_pending(sent()).map((resume) => resume.channel), ['nails']);
    });

    test('refused: the hold is open again and the reason stays', () {
      final state = _say(sent(), const ResumeFailedMsg(request: 2, reason: 'board down'));
      expect(_holdOf(viewOf(state))?.answered, isFalse);
      expect(_pending(state).single.failure, 'board down');
    });

    test('resumed: it keeps drawing until the log shows the hold lifted', () {
      var state = _say(sent(), const ResumedMsg(2));
      expect(_pending(state), isEmpty);
      expect(_holdOf(viewOf(state))?.answered, isTrue);
      const lifted = ChannelTask(
        id: '30',
        by: YouAuthor(),
        at: 1762880000,
        title: 'migrate',
        state: TaskState.working,
        hold: Hold(
          by: AgentAuthor(pane: 'w1:p1', profile: 'claude-1'),
          text: 'which db?',
          answered: true,
        ),
      );
      state = _say(state, const ChannelMsg(channel: 'nails', from: 0, entries: [_goal, lifted]));
      expect(state.mutations.isEmpty, isTrue);
    });

    test('a reply that resumes draws the hold answered too, until it fails', () {
      final state = postSent(
        _channel(),
        const PendingPost(request: 5, channel: 'nails', text: 'postgres', thread: '30', resume: true),
      );
      expect(_holdOf(viewOf(state))?.answered, isTrue);
      final failed = _say(state, const PostFailedMsg(request: 5, reason: 'no'));
      expect(_holdOf(viewOf(failed))?.answered, isFalse);
      expect(viewOf(failed).posts[5]?.delivery, Delivery.failed, reason: 'the block stays with its retry');
    });

    test('another slice changing hands the view the same log', () {
      final server = sent();
      final before = viewOf(server);
      final after = viewOf(_say(server, const WorkingMsg(pane: 'p', busy: Busy(verb: 'thinking'))));
      expect(identical(after.channels['nails'], before.channels['nails']), isTrue);
    });
  });

  group('closing a goal', () {
    AppState sent() => closeGoalSent(_channel(), const GoalClose(request: 3, channel: 'nails', goal: '23'));

    test('reads canceled, by you, at once', () {
      expect(_goalOf(sent()).state, TaskState.working);
      expect(_goalOf(viewOf(sent())).state, TaskState.canceled);
      expect(_goalOf(viewOf(sent())).closed, isA<GoalClosedByYou>());
    });

    test('refused: the goal runs again in the view', () {
      final state = _say(sent(), const CloseGoalFailedMsg(request: 3, reason: 'no goal 23'));
      expect(_goalOf(viewOf(state)).state, TaskState.working);
      expect(state.closes['23']?.failure, 'no goal 23');
    });

    test('closed: canceled until the feed says so, then settled', () {
      var state = _say(sent(), const GoalClosedMsg(3));
      expect(state.closes, isEmpty);
      expect(_goalOf(viewOf(state)).state, TaskState.canceled);
      state = reduce(state, const ConnectionEvent(Connection.reconnecting));
      expect(_goalOf(viewOf(state)).state, TaskState.canceled, reason: 'the host took it');
      const ended = ChannelGoal(
        id: '23',
        by: YouAuthor(),
        at: 1762880000,
        text: 'ship the digest',
        state: TaskState.canceled,
        tasks: 1,
      );
      state = _say(state, const ChannelMsg(channel: 'nails', from: 0, entries: [ended, _task]));
      expect(state.mutations.isEmpty, isTrue);
    });
  });

  group('a channel setting', () {
    const host = RoleSetting(choice: RoleChoice(harness: 'hermes'));
    const codex = RoleChoice(
      harness: 'codex',
      model: HarnessModel(id: 'gpt-5'),
    );
    final read = _say(
      const AppState(connection: Connection.live),
      const ChannelSettingsMsg(channel: 'nails', lead: host, workers: host),
    );
    AppState sent() =>
        roleSetSent(read, const RoleSet(request: 4, channel: 'nails', role: AgentRole.lead, choice: codex));

    test('reads as current at once', () {
      expect(sent().channelRoles['nails']?.lead.choice.harness, 'hermes');
      expect(viewOf(sent()).channelRoles['nails']?.lead.choice.harness, 'codex');
      expect(viewOf(sent()).channelRoles['nails']?.workers.choice.harness, 'hermes');
    });

    test('refused: the old setting is current again', () {
      final state = _say(sent(), const SetChannelSettingsFailedMsg(request: 4, reason: 'no gpt-5'));
      expect(viewOf(state).channelRoles['nails']?.lead.choice.harness, 'hermes');
      expect(state.roleSet?.failure, 'no gpt-5');
    });

    test('taken, it draws until the fresh settings come, then goes', () {
      var state = _say(sent(), const ChannelSettingsSetMsg(4));
      expect(state.roleSet, isNull);
      expect(viewOf(state).channelRoles['nails']?.lead.choice.harness, 'codex');
      state = _say(
        state,
        const ChannelSettingsMsg(
          channel: 'nails',
          lead: RoleSetting(choice: codex, own: true),
          workers: host,
        ),
      );
      expect(state.mutations.isEmpty, isTrue);
    });
  });

  test('an opened agent that the link dropped on stays, to be sent again', () {
    const opened = Opened(id: 1, pane: 'p', completionSeq: 3);
    expect(opened.dropped(), same(opened));
  });
}
