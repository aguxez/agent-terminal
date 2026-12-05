/// What a workspace's canvas holds beside its goals (goal #8283; Open Design
/// `specs/canvas-handoff.md`): the loose notes, the notes handed to each goal,
/// the brought-in tray, the shelf and what headless agents said about notes.
/// Read once per change of the canvas or the log, so building them parses
/// nothing.
library;

import '../proto/messages.dart';
import 'media.dart';
import 'app_state.dart';
import 'canvas_acts.dart';
import 'derive.dart';
import 'since_left.dart';
import 'workspace_goals.dart';

final _spaces = RegExp(r'\s+');

/// A goal by a name short enough for a button: its first three words.
String shortGoalName(String title) {
  final words = title.trim().split(_spaces);
  return words.take(3).join(' ');
}

String _agoOf(int at, DateTime now) =>
    '${sinceLabel(now.difference(DateTime.fromMillisecondsSinceEpoch(at * 1000)))} ago';

/// One open goal as the tray, the notes and the pickers name it.
final class HomeGoal {
  const HomeGoal({
    required this.id,
    required this.title,
    required this.needsYou,
    required this.stalled,
    this.lead,
  });

  final String id;
  final String title;
  final bool needsYou;
  final bool stalled;
  final String? lead;

  String get name => shortGoalName(title);

  /// `needs you`, `working`, `stalled`.
  String get word => needsYou
      ? 'needs you'
      : stalled
          ? 'stalled'
          : 'working';

  @override
  bool operator ==(Object other) =>
      other is HomeGoal &&
      other.id == id &&
      other.title == title &&
      other.needsYou == needsYou &&
      other.stalled == stalled &&
      other.lead == lead;

  @override
  int get hashCode => Object.hash(id, title, needsYou, stalled, lead);
}

enum NoteLook { mine, agent, brought }

/// A note as the canvas draws it: loose, or on a goal's hairline.
final class NoteCard {
  const NoteCard({
    required this.id,
    required this.label,
    required this.text,
    required this.look,
    this.media = const [],
    this.goal,
    this.note,
    this.said,
    this.action,
    this.waiting = false,
    this.unsent = false,
    this.unsentEdit = false,
    this.failure,
  });

  /// The board's number, a phone's `p<request>` while it is on its way, or
  /// `t<thought>.<index>` for something an agent said in a thought.
  final String id;
  final String label;

  /// Its words; empty on a note that is only what it carries.
  final String text;
  final NoteLook look;

  /// The photos and files it carries, under its words.
  final List<Media> media;

  /// The goal it is handed to; null while loose.
  final String? goal;

  /// Null for a thought's line, which is not a note on the board.
  final CanvasNote? note;
  final ThoughtLine? said;

  /// `Add to #24`, where an agent's line points at a goal.
  final String? action;

  /// On its way, or waiting for the link.
  final bool waiting;

  /// A note that did not go; its words are kept for another try.
  final bool unsent;

  /// What did not go is an edit: the board holds the note as it was.
  final bool unsentEdit;

  /// Why a thought failed, on the card that offers it again.
  final String? failure;

  bool get loose => goal == null;

  /// When it was written or said, in unix seconds.
  int? get at => note?.at ?? said?.at;

  /// Its words, or the names of what it carries when it has none.
  String get summary => text.isNotEmpty ? text : media.map(mediaName).join(' · ');

  /// A note of yours, whatever it carries: a tap types into it.
  bool get editable => note != null && look == NoteLook.mine && loose && !waiting;

  /// Whether a hold or the marquee may take it: only what the host holds.
  bool get gatherable => failure == null && !waiting && !unsent && (said != null || loose && note != null);

  @override
  bool operator ==(Object other) =>
      other is NoteCard &&
      other.id == id &&
      other.label == label &&
      other.text == text &&
      other.look == look &&
      other.goal == goal &&
      other.action == action &&
      other.waiting == waiting &&
      other.unsent == unsent &&
      other.unsentEdit == unsentEdit &&
      other.failure == failure &&
      other.said == said &&
      other._carried == _carried;

  String get _carried => media.map((item) => '${item.id} ${mediaLine(item)}').join('\n');

  @override
  int get hashCode =>
      Object.hash(id, label, text, look, goal, action, waiting, unsent, unsentEdit, failure, said, _carried);
}

/// One line of a thought: which thought, what it said, and for a question
/// whether it was answered.
final class ThoughtLine {
  const ThoughtLine({
    required this.thought,
    required this.kind,
    required this.at,
    this.goal,
    this.choices = const [],
    this.answered,
    this.notes = const [],
    this.by,
  });

  final String thought;
  final SaidKind kind;
  final int at;
  final String? goal;
  final List<String> choices;

  /// What you answered a question with.
  final String? answered;

  /// The notes the thought was asked about.
  final List<String> notes;
  final Author? by;

  bool get asking => kind == SaidKind.asks && answered == null;

  @override
  bool operator ==(Object other) =>
      other is ThoughtLine &&
      other.thought == thought &&
      other.kind == kind &&
      other.at == at &&
      other.goal == goal &&
      other.answered == answered &&
      other.choices.join('\n') == choices.join('\n');

  @override
  int get hashCode => Object.hash(thought, kind, at, goal, answered, choices.join('\n'));
}

/// A thought's cluster on the canvas: the agent that answered, its lines, and
/// the notes it sits beside.
final class ThoughtCluster {
  const ThoughtCluster({
    required this.id,
    required this.notes,
    required this.cards,
    required this.state,
    this.by,
  });

  final String id;
  final List<String> notes;
  final List<NoteCard> cards;
  final ThoughtState state;
  final Author? by;
}

/// What waits in the tray.
final class TrayItem {
  const TrayItem({
    required this.id,
    required this.note,
    required this.kind,
    required this.age,
    required this.text,
    this.home,
    this.waiting = false,
    this.held = false,
  });

  final String id;
  final CanvasNote note;

  /// `link`, `text`, `photo`, `video`, `file`.
  final String kind;

  /// `2 h ago`.
  final String age;
  final String text;

  /// Where the host suggests it belongs.
  final HomeGoal? home;

  /// On its way: nothing can be asked of it yet.
  final bool waiting;

  /// It waits for the link.
  final bool held;

  String get label => held ? '$kind · $age · sends when back' : '$kind · $age';

  @override
  bool operator ==(Object other) =>
      other is TrayItem &&
      other.id == id &&
      other.kind == kind &&
      other.age == age &&
      other.text == text &&
      other.home == home &&
      other.waiting == waiting &&
      other.held == held;

  @override
  int get hashCode => Object.hash(id, kind, age, text, home, waiting, held);
}

String trayKind(CanvasNote note) {
  final brought = note.brought!.what.kind;
  if (brought == BroughtKind.link) return 'link';
  if (brought == BroughtKind.text) return 'text';
  return switch (note.media.firstOrNull?.kind) {
    MediaKind.photo => 'photo',
    MediaKind.video => 'video',
    MediaKind.file || null => 'file',
  };
}

/// A note's words, or the name of what it carries when it has none.
String noteWords(AppState state, CanvasNote note) {
  final text = channelText(state, note.text).trim();
  if (text.isNotEmpty) return text;
  return note.media.map(mediaName).join(' · ');
}

/// A file by its name; a drawing made on this phone by its number on its note;
/// a photo or a video by its kind, since it comes with none.
String mediaName(Media media) {
  if (media.file case final file?) return file.name;
  if (mediaPreviews[media.id]?.drawing case final number?) return 'drawing $number';
  return _mediaWord(media.kind);
}

/// `file · price-list.pdf`, `photo`: what a note carries, on its own line.
String mediaLine(Media media) => switch (media.file) {
      final file? => '${_mediaWord(media.kind)} · ${file.name}',
      null => _mediaWord(media.kind),
    };

String _mediaWord(MediaKind kind) => switch (kind) {
      MediaKind.photo => 'photo',
      MediaKind.video => 'video',
      MediaKind.file => 'file',
    };

/// A finished or parked goal on the shelf.
final class ShelfGoal {
  const ShelfGoal({
    required this.id,
    required this.title,
    required this.line,
    this.waits,
    this.fresh = false,
    this.parked = false,
    this.going = false,
    this.pr,
  });

  final String id;
  final String title;

  /// `merged into main · 7c1e9a0 · 8 h ago`.
  final String line;

  /// Set while it waits on your review: put away never touches it.
  final Waits? waits;

  /// News you have not put away.
  final bool fresh;
  final bool parked;

  /// Something asked of it still waits for devbox.
  final bool going;
  final PullRequest? pr;

  String get name => shortGoalName(title);

  @override
  bool operator ==(Object other) =>
      other is ShelfGoal &&
      other.id == id &&
      other.title == title &&
      other.line == line &&
      other.waits == waits &&
      other.fresh == fresh &&
      other.parked == parked &&
      other.going == going;

  @override
  int get hashCode => Object.hash(id, title, line, waits, fresh, parked, going);
}

final class Shelf {
  const Shelf({this.waiting = const [], this.parked = const [], this.done = const []});

  /// Finished by the agents, waiting on you: newest first.
  final List<ShelfGoal> waiting;

  /// Open goals you parked, the last parked first.
  final List<ShelfGoal> parked;

  /// The rest of the finished, unseen news first.
  final List<ShelfGoal> done;

  int get count => waiting.length + parked.length + done.length;

  List<ShelfGoal> get news => [for (final goal in done) if (goal.fresh) goal];

  bool get isEmpty => count == 0;
}

final class CanvasAside {
  const CanvasAside({
    this.loose = const [],
    this.ground = const [],
    this.used = const {},
    this.handed = const {},
    this.thoughts = const [],
    this.tray = const [],
    this.shelf = const Shelf(),
    this.homes = const [],
    this.parked = const {},
    this.sorts = const [],
  });

  /// Notes of no goal, oldest first.
  final List<NoteCard> loose;

  /// [loose] with the notes a thought holds among them: each keeps its spot,
  /// and a thought sits down where its first one was.
  final List<NoteCard> ground;

  /// The notes put away because they were used, by a thought that stands or a
  /// goal on its way, each with its turn in the order they were gathered.
  final Map<String, int> used;

  /// The notes on each open goal's hairline, oldest first.
  final Map<String, List<NoteCard>> handed;

  /// What agents said about notes, oldest first.
  final List<ThoughtCluster> thoughts;

  /// Oldest first.
  final List<TrayItem> tray;
  final Shelf shelf;

  /// The open goals that take notes: what asks of you first.
  final List<HomeGoal> homes;

  /// Goals off the canvas because you parked them.
  final Set<String> parked;

  /// The sorts asked for, by id.
  final List<Thought> sorts;

  HomeGoal? home(String id) => homes.where((goal) => goal.id == id).firstOrNull;

  NoteCard? card(String id) {
    for (final card in cards) {
      if (card.id == id) return card;
    }
    return null;
  }

  /// A note a thought was asked about, drawn or held by it.
  NoteCard? asked(String id) => card(id) ?? ground.where((card) => card.id == id).firstOrNull;

  /// Every note the canvas draws.
  Iterable<NoteCard> get cards => loose
      .followedBy(handed.values.expand((notes) => notes))
      .followedBy(thoughts.expand((cluster) => cluster.cards));
}

String _hhmm(int at) {
  final time = DateTime.fromMillisecondsSinceEpoch(at * 1000);
  String two(int n) => n.toString().padLeft(2, '0');
  return '${two(time.hour)}:${two(time.minute)}';
}

/// `you · 09:12` today, `you · mon` this week, `you · 2 dec` before.
String noteStamp(int at, DateTime now) {
  final time = DateTime.fromMillisecondsSinceEpoch(at * 1000);
  final days = DateTime(now.year, now.month, now.day).difference(DateTime(time.year, time.month, time.day)).inDays;
  if (days <= 0) return _hhmm(at);
  if (days == 1) return 'yesterday';
  if (days < 7) return const ['mon', 'tue', 'wed', 'thu', 'fri', 'sat', 'sun'][time.weekday - 1];
  const months = ['jan', 'feb', 'mar', 'apr', 'may', 'jun', 'jul', 'aug', 'sep', 'oct', 'nov', 'dec'];
  return '${time.day} ${months[time.month - 1]}';
}

NoteCard _card(
  AppState state,
  CanvasNote note,
  DateTime now,
  HomeGoal? goal, {
  required bool waiting,
  required bool unsent,
  required bool unsentEdit,
}) {
  final agent = note.by is AgentAuthor;
  final who = authorName(state, note.by);
  final String label;
  final look = note.brought != null
      ? NoteLook.brought
      : agent
          ? NoteLook.agent
          : NoteLook.mine;
  if (goal != null) {
    final lead = goal.lead;
    final said = lead == null ? 'added to #${goal.id}' : 'added to #${goal.id} · $lead leads it';
    label = note.brought != null
        ? 'brought in · ${trayKind(note)} · ${_agoOf(note.at, now)} · filed in #${goal.id}'
        : agent
            ? '$who found · #${goal.id}'
            : said;
  } else {
    label = switch (look) {
      NoteLook.brought => 'brought in · ${trayKind(note)} · ${_agoOf(note.at, now)}',
      NoteLook.agent => '$who · found',
      NoteLook.mine => 'you · ${noteStamp(note.at, now)}',
    };
  }
  return NoteCard(
    id: note.id,
    label: unsent
        ? '// not sent · text kept'
        : waiting && state.connection != Connection.live
            ? '$label · sends when back'
            : label,
    text: channelText(state, note.text).trim(),
    look: look,
    media: note.media,
    goal: goal?.id,
    note: note,
    waiting: waiting,
    unsent: unsent,
    unsentEdit: unsentEdit,
  );
}

const _saidWords = {
  SaidKind.option: 'option',
  SaidKind.risk: 'risk',
  SaidKind.asks: 'asks you',
  SaidKind.then: 'then',
  SaidKind.plain: 'said',
};

ThoughtCluster _cluster(AppState state, Thought thought, Map<String, HomeGoal> homes, Set<String> loose) {
  final cards = <NoteCard>[];
  final said = thought.said;
  // What a line pointing at a goal offers to file: what was asked about and is
  // still loose.
  final fileable = thought.notes.any(loose.contains);
  for (final (i, line) in said.indexed) {
    if (line.kind == SaidKind.you) continue;
    final who = authorName(state, line.by);
    final answer = line.kind == SaidKind.asks
        ? said.skip(i + 1).where((later) => later.kind == SaidKind.you).firstOrNull?.text
        : null;
    final goal = line.goal == null ? null : homes[line.goal];
    final tag = goal != null && line.kind == SaidKind.option ? 'already moving' : _saidWords[line.kind]!;
    cards.add(NoteCard(
      id: 't${thought.id}.$i',
      label: answer == null ? '$who · $tag' : '$who asked · you: $answer',
      text: channelText(state, line.text),
      look: NoteLook.agent,
      said: ThoughtLine(
        thought: thought.id,
        kind: line.kind,
        at: line.at,
        goal: goal?.id,
        choices: line.choices,
        answered: answer,
        notes: thought.notes,
        by: line.by,
      ),
      action: goal == null || !fileable ? null : 'Add to #${goal.id}',
    ));
  }
  final line =
      ThoughtLine(thought: thought.id, kind: SaidKind.plain, at: thought.at, notes: thought.notes, by: thought.by);
  switch (thought.state) {
    case ThoughtThinking():
      cards.add(NoteCard(
        id: 't${thought.id}.wait',
        label: readingWord(thought.notes.length),
        text: '',
        look: NoteLook.agent,
        said: line,
        waiting: true,
      ));
    case ThoughtFailed(:final reason):
      cards.add(NoteCard(
        id: 't${thought.id}.failed',
        label: thoughtFailedWord(thought.kind),
        text: '',
        look: NoteLook.agent,
        said: line,
        failure: reason,
      ));
    case ThoughtAnswered():
      break;
  }
  return ThoughtCluster(id: thought.id, notes: thought.notes, cards: cards, state: thought.state, by: thought.by);
}

/// `// reading 3 notes…`, while a headless agent has them.
String readingWord(int notes) => '// reading $notes ${notes == 1 ? 'note' : 'notes'}…';

String thoughtFailedWord(ThinkKind kind) =>
    kind == ThinkKind.think ? "// it didn't think it through" : "// it didn't sort them";

ShelfGoal _shelved(AppState state, GoalStanding goal, DateTime now, {required bool going}) {
  final title = channelText(state, goal.title);
  final waits = going ? ' · sends when back' : '';
  if (goal.parked case final parked? when goal.finishedAt == null) {
    final quiet = Duration(seconds: (parked - goal.movedAt).clamp(0, 1 << 40));
    return ShelfGoal(
      id: goal.id,
      title: title,
      line: 'parked · was quiet ${sinceLabel(quiet)} · nothing lost$waits',
      parked: true,
      going: going,
    );
  }
  final at = goal.finishedAt ?? goal.movedAt;
  final result = channelText(state, goal.result ?? '').split('\n').first.trim();
  final ended = result.isNotEmpty
      ? result
      : switch (goal.state) {
          TaskState.failed => 'failed',
          TaskState.canceled => 'closed',
          _ => 'finished',
        };
  final reviewed = goal.reviewed;
  final when = reviewed == null
      ? _agoOf(at, now)
      : 'you ${goal.pr == null ? 'read' : 'reviewed'} it ${noteStamp(reviewed, now)}';
  return ShelfGoal(
    id: goal.id,
    title: title,
    line: '$ended · $when$waits',
    waits: goal.reviewed == null ? goal.waits : null,
    fresh: goal.fresh,
    going: going,
    pr: goal.pr,
  );
}

/// The canvas of [workspaceId] read beside [workspace]'s goals, with this
/// phone's pending changes already drawn in [state].
CanvasAside canvasAside(AppState state, String workspaceId, WorkspaceModel workspace, {DateTime? now}) {
  final channel = state.channelOf(workspaceId)?.id;
  final canvas = channel == null ? null : state.canvases[channel];
  if (channel == null || canvas == null) return const CanvasAside();
  final at = now ?? DateTime.now();
  final standings = {for (final goal in canvas.goals) goal.id: goal};
  final parked = {
    for (final goal in canvas.goals)
      if (goal.parked != null && goal.finishedAt == null) goal.id,
  };

  // Acts on a goal that still wait for devbox.
  final going = {
    for (final act in state.mutations.of<GoalActing>())
      if (act.channel == channel && act.unsent) act.goal,
  };

  HomeGoal homeOf(WorkspaceGoal goal) => HomeGoal(
        id: goal.id,
        title: goal.row.title,
        needsYou: goal.row.state == GoalRowState.needsYou,
        stalled: goal.row.state == GoalRowState.failed || (standings[goal.id]?.stalled ?? false),
        lead: goal.lead == null ? null : authorName(state, goal.lead!),
      );
  final homes = [
    for (final goal in workspace.needsYou) if (!parked.contains(goal.id)) homeOf(goal),
    for (final goal in workspace.working)
      if (!parked.contains(goal.id) && goal.row.state != GoalRowState.failed) homeOf(goal),
    for (final goal in workspace.working)
      if (!parked.contains(goal.id) && goal.row.state == GoalRowState.failed) homeOf(goal),
  ];
  final byId = {for (final goal in homes) goal.id: goal};

  // A goal on its way carries its notes with it: they are not loose any more.
  final used = <String, int>{};
  final gone = <String>{};
  for (final post in state.pendingPosts(channel)) {
    if (post.notSent(state.connection)) continue;
    for (final (i, note) in post.notes.indexed) {
      used[note] = i;
      gone.add(note);
    }
  }
  final waiting = state.canvasWaiting(channel);
  final unsent = state.canvasUnsent(channel);
  final unsentEdits = state.canvasUnsentEdits(channel);
  NoteCard cardOf(CanvasNote note, HomeGoal? goal) => _card(
        state,
        note,
        at,
        goal,
        waiting: waiting.contains(note.id),
        unsent: unsent.contains(note.id),
        unsentEdit: unsentEdits.contains(note.id),
      );

  final loose = <NoteCard>[];
  final handed = <String, List<NoteCard>>{};
  final tray = <TrayItem>[];
  for (final note in canvas.notes) {
    if (gone.contains(note.id)) continue;
    final brought = note.brought;
    if (note.goal case final goal?) {
      final home = byId[goal];
      if (home != null) {
        (handed[goal] ??= []).add(cardOf(note, home));
      }
    } else if (brought != null && brought.waiting && !unsent.contains(note.id)) {
      final going = waiting.contains(note.id);
      tray.add(TrayItem(
        id: note.id,
        note: note,
        kind: trayKind(note),
        age: _agoOf(note.at, at),
        text: noteWords(state, note),
        home: going || brought.suggested == null ? null : byId[brought.suggested],
        waiting: going,
        held: going && state.connection != Connection.live,
      ));
    } else {
      loose.add(cardOf(note, null));
    }
  }

  final shelved = [
    for (final goal in canvas.goals)
      if (goal.finishedAt != null || parked.contains(goal.id)) _shelved(state, goal, at, going: going.contains(goal.id)),
  ];
  int when(ShelfGoal shelved) {
    final goal = standings[shelved.id]!;
    return goal.parked ?? goal.finishedAt ?? goal.movedAt;
  }

  int newestFirst(ShelfGoal a, ShelfGoal b) => when(b).compareTo(when(a));
  final waits = shelved.where((goal) => goal.waits != null).toList()..sort(newestFirst);
  final idle = shelved.where((goal) => goal.parked).toList()..sort(newestFirst);
  final done = shelved.where((goal) => goal.waits == null && !goal.parked).toList()
    ..sort((a, b) => a.fresh == b.fresh ? newestFirst(a, b) : (a.fresh ? -1 : 1));

  // What the host would not even take on reads as a thought that failed.
  final thoughts = [
    ...canvas.thoughts,
    for (final refused in state.canvasRefusedThoughts(channel))
      Thought(
        id: refused.thoughtId,
        at: refused.at,
        kind: refused.kind,
        notes: refused.notes,
        state: ThoughtFailed(refused.reason ?? ''),
      ),
  ];
  final free = {for (final card in loose) card.id};
  final held = <String>{};
  for (final thought in thoughts) {
    if (thought.kind != ThinkKind.think || (thought.state is ThoughtFailed && thought.said.isEmpty)) continue;
    for (final (i, note) in thought.notes.indexed) {
      if (!free.contains(note)) continue;
      used[note] = i;
      held.add(note);
    }
  }

  // A thought handed to a goal leaves like its notes: each of its cards is put
  // away with its turn, so it exits with the same motion.
  for (final thought in thoughts) {
    if (!gone.contains(thought.id)) continue;
    for (final card in _cluster(state, thought, byId, free).cards) {
      used[card.id] = used[thought.id] ?? 0;
    }
  }

  return CanvasAside(
    loose: [for (final card in loose) if (!held.contains(card.id)) card],
    ground: loose,
    used: used,
    handed: handed,
    thoughts: [
      for (final thought in thoughts)
        if (thought.kind == ThinkKind.think && !gone.contains(thought.id)) _cluster(state, thought, byId, free),
    ],
    tray: tray,
    shelf: Shelf(waiting: waits, parked: idle, done: done),
    homes: homes,
    parked: parked,
    sorts: [for (final thought in thoughts) if (thought.kind == ThinkKind.sort) thought],
  );
}
