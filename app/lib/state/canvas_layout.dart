/// Where the canvas places things, in its own logical pixels. Pure: a region's
/// size comes from how many rows it holds, so what is on screen is known
/// without building anything.
library;

import 'dart:math' as math;
import 'dart:ui';

/// The measures of a region (Open Design `explorations/beyond-chat/canvas.html`),
/// grown with the phone's text size so a row keeps holding its two lines.
final class CanvasMetrics {
  const CanvasMetrics({this.textScale = 1});

  final double textScale;

  double get _scale => math.max(1, textScale);

  double get regionWidth => 340;

  /// The head's own room.
  double get headHeight => 112 * _scale;

  /// What a head's words take; the rest of its room is air a grown head can
  /// spend.
  double get headWords => 88 * _scale;

  /// The lead's tile and its one line.
  double get leadHeight => 64 * _scale;
  double get rowHeight => 72 * _scale;
  double get rowPitch => rowHeight + 8;

  /// One-line folded summary row (done / waiting) inside a large goal region.
  double get foldHeight => 44 * _scale;
  double get foldPitch => foldHeight + 8;

  /// Where a task and the lead's line start, past the tiles.
  double get inset => 68;
  double get tileX => 12;

  double get left => 40;
  double get top => 56;
  double get columnPitch => regionWidth + 40;
  double get gap => 24;

  /// Between agents of no goal.
  double get agentPitch => 52;

  /// A loose note of yours or brought in, and one an agent wrote.
  double get noteWidth => 168;
  double get agentNoteWidth => 200;
  double get handedWidth => regionWidth - 80;
  double get noteGap => 8;

  /// The pile the loose notes become from far away, and how far it grows.
  Size get pile => Size(168, 72 * _scale);
  double get pileGrowth => 1.9;

  /// A thought's agent tile, and the room under it before its first line.
  double get thoughtTile => 44;
  double get thoughtHead => 56;

  /// What an answer comes to. A thought is seated while it only waits, so its
  /// spot is picked with this much room under it.
  double get thoughtRoom => 420 * _scale;

  double regionHeight(int rows, {int folds = 0}) => headHeight + leadHeight + rows * rowPitch + folds * foldPitch;

  /// What the notes on a goal's hairline add to its region.
  double handedExtent(List<NoteBox> notes) =>
      notes.fold(0.0, (sum, note) => sum + note.height + noteGap) + (notes.isEmpty ? 0 : 4);

  /// A task row's rect inside its region when no rows above it are folded.
  Rect row(int index) =>
      Rect.fromLTWH(inset, headHeight + leadHeight + index * rowPitch, regionWidth - inset - 12, rowHeight);

  /// The rect of item [index] inside a region whose rows have [isFold] flags.
  Rect rowAt(List<bool> isFold, int index) {
    var top = headHeight + leadHeight;
    for (var i = 0; i < index; i++) {
      top += isFold[i] ? foldPitch : rowPitch;
    }
    return Rect.fromLTWH(inset, top, regionWidth - inset - 12, isFold[index] ? foldHeight : rowHeight);
  }

  @override
  bool operator ==(Object other) => other is CanvasMetrics && other.textScale == textScale;

  @override
  int get hashCode => textScale.hashCode;
}

/// The stretches of a goal's hairline from [from] down to [to] that stay clear
/// of its steps' agent tiles: each starts at a top in [tiles], is [tall] high,
/// and keeps [air] free above and below it.
List<(double, double)> spineRuns(double from, double to, Iterable<double> tiles, {required double tall, double air = 4}) {
  final runs = <(double, double)>[];
  var at = from;
  for (final top in tiles.toList()..sort()) {
    final start = top - air;
    if (start >= to) break;
    if (start > at) runs.add((at, start));
    at = math.max(at, top + tall + air);
  }
  if (at < to) runs.add((at, to));
  return runs;
}

const canvasColumns = 2;
const _agentsAcross = 14;
const _notesAcross = 4;
const _notePitch = 180.0;

/// A note as the layout needs it: its measured size.
typedef NoteBox = ({String id, double width, double height});

/// What an agent said about some notes: it sits down where the first of them
/// was, under its tile once the host has said which agent it is. A [failed]
/// one gives that spot back to the note.
typedef ThoughtBox = ({String id, List<String> about, bool seated, bool failed, List<NoteBox> cards});

/// The key [CanvasLayout.places] keeps a thought's spot under.
String thoughtPlace(String id) => 'thought $id';

/// The key a goal's own spot is kept under: one begun from notes stands where
/// they were.
String goalPlace(String name) => 'goal $name';

/// The key a loose agent tile's own spot is kept under once moved by hand.
String agentPlace(String id) => 'agent $id';

/// Where a goal begun from the notes at [notes] stands: just above them, its
/// tasks' inset left of them, so they are under it if they come back.
Offset goalSpot(Iterable<Rect> notes, CanvasMetrics metrics) {
  final around = notes.reduce((a, b) => a.expandToInclude(b));
  return Offset(
    math.max(metrics.left, around.left - metrics.inset),
    around.top - metrics.regionHeight(0) - metrics.noteGap,
  );
}

final class CanvasLayout {
  const CanvasLayout({
    this.metrics = const CanvasMetrics(),
    this.regions = const {},
    this.agents = const {},
    this.columns = const [],
    this.notes = const {},
    this.thoughts = const {},
    this.pile,
    this.looseAt,
  });

  final CanvasMetrics metrics;

  /// Each goal's region.
  final Map<String, Rect> regions;

  /// Each agent of no goal, its tile's rect.
  final Map<String, Rect> agents;

  /// Which goals stand in which column, top down: kept, so a goal stays where
  /// it was put.
  final List<List<String>> columns;

  /// Every note's rect: loose, on a goal's hairline, or a thought's line.
  final Map<String, Rect> notes;

  /// Each thought's agent tile.
  final Map<String, Rect> thoughts;

  /// Where the loose notes' pile stands: where they start, or below whatever
  /// it would cover there. Null with none loose.
  final Offset? pile;

  /// The top left of the loose notes themselves.
  final Offset? looseAt;

  bool get isEmpty => regions.isEmpty && agents.isEmpty && notes.isEmpty && thoughts.isEmpty;

  /// Around everything placed; zero when nothing is.
  Rect get bounds => _around(regions.values.followedBy(agents.values).followedBy(notes.values).followedBy(thoughts.values));

  /// Around what is still drawn from far away: the goals, the agents and the
  /// pile as it grows.
  Rect get farBounds => _around([
        ...regions.values,
        ...agents.values,
        ?pileRect,
      ]);

  /// The room the pile takes fully grown.
  Rect? get pileRect => pile == null ? null : pile! & (metrics.pile * metrics.pileGrowth);

  static Rect _around(Iterable<Rect> all) =>
      all.isEmpty ? Rect.zero : all.reduce((a, b) => a.expandToInclude(b));
}

/// Places [goals] (an id and its row count) and [agents]. A goal that [kept]
/// already stands somewhere stays in its column, in its order; a new one goes
/// under the shortest. A goal in [away] is not drawn and takes no room, but
/// keeps its place for when it comes back. A column that grows pushes what is under it down.
/// A goal in [pins] stands at its own spot, below any column it would cover.
/// [handed] notes grow their goal's region. A [loose] note stands where
/// [places] has it, below any region it would be under, and otherwise in rows
/// under everything. One in [held] keeps that spot and is not drawn there; a
/// thought sits down in the first clear spot of where its first note stands and
/// beside the notes it is about.
CanvasLayout layoutCanvas({
  required List<({String id, int rows})> goals,
  Map<String, int> folds = const {},
  List<String> agents = const [],
  List<List<String>> kept = const [],
  Set<String> away = const {},
  CanvasMetrics metrics = const CanvasMetrics(),
  Map<String, List<NoteBox>> handed = const {},
  List<NoteBox> loose = const [],
  Set<String> held = const {},
  List<ThoughtBox> thoughts = const [],
  Map<String, Offset> places = const {},
  Map<String, Offset> pins = const {},
}) {
  final rows = {for (final goal in goals) goal.id: goal.rows};
  final columns = [
    for (var i = 0; i < canvasColumns; i++)
      <String>[if (i < kept.length) ...kept[i].where((id) => rows.containsKey(id) || away.contains(id))],
  ];
  double regionTall(String id) => metrics.regionHeight(rows[id]!, folds: folds[id] ?? 0);
  double tallOf(String id) => regionTall(id) + metrics.handedExtent(handed[id] ?? const []);
  double height(List<String> column) =>
      column.where(rows.containsKey).fold(0, (sum, id) => sum + tallOf(id) + metrics.gap);
  for (final column in columns) {
    column.removeWhere(pins.containsKey);
  }
  final standing = columns.expand((column) => column).toSet();
  for (final goal in goals) {
    if (standing.contains(goal.id) || pins.containsKey(goal.id)) continue;
    columns.reduce((a, b) => height(b) < height(a) ? b : a).add(goal.id);
  }
  final regions = <String, Rect>{};
  final notes = <String, Rect>{};
  void stand(String id, Rect region) {
    regions[id] = region;
    var under = region.top + regionTall(id);
    for (final note in handed[id] ?? const <NoteBox>[]) {
      notes[note.id] = Rect.fromLTWH(region.left + metrics.inset, under, metrics.handedWidth, note.height);
      under += note.height + metrics.noteGap;
    }
  }

  var bottom = metrics.top;
  for (final (i, column) in columns.indexed) {
    var y = metrics.top;
    for (final id in column.where(rows.containsKey)) {
      final tall = tallOf(id);
      stand(id, Rect.fromLTWH(metrics.left + i * metrics.columnPitch, y, metrics.regionWidth, tall));
      y += tall + metrics.gap;
    }
    bottom = math.max(bottom, y);
  }
  final pinned = pins.entries.where((pin) => rows.containsKey(pin.key)).toList()
    ..sort((a, b) => a.value.dy.compareTo(b.value.dy));
  for (final MapEntry(key: id, value: at) in pinned) {
    final size = Size(metrics.regionWidth, tallOf(id));
    final region = _below(at & size, regions.values.toList()..sort((a, b) => a.top.compareTo(b.top)), metrics.gap) & size;
    stand(id, region);
    bottom = math.max(bottom, region.bottom + metrics.gap);
  }
  final under = regions.isEmpty ? metrics.top : bottom + metrics.gap;
  // Regions top down, so anything pushed below one is tried against those under it.
  final stacked = regions.values.toList()..sort((a, b) => a.top.compareTo(b.top));
  final tiles = <String, Rect>{};
  final unplacedAgents = <String>[];
  for (final id in agents) {
    final place = places[agentPlace(id)];
    if (place == null) {
      unplacedAgents.add(id);
      continue;
    }
    final rect = place & const Size(44, 44);
    tiles[id] = _hit(rect, stacked) != null
        ? _below(rect, [...stacked, ...tiles.values], metrics.noteGap) & rect.size
        : rect;
  }
  var ground = under;
  for (final (i, id) in unplacedAgents.indexed) {
    var rect = Rect.fromLTWH(
      metrics.left + (i % _agentsAcross) * metrics.agentPitch,
      under + (i ~/ _agentsAcross) * metrics.agentPitch,
      44,
      44,
    );
    for (var hit = _hit(rect, tiles.values); hit != null; hit = _hit(rect, tiles.values)) {
      rect = Offset(rect.left, hit.bottom + metrics.noteGap) & rect.size;
    }
    tiles[id] = rect;
    ground = math.max(ground, rect.bottom + metrics.gap);
  }
  final taken = <Rect>[];
  final unplaced = <NoteBox>[];
  final covered = <(String, Rect)>[];
  for (final note in loose) {
    final place = places[note.id];
    if (place == null) {
      unplaced.add(note);
      continue;
    }
    final rect = place & Size(note.width, note.height);
    if (_hit(rect, stacked) != null) {
      covered.add((note.id, rect));
      continue;
    }
    notes[note.id] = rect;
    taken.add(rect);
  }
  // One a goal grew over steps down, past the goals and the notes already there.
  covered.sort((a, b) => a.$2.top.compareTo(b.$2.top));
  for (final (id, stood) in covered) {
    final rect = _below(stood, [...stacked, ...taken], metrics.noteGap) & stood.size;
    notes[id] = rect;
    taken.add(rect);
  }
  final tops = List.filled(_notesAcross, ground);
  for (final note in unplaced) {
    var column = 0;
    for (var i = 1; i < _notesAcross; i++) {
      if (tops[i] < tops[column]) column = i;
    }
    var rect = Rect.fromLTWH(metrics.left + column * _notePitch, tops[column], note.width, note.height);
    for (var hit = _hit(rect, taken); hit != null; hit = _hit(rect, taken)) {
      rect = Offset(rect.left, hit.bottom + metrics.noteGap) & rect.size;
    }
    notes[note.id] = rect;
    taken.add(rect);
    tops[column] = rect.bottom + metrics.noteGap;
    // A wider note reaches into the next column.
    if (note.width > _notePitch && column + 1 < _notesAcross) tops[column + 1] = math.max(tops[column + 1], tops[column]);
  }
  final vacated = {for (final id in held) id: ?notes.remove(id)};
  final drawn = [for (final note in loose) if (!vacated.containsKey(note.id)) note];
  Offset? looseAt;
  Offset? pile;
  if (drawn.isNotEmpty) {
    final all = [for (final note in drawn) notes[note.id]!];
    looseAt = all.reduce((a, b) => a.expandToInclude(b)).topLeft;
    // Its leftmost and its topmost note differ, so their corner can be a goal's.
    pile = _below(looseAt & (metrics.pile * metrics.pileGrowth), [...regions.values, ...tiles.values], metrics.noteGap);
  }

  final seats = <String, Rect>{};
  final solid = [...regions.values, ...tiles.values, for (final note in drawn) notes[note.id]!];
  for (final thought in thoughts) {
    final head = thought.seated ? metrics.thoughtHead : 0.0;
    final stackedCards = [for (final card in thought.cards) if (!places.containsKey(card.id)) card];
    final tall = head + stackedCards.fold(0.0, (sum, card) => sum + card.height + metrics.noteGap);
    final size = Size(metrics.agentNoteWidth, math.max(tall, metrics.thoughtRoom));
    var kept = places[thoughtPlace(thought.id)];
    // Seated where a goal region now stands, or a note that has come back: it
    // steps into a clear spot.
    if (kept != null) {
      final covers = kept & Size(size.width, tall);
      if (_hit(covers, regions.values) != null ||
          (thought.failed && thought.about.any((id) => notes[id]?.overlaps(covers) ?? false))) {
        kept = null;
      }
    }
    final about = [for (final id in thought.about) ?notes[id] ?? vacated[id]];
    final at = kept ?? _seat(about, vacated[thought.about.firstOrNull], solid, size, Offset(metrics.left, ground), metrics);
    seats[thought.id] = at & Size.square(thought.seated ? metrics.thoughtTile : 0);
    var y = at.dy + head;
    for (final card in thought.cards) {
      if (places[card.id] case final placed?) {
        final rect = placed & Size(card.width, card.height);
        final clear = _hit(rect, stacked) != null ? _below(rect, stacked, metrics.noteGap) & rect.size : rect;
        notes[card.id] = clear;
        solid.add(clear);
      } else {
        notes[card.id] = Rect.fromLTWH(at.dx, y, card.width, card.height);
        y += card.height + metrics.noteGap;
      }
    }
    solid.add(at & size);
  }
  return CanvasLayout(
    metrics: metrics,
    columns: columns,
    regions: regions,
    agents: tiles,
    notes: notes,
    thoughts: seats,
    pile: pile,
    looseAt: looseAt,
  );
}

/// Where [rect] stands once moved down past all of [solid] it would cover.
Offset _below(Rect rect, List<Rect> solid, double gap) {
  var at = rect;
  for (var hit = _hit(at, solid); hit != null; hit = _hit(at, solid)) {
    at = Offset(at.left, hit.bottom + gap) & at.size;
  }
  return at.topLeft;
}

Rect? _hit(Rect rect, Iterable<Rect> others) {
  for (final other in others) {
    if (rect.overlaps(other)) return other;
  }
  return null;
}

/// Where its [first] note was, else right of what it is about, under it, left
/// of it, then further out.
Offset _seat(
  List<Rect> about,
  Rect? first,
  List<Rect> solid,
  Size size,
  Offset ground,
  CanvasMetrics metrics,
) {
  final around = about.isEmpty ? ground & Size.zero : about.reduce((a, b) => a.expandToInclude(b));
  final gap = metrics.gap;
  final spots = [
    ?first?.topLeft,
    Offset(around.right + gap, around.top),
    Offset(around.left, around.bottom + gap),
    Offset(around.left - size.width - gap, around.top),
    for (var i = 1; i < 8; i++) ...[
      Offset(around.right + gap + i * 120, around.top),
      Offset(around.left, around.bottom + gap + i * 120),
    ],
  ];
  for (final spot in spots) {
    if (_hit(spot & size, solid) == null) return spot;
  }
  final lowest = solid.fold(ground.dy, (low, rect) => math.max(low, rect.bottom));
  return Offset(metrics.left, lowest + gap);
}
