import 'dart:math' as math;

/// What the phone remembers of a workspace's queue between visits, while the
/// app runs.
final class AttentionMemory {
  final _later = <String, int>{};
  int _turn = 0;

  /// Each goal's newest movement you have been to, Unix seconds.
  final seen = <String, int>{};

  /// You said you were done: the foot says what is left.
  bool done = false;

  int? turnOf(String key) => _later[key];

  void putOff(String key) => _later[key] = ++_turn;

  void saw(String goal, int movedAt) => seen[goal] = math.max(seen[goal] ?? 0, movedAt);
}
