import 'dart:io';

import 'package:agent_terminal/proto/json.dart';
import 'package:agent_terminal/proto/messages.dart';
import 'package:agent_terminal/proto/pair.dart';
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
      'hello', 'watch', 'unwatch', 'answer', 'send', 'upload', 'opened', 'start', 'stop', 'terminate',
      'create_workspace', 'close_workspace', 'list_sessions', 'sessions',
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

  group('pair shapes', () {
    test('PairCode', () {
      final json = lines.firstWhere((l) => l.containsKey('gateway_port'));
      expect(PairCode.fromJson(json).toJson(), equals(json));
    });

    test('PairRequest', () {
      final json = lines.firstWhere((l) => l.containsKey('device_name'));
      expect(PairRequest.fromJson(json).toJson(), equals(json));
    });

    for (final json in lines.where((l) => l.containsKey('result'))) {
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
    expect([for (final m in withMedia.media) m.kind], [MediaKind.photo, MediaKind.video]);
    expect(withMedia.media.first.id, 'ab' * 32);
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
      'mirror_argv': ['agent-terminal-host', 'mirror', '{pane}'],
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

  test('start carries a request id, and the host answers in kind', () {
    final start = ClientMsg.fromJson({
      'type': 'start',
      'request': 7,
      'workspace': 'w17',
      'kind': 'hermes',
    });
    expect(start, isA<StartMsg>());
    expect((start as StartMsg).request, 7);
    expect(start.toJson(), {
      'type': 'start',
      'request': 7,
      'workspace': 'w17',
      'kind': 'hermes',
    });

    final started = ServerMsg.fromJson({'type': 'started', 'request': 7, 'pane': 'w17:p3V'});
    expect(started, isA<StartedMsg>());
    expect((started as StartedMsg).pane, 'w17:p3V');

    final failed = ServerMsg.fromJson({
      'type': 'start_failed',
      'request': 8,
      'reason': 'hermes did not start',
    });
    expect(failed, isA<StartFailedMsg>());
    expect((failed as StartFailedMsg).reason, 'hermes did not start');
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
    expect(link, startsWith('agentterminal://pair?d='));
    final decoded = PairLink.decode(link);
    expect(decoded, isA<LinkCode>());
    expect((decoded as LinkCode).code.toJson(), equals(code.toJson()));

    expect(
      PairLink.decode('https://example.com/pair?d=x'),
      isA<LinkRejected>().having((r) => r.error, 'error', PairLinkError.notACode),
    );
    expect(
      PairLink.decode('agentterminal://pair?d=%21%21'),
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
};

bool _isServerType(Object type) => _serverTypes.contains(type);
