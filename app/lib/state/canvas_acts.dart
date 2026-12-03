/// What this phone asked of a workspace's canvas and the host does not show
/// yet (goal #8283, decision 74): a note on its way, notes being moved, a goal
/// act, a thought asked for or answered. Each draws itself on the host's
/// canvas until the host's own says the same, or the host refuses it.
library;

import 'package:flutter/foundation.dart' show listEquals, setEquals;

import '../proto/messages.dart';
import 'app_state.dart';
import 'canvas_model.dart' show actRefusal;
import 'derive.dart' show channelText;
import 'media.dart';

/// One thing asked of [channel]'s canvas. [sent] is false while it waits for
/// the link; [done] once the host answered that it is on the board.
abstract base class CanvasMutation extends Mutation {
  CanvasMutation({
    required super.id,
    required this.channel,
    this.sent = false,
    this.done = false,
    this.resultId,
    super.delivery,
    super.reason,
  });

  final String channel;
  final bool sent;
  final bool done;

  /// The note or thought the host made of it.
  final String? resultId;

  /// The message that asks it.
  ClientMsg message();

  CanvasMutation copy({bool? sent, bool? done, String? resultId, Delivery? delivery, String? reason});

  CanvasMutation acked(String? id) => copy(done: true, resultId: id);

  @override
  CanvasMutation withDelivery(Delivery delivery, {String? reason}) => copy(delivery: delivery, reason: reason);

  /// Asked and not answered: it goes again once the host's canvas is back,
  /// unless that canvas already shows it.
  bool get unsent => !sent && !done && delivery != Delivery.failed;

  /// What a drop leaves of something the host does the same twice.
  @override
  Mutation? dropped() => done || delivery == Delivery.failed ? this : copy(sent: false);

  /// The effect on the host's canvas, or the canvas itself when it has none.
  WorkspaceCanvas draw(WorkspaceCanvas canvas);

  /// What it is drawn on while the host has sent no canvas; null when it
  /// changes only what such a canvas holds.
  WorkspaceCanvas? get bare => null;

  /// The same canvas in gives the same canvas out, so a screen that compares
  /// by identity redraws only for a change.
  WorkspaceCanvas? _drawnFrom;
  WorkspaceCanvas? _drawn;

  @override
  AppState apply(AppState state) {
    final canvas = state.canvases[channel] ?? bare;
    if (canvas == null) return state;
    if (!identical(canvas, _drawnFrom)) {
      _drawnFrom = canvas;
      _drawn = draw(canvas);
    }
    final next = _drawn!;
    if (identical(next, canvas)) return state;
    return state.copyWith(canvases: {...state.canvases, channel: next});
  }
}

WorkspaceCanvas _with(WorkspaceCanvas canvas, {List<GoalStanding>? goals, List<CanvasNote>? notes, List<Thought>? thoughts}) =>
    WorkspaceCanvas(goals: goals ?? canvas.goals, notes: notes ?? canvas.notes, thoughts: thoughts ?? canvas.thoughts);

CanvasNote _moved(CanvasNote note, {required String? goal, required bool? waiting}) => CanvasNote(
      id: note.id,
      by: note.by,
      at: note.at,
      text: note.text,
      media: note.media,
      goal: goal,
      told: goal != null && note.goal == goal && note.told,
      brought: note.brought == null
          ? null
          : Brought(
              what: note.brought!.what,
              waiting: waiting ?? note.brought!.waiting,
              suggested: (waiting ?? note.brought!.waiting) ? note.brought!.suggested : null,
            ),
    );

/// A note on its way: a new one, or one of yours typed over. It stays drawn
/// when it did not go, so its words are never lost.
abstract base class PendingNote extends CanvasMutation {
  PendingNote({
    required super.id,
    required super.channel,
    required this.text,
    required this.at,
    this.media = const [],
    this.before = const {},
    super.sent,
    super.done,
    super.resultId,
    super.delivery,
    super.reason,
  });

  final String text;
  final int at;

  /// What was picked for it here, which is uploaded before it is sent.
  final List<Attachment> media;

  /// The notes the host showed when this was first asked: a new one with the
  /// same words, after a lost answer, is this one.
  final Set<String> before;

  /// The note it is drawn over as another one.
  String? get replaces => null;

  /// Everything it carries, in the order it is drawn.
  List<Media> get carried => [for (final item in media) item.media];

  BroughtIn? get brought => null;

  /// What the canvas calls it until the host names it.
  String get localId => 'p$id';

  String get noteId => resultId ?? localId;

  /// Asked again after it did not go, as [words], carrying [more] and no
  /// longer what stood at [without] in [carried].
  PendingNote again(String words, [List<Attachment> more = const [], Set<int> without = const {}]);

  @override
  PendingNote copy({bool? sent, bool? done, String? resultId, Delivery? delivery, String? reason});

  /// What is left of [media], the first of which stands at [from] in
  /// [carried], with [more] after it that neither it nor [held] names.
  List<Attachment> _rest(List<Attachment> more, Set<int> without, {int from = 0, Iterable<String> held = const []}) {
    final kept = [for (final (i, item) in media.indexed) if (!without.contains(from + i)) item];
    final ids = {...held, for (final item in kept) item.id};
    return [...kept, ...more.where((item) => ids.add(item.id))];
  }

  List<String> get _uploads => [for (final item in media) item.name];

  List<SentFile> get _files => [
        for (final item in media)
          if (item.file case final file?) SentFile(upload: item.name, name: file.name),
      ];

  @override
  bool get appliesWhenFailed => true;

  /// The words are the person's, and show whatever the host has sent.
  @override
  WorkspaceCanvas get bare => const WorkspaceCanvas();

  /// The note it was typed over leaves the canvas while it goes, and comes
  /// back if it did not.
  @override
  WorkspaceCanvas draw(WorkspaceCanvas canvas) {
    if (canvas.notes.any((note) => note.id == noteId)) return canvas;
    final replaced = delivery == Delivery.failed ? null : replaces;
    final drawn = CanvasNote(
      id: noteId,
      by: const YouAuthor(),
      at: at,
      text: text,
      media: carried,
      brought: brought == null ? null : Brought(what: brought!, waiting: true),
    );
    final placed = canvas.notes.any((note) => note.id == replaced);
    return _with(canvas, notes: [
      for (final note in canvas.notes)
        if (note.id != replaced) note else drawn,
      if (!placed) drawn,
    ]);
  }

  /// Whether [note] reads as this one, for an answer that was lost.
  bool _same(CanvasNote note) => note.by is YouAuthor && note.text.trim() == text.trim();

  @override
  bool settledBy(AppState server) {
    final notes = server.canvases[channel]?.notes ?? const <CanvasNote>[];
    if (resultId case final id?) return notes.any((note) => note.id == id);
    return delivery == Delivery.unconfirmed && notes.any((note) => !before.contains(note.id) && _same(note));
  }

  @override
  Mutation? dropped() => done || delivery == Delivery.failed
      ? this
      : sent
          ? copy(sent: false, delivery: Delivery.unconfirmed)
          : this;
}

/// A note typed, said or brought in.
final class NoteAdd extends PendingNote {
  NoteAdd({
    required super.id,
    required super.channel,
    required super.text,
    required super.at,
    super.media,
    this.brought,
    super.before,
    this.fileInto,
    super.sent,
    super.done,
    super.resultId,
    super.delivery,
    super.reason,
  });

  @override
  final BroughtIn? brought;

  /// Hand it to this goal once the host has it.
  final String? fileInto;

  @override
  NoteAdd again(String words, [List<Attachment> more = const [], Set<int> without = const {}]) => NoteAdd(
        id: id,
        channel: channel,
        text: words,
        at: at,
        media: _rest(more, without),
        brought: brought,
        before: before,
        fileInto: fileInto,
        delivery: Delivery.sending,
      );

  @override
  NoteAdd copy({bool? sent, bool? done, String? resultId, Delivery? delivery, String? reason}) => NoteAdd(
        id: id,
        channel: channel,
        text: text,
        at: at,
        media: media,
        brought: brought,
        before: before,
        fileInto: fileInto,
        sent: sent ?? this.sent,
        done: done ?? this.done,
        resultId: resultId ?? this.resultId,
        delivery: delivery ?? this.delivery,
        reason: reason ?? this.reason,
      );

  /// The upload names are sent by the controller, which reads the bytes.
  @override
  ClientMsg message() => AddNoteMsg(
        request: id,
        channel: channel,
        text: text,
        media: _uploads,
        files: _files,
        brought: brought,
      );
}

CanvasNote _reworded(CanvasNote note, String text) => CanvasNote(
      id: note.id,
      by: note.by,
      at: note.at,
      text: text,
      media: note.media,
      goal: note.goal,
      told: note.told,
      brought: note.brought,
    );

/// A note of yours typed over. With words and every file it had, the host
/// changes it where it is; otherwise it puts a new note in its place and
/// discards it, keeping [kept] without another upload.
final class NoteEdit extends PendingNote {
  NoteEdit({
    required super.id,
    required super.channel,
    required this.note,
    required super.text,
    required super.at,
    required this.held,
    this.kept = const [],
    this.was = const {},
    super.media,
    super.before,
    super.sent,
    super.done,
    super.resultId,
    super.delivery,
    super.reason,
  });

  final String note;

  /// What [note] carried when this was first asked.
  final List<Media> held;

  /// What of [held] it still carries.
  final List<Media> kept;

  /// The words the host may still show from before this.
  final Set<String> was;

  /// The board edits text only and takes no blank one.
  bool get inPlace => text.trim().isNotEmpty && media.isEmpty && kept.length == held.length;

  @override
  String get noteId => resultId ?? (inPlace ? note : localId);

  @override
  String? get replaces => inPlace ? null : note;

  @override
  List<Media> get carried => [...kept, ...super.carried];

  @override
  NoteEdit again(String words, [List<Attachment> more = const [], Set<int> without = const {}]) {
    final left = [for (final (i, item) in kept.indexed) if (!without.contains(i)) item];
    return NoteEdit(
      id: id,
      channel: channel,
      note: note,
      text: words,
      at: at,
      held: held,
      kept: left,
      was: was,
      media: _rest(more, without, from: kept.length, held: [for (final item in left) item.id]),
      before: before,
      delivery: Delivery.sending,
    );
  }

  @override
  NoteEdit copy({bool? sent, bool? done, String? resultId, Delivery? delivery, String? reason}) => NoteEdit(
        id: id,
        channel: channel,
        note: note,
        text: text,
        at: at,
        held: held,
        kept: kept,
        was: was,
        media: media,
        before: before,
        sent: sent ?? this.sent,
        done: done ?? this.done,
        resultId: resultId ?? this.resultId,
        delivery: delivery ?? this.delivery,
        reason: reason ?? this.reason,
      );

  @override
  ClientMsg message() => EditNoteMsg(
        request: id,
        channel: channel,
        note: note,
        text: text,
        keep: [for (final item in kept) item.id],
        media: _uploads,
        files: _files,
      );

  /// In place it changes only the words, and is drawn as a card of its own
  /// only when its note is gone and they did not go.
  @override
  WorkspaceCanvas draw(WorkspaceCanvas canvas) {
    if (!inPlace) return super.draw(canvas);
    if (resultId case final id? when id != note && canvas.notes.any((other) => other.id == id)) return canvas;
    final target = canvas.notes.where((other) => other.id == note).firstOrNull;
    if (target == null) return delivery == Delivery.failed ? super.draw(canvas) : canvas;
    if (target.text == text) return canvas;
    return _with(canvas, notes: [for (final other in canvas.notes) other.id == note ? _reworded(other, text) : other]);
  }

  /// A note of media alone has no words to be known by, so what it carries
  /// counts too, and the old one is gone from a host that took the edit.
  @override
  bool _same(CanvasNote other) =>
      super._same(other) &&
      setEquals({for (final item in other.media) item.id}, {for (final item in carried) item.id});

  /// In place, an answered edit stays drawn over the words it replaced, since
  /// the host answers before it sends the canvas that holds the new ones. A
  /// host that answers another id put a new note in this one's place.
  @override
  bool settledBy(AppState server) {
    final canvas = server.canvases[channel];
    if (canvas == null) return false;
    final target = canvas.notes.where((other) => other.id == note).firstOrNull;
    if (!inPlace) return super.settledBy(server) && (resultId != null || target == null);
    if (resultId != null && resultId != note) return super.settledBy(server);
    if (target == null) return done || super.settledBy(server);
    String read(String words) => channelText(server, words).trim();
    final shown = read(target.text);
    final stale = was.any((words) => read(words) == shown);
    return done ? shown == read(text) || !stale : shown == read(text) && !stale;
  }
}

/// Notes discarded, restored, filed, unfiled or placed.
final class NoteActing extends CanvasMutation {
  NoteActing({
    required super.id,
    required super.channel,
    required this.notes,
    required this.act,
    this.kept = const [],
    super.sent,
    super.done,
    super.resultId,
    super.delivery,
    super.reason,
  });

  final List<String> notes;
  final NoteAct act;

  /// For [RestoreNotes]: the notes as they were, drawn until the host has
  /// them back.
  final List<CanvasNote> kept;

  @override
  NoteActing copy({bool? sent, bool? done, String? resultId, Delivery? delivery, String? reason}) => NoteActing(
        id: id,
        channel: channel,
        notes: notes,
        act: act,
        kept: kept,
        sent: sent ?? this.sent,
        done: done ?? this.done,
        resultId: resultId ?? this.resultId,
        delivery: delivery ?? this.delivery,
        reason: reason ?? this.reason,
      );

  @override
  ClientMsg message() => NoteActMsg(request: id, channel: channel, notes: notes, act: act);

  @override
  WorkspaceCanvas draw(WorkspaceCanvas canvas) {
    final named = notes.toSet();
    final shown = {for (final note in canvas.notes) note.id};
    return switch (act) {
      DiscardNotes() => _with(
          canvas,
          notes: [for (final note in canvas.notes) if (!named.contains(note.id)) note],
          thoughts: [for (final thought in canvas.thoughts) if (!named.contains(thought.id)) thought],
        ),
      RestoreNotes() => _with(canvas, notes: [
          ...canvas.notes,
          for (final note in kept) if (!shown.contains(note.id)) note,
        ]),
      FileNotes(:final goal) => _with(canvas, notes: [
          for (final note in canvas.notes) named.contains(note.id) ? _moved(note, goal: goal, waiting: false) : note,
        ]),
      UnfileNotes() => _with(canvas, notes: [
          for (final note in canvas.notes)
            named.contains(note.id) ? _moved(note, goal: null, waiting: kept.any((k) => k.id == note.id)) : note,
        ]),
      PlaceNotes() => _with(canvas, notes: [
          for (final note in canvas.notes) named.contains(note.id) ? _moved(note, goal: note.goal, waiting: false) : note,
        ]),
    };
  }

  @override
  bool settledBy(AppState server) {
    final canvas = server.canvases[channel];
    if (canvas == null) return false;
    final held = {for (final note in canvas.notes) note.id: note};
    final named = notes.map((id) => held[id]);
    return switch (act) {
      DiscardNotes() => named.every((note) => note == null) && !canvas.thoughts.any((t) => notes.contains(t.id)),
      RestoreNotes() => named.every((note) => note != null),
      FileNotes(:final goal) => done && named.every((note) => note == null || note.goal == goal),
      UnfileNotes() => done && named.every((note) => note == null || note.goal == null),
      PlaceNotes() => named.every((note) => note == null || !(note.brought?.waiting ?? false)),
    };
  }
}

/// A goal parked, put away, reviewed, nudged or restarted. Given while devbox
/// is away it waits here, and goes in order with the answers held then.
final class GoalActing extends CanvasMutation {
  GoalActing({
    required super.id,
    required super.channel,
    required this.goal,
    required this.act,
    required this.at,
    super.sent,
    super.done,
    super.resultId,
    super.delivery,
    super.reason,
  });

  final String goal;
  final GoalAct act;

  /// When it was asked, Unix seconds on the phone's clock.
  final int at;

  /// Whether doing it twice does it twice: a nudge types again, a restart
  /// ends the lead the first one started.
  bool get _once => act == GoalAct.nudge || act == GoalAct.restart;

  /// Never left the phone, so the host's canvas cannot show it landed. One that
  /// left and was not answered waits for that canvas first, since the host
  /// refuses a second park or review.
  bool get queued => unsent && delivery != Delivery.unconfirmed;

  String? get failure => delivery == Delivery.failed ? reason : null;

  @override
  GoalActing copy({bool? sent, bool? done, String? resultId, Delivery? delivery, String? reason}) => GoalActing(
        id: id,
        channel: channel,
        goal: goal,
        act: act,
        at: at,
        sent: sent ?? this.sent,
        done: done ?? this.done,
        resultId: resultId ?? this.resultId,
        delivery: delivery ?? this.delivery,
        reason: reason ?? this.reason,
      );

  @override
  ClientMsg message() => GoalActMsg(request: id, channel: channel, goal: goal, act: act);

  GoalStanding _changed(GoalStanding now) => GoalStanding(
        id: now.id,
        title: now.title,
        state: now.state,
        at: now.at,
        stalled: act == GoalAct.nudge || act == GoalAct.restart || act == GoalAct.park ? false : now.stalled,
        parked: switch (act) { GoalAct.park => at, GoalAct.unpark => null, _ => now.parked },
        waits: act == GoalAct.reviewed ? null : now.waits,
        reviewed: act == GoalAct.reviewed ? at : now.reviewed,
        fresh: act == GoalAct.putAway || act == GoalAct.reviewed ? false : now.fresh,
        finishedAt: now.finishedAt,
        result: now.result,
        pr: now.pr,
        movedAt: now.movedAt,
        moves: now.moves,
      );

  @override
  WorkspaceCanvas draw(WorkspaceCanvas canvas) {
    if (!canvas.goals.any((each) => each.id == goal)) return canvas;
    return _with(canvas, goals: [for (final each in canvas.goals) each.id == goal ? _changed(each) : each]);
  }

  final Object _logSide = Object();

  /// What waits for devbox draws nothing: the canvas says `sends when back`
  /// where it was given. Putting news away is the shelf's own tidying and
  /// draws at once.
  @override
  AppState apply(AppState state) {
    if (unsent && act != GoalAct.putAway) return state;
    final drawn = super.apply(state);
    return switch (act) {
      GoalAct.nudge || GoalAct.restart || GoalAct.park => goalNotStalled(_logSide, drawn, channel, goal),
      GoalAct.unpark || GoalAct.reviewed || GoalAct.putAway => drawn,
    };
  }

  /// A nudge and a restart write nothing the canvas shows until the lead works
  /// again, so they draw until it does; a refusal is not carried into the
  /// goal's next quiet spell.
  @override
  bool settledBy(AppState server) {
    final canvas = server.canvases[channel];
    if (canvas == null) return false;
    final standing = canvas.goals.where((each) => each.id == goal).firstOrNull;
    if (standing == null) return done;
    return switch (act) {
      GoalAct.park => standing.parked != null,
      GoalAct.unpark => standing.parked == null,
      GoalAct.reviewed => standing.waits == null,
      GoalAct.putAway => !standing.fresh,
      GoalAct.nudge || GoalAct.restart => (done || delivery == Delivery.failed) && !standing.stalled,
    };
  }

  /// A nudge or a restart the host never answered may not have landed: the
  /// card comes back rather than typing to a lead twice.
  @override
  Mutation? dropped() => done || delivery == Delivery.failed
      ? this
      : !sent
          ? this
          : _once
              ? null
              : copy(sent: false, delivery: Delivery.unconfirmed);
}

/// A headless agent asked to think notes through, or to sort them.
final class ThinkAsking extends CanvasMutation {
  ThinkAsking({
    required super.id,
    required super.channel,
    required this.kind,
    required this.notes,
    required this.at,
    super.sent,
    super.done,
    super.resultId,
    super.delivery,
    super.reason,
  });

  final ThinkKind kind;
  final List<String> notes;
  final int at;

  String get thoughtId => resultId ?? 'p$id';

  @override
  ThinkAsking copy({bool? sent, bool? done, String? resultId, Delivery? delivery, String? reason}) => ThinkAsking(
        id: id,
        channel: channel,
        kind: kind,
        notes: notes,
        at: at,
        sent: sent ?? this.sent,
        done: done ?? this.done,
        resultId: resultId ?? this.resultId,
        delivery: delivery ?? this.delivery,
        reason: reason ?? this.reason,
      );

  @override
  ClientMsg message() => ThinkMsg(request: id, channel: channel, kind: kind, notes: notes);

  @override
  WorkspaceCanvas draw(WorkspaceCanvas canvas) => canvas.thoughts.any((t) => t.id == thoughtId)
      ? canvas
      : _with(canvas, thoughts: [
          ...canvas.thoughts,
          Thought(id: thoughtId, at: at, kind: kind, notes: notes, state: const ThoughtThinking()),
        ]);

  @override
  bool settledBy(AppState server) =>
      resultId != null && (server.canvases[channel]?.thoughts.any((t) => t.id == resultId) ?? false);

  /// Asking twice would think twice.
  @override
  Mutation? dropped() => done || delivery == Delivery.failed || !sent ? this : null;
}

/// Your words to a thought, posted in its thread.
final class ThoughtReply extends CanvasMutation {
  ThoughtReply({
    required super.id,
    required super.channel,
    required this.thought,
    required this.text,
    required this.at,
    this.after = 0,
    super.sent,
    super.done,
    super.resultId,
    super.delivery,
    super.reason,
  });

  final String thought;
  final String text;
  final int at;

  /// How many of your lines the thought held when this was asked.
  final int after;

  @override
  ThoughtReply copy({bool? sent, bool? done, String? resultId, Delivery? delivery, String? reason}) => ThoughtReply(
        id: id,
        channel: channel,
        thought: thought,
        text: text,
        at: at,
        after: after,
        sent: sent ?? this.sent,
        done: done ?? this.done,
        resultId: resultId ?? this.resultId,
        delivery: delivery ?? this.delivery,
        reason: reason ?? this.reason,
      );

  @override
  ClientMsg message() => PostMsg(request: id, channel: channel, text: text, thread: thought);

  int _mine(Thought thought) => thought.said.where((said) => said.kind == SaidKind.you).length;

  @override
  WorkspaceCanvas draw(WorkspaceCanvas canvas) {
    final target = canvas.thoughts.where((t) => t.id == thought).firstOrNull;
    if (target == null || _mine(target) > after) return canvas;
    return _with(canvas, thoughts: [
      for (final each in canvas.thoughts)
        if (each.id == thought)
          Thought(
            id: each.id,
            at: each.at,
            kind: each.kind,
            notes: each.notes,
            state: const ThoughtThinking(),
            by: each.by,
            bundles: each.bundles,
            said: [...each.said, Said(at: at, by: const YouAuthor(), kind: SaidKind.you, text: text)],
          )
        else
          each,
    ]);
  }

  @override
  bool settledBy(AppState server) {
    final target = server.canvases[channel]?.thoughts.where((t) => t.id == thought).firstOrNull;
    return target != null && _mine(target) > after;
  }

  @override
  Mutation? dropped() => done || delivery == Delivery.failed ? this : copy(sent: false, delivery: Delivery.unconfirmed);
}

bool _unread(String reason, String type) =>
    reason.startsWith('unreadable message') && reason.contains('unknown variant `$type`');

/// Whether [reason] is a host too old to read `add_note`, which answers with a
/// bare `Refused` that names no request.
bool refusesNotes(String reason) => _unread(reason, 'add_note');

/// The same for `edit_note`, which a host that takes new notes may not read.
bool refusesEdits(String reason) => _unread(reason, 'edit_note');

/// What the host refused, as the canvas says it: `// #21 wasn't nudged` over
/// the host's reason (BR's refusal).
typedef CanvasRefusal = ({int request, String line, String reason});

String? _refused(CanvasMutation mutation) => switch (mutation) {
      GoalActing(:final goal, :final act) => actRefusal(goal, act),
      NoteActing(:final notes, :final act) => switch (act) {
          FileNotes() => "// #${notes.first} wasn't filed",
          DiscardNotes() => "// #${notes.first} wasn't discarded",
          RestoreNotes() || UnfileNotes() || PlaceNotes() => null,
        },
      _ => null,
    };

extension CanvasQueue on AppState {
  /// Everything asked of a canvas and not yet shown or put away; the same list
  /// until one of them changes.
  List<CanvasMutation> get canvasQueue => mutations.derive(
        #canvas,
        (all) => all.of<CanvasMutation>().toList(),
        (before, now) => listEquals(before, now) ? before : now,
      );

  /// The notes of [channel] something is still on its way for.
  Set<String> canvasWaiting(String channel) => {
        for (final mutation in mutations.of<CanvasMutation>())
          if (mutation.channel == channel && !mutation.done && mutation.delivery != Delivery.failed)
            ...switch (mutation) {
              PendingNote() => [mutation.noteId],
              NoteActing(:final notes) => notes,
              _ => const <String>[],
            },
      };

  /// No [T] on its way can go to a host that cannot read one.
  AppState notesFailed<T extends PendingNote>(String reason) {
    var next = mutations;
    for (final note in mutations.of<T>()) {
      if (note.done || note.delivery == Delivery.failed) continue;
      next = next.update(note.id, (_) => note.withDelivery(Delivery.failed, reason: reason));
    }
    return copyWith(mutations: next, refused: reason);
  }

  /// The goal acts and note moves the host refused, oldest first.
  List<CanvasRefusal> canvasRefusals(String channel) => [
        for (final mutation in mutations.of<CanvasMutation>())
          if (mutation.channel == channel && mutation.delivery == Delivery.failed)
            if (_refused(mutation) case final line?)
              (request: mutation.id, line: line, reason: mutation.reason ?? ''),
      ];

  /// Thoughts asked for that the host refused to take on.
  List<ThinkAsking> canvasRefusedThoughts(String channel) => [
        for (final mutation in mutations.of<ThinkAsking>())
          if (mutation.channel == channel && mutation.delivery == Delivery.failed) mutation,
      ];

  /// The notes of [channel] that did not go: their words are kept.
  Set<String> canvasUnsent(String channel) => {
        for (final mutation in mutations.of<PendingNote>())
          if (mutation.channel == channel && mutation.delivery == Delivery.failed) mutation.noteId,
      };

  /// The notes of [channel] the host holds under older words than the ones
  /// that did not go.
  Set<String> canvasUnsentEdits(String channel) => {
        for (final mutation in mutations.of<NoteEdit>())
          if (mutation.channel == channel && mutation.delivery == Delivery.failed && mutation.inPlace) mutation.note,
      };

  /// Those drawn as another note than the one typed over, each with that note.
  Map<String, String> canvasUnsentOver(String channel) => {
        for (final mutation in mutations.of<PendingNote>())
          if (mutation.channel == channel && mutation.delivery == Delivery.failed)
            mutation.noteId: ?mutation.replaces,
      };
}
