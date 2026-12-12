import 'dart:io';

import 'package:redil/proto/json.dart';
import 'package:redil/proto/messages.dart';
import 'package:redil/proto/pair.dart';
import 'package:redil/state/derive.dart';
import 'package:flutter_test/flutter_test.dart';

/// Every shape the Rust side puts on the wire, exactly as it emits it.
List<Map<String, Object?>> _fixtures() {
  final file = File('../fixtures/proto/messages.jsonl');
  if (!file.existsSync()) fail('fixtures not found at ${file.absolute.path}');
  return file
      .readAsLinesSync()
      .where((l) => l.trim().isNotEmpty)
      .map(jsonObject)
      .toList(growable: false);
}

void main() {
  final lines = _fixtures();

  test('the fixture file carries every shape', () {
    expect(lines, isNotEmpty);
    final types = lines.map((l) => l['type'] ?? l['v'] ?? l['result'] ?? l['token']).toSet();
    for (final expected in [
      'welcome', 'fleet', 'changed', 'gone', 'asked', 'resolved', 'turns', 'refused',
      'started', 'start_failed', 'terminated', 'terminate_failed', 'workspace_closed', 'close_workspace_failed', 'working', 'subagents', 'commands',
      'received', 'upload_failed', 'send_failed', 'workspace_created', 'create_workspace_failed',
      'worktree_created', 'create_worktree_failed', 'create_worktree',
      'hello', 'watch', 'unwatch', 'answer', 'send', 'upload', 'opened', 'start', 'start_lead', 'stop', 'terminate',
      'create_workspace', 'close_workspace', 'register_push', 'unregister_push', 'push_registered', 'push_failed', 'push', 'list_sessions', 'sessions',
      'channel', 'channel_failed', 'channel_older', 'channel_older_failed', 'read_older', 'posted', 'post_failed', 'resumed', 'resume_failed',
      'watch_channel', 'unwatch_channel', 'post', 'resume',
      'goal_closed', 'close_goal_failed', 'channel_settings', 'channel_settings_set', 'set_channel_settings_failed', 'models',
      'close_goal', 'read_channel_settings', 'set_channel_settings', 'read_models',
      'lead_notice', 'tell_lead',
      'canvas', 'canvas_acted', 'canvas_act_failed', 'goal_act', 'link_goals', 'add_note', 'edit_note', 'note_act', 'think',
      1, 'paired', 'expired',
    ]) {
      expect(types, contains(expected), reason: 'fixture set is missing $expected');
    }
  });

  group('server messages round-trip through the typed models', () {
    final server = lines.where((l) => l['type'] is String && _isServerType(l['type']!)).toList();

    for (final json in server) {
      test('${json['type']}', () {
        final msg = ServerMsg.fromJson(json);
        expect(msg.toJson(), equals(json));
      });
    }
  });

  group('client messages round-trip through the typed models', () {
    final client = lines.where((l) => l['type'] is String && !_isServerType(l['type']!)).toList();

    for (final json in client) {
      test('${json['type']}', () {
        final msg = ClientMsg.fromJson(json);
        expect(msg.toJson(), equals(json));
      });
    }
  });

  group('push notes round-trip through the typed models', () {
    // A client message may name a canvas `note`; a push note has no `type`.
    final notes = lines.where((l) => l['note'] is String && l['type'] == null).toList();

    test('every note is in the fixtures', () {
      expect(notes.map((n) => n['note']).toSet(), {'asked', 'resolved', 'failed', 'held', 'hold_lifted', 'goal_failed', 'goal_done'});
    });

    for (final json in notes) {
      test('${json['note']}', () {
        expect(PushNote.fromJson(json).toJson(), equals(json));
      });
    }

    test('envelope', () {
      final json = lines.firstWhere((l) => l.containsKey('epk'));
      expect(PushEnvelope.fromJson(json).toJson(), equals(json));
    });
  });

  group('pair shapes', () {
    test('PairCode', () {
      final json = lines.firstWhere((l) => l.containsKey('gateway_port'));
      expect(PairCode.fromJson(json).toJson(), equals(json));
    });

    test('PairRequest', () {
      final json = lines.firstWhere((l) => l.containsKey('device_name'));
      expect(PairRequest.fromJson(json).toJson(), equals(json));
    });

    for (final json in lines.where((l) => l.containsKey('result') && !l.containsKey('note'))) {
      test('PairResponse ${json['result']}', () {
        expect(PairResponse.fromJson(json).toJson(), equals(json));
      });
    }
  });

  test('the turns fixture decodes into typed turns', () {
    final json = lines.firstWhere((l) => l['type'] == 'turns');
    final msg = ServerMsg.fromJson(json) as TurnsMsg;
    expect(msg.from, 0);
    expect(msg.turns, hasLength(7));
    expect(msg.turns[0], isA<YouTurn>());
    expect((msg.turns[0] as YouTurn).at, 1762880000);
    expect(msg.turns[1], isA<ToolTurn>());
    expect((msg.turns[1] as ToolTurn).verb, 'ran');
    expect((msg.turns[2] as AgentTurn).text, contains('```sh'));
    expect((msg.turns[3] as NoteTurn).text, 'Background Process Finished: cargo test');
    expect((msg.turns[4] as CompactedTurn).at, 1762880100);
    final queued = msg.turns[5] as YouTurn;
    expect(queued.queued, isTrue);
    expect(queued.at, isNull);
    expect((msg.turns[0] as YouTurn).queued, isFalse);
    expect((msg.turns[0] as YouTurn).media, isEmpty);
    final withMedia = msg.turns[6] as YouTurn;
    expect([for (final m in withMedia.media) m.kind], [MediaKind.photo, MediaKind.video, MediaKind.file]);
    expect(withMedia.media.first.id, 'ab' * 32);
    expect(withMedia.media.first.file, isNull);
    expect(withMedia.media.last.file?.name, 'crash-2026-11-17.log');
    expect(withMedia.media.last.file?.bytes, 49152);
  });

  test('a pane keeps herdr\'s harness name and null size', () {
    final json = lines.firstWhere((l) => l['type'] == 'fleet');
    final fleet = (ServerMsg.fromJson(json) as FleetMsg).fleet;
    final panes = fleet.workspaces.single.panes;
    expect(panes[0].agent!.harness.name, 'hermes');
    expect(panes[1].agent!.harness, isA<ClaudeHarness>());
    expect(panes[2].size, isNull);
    expect(panes[2].kind, isA<ShellKind>());
    expect(panes[3].agent!.harness, isA<CodexHarness>());
    expect(panes[4].agent!.harness.name, 'opencode');
    expect(panes[5].agent!.harness, isA<AntigravityHarness>());
  });

  test('the channel fixture decodes into typed entries', () {
    final json = lines.firstWhere((l) => l['type'] == 'channel');
    final msg = ServerMsg.fromJson(json) as ChannelMsg;
    expect(msg.channel, 'nails');
    expect(msg.from, 0);
    expect(msg.entries, hasLength(10));
    final goal = msg.entries.first as ChannelMessage;
    expect(goal.by, isA<YouAuthor>());
    expect(goal.text, '@[t2] add a reminder email 24 h before each booking.');
    expect(goal.thread, isNull);

    final hold = msg.entries.whereType<ChannelTask>().first;
    expect(hold.id, '6');
    expect(hold.state, TaskState.blocked);
    expect((hold.holder as AgentAuthor).pane, 't4');
    expect(hold.hold?.answered, isFalse);
    expect(hold.hold?.text, startsWith('Can you commit'));

    final done = msg.entries.whereType<ChannelTask>().last;
    expect(done.id, '12');
    expect(done.state, TaskState.done);
    expect(done.hold?.answered, isTrue);
    expect(done.result, 'reviewed · a1c9e3');
    expect(done.finishedAt, 1795341000);
    expect(done.needs, ['8', '10']);

    final hosts = msg.entries.whereType<ChannelHost>().toList();
    final started = hosts.first.did as HostStarted;
    expect(started.lead, 't2');
    expect(started.workers, ['t4', 't5']);
    final ended = hosts.last.did as HostEnded;
    expect((ended.lead, ended.worker, ended.name), ('t2', 't4', 'codex 01'));

    final bySomeone = msg.entries.whereType<ChannelMessage>().last;
    expect((bySomeone.by as SomeoneAuthor).handle, 'ada');
    expect(bySomeone.media.single.kind, MediaKind.photo);
  });

  test('an entry this build cannot read costs its own line, not the log', () {
    Map<String, Object?> page(String type, List<Map<String, Object?>> entries) => {
          'type': type,
          'channel': 'nails',
          if (type == 'channel') 'from': 0 else 'before': '9',
          'entries': entries,
        };
    final message = <String, Object?>{
      'kind': 'message',
      'id': '3',
      'by': {'kind': 'you'},
      'at': 1795340000,
      'text': 'hello',
    };
    final later = <String, Object?>{'kind': 'poll', 'id': '4', 'at': 1795340001};
    final channel = ServerMsg.fromJson(page('channel', [message, later, message])) as ChannelMsg;
    // It keeps its place, so the host's `from` still indexes the page.
    expect(channel.entries.map((e) => e.runtimeType), [ChannelMessage, ChannelUnknown, ChannelMessage]);
    final older = ServerMsg.fromJson(page('channel_older', [later, message])) as ChannelOlderMsg;
    expect(older.entries.map((e) => e.runtimeType), [ChannelUnknown, ChannelMessage]);
    expect(goalEntries(channel.entries, '3').whereType<ChannelUnknown>(), isEmpty, reason: 'it draws nothing');

    final broken = <String, Object?>{...message}..remove('text');
    final kindless = <String, Object?>{...message}..remove('kind');
    final distant = <String, Object?>{...message, 'at': 9000000000000};
    final held = ServerMsg.fromJson(page('channel', [message, broken, kindless, distant, message])) as ChannelMsg;
    expect(held.entries.map((e) => e.runtimeType),
        [ChannelMessage, ChannelUnknown, ChannelUnknown, ChannelUnknown, ChannelMessage],
        reason: 'a line that does not decode, or whose time cannot be drawn, is skipped, not the page');
  });

  test('a worker and its hold decode off the pane, and a fleet member leads', () {
    final fleet = (ServerMsg.fromJson(
      lines.firstWhere((l) => l['type'] == 'fleet' && l['workspaces'] != null &&
          (l['workspaces']! as List<Object?>).any((w) => (w! as Map<String, Object?>).containsKey('channel'))),
    ) as FleetMsg).fleet;
    final workspace = fleet.workspaces.single;
    expect(workspace.channel?.id, 'nails');
    expect(workspace.channel?.onHold, 1);
    expect(workspace.channel?.inPlay, 4);
    final lead = workspace.panes[0];
    expect(lead.member?.lead, isTrue);
    final worker = workspace.panes[1];
    expect(worker.member?.workerOf, 't2');
    expect(worker.heldTask, '6');
    expect(worker.shown, AgentStatus.blocked);
  });

  test('a channel summary carries its open goals and their questions, oldest first', () {
    final fleet = (ServerMsg.fromJson(
      lines.firstWhere((l) => l['type'] == 'fleet' && l['workspaces'] != null &&
          (l['workspaces']! as List<Object?>).any((w) => (w! as Map<String, Object?>).containsKey('channel'))),
    ) as FleetMsg).fleet;
    final goals = fleet.workspaces.single.channel!.goals;
    expect(goals.map((goal) => goal.id), ['23', '24']);
    final held = goals.first;
    expect(held.title, 'Send booking reminder emails the day before');
    expect(held.state, TaskState.blocked);
    expect(held.lead, isA<AgentAuthor>().having((a) => a.pane, 'pane', 't2'));
    expect((held.done, held.tasks), (1, 4));
    expect(held.questions.map((q) => (q.task, q.at)), [('6', 1795340050), ('23', null)]);
    expect(held.questions.first.text, 'Can I apply the pending migrations on staging?');
    expect(held.questions.first.by, isA<AgentAuthor>().having((a) => a.profile, 'profile', 'codex'));
    expect(goals.last.lead, isNull);
    expect(goals.last.questions, isEmpty);
  });

  test('a hold says when it was asked, and an older host leaves that and the goals out', () {
    final page = ServerMsg.fromJson(
      lines.firstWhere((l) => l['type'] == 'channel' && l['channel'] == 'nails'),
    ) as ChannelMsg;
    final holds = page.entries.whereType<ChannelTask>().map((task) => task.hold).nonNulls.toList();
    expect(holds.map((hold) => hold.at), [1795340200, null]);

    final summary = ChannelSummary.fromJson({'id': 'nails', 'on_hold': 1, 'in_play': 4});
    expect(summary.goals, isEmpty);
    expect(summary.toJson(), {'id': 'nails', 'on_hold': 1, 'in_play': 4});
    final hold = Hold.fromJson({'by': {'kind': 'you'}, 'text': 'ok?'});
    expect(hold.at, isNull);
  });

  test('a post and a resume decode with their request ids', () {
    final post = ClientMsg.fromJson(lines.firstWhere((l) => l['type'] == 'post')) as PostMsg;
    expect(post.request, 20);
    expect(post.mentions, ['t2']);
    expect(post.thread, isNull);
    final reply = ClientMsg.fromJson(lines.where((l) => l['type'] == 'post').last) as PostMsg;
    expect(reply.thread, '6');
    expect(reply.resume, isTrue);
    expect(reply.media.single, endsWith('.jpg'));
    final resume = ClientMsg.fromJson(lines.firstWhere((l) => l['type'] == 'resume')) as ResumeMsg;
    expect(resume.task, '6');
    expect(resume.channel, 'nails');
  });

  test('a harness this build does not know keeps its name instead of failing the fleet', () {
    expect(Harness.fromJson({'name': 'gemini'}).name, 'gemini');
    expect(Harness.fromJson({'name': 'gemini'}), isA<OtherHarness>());
  });

  test('the host names the agents it can start and the folder it starts them in', () {
    final welcome = ServerMsg.fromJson(
      lines.firstWhere((l) => l['type'] == 'welcome'),
    ) as Welcome;
    expect(welcome.launchers, hasLength(1));
    expect(welcome.launchers.single.kind, 'hermes');
    expect(welcome.launchers.single.command, 'hermes --tui');

    final fleet = (ServerMsg.fromJson(
      lines.firstWhere((l) => l['type'] == 'fleet'),
    ) as FleetMsg).fleet;
    expect(fleet.workspaces.single.path, '/home/u/src/datfit');
  });

  test('an older host without launchers or a folder still decodes', () {
    final welcome = ServerMsg.fromJson({
      'type': 'welcome',
      'proto': 1,
      'host': 'devbox',
      'session': 'pi',
      'mirror_argv': ['redil', 'mirror', '{pane}'],
    }) as Welcome;
    expect(welcome.launchers, isEmpty);

    final workspace = Workspace.fromJson({
      'id': 'w1',
      'label': 'datfit',
      'repo': null,
      'linked_worktree': false,
      'panes': const <Object?>[],
    });
    expect(workspace.path, isNull);
  });

  test('a canvas reads typed, with a filed note, a suggested home and a failed thought', () {
    final msg = ServerMsg.fromJson(lines.firstWhere((l) => l['type'] == 'canvas')) as CanvasMsg;
    final canvas = msg.canvas;
    expect(canvas.goals.where((g) => g.waits != null).map((g) => g.waits), [Waits.review, Waits.read]);
    expect(canvas.goals.singleWhere((g) => g.fresh).id, '48');
    expect(canvas.notes[1].brought?.suggested, '21');
    expect(canvas.notes[2].goal, '21');
    expect(canvas.thoughts[1].bundles.map((b) => b.into), [isA<IntoGoal>(), isA<IntoNewGoal>(), isA<IntoKeep>()]);
    expect(canvas.thoughts[2].state, isA<ThoughtFailed>().having((s) => s.reason, 'reason', 'codex did not start'));
  });

  test('an unknown message type is refused, not guessed', () {
    expect(() => ServerMsg.fromJson({'type': 'shrug'}), throwsFormatException);
    expect(() => ClientMsg.fromJson({'type': 'shrug'}), throwsFormatException);
    expect(
      () => ServerMsg.fromJson({'type': 'gone', 'revision': '5', 'pane': 'w1:p3'}),
      throwsFormatException,
    );
  });

  test('a pair link carries the code and rejects everything else', () {
    final code = PairCode.fromJson(lines.firstWhere((l) => l.containsKey('gateway_port')));
    final link = PairLink.encode(code);
    expect(link, startsWith('redil://pair?d='));
    final decoded = PairLink.decode(link);
    expect(decoded, isA<LinkCode>());
    expect((decoded as LinkCode).code.toJson(), equals(code.toJson()));

    expect(
      PairLink.decode('https://example.com/pair?d=x'),
      isA<LinkRejected>().having((r) => r.error, 'error', PairLinkError.notACode),
    );
    expect(
      PairLink.decode('redil://pair?d=%21%21'),
      isA<LinkRejected>().having((r) => r.error, 'error', PairLinkError.badPayload),
    );
  });

  test('expiry is compared against the code, in UTC seconds', () {
    final code = PairCode.fromJson(lines.firstWhere((l) => l.containsKey('gateway_port')));
    expect(code.isExpired(DateTime.fromMillisecondsSinceEpoch((code.expires - 1) * 1000)), isFalse);
    expect(code.isExpired(DateTime.fromMillisecondsSinceEpoch(code.expires * 1000)), isTrue);
  });
}

const _serverTypes = {
  'welcome', 'fleet', 'changed', 'gone', 'asked', 'resolved', 'turns', 'refused',
  'started', 'start_failed', 'terminated', 'terminate_failed', 'workspace_closed', 'close_workspace_failed', 'working', 'subagents', 'commands',
  'received', 'upload_failed', 'send_failed', 'workspace_created', 'create_workspace_failed',
  'worktree_created', 'create_worktree_failed', 'sessions',
  'channel', 'channel_failed', 'channel_older', 'channel_older_failed', 'posted', 'post_failed', 'resumed', 'resume_failed',
  'goal_closed', 'close_goal_failed', 'channel_settings', 'channel_settings_set', 'set_channel_settings_failed', 'models',
  'lead_notice', 'push_registered', 'push_failed', 'push', 'canvas', 'canvas_acted', 'canvas_act_failed',
};

bool _isServerType(Object type) => _serverTypes.contains(type);
