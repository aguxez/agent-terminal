/// What your hands are doing with the canvas's notes: what is gathered, the
/// note being typed or said, the canvas line with its undo, and the
/// goal a drop lights. The surface and what stands over and under it read it.
library;

import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/widgets.dart';

import '../../proto/messages.dart';
import '../../state/canvas_aside.dart';
import '../../state/canvas_camera.dart';
import '../../state/canvas_layout.dart';
import '../../state/canvas_model.dart';
import '../../state/media.dart';
import '../../state/sketch.dart';
import '../../voice/voice_input.dart';
import '../box_attach.dart' show Picks, withFiles;
import '../composer.dart';
import '../media_tiles.dart' show noteRemoveTime;
import 'canvas_controller.dart';

/// What the canvas asks of the host, for one channel.
abstract interface class CanvasAsks {
  /// Returns the name the canvas draws the note under until the host's own,
  /// or null when nothing was asked.
  String? addNote(String text, {List<Attachment> media, BroughtIn? brought, String? fileInto});

  /// Types over [note], keeping [keep] of what it carries and adding [media].
  /// Returns the name the edit is drawn under, or null when nothing was asked.
  String? editNote(String note, String text, {List<Media> keep, List<Attachment> media});
  void noteAct(List<String> notes, NoteAct act, {List<CanvasNote> kept});

  /// Drops what never reached the host: a note, or an edit of one.
  void forgetNote(String note);

  /// Sends such a note again with what it carries, [more] besides and without
  /// what stood at [without] among what it carried.
  void retryNote(String note, {String? text, List<Attachment> more, Set<int> without});
  String? think(ThinkKind kind, List<String> notes);
  String? retryThought(String thought, ThinkKind kind, List<String> notes);
  void replyThought(String thought, String text);
  void goalAct(String goal, GoalAct act);
  void linkGoals(String a, String b, {bool unlink = false});
  void dismissRefusal(int request);
}

/// What the canvas line teaches on a first look.
const canvasHint = 'double-tap to type a note · hold 1 s to say one · hold and drag to gather';

/// The same on a phone with voice input off.
const canvasQuietHint = 'double-tap to type a note · hold and drag to gather';

const _listeningHint = 'listening · let go to check the words';
const _listeningKeyHint = 'listening · press again to stop';

/// How long the canvas keeps a line.
const _sayFor = Duration(milliseconds: 6000);

/// A finger on the mic for less than this brushed it: nothing was said.
const _micMeant = Duration(milliseconds: 300);

/// How long a goal stays outlined after something landed in it.
const _flashFor = Duration(milliseconds: 1400);

/// The key a note that is not on the board yet has on the canvas.
const draftNote = 'draft';

typedef DeskLine = ({String text, VoidCallback? undo});

/// The note being typed: [card] is what it was; null for a new one.
typedef Typing = ({NoteCard? card, Offset at, int since});

class CanvasDesk extends ChangeNotifier {
  CanvasDesk({
    required TickerProvider vsync,
    required this.controller,
    required this.places,
    required this.asks,
    required VoiceInput? Function() voice,
    required bool Function() reduceMotion,
    required this.onStall,
    required this.onMakeGoal,
    required this.pick,
    required this.front,
  }) {
    dictation = Dictation(vsync: vsync, voice: voice, controller: _spoken, reduceMotion: reduceMotion);
    dictation.addListener(notifyListeners);
    text.addListener(_typed);
    for (final key in _keys) {
      key.addListener(_focused);
    }
  }

  final CanvasController controller;

  /// Where notes were put by hand, in world pixels.
  final Map<String, Offset> places;

  /// Null where the canvas only shows.
  CanvasAsks? Function() asks;

  /// A suggestion or a drop for a goal that went quiet opens its stall card.
  ValueChanged<String> onStall;

  /// Opens the New goal sheet on these words.
  ValueChanged<String> onMakeGoal;

  /// Asks the person for photos or files to go with a note that has [held];
  /// null when they picked nothing.
  Future<Picks?> Function(List<Attachment> held) pick;

  /// Whether nothing stands over the canvas, so a field may take the keyboard.
  bool Function() front;

  /// Where in the world a point of the window is; null off the canvas. The
  /// surface sets it.
  Offset? Function(Offset global)? dropAt;

  /// What the canvas holds, as the screen last read it.
  CanvasAside aside = const CanvasAside();

  late final Dictation dictation;
  final _spoken = TextEditingController();
  final text = TextEditingController();

  /// A node for each note opened, so that going from one note to the next asks
  /// for the keyboard again.
  FocusNode get focus => _focus;
  late FocusNode _focus = _node();

  FocusNode _node() => FocusNode(debugLabel: 'canvas note')..addListener(_focused);

  /// The touch that last caught the canvas in motion: it is not a tap away
  /// from a field.
  int? _caught;
  String? _answering;

  /// The thought's card whose own field has the keyboard.
  String? get answering => _answering;

  void catches(int pointer) => _caught = pointer;
  bool caughtBy(int pointer) => _caught == pointer;

  void answers(String card, bool on) {
    if (on) {
      _answering = card;
    } else if (_answering == card) {
      _answering = null;
    } else {
      return;
    }
    notifyListeners();
  }

  /// The goal a carried note is over, and the one something just landed in.
  final over = ValueNotifier<String?>(null);
  final flashed = ValueNotifier<String?>(null);

  /// The typed note's `attach` and `draw` keys: a keyboard moving to one has
  /// not left the note.
  final attachFocus = FocusNode(debugLabel: 'attach to note');
  final drawFocus = FocusNode(debugLabel: 'draw on note');

  /// The same for what the note carries, and the `remove` for what is picked.
  final carriedFocus = FocusNode(debugLabel: 'carried by note');
  final removeFocus = FocusNode(debugLabel: 'remove from note');

  List<FocusNode> get _keys => [attachFocus, drawFocus, carriedFocus, removeFocus];

  final _gathered = <String>{};
  final _selectedGoals = <String>{};
  Typing? _typing;

  /// Picked for the note being typed, to go with it, and what it had and still
  /// has, each with its place in that; [_media] is the two as it draws them.
  List<Attachment> _added = const [];
  List<({int at, Media item})> _kept = const [];
  List<Media> _media = const [];

  /// What a tap picked of it, and what `remove` is taking off.
  Media? _marked;
  Media? _going;
  Timer? _goingTimer;
  String? _leftOut;

  /// A picker or the pad stands over the typed note: it takes the keyboard, and
  /// Android's picker hides the app, without the note being left.
  bool _covered = false;
  Offset? _listening;

  /// The mic has been pressed and its words are not in yet.
  bool _speaking = false;

  /// Runs while a finger has not been on the mic long enough to be meant.
  Timer? _brushing;
  bool _released = false;
  DeskLine? _line;
  bool _sortOffered = false;
  Timer? _lineTimer;
  Timer? _flashTimer;
  int _lines = 0;
  bool _disposed = false;

  Set<String> get gathered => _gathered;
  Set<String> get selectedGoals => _selectedGoals;
  Typing? get typing => _typing;

  /// What the typed note carries now; the same list until that changes.
  List<Media> get media => _media;
  Media? get marked => _marked;
  Media? get going => _going;

  /// Why a pick for the typed note left something out.
  String? get leftOut => _leftOut;

  /// Where the note being said stands.
  Offset? get listening => _listening;
  DeskLine? get line => _line;
  bool get sortOffered => _sortOffered;

  /// Whether this phone can be talked to.
  bool get hears => dictation.voice() != null;

  /// Whether something said now would be taken.
  bool get canListen => asks() != null && hears && _typing == null && !_speaking && dictation.idle;

  String get teaching => hears ? canvasHint : canvasQuietHint;

  /// How long the line being typed is: the canvas measures again when it grows.
  int get lines => _lines;

  /// The gathered notes the canvas still draws, oldest first; those of one
  /// time, and after them those of none, top down.
  List<NoteCard> get picked {
    final cards = [for (final id in _gathered) ?aside.card(id)];
    Offset spot(NoteCard card) => controller.layout.notes[card.id]?.topLeft ?? Offset.zero;
    int age(NoteCard a, NoteCard b) => switch ((a.at, b.at)) {
          (final first?, final second?) => first.compareTo(second),
          (null, null) => 0,
          (null, _) => 1,
          (_, null) => -1,
        };
    return cards
      ..sort((a, b) {
        final older = age(a, b);
        if (older != 0) return older;
        final down = spot(a).dy.compareTo(spot(b).dy);
        return down != 0 ? down : spot(a).dx.compareTo(spot(b).dx);
      });
  }

  /// The loose notes an agent could read: those the board holds.
  List<String> get sortable => [for (final card in aside.loose) if (card.gatherable) card.id];

  /// The canvas changed: what left it is no longer gathered.
  void read(CanvasAside now) {
    if (identical(now, aside)) return;
    aside = now;
    _gathered.removeWhere((id) => !(aside.card(id)?.gatherable ?? false));
  }

  @override
  void notifyListeners() {
    if (!_disposed) super.notifyListeners();
  }

  /// Gathering ends the note being typed: the foot is the gathered notes'.
  void toggle(String id) {
    if (!_gathered.remove(id)) {
      if (!(aside.card(id)?.gatherable ?? false)) return;
      commit();
      _selectedGoals.clear();
      _gathered.add(id);
    }
    notifyListeners();
  }

  /// Selects or deselects a goal on the canvas for manual linking.
  void toggleGoal(String id) {
    if (asks() == null) return;
    if (!_selectedGoals.remove(id)) {
      commit();
      _gathered.clear();
      _selectedGoals.add(id);
    }
    notifyListeners();
  }

  /// Drops selected goals that are no longer on the canvas.
  void pruneGoals(Set<String> openIds) {
    _selectedGoals.removeWhere((id) => !openIds.contains(id));
  }

  void clearGoals() {
    if (_selectedGoals.isEmpty) return;
    _selectedGoals.clear();
    notifyListeners();
  }

  /// Links all selected goals pairwise, or unlinks them if every pair is
  /// already linked.
  void linkSelected(CanvasModel model) {
    final ask = asks();
    final ids = [for (final goal in model.goals) if (_selectedGoals.contains(goal.id)) goal.id];
    if (ask == null || ids.length < 2) return;
    final pairs = <(String, String)>[
      for (var i = 0; i < ids.length; i++)
        for (var j = i + 1; j < ids.length; j++) (ids[i], ids[j]),
    ];
    final allLinked = pairs.every((pair) => model.areLinked(pair.$1, pair.$2));
    for (final (a, b) in pairs) {
      if (allLinked || !model.areLinked(a, b)) {
        ask.linkGoals(a, b, unlink: allLinked);
      }
    }
    _selectedGoals.clear();
    say(
      allLinked
          ? (ids.length == 2 ? 'unlinked #${ids[0]} and #${ids[1]}' : 'unlinked ${ids.length} goals')
          : (ids.length == 2 ? 'linked #${ids[0]} and #${ids[1]}' : 'linked ${ids.length} goals'),
    );
  }

  /// A tap on a note picks it up or puts it down, and a tap on the only one
  /// picked writes in it where it can be written in. One that can't be picked
  /// up, as one that did not go, is written in at once.
  void tap(NoteCard card, Offset at) {
    if (asks() == null) return;
    if (!card.gatherable) {
      edit(card, at);
    } else if (card.editable && _gathered.length == 1 && _gathered.contains(card.id)) {
      commit();
      _gathered.clear();
      edit(card, at);
    } else if (_gathered.isNotEmpty || !(card.said?.asking ?? false)) {
      // A question is answered on its card: a tap there starts no gathering.
      toggle(card.id);
    }
  }

  void gather(Iterable<String> ids) {
    final taken = [for (final id in ids) if (aside.card(id)?.gatherable ?? false) id];
    if (taken.isNotEmpty) {
      commit();
      _selectedGoals.clear();
    }
    _gathered.addAll(taken);
    notifyListeners();
  }

  /// Tapping an answered thought's agent tile gathers all of its gatherable
  /// notes at once, or clears them when all are already gathered.
  void toggleThought(String thoughtId) {
    if (asks() == null) return;
    final cluster = aside.thoughts.where((thought) => thought.id == thoughtId).firstOrNull;
    if (cluster == null) return;
    final ids = [for (final card in cluster.cards) if (card.gatherable) card.id];
    if (ids.isEmpty) return;
    if (ids.every(_gathered.contains)) {
      _gathered.removeAll(ids);
      notifyListeners();
    } else {
      gather(ids);
    }
  }

  /// When any card of a thought is gathered and that thought still has
  /// ungathered gatherable cards, offers the full set for `all N`.
  ({int count, List<String> ids})? get thoughtMore {
    final thoughts = {for (final card in picked) ?card.said?.thought};
    if (thoughts.isEmpty) return null;
    final ids = [
      for (final cluster in aside.thoughts)
        if (thoughts.contains(cluster.id))
          for (final card in cluster.cards)
            if (card.gatherable) card.id,
    ];
    if (ids.isEmpty || ids.every(_gathered.contains)) return null;
    return (count: ids.length, ids: ids);
  }

  void gatherThoughtAll() {
    if (thoughtMore case final more?) gather(more.ids);
  }

  void clear() {
    if (_gathered.isEmpty && _selectedGoals.isEmpty) return;
    _gathered.clear();
    _selectedGoals.clear();
    notifyListeners();
  }

  /// A tap on bare canvas puts several gathered notes down at once: one near
  /// miss must not lose them.
  void putDown() {
    final were = [..._gathered];
    clear();
    say('cleared', undo: () => gather(were));
  }

  void say(String? words, {VoidCallback? undo, bool stays = false}) {
    _lineTimer?.cancel();
    _line = words == null ? null : (text: words, undo: undo);
    if (words != null && !stays) _lineTimer = Timer(_sayFor, () => say(null));
    notifyListeners();
  }

  void undo() {
    final back = _line?.undo;
    say(null);
    back?.call();
  }

  void flash(String goal) {
    _flashTimer?.cancel();
    flashed.value = goal;
    _flashTimer = Timer(_flashFor, () => flashed.value = null);
  }

  void offerSort(bool on) {
    if (_sortOffered == on) return;
    _sortOffered = on;
    notifyListeners();
  }

  // Typing and saying.

  int _now() => DateTime.now().millisecondsSinceEpoch ~/ 1000;

  /// A point of the view, as the world has it.
  Offset inView(double across, double down, [Offset by = Offset.zero]) {
    final view = controller.viewport;
    return controller.camera.value.toWorld(Offset(view.width * across, view.height * down)) + by;
  }

  /// Brings [world] to where it can be typed at, when it is too far to read.
  void _comeTo(Offset world, {required bool still}) {
    if (controller.camera.value.scale >= 0.85) return;
    final view = controller.viewport;
    controller.flyTo(Camera.placing(world, Offset(view.width / 2, view.height * 0.35), 1), still: still);
  }

  /// A new note at [at].
  void startNote(Offset at, {bool still = false, String words = ''}) {
    if (asks() == null) return;
    commit();
    dictation.clearNote();
    _comeTo(at, still: still);
    _typing = (card: null, at: at, since: _now());
    _open(words);
  }

  /// A new note where you are looking, for what has no spot to double-tap.
  void addHere({bool still = false}) => startNote(inView(0.5, 0.4, const Offset(-84, -24)), still: still);

  void edit(NoteCard card, Offset at) {
    if (asks() == null || _typing != null || !(card.editable || card.unsent)) return;
    _typing = (card: card, at: at, since: _now());
    _open(card.text);
  }

  void _carry() => _media = [for (final had in _kept) had.item, for (final item in _added) item.media];

  void _open(String words) {
    _kept = [for (final (at, item) in (_typing?.card?.media ?? const <Media>[]).indexed) (at: at, item: item)];
    _carry();
    text.value = TextEditingValue(text: words, selection: TextSelection.collapsed(offset: words.length));
    _lines = words.length;
    final old = _focus..removeListener(_focused);
    WidgetsBinding.instance.addPostFrameCallback((_) => old.dispose());
    _focus = _node()..requestFocus();
    notifyListeners();
  }

  void _typed() {
    if (_typing == null || text.text.length == _lines) return;
    _lines = text.text.length;
    notifyListeners();
  }

  void _focused() {
    if (!focus.hasFocus && !_keys.any((key) => key.hasFocus)) leave();
  }

  /// The keyboard or the app left the typed note.
  void leave() {
    if (!_covered) commit();
  }

  /// The typed note's `attach`.
  Future<void> attach() => _under(() => pick(_added), (picks) {
        if (picks == null) return;
        final had = {for (final each in _kept) each.item.id};
        _added = [for (final item in picks.attached) if (!had.contains(item.id)) item];
        _marked = null;
        _carry();
        _leftOut = picks.note;
        // The note draws what was picked before it is sent.
        for (final item in picks.attached) {
          if (item.preview case final preview?) mediaPreviews[item.id] = preview;
        }
      });

  /// The typed note's `draw`: what [open]'s pad gives back goes on the note.
  Future<void> draw(Future<Uint8List?> Function() open) => _under(open, (png) {
        if (png == null) return;
        // Past the highest it still has, so taking one off doubles no number.
        final last = _media.fold(0, (top, item) => math.max(top, mediaPreviews[item.id]?.drawing ?? 0));
        final drawing = drawingAttachment(png, last + 1);
        _added = withFiles(_added, [drawing]);
        _marked = null;
        _carry();
        mediaPreviews[drawing.id] = drawing.preview!;
      });

  /// A tap on something the typed note carries picks it, and one on the picked
  /// lets it go.
  void mark(Media item) {
    if (_typing == null || _going != null) return;
    _marked = identical(_marked, item) ? null : item;
    _focus.requestFocus();
    notifyListeners();
  }

  /// `remove`: the picked one leaves the note, which stays typed.
  void remove() {
    if (_marked == null || _going != null) return;
    _going = _marked;
    _goingTimer = Timer(noteRemoveTime, () {
      _drop();
      notifyListeners();
    });
    _focus.requestFocus();
    notifyListeners();
  }

  /// Takes what is leaving off the note.
  void _drop() {
    _goingTimer?.cancel();
    final at = _media.indexWhere((item) => identical(item, _going));
    _going = null;
    if (at < 0) return;
    _marked = null;
    if (at < _kept.length) {
      _kept = [..._kept]..removeAt(at);
    } else {
      _added = [..._added]..removeAt(at - _kept.length);
    }
    _carry();
  }

  /// The note stays open under what [open] puts over it, takes what came of it
  /// and has the keyboard again.
  Future<void> _under<T>(Future<T> Function() open, void Function(T came) take) async {
    final typing = _typing;
    if (typing == null || _covered) return;
    _covered = true;
    _unfocus();
    final T came;
    try {
      came = await open();
    } finally {
      _covered = false;
    }
    // Something else ended the note meanwhile: what came of it has no note.
    if (_disposed || !identical(_typing, typing)) return;
    take(came);
    _focus.requestFocus();
    notifyListeners();
  }

  /// Keeps what was typed and what the note carries now; a note left with
  /// neither goes.
  void commit() {
    final typing = _typing;
    final asks = this.asks();
    if (typing == null || asks == null) return;
    _drop();
    final added = _added;
    final kept = [for (final had in _kept) had.item];
    final removed = {
      for (var at = 0; at < (typing.card?.media.length ?? 0); at++)
        if (!_kept.any((had) => had.at == at)) at,
    };
    _close();
    final words = text.text.trim();
    final card = typing.card;
    if (card == null) {
      if (words.isNotEmpty || added.isNotEmpty) _keep(asks.addNote(words, media: added), typing.at);
      notifyListeners();
      return;
    }
    final empty = words.isEmpty && kept.isEmpty && added.isEmpty;
    if (card.unsent) {
      if (empty) {
        card.unsentEdit ? _discard([card]) : asks.forgetNote(card.id);
      } else if (card.unsentEdit || card.media.isNotEmpty || card.note?.brought != null) {
        // Words left as they were are its own, as it holds them.
        asks.retryNote(card.id, text: words == card.text ? null : words, more: added, without: removed);
      } else {
        asks.forgetNote(card.id);
        _keep(asks.addNote(words, media: added), typing.at);
      }
    } else if (empty) {
      _discard([card]);
    } else if (words != card.text || added.isNotEmpty || removed.isNotEmpty) {
      asks.editNote(card.id, words == card.text ? card.note?.text ?? words : words, keep: kept, media: added);
    }
    notifyListeners();
  }

  /// Escape on a note you had: it is left as it was, words and all it carried.
  /// False when none is being typed over.
  bool revert() {
    if (_typing?.card == null) return false;
    _close();
    notifyListeners();
    return true;
  }

  /// Nothing is typed any more.
  void _close() {
    _typing = null;
    _added = const [];
    _kept = const [];
    _media = const [];
    _marked = null;
    _going = null;
    _goingTimer?.cancel();
    _leftOut = null;
    _unfocus();
  }

  void _unfocus() {
    focus.unfocus();
    for (final key in _keys) {
      key.unfocus();
    }
  }

  void _keep(String? note, Offset at) {
    if (note != null) places[note] = at;
  }

  /// Records from now. The note fills at [at], under the finger that rested
  /// there, or else where you are looking: at once, or under a [held] mic once
  /// the finger has stayed on it.
  Future<void> listen({bool still = false, bool held = false, Offset? at}) async {
    if (asks() == null || _typing != null || _speaking || !dictation.idle) return;
    _speaking = true;
    _released = false;
    _spoken.clear();
    if (held) {
      _brushing = Timer(_micMeant, () => _fill(still: still, held: true));
    } else {
      _fill(still: still, at: at);
    }
    await dictation.start();
    if (_disposed) return;
    if (!_speaking) {
      unawaited(dictation.cancel());
    } else if (dictation.idle) {
      _hush();
    } else if (_released) {
      await heard(kept: true);
    }
  }

  void _fill({required bool still, bool held = false, Offset? at}) {
    _brushing = null;
    // A note said under a finger hangs centred from it.
    final spot = at == null ? inView(0.5, 0.4, const Offset(-84, -40)) : at - const Offset(84, 0);
    _comeTo(at ?? spot, still: still);
    _listening = spot;
    say(held || at != null ? _listeningHint : _listeningKeyHint, stays: true);
  }

  /// Nothing is being said any more.
  void _hush() {
    _speaking = false;
    _brushing?.cancel();
    _brushing = null;
    if (_listening == null) return;
    _listening = null;
    say(null);
  }

  /// The mic is let go: the words open to be checked, or are dropped.
  Future<void> heard({required bool kept}) async {
    if (!_speaking) return;
    final keep = kept && _brushing == null;
    // Let go before the mic had opened: it ends as soon as it has.
    if (dictation.idle) {
      if (keep) {
        _released = true;
      } else {
        _hush();
      }
      return;
    }
    if (!keep) {
      _hush();
      await dictation.cancel();
      return;
    }
    final at = _listening;
    if (at == null) return;
    say(null);
    await dictation.finish();
    if (_disposed) return;
    _speaking = false;
    _listening = null;
    final words = _spoken.text.trim();
    if (words.isNotEmpty && front()) {
      startNote(at, words: words, still: true);
      return;
    }
    // Something was opened while they were read: they are kept, unchecked.
    if (words.isNotEmpty) _keep(asks()?.addNote(words), at);
    notifyListeners();
  }

  // What the gathered can become.

  void discard() {
    final cards = picked;
    _gathered.clear();
    _discard(cards);
    notifyListeners();
  }

  void _discard(List<NoteCard> cards) {
    final asks = this.asks();
    if (asks == null || cards.isEmpty) return;
    final notes = [for (final card in cards) if (!card.unsent || card.unsentEdit) ?card.note];
    final thoughts = {for (final card in cards) ?card.said?.thought};
    for (final card in cards) {
      if (card.unsent) asks.forgetNote(card.id);
    }
    final ids = [for (final note in notes) note.id];
    if (ids.isNotEmpty) asks.noteAct(ids, const DiscardNotes());
    if (thoughts.isNotEmpty) asks.noteAct([...thoughts], const DiscardNotes());
    say(
      'discarded ${cards.length}',
      undo: ids.isEmpty ? null : () => asks.noteAct(ids, const RestoreNotes(), kept: notes),
    );
  }

  /// Hands [cards] to [goal], outlines it and offers the way back. A goal
  /// that went quiet is woken first: what was gathered stays gathered.
  bool file(List<NoteCard> cards, String goal) {
    final asks = this.asks();
    final home = aside.home(goal);
    final moving = [for (final card in cards) if (card.goal != goal && card.failure == null) card];
    if (asks == null || home == null || moving.isEmpty) return false;
    if (home.stalled) {
      onStall(goal);
      return false;
    }
    _gathered.clear();
    // What stays loose is not packed again while the goal grows.
    _holdLoose();
    final notes = [for (final card in moving) ?card.note];
    final loose = [for (final note in notes) if (note.goal == null) note.id];
    final from = <String, List<String>>{};
    for (final note in notes) {
      if (note.goal case final old?) (from[old] ??= []).add(note.id);
    }
    if (notes.isNotEmpty) asks.noteAct([for (final note in notes) note.id], FileNotes(goal));
    // An agent's line is not a note yet: it becomes one, in the goal.
    for (final card in moving) {
      if (card.note == null) asks.addNote(card.text, fileInto: goal);
    }
    flash(goal);
    final lead = home.lead == null ? '' : ' · ${home.lead} is told';
    say(
      '${moving.length} added to #${home.id} ${home.title}$lead',
      undo: notes.isEmpty
          ? null
          : () {
              if (loose.isNotEmpty) asks.noteAct(loose, const UnfileNotes());
              for (final MapEntry(key: old, value: ids) in from.entries) {
                asks.noteAct(ids, FileNotes(old));
              }
            },
    );
    notifyListeners();
    return true;
  }

  /// Pulled off a goal's hairline and put down at [at]: loose again.
  void unfile(List<NoteCard> cards, Map<String, Offset> at) {
    final asks = this.asks();
    final notes = [for (final card in cards) ?card.note];
    if (asks == null || notes.isEmpty) return;
    places.addAll(at);
    asks.noteAct([for (final note in notes) note.id], const UnfileNotes());
    // One that was never put on the canvas would go back to the tray.
    final brought = [for (final note in notes) if (note.brought != null) note.id];
    if (brought.isNotEmpty) asks.noteAct(brought, const PlaceNotes());
    notifyListeners();
  }

  void _holdLoose() {
    for (final card in aside.loose) {
      if (controller.layout.notes[card.id] case final rect?) places.putIfAbsent(card.id, () => rect.topLeft);
    }
  }

  /// A goal named [name] left the phone, gathered from [notes]: it stands where
  /// they are, and they and the rest keep their spots. Read before the canvas
  /// is laid out without them.
  void begun(String name, List<String> notes) {
    final layout = controller.layout;
    final at = [
      for (final id in notes) ...[
        ?layout.notes[id],
        if (layout.thoughts[id] case final seat? when !seat.isEmpty) seat,
        for (final cluster in aside.thoughts)
          if (cluster.id == id)
            for (final card in cluster.cards) ?layout.notes[card.id],
      ],
    ];
    if (at.isEmpty) return;
    _holdLoose();
    places.putIfAbsent(goalPlace(name), () => goalSpot(at, layout.metrics));
  }

  /// Where a carried note was put down.
  void put(Map<String, Offset> at) {
    places.addAll(at);
    notifyListeners();
  }

  /// The names of what the gathered notes carry, which goes with their goal.
  List<String> get carried {
    final seen = <String>{};
    final names = <String>[];
    for (final card in picked) {
      if (seen.add(card.id)) names.addAll(card.media.map(mediaName));
      for (final id in card.said?.notes ?? const <String>[]) {
        final note = aside.asked(id);
        if (note != null && note.loose && seen.add(note.id)) names.addAll(note.media.map(mediaName));
      }
    }
    return names;
  }

  /// What the host is given to hand to a goal for the gathered cards: their
  /// loose notes, and for each thought its id and the loose notes it was asked
  /// about, each once.
  List<String> get handedIds {
    final ids = <String>{};
    for (final card in picked) {
      if (card.note case final note?) ids.add(note.id);
      final said = card.said;
      if (said == null) continue;
      ids.add(said.thought);
      ids.addAll(said.notes.where((id) => aside.asked(id)?.loose ?? false));
    }
    return ids.toList();
  }

  /// The gathered notes as the start of a goal. They stay gathered until it
  /// goes.
  void makeGoal({String? title}) {
    final cards = picked;
    if (cards.isEmpty) return;
    onMakeGoal([?title, for (final card in cards) if (card.text.isNotEmpty) card.text].join('\n'));
  }

  /// The thought asked for here, until the canvas has shown where it sat down.
  String? sought;

  void think() {
    final notes = [for (final card in picked) ?card.note?.id];
    if (notes.isEmpty) return;
    sought = asks()?.think(ThinkKind.think, notes);
    clear();
  }

  /// What a thought's line offers: what was asked about goes to its goal.
  void act(NoteCard card) {
    final said = card.said;
    final goal = said?.goal;
    if (said == null || goal == null) return;
    file([
      for (final id in said.notes)
        if (aside.asked(id) case final note? when note.loose && note.gatherable) note,
    ], goal);
  }

  void answer(NoteCard card, String words) {
    final thought = card.said?.thought;
    if (thought != null) asks()?.replyThought(thought, words);
  }

  void retry(NoteCard card) {
    final said = card.said;
    if (said == null) return;
    final kind = aside.sorts.any((thought) => thought.id == said.thought) ? ThinkKind.sort : ThinkKind.think;
    asks()?.retryThought(said.thought, kind, said.notes);
  }

  // The tray.

  /// One tap files a brought-in thing where it was suggested; undo puts it
  /// back in the tray.
  void fileBrought(TrayItem item) {
    final asks = this.asks();
    final home = item.home;
    if (asks == null || home == null) return;
    if (home.stalled) {
      onStall(home.id);
      return;
    }
    asks.noteAct([item.id], FileNotes(home.id));
    flash(home.id);
    final lead = home.lead == null ? '' : ' · ${home.lead} is told';
    say(
      'filed in #${home.id} ${home.title}$lead',
      undo: () => asks.noteAct([item.id], const UnfileNotes(), kept: [item.note]),
    );
  }

  /// Puts a brought-in thing on the canvas at [at].
  void placeBrought(String note, Offset at) {
    final asks = this.asks();
    if (asks == null) return;
    places[note] = at;
    asks.noteAct([note], const PlaceNotes());
  }

  @override
  void dispose() {
    _disposed = true;
    _lineTimer?.cancel();
    _flashTimer?.cancel();
    _brushing?.cancel();
    _goingTimer?.cancel();
    dictation.dispose();
    _spoken.dispose();
    text.dispose();
    focus.dispose();
    for (final key in _keys) {
      key.dispose();
    }
    over.dispose();
    flashed.dispose();
    super.dispose();
  }
}
