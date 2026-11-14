import 'package:agent_terminal/proto/messages.dart';
import 'package:agent_terminal/state/since_left.dart';
import 'package:flutter_test/flutter_test.dart';

final _now = DateTime(2026, 11, 14, 10, 24);

final _away = _now.subtract(const Duration(minutes: 52)).millisecondsSinceEpoch ~/ 1000;

ToolTurn _tool(String verb, [String title = 'did a thing']) => ToolTurn(verb: verb, title: title);

const _reply = AgentTurn(text: 'done', complete: true);

/// What the rows draw, in order.
String _kinds(List<Turn> turns, List<LogRow> rows) => rows.map((row) => switch (row) {
      DividerRow(:final ago) => 'divider ${ago ?? '-'}',
      RunRow(:final digest) => 'run $digest',
      TurnRow(:final index) => switch (turns[index]) {
          YouTurn() => 'you',
          AgentTurn() => 'reply',
          ToolTurn(:final verb) => 'tool $verb',
          _ => 'other',
        },
    }).join(' | ');

void main() {
  test('the divider sits over your last message, above everything after it', () {
    final turns = <Turn>[
      const YouTurn(text: 'older', at: 1, answered: true),
      const AgentTurn(text: 'ok', complete: true),
      _tool('ran'),
      YouTurn(text: 'and now', at: _away, answered: false),
      _tool('edit'),
      _reply,
    ];
    final rows = catchUpRows(turns, now: _now);
    expect(rows, isNotNull);
    expect(
      _kinds(turns, rows!),
      'you | reply | tool ran | divider 52 min | you | tool edit | reply',
    );
  });

  test('two or more tool lines fold; one stays as it is', () {
    final turns = <Turn>[
      YouTurn(text: 'go', at: _away, answered: false),
      _tool('ran'),
      _tool('ran'),
      _tool('edit'),
      _tool('read'),
      _reply,
      _tool('grep'),
      _reply,
    ];
    final rows = catchUpRows(turns, now: _now)!;
    expect(_kinds(turns, rows), 'divider 52 min | you | run ran 2 · edit 1 · read 1 | reply | tool grep | reply');
    expect(rows.whereType<RunRow>().single, isA<RunRow>().having((r) => r.tools.length, 'tools', 4));
  });

  test('a run after a reply folds too, and nothing above the divider does', () {
    final turns = <Turn>[
      _tool('ran'),
      _tool('ran'),
      _tool('ran'),
      YouTurn(text: 'go', at: _away, answered: false),
      _reply,
      _tool('ran'),
      _tool('ran'),
      _tool('ran'),
      _tool('ran'),
    ];
    final rows = catchUpRows(turns, now: _now)!;
    expect(
      _kinds(turns, rows),
      'tool ran | tool ran | tool ran | divider 52 min | you | reply | run ran 4',
    );
  });

  test('the digest counts verbs, most first, ties in the order they ran', () {
    final turns = <Turn>[
      YouTurn(text: 'go', at: _away, answered: false),
      _tool('read'),
      _tool('ran'),
      _tool('edit'),
      _tool('ran'),
      _tool('read'),
      _tool('ran'),
    ];
    final rows = catchUpRows(turns, now: _now)!;
    expect(rows.last, isA<RunRow>().having((r) => r.digest, 'digest', 'ran 3 · read 2 · edit 1'));
  });

  test('nothing to catch up on when there is no message or nothing after it', () {
    expect(catchUpRows(const [], now: _now), isNull);
    expect(
      catchUpRows([_tool('ran'), _reply], now: _now),
      isNull,
    );
    expect(
      catchUpRows([YouTurn(text: 'go', at: _away, answered: false)], now: _now),
      isNull,
    );
  });

  test('a message with no time still gets a divider', () {
    final turns = <Turn>[
      const YouTurn(text: 'go', at: null, answered: false),
      _tool('ran'),
    ];
    final rows = catchUpRows(turns, now: _now)!;
    expect(rows.first, isA<DividerRow>().having((r) => r.ago, 'ago', isNull));
  });

  test('how long you were away reads in the design words', () {
    expect(sinceLabel(const Duration(minutes: 52)), '52 min');
    expect(sinceLabel(const Duration(seconds: 20)), '1 min');
    expect(sinceLabel(const Duration(minutes: 60)), '1 h');
    expect(sinceLabel(const Duration(hours: 5, minutes: 59)), '5 h');
    expect(sinceLabel(const Duration(hours: 30)), '1 d');
    expect(sinceLabel(const Duration(days: -1)), '1 min');
  });
}
