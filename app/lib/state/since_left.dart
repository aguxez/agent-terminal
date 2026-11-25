/// Decision AH: the zen log as it opens on an agent that turned ready while you
/// were elsewhere. Your last message carries a `since you left` divider above
/// it, and after it every run of two or more tool lines folds to one count line.
library;

import '../proto/messages.dart';

/// A row of the zen log: a turn as it is drawn, the divider, or a folded run.
sealed class LogRow {
  const LogRow();
}

final class TurnRow extends LogRow {
  const TurnRow(this.index);

  final int index;
}

/// The hairline over your last message; [ago] is null when the store gave no
/// time for it.
final class DividerRow extends LogRow {
  const DividerRow(this.ago);

  final String? ago;
}

/// Two or more tool lines folded to one count line.
final class RunRow extends LogRow {
  const RunRow(this.tools, {required this.from});

  final List<ToolTurn> tools;

  /// The index of the first of its turns.
  final int from;

  /// `ran 4 · edit 2 · read 1`: most used first, ties in the order they ran.
  String get digest {
    final counts = <String, int>{};
    for (final tool in tools) {
      counts.update(tool.verb, (n) => n + 1, ifAbsent: () => 1);
    }
    // Insertion order is first-ran order; the index keeps ties in it.
    final verbs = counts.entries.indexed.toList()
      ..sort((a, b) {
        final byCount = b.$2.value.compareTo(a.$2.value);
        return byCount != 0 ? byCount : a.$1.compareTo(b.$1);
      });
    return [for (final (_, e) in verbs) '${e.key} ${e.value}'].join(' · ');
  }
}

/// The rows for [turns], or null when there is nothing to catch up on: no
/// message of yours, or nothing after it.
List<LogRow>? catchUpRows(List<Turn> turns, {required DateTime now}) {
  final from = turns.lastIndexWhere((t) => t is YouTurn);
  if (from < 0 || from == turns.length - 1) return null;
  final last = turns[from];
  final at = last is YouTurn ? last.at : null;
  final rows = <LogRow>[
    for (var i = 0; i < from; i++) TurnRow(i),
    DividerRow(
      at == null
          ? null
          : sinceLabel(now.difference(DateTime.fromMillisecondsSinceEpoch(at * 1000))),
    ),
    TurnRow(from),
  ];
  for (var i = from + 1; i < turns.length;) {
    var end = i;
    while (end < turns.length && turns[end] is ToolTurn) {
      end++;
    }
    if (end - i > 1) {
      rows.add(RunRow(turns.sublist(i, end).whereType<ToolTurn>().toList(), from: i));
      i = end;
    } else {
      rows.add(TurnRow(i));
      i++;
    }
  }
  return rows;
}

/// `52 min`, `3 h`, `4 d`: how long you were away.
String sinceLabel(Duration away) {
  if (away.inMinutes < 60) return '${away.inMinutes < 1 ? 1 : away.inMinutes} min';
  if (away.inHours < 24) return '${away.inHours} h';
  return '${away.inDays} d';
}

/// The first row of [rows] that draws turn [turn] or one after it; the divider
/// goes with the row it sits above.
int firstRowFrom(List<LogRow> rows, int turn) {
  for (var i = 0; i < rows.length; i++) {
    final at = switch (rows[i]) {
      TurnRow(:final index) => index,
      RunRow(:final from) => from,
      DividerRow() => null,
    };
    if (at != null && at >= turn) return i > 0 && rows[i - 1] is DividerRow ? i - 1 : i;
  }
  return rows.length;
}
