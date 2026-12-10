/// The pure half of the desk's diagnostic log (#16451): when a change counts as
/// stalled, when the log file turns over, and how each event reads. Nothing
/// here holds what was said.
library;

import '../proto/messages.dart';
import '../state/app_state.dart';

/// How long a change may wait for a frame to be built.
const buildWithin = Duration(milliseconds: 500);

/// How long it may wait for one to be rasterized: a release build reports
/// raster timings up to a second late.
const rasterWithin = Duration(seconds: 2);

enum Verdict { drawn, noFrame, notRastered }

/// Follows the oldest unchecked change to a built and then a rasterized frame.
final class FrameWatch {
  DateTime? _since;
  DateTime? _latest;
  DateTime? _built;
  DateTime? _rastered;
  (Verdict, DateTime)? _stall;

  /// Whether a change is waiting for [check].
  bool get waiting => _since != null;

  DateTime? get lastRaster => _rastered;

  void changed(DateTime at) {
    _since ??= at;
    _latest = at;
  }

  /// The stall this frame ends, if one was waiting for a build.
  Duration? built(DateTime at) {
    _built = at;
    return _resumed(Verdict.noFrame, at);
  }

  /// The stall this frame ends, if one was waiting for a raster.
  Duration? rastered(DateTime at) {
    if (_rastered case final last? when !at.isAfter(last)) return null;
    _rastered = at;
    return _resumed(Verdict.notRastered, at);
  }

  Duration? _resumed(Verdict waited, DateTime at) {
    final stall = _stall;
    if (stall == null || stall.$1 != waited || at.isBefore(stall.$2)) return null;
    _stall = null;
    return at.difference(stall.$2);
  }

  /// What became of the waiting change; null while it is too early to say. A
  /// change that came after the frame that answered the first stays waiting.
  Verdict? check(DateTime now) {
    final since = _since;
    if (since == null || now.difference(since) < buildWithin) return null;
    final built = _built;
    final Verdict verdict;
    if (built == null || built.isBefore(since)) {
      verdict = Verdict.noFrame;
    } else if (_rastered case final raster? when !raster.isBefore(since)) {
      verdict = Verdict.drawn;
    } else if (now.difference(since) < rasterWithin) {
      return null;
    } else {
      verdict = Verdict.notRastered;
    }
    if (verdict != Verdict.drawn) _stall = (verdict, since);
    final latest = _latest;
    _since = verdict == Verdict.drawn && latest != null && latest.isAfter(built ?? latest) ? latest : null;
    return verdict;
  }
}

/// The size cap of one log file.
final class LogBudget {
  LogBudget({required this.cap, this.written = 0});

  final int cap;

  /// Bytes in the file now.
  int written;

  /// Counts [bytes] in, and says whether the file turns over first.
  bool take(int bytes) {
    final turns = written > 0 && written + bytes > cap;
    written = turns ? bytes : written + bytes;
    return turns;
  }
}

/// A host message by kind and position.
String describeMessage(ServerMsg msg) => switch (msg) {
      FleetMsg(:final fleet) => 'fleet revision=${fleet.revision}',
      TurnsMsg(:final pane, :final from, :final turns) => 'turns pane=$pane from=$from n=${turns.length}',
      ChannelMsg(:final channel, :final from, :final entries) => 'channel $channel from=$from n=${entries.length}',
      CanvasMsg(:final channel, :final canvas) => 'canvas $channel notes=${canvas.notes.length}',
      _ => '${msg.runtimeType}',
    };

/// A line for each mutation added, gone or marked differently between [before]
/// and [after].
List<String> mutationLines(Mutations before, AppState after) {
  final now = after.mutations;
  String name(Mutation m) => '${m.runtimeType}#${m.id}';
  return [
    for (final m in now.all)
      if (before[m.id] case final old?)
        if (old.delivery != m.delivery) 'mutation ${name(m)} now ${m.delivery.name}' else ...const <String>[]
      else
        'mutation ${name(m)} added ${m.delivery.name}',
    for (final m in before.all)
      if (now[m.id] == null) 'mutation ${name(m)} ${m.settledBy(after) ? 'settled' : 'dropped'}',
  ];
}
