/// The worst data a real fleet can send (docs/UI_AUDIT.md, break-ui): long and
/// unbreakable names, scripts without spaces, emoji, huge counts, missing
/// optional fields. It enters as the host's JSON lines, where the demo data
/// does, and is read by a phone 320dp wide at twice the text size.
library;

import 'dart:convert';

import 'package:agent_terminal/proto/json.dart';
import 'package:agent_terminal/proto/messages.dart';
import 'package:agent_terminal/state/app_state.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

/// No break anywhere: a repo folder named the way people name them.
const longLabel = 'northwind-industries-holdings-booking-platform-migration';
const longUrl =
    'https://example.com/workspaces/acme/projects/q3-launch/docs/9f8e7d6c-5b4a-4c3d-8e2f-1a0b9c8d7e6f?tab=comments&filter=unresolved';
const longPath = '/home/bartholomew/workspace/northwind-industries/services/notifications/src/templates/reminder_before_booking.html.tera';
const longFile = 'Q3 Board Deck — FINAL (revised) v12 [approved by legal].pdf';
const germanWord = 'Benachrichtigungseinstellungenüberarbeitung';
const cjk = '预约提醒邮件在每次预订前二十四小时发送给客户并记录是否送达以及是否被打开';
const viet = 'Đặng Thị Ngọc Hân nhắc lịch hẹn trước mỗi lần đặt chỗ';
const rtl = 'نور الهدى عبد الرحمن تذكير بالموعد قبل كل حجز';
const emojiName = '👩🏽‍💻 Priya 🦊';

/// `crates/host/src/board/log.rs` TITLE_MAX is 120 characters.
const longTitle =
    'Send the reminder email 24 h before each booking and record whether it was delivered, opened or bounced back to ops';

const longCommand =
    'RUSTFLAGS="-D warnings" cargo test --workspace --all-targets --no-fail-fast -- --test-threads=1 > /tmp/northwind-test-output.log 2>&1';

const longQuestion = 'Can I force-push `board/claude-4` over $longUrl, or should I open a second branch '
    'named $germanWord instead?\nThe first push was rejected.';

const Map<String, Object?> _you = {'kind': 'you'};
const Map<String, Object?> _lead = {'kind': 'agent', 'pane': 'w1:p1', 'profile': 'hermes'};
const Map<String, Object?> _worker = {'kind': 'agent', 'pane': 'w1:p2', 'profile': 'antigravity-experimental-nightly'};

Map<String, Object?> worstWelcome() => {
      'type': 'welcome',
      'proto': 1,
      'host': 'bartholomews-workstation.northwind-industries-holdings',
      'session': 'at-customer-onboarding-rehearsal',
      'mirror_argv': ['redil', 'mirror', '{pane}'],
      'launchers': [
        {'kind': 'hermes', 'args': <String>[]},
        {'kind': 'claude', 'args': <String>[]},
        {'kind': 'codex', 'args': <String>[]},
        {'kind': 'agy', 'args': <String>[]},
      ],
    };

Map<String, Object?> worstPane(
  String id, {
  int tab = 1,
  Map<String, Object?> harness = const {'name': 'claude'},
  String status = 'working',
  String title = longTitle,
  Map<String, Object?>? member,
  int subagents = 0,
}) =>
    {
      'id': id,
      'tab': tab,
      'kind': {
        'kind': 'agent',
        'harness': harness,
        'status': status,
        'completion_seq': 1,
        'state_change_seq': 40,
      },
      'title': title,
      'size': {'cols': 120, 'rows': 40},
      'seen': false,
      'member': ?member,
      if (subagents > 0) 'subagents': subagents,
    };

Map<String, Object?> _goalSummary(
  String id,
  String title, {
  String state = 'working',
  int done = 0,
  int tasks = 0,
  List<Map<String, Object?>> questions = const [],
}) =>
    {
      'id': id,
      'title': title,
      'state': state,
      'lead': _lead,
      'done': done,
      'tasks': tasks,
      'questions': questions,
    };

Map<String, Object?> _question(String task, String text) => {'task': task, 'by': _worker, 'text': text, 'at': 1795340100};

Map<String, Object?> _workspace(
  String id,
  String label, {
  List<Map<String, Object?>> panes = const [],
  Map<String, Object?>? channel,
  String? repo,
  bool linked = false,
  String? path = longPath,
}) =>
    {
      'id': id,
      'label': label,
      'repo': repo,
      'linked_worktree': linked,
      'path': path,
      'panes': panes,
      'channel': ?channel,
    };

/// One workspace that has everything long, then the other kinds of label, then
/// enough more to fill the list.
Map<String, Object?> worstFleet({int more = 30}) => {
      'type': 'fleet',
      'revision': 3,
      'workspaces': [
        _workspace(
          'w1',
          longLabel,
          repo: longLabel,
          panes: [
            worstPane('w1:p1', member: {'lead': true, 'goal': '1284'}, subagents: 128),
            worstPane('w1:p2', tab: 2, status: 'blocked', harness: {'name': 'other', 'raw': 'antigravity-experimental-nightly'}, member: {'worker_of': 'w1:p1', 'hold': '12846'}),
            worstPane('w1:p3', tab: 3, status: 'idle', harness: {'name': 'codex'}, title: ''),
            for (var i = 4; i <= 24; i++) worstPane('w1:p$i', tab: i, harness: {'name': 'hermes'}, title: i.isEven ? cjk : rtl),
          ],
          channel: {
            'id': 'northwind',
            'on_hold': 1284,
            'in_play': 1284,
            'goals': [
              _goalSummary('1284', longTitle, state: 'blocked', done: 1283, tasks: 1284, questions: [
                _question('12846', longQuestion),
                for (var i = 0; i < 11; i++) _question('${12847 + i}', cjk),
              ]),
              _goalSummary('1285', germanWord),
              _goalSummary('1286', viet, done: 1, tasks: 1),
              _goalSummary('1287', longUrl),
              _goalSummary('1288', emojiName),
            ],
          },
        ),
        _workspace('w2', emojiName, repo: longLabel, linked: true, panes: [worstPane('w2:p1')]),
        _workspace('w3', 'j', path: null, panes: [worstPane('w3:p1', status: 'idle', title: '')]),
        _workspace('w4', rtl, panes: [worstPane('w4:p1', status: 'blocked')]),
        _workspace('w5', germanWord, panes: const [], channel: {'id': 'g', 'on_hold': 0, 'in_play': 0, 'goals': <Object>[]}),
        _workspace('w6', cjk, panes: [for (var i = 1; i <= 1; i++) worstPane('w6:p$i')]),
        for (var i = 7; i < 7 + more; i++) _workspace('w$i', '$viet $i', panes: [worstPane('w$i:p1', status: 'done')]),
      ],
    };

Map<String, Object?> _entryGoal(String id, String text, {String state = 'working', int tasks = 0, Map<String, Object?> more = const {}}) =>
    {
      'kind': 'goal',
      'id': id,
      'by': _you,
      'at': 1795340000,
      'text': text,
      'state': state,
      'tasks': tasks,
      'lead': _lead,
      ...more,
    };

Map<String, Object?> _entryTask(String id, String state, String title, {Map<String, Object?> more = const {}}) => {
      'kind': 'task',
      'id': id,
      'goal': '1284',
      'by': _lead,
      'at': 1795340010,
      'title': title,
      'state': state,
      'holder': _worker,
      ...more,
    };

Map<String, Object?> _entryMessage(String id, Map<String, Object?> by, String text, {String thread = '1284'}) =>
    {'kind': 'message', 'id': id, 'by': by, 'at': 1795340020, 'text': text, 'thread': thread};

const worstMarkdown = '''
# $germanWord and the rest of a heading that runs on past the edge of a phone

See $longUrl and `$longPath`.

| Template | Delivered | Opened | Bounced | Unsubscribed | $germanWord |
| --- | --- | --- | --- | --- | --- |
| reminder | 12,846 | 9,301 | 4 | 0 | $longFile |

```sh
$longCommand
```

- $cjk
  - $rtl
    - $viet
      - four levels down with $germanWord
> $longUrl
''';

Map<String, Object?> worstChannel() => {
      'type': 'channel',
      'channel': 'northwind',
      'from': 0,
      'start': true,
      'entries': [
        _entryGoal('1284', '$longTitle\n$worstMarkdown', tasks: 1284),
        _entryTask('12846', 'blocked', longTitle, more: {
          'hold': {'by': _worker, 'text': longQuestion, 'at': 1795340100},
        }),
        _entryTask('12847', 'done', germanWord, more: {'result': longUrl}),
        _entryTask('12848', 'waiting', cjk, more: {'needs': [for (var i = 0; i < 12; i++) '${12850 + i}']}),
        _entryMessage('30', _lead, worstMarkdown),
        _entryMessage('31', _you, '$longUrl $germanWord'),
        _entryMessage('32', _worker, '$emojiName $viet', thread: '12846'),
        _entryGoal('1285', germanWord),
        _entryGoal('1286', viet),
        _entryGoal('1287', longUrl),
        _entryGoal('1288', emojiName),
        _entryGoal('1200', longUrl, state: 'done', more: {'result': longUrl, 'finished_at': 1795340500}),
      ],
    };

Map<String, Object?> worstCanvas({int notes = 60}) => {
      'type': 'canvas',
      'channel': 'northwind',
      'canvas': {
        'goals': [
          {'id': '1284', 'title': longTitle, 'state': 'blocked', 'at': 100, 'moved_at': 200},
          {'id': '1285', 'title': germanWord, 'state': 'working', 'at': 101, 'stalled': true, 'moved_at': 200},
          {'id': '1286', 'title': viet, 'state': 'working', 'at': 102, 'moved_at': 200},
          {'id': '1287', 'title': longUrl, 'state': 'ready', 'at': 103, 'parked': 400, 'moved_at': 200},
          {'id': '1288', 'title': emojiName, 'state': 'working', 'at': 104, 'moved_at': 200},
          {
            'id': '1200', 'title': longTitle, 'state': 'done', 'at': 90, 'waits': 'review', 'finished_at': 300, 'moved_at': 200,
            'result': 'PR #12846 open for your review $longUrl',
            'pr': {'number': 12846, 'url': longUrl, 'state': 'open'},
          },
          {'id': '1201', 'title': cjk, 'state': 'done', 'at': 91, 'waits': 'read', 'finished_at': 310, 'moved_at': 200, 'result': germanWord},
          {'id': '1202', 'title': rtl, 'state': 'done', 'at': 91, 'fresh': true, 'finished_at': 310, 'moved_at': 200},
        ],
        'notes': [
          {'id': '61', 'by': {'kind': 'you'}, 'at': 500, 'text': '$germanWord $longUrl'},
          {
            'id': '62', 'by': {'kind': 'you'}, 'at': 501, 'text': longQuestion,
            'brought': {'kind': 'link', 'from': 'Samsung Internet Browser Beta for $germanWord', 'waiting': true, 'suggested': '1284'},
          },
          {
            'id': '63', 'by': _worker, 'at': 502, 'text': '', 'goal': '1284', 'told': true,
            'media': [
              {'id': 'a' * 64, 'kind': 'file', 'file': {'name': longFile, 'bytes': 25000000}},
              {'id': 'b' * 64, 'kind': 'file', 'file': {'name': 'IMG_20250914_183022_HDR_portrait_edited_edited.HEIC', 'bytes': 1}},
            ],
            'brought': {'kind': 'file'},
          },
          for (var i = 64; i < 64 + notes; i++) {'id': '$i', 'by': {'kind': 'you'}, 'at': 500 + i, 'text': i.isEven ? cjk : viet},
        ],
        'thoughts': [
          {
            'id': '700', 'at': 600, 'kind': 'think', 'notes': ['61'], 'state': {'is': 'answered'}, 'by': _worker,
            'said': [
              {'at': 601, 'by': _worker, 'kind': 'option', 'text': '$longTitle $longUrl', 'goal': '1284'},
              {'at': 601, 'by': _worker, 'kind': 'risk', 'text': germanWord},
              {'at': 601, 'by': _worker, 'kind': 'asks', 'text': longQuestion, 'choices': [germanWord, longTitle, cjk, 'A']},
            ],
          },
          {
            'id': '701', 'at': 600, 'kind': 'sort', 'notes': ['61', '62', '63'], 'state': {'is': 'answered'},
            'bundles': [
              {'notes': ['61'], 'into': {'is': 'goal', 'goal': '1284'}},
              {'notes': ['62'], 'into': {'is': 'new', 'title': longTitle}},
              {'notes': ['63'], 'into': {'is': 'keep'}},
            ],
          },
          {'id': '702', 'at': 600, 'kind': 'think', 'notes': ['64'], 'state': {'is': 'failed', 'reason': '$germanWord: $longPath'}},
        ],
      },
    };

List<Map<String, Object?>> worstTurns() => [
      {'kind': 'you', 'text': '$longUrl $germanWord', 'at': 1762880000, 'answered': false, 'queued': true},
      {'kind': 'tool', 'verb': 'ran', 'title': longCommand},
      {'kind': 'tool', 'verb': 'edited', 'title': longPath},
      {'kind': 'agent', 'text': worstMarkdown, 'complete': true},
      {'kind': 'note', 'text': 'Background Process Finished: $longCommand'},
      {'kind': 'compacted', 'at': 1762880100},
    ];

Map<String, Object?> worstWorking() => {
      'type': 'working',
      'pane': 'w1:p1',
      'busy': {
        'verb': 'reticulating-$germanWord…',
        'elapsed': 4622400,
        'extras': ['claude-opus-5-5-thinking-experimental', '100% context', '1,284k tokens', longPath],
      },
    };

Map<String, Object?> worstSubagents() => {
      'type': 'subagents',
      'pane': 'w1:p1',
      'subagents': {
        'live': 1284,
        'shown': [
          {'goal': longTitle, 'elapsed': 4622400, 'activity': germanWord},
          {'goal': cjk, 'elapsed': null, 'activity': null},
        ],
      },
      'processes': {
        'live': 1284,
        'shown': [
          {'command': longCommand, 'elapsed': 4622400, 'activity': longUrl},
        ],
      },
    };

Map<String, Object?> worstApprove() => {
      'type': 'asked',
      'pane': 'w1:p2',
      'episode': 40,
      'text': 'Run this command in $longPath?',
      'kind': {
        'kind': 'approve',
        'command': '$longCommand && $longCommand',
        'more': ['Yes, and don\'t ask again for `cargo test` commands in $longPath', 'Allow all edits during this session'],
      },
    };

Map<String, Object?> worstChoose() => {
      'type': 'asked',
      'pane': 'w1:p2',
      'episode': 40,
      'text': longQuestion,
      'kind': {
        'kind': 'choose',
        'options': [
          'Yes, and don\'t ask again for `cargo test` commands in $longPath',
          germanWord,
          cjk,
          for (var i = 4; i <= 9; i++) 'Option $i',
        ],
      },
    };

Map<String, Object?> worstSecret() => {
      'type': 'asked',
      'pane': 'w1:p2',
      'episode': 40,
      'text': 'sudo password required for $longPath',
      'kind': {'kind': 'secret', 'need': 'your sudo password for $germanWord', 'lines': ['🔐 [sudo] password for bartholomew.fitzgerald@northwind-industries-holdings: $longPath']},
    };

Map<String, Object?> worstUnreadable() => {
      'type': 'asked',
      'pane': 'w1:p2',
      'episode': 40,
      'text': longQuestion,
      'kind': {'kind': 'unreadable', 'tail': [longCommand, longUrl, cjk]},
    };

Map<String, Object?> worstCommands() => {
      'type': 'commands',
      'harness': {'name': 'claude'},
      'commands': [
        {'name': 'northwind-holdings:booking-platform-release-checklist-and-rollback', 'description': longTitle * 3, 'kind': 'skill'},
        {'name': 'a', 'description': '', 'kind': 'command'},
        for (var i = 0; i < 300; i++) {'name': 'skill-$i', 'description': cjk, 'kind': 'skill'},
      ],
    };

Map<String, Object?> worstSessions() => {
      'type': 'sessions',
      'sessions': [
        {'name': 'at-customer-onboarding-rehearsal', 'workspaces': 1284, 'agents': 1284, 'blocked': 1284},
        {'name': germanWord, 'workspaces': 1, 'agents': 1, 'blocked': 1},
        {'name': 'a', 'workspaces': 0, 'agents': 0, 'blocked': 0},
      ],
    };

ServerEvent worstEvent(Map<String, Object?> line) => ServerEvent(ServerMsg.fromJson(jsonObject(jsonEncode(line))));

AppState worstState({
  List<Map<String, Object?>> extra = const [],
  Connection connection = Connection.live,
  int more = 30,
}) {
  var state = reduce(const AppState(), worstEvent(worstWelcome()));
  state = reduce(state, worstEvent(worstFleet(more: more)));
  state = reduce(state, worstEvent(worstChannel()));
  for (final line in extra) {
    state = reduce(state, worstEvent(line));
  }
  return reduce(state, ConnectionEvent(connection));
}

/// The narrowest phone the app is read on, at the largest text Android's
/// settings reach, and a common one at the size it ships at.
const worstSizes = [
  (size: Size(320, 640), scale: 2.0),
  (size: Size(320, 640), scale: 1.0),
  (size: Size(412, 915), scale: 2.0),
  (size: Size(412, 915), scale: 1.0),
];

/// Every layout error thrown while [body] draws on a phone of [size] with text
/// at [scale], each with the widget that threw it. Empty means it held.
Future<List<String>> breaksAt(
  WidgetTester tester,
  Size size,
  double scale,
  Future<void> Function() body, {
  double keyboard = 0,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  tester.view.viewInsets = FakeViewPadding(bottom: keyboard);
  tester.platformDispatcher.textScaleFactorTestValue = scale;
  addTearDown(tester.view.reset);
  addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
  final found = <String>{};
  final before = FlutterError.onError;
  FlutterError.onError = (details) {
    // The scanner has no platform side here; drawing a PNG gives it time to say so.
    if (details.exception is MissingPluginException) return;
    final lines = details.toString().split('\n');
    final at = lines.indexWhere((l) => l.contains('error-causing widget'));
    found.add([
      details.exceptionAsString().split('\n').first,
      if (at >= 0) ...lines.skip(at + 1).take(2).map((l) => l.trim()),
    ].join(' | '));
  };
  try {
    await body();
  } finally {
    FlutterError.onError = before;
  }
  return found.toList();
}
