/// The canvas: one surface you pan and pinch, with the workspace's goals
/// placed on it as regions, the agents of no goal under them and the notes
/// among them. Only what is on screen builds, and moving the camera rebuilds
/// nothing that stays there.
library;

import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../design/motion.dart';
import '../../design/style.dart';
import '../../design/tokens.dart';
import '../../proto/messages.dart';
import '../../state/app_state.dart';
import '../../state/canvas_aside.dart';
import '../../state/canvas_camera.dart';
import '../../state/canvas_layout.dart';
import '../../state/canvas_model.dart';
import '../../state/derive.dart';
import '../agent_peek_of.dart';
import '../../design/focus_ring.dart';
import '../../design/glass.dart';
import '../strip_tile.dart';
import 'canvas_controller.dart';
import 'canvas_desk.dart';
import 'draw_pad.dart';
import 'canvas_gesture.dart';
import 'canvas_end_bar.dart';
import 'canvas_hold_ring.dart';
import 'canvas_note.dart';
import 'canvas_sheets.dart' show showGoalTasksSheet;
import 'canvas_world.dart';
import 'goal_links_painter.dart';
import 'goal_region.dart';

/// How far past the surface's edges things are already built, in screen px.
const _reach = 200.0;

/// What something over shrinks to as it fades, and a note that was used.
const _goneTo = 0.98;
const _usedTo = 0.96;

/// The most notes that take turns; the rest go with the last of them.
const _staggered = 5;

/// Something on its way off the canvas.
typedef _Gone = ({Widget widget, Rect rect, Duration delay, double to});

/// The share of the surface a screen reader's scroll moves by.
const _page = 0.6;

/// The most ways a second a dropped note's own speed gives its settle.
const _fastest = 12.0;

class CanvasSurface extends StatefulWidget {
  const CanvasSurface({
    required this.state,
    required this.model,
    required this.aside,
    required this.desk,
    required this.logged,
    required this.controller,
    required this.memory,
    required this.closeDock,
    required this.unread,
    required this.onOpenGoal,
    required this.onAsk,
    required this.onSteer,
    required this.onOpenAgent,
    required this.onTerminate,
    required this.onRetryPost,
    required this.onDeletePost,
    this.onTwoFingerHold,
    this.lit,
    this.under = 0,
    this.over = 0,
    super.key,
  });

  final AppState state;
  final CanvasModel model;
  final CanvasAside aside;
  final CanvasDesk desk;

  /// The workspace's log is here: before it the goals have no tasks yet.
  final bool logged;
  final CanvasController controller;
  final CanvasMemory memory;

  /// Closes the dock; true when it was open.
  final bool Function() closeDock;
  final int Function(String goal) unread;

  /// A goal just sent from this screen, while its light is on it.
  final String? lit;

  /// How much of the canvas's foot and head stands under what floats there.
  final double under;
  final double over;
  final ValueChanged<String> onOpenGoal;
  final void Function(String goal, String task) onAsk;
  final void Function(CanvasGoal goal, CanvasTask task) onSteer;
  final ValueChanged<Pane> onOpenAgent;

  /// Asks the host to close the agent in [pane]; [name] is how it is called.
  final void Function(String pane, String name) onTerminate;

  /// A goal that did not go: another try, or off this phone.
  final ValueChanged<PendingPost> onRetryPost;
  final ValueChanged<PendingPost> onDeletePost;

  /// Two fingers rested still on the canvas for 1 s: start a 1-on-1 session
  /// with the workspace's configured lead.
  final VoidCallback? onTwoFingerHold;

  @override
  State<CanvasSurface> createState() => _CanvasSurfaceState();
}

/// What a region was last built from, so it is handed back unchanged until
/// that does.
typedef _Built = ({CanvasGoal goal, CanvasMetrics metrics, int unread, bool lit, bool stale, _Ends ends, Widget widget});

/// What the tiles show of a terminate: the one under a held finger, the one
/// asked of the host, and whether another can be asked.
typedef _Ends = ({String? held, String? sent, bool can});

/// The same for a note.
typedef _Noted = ({
  NoteCard card,
  bool gathered,
  bool lifted,
  bool typing,
  List<Media>? media,
  Media? marked,
  Media? going,
  bool saying,
  Widget widget,
});

/// What a finger is carrying on the canvas, and where in the world it took hold.
sealed class _Carried {
  const _Carried({required this.from});

  final Offset from;
}

final class _CarriedNotes extends _Carried {
  const _CarriedNotes({required this.held, required this.notes, required super.from});

  final String held;
  final List<NoteCard> notes;
}

final class _CarriedGoal extends _Carried {
  const _CarriedGoal({required this.id, required this.handed, required super.from});

  final String id;
  final List<String> handed;
}

final class _CarriedAgent extends _Carried {
  const _CarriedAgent({required this.id, required super.from});

  final String id;
}

final class _CarriedThought extends _Carried {
  const _CarriedThought({required this.id, required this.cards, required super.from});

  final String id;
  final List<NoteCard> cards;
}

final class _CarriedPile extends _Carried {
  const _CarriedPile({required this.notes, required super.from});

  final List<String> notes;
}

class _CanvasSurfaceState extends State<CanvasSurface> with TickerProviderStateMixin {
  late final _settle = AnimationController.unbounded(vsync: this, value: 1);
  late final _linkPhase = AnimationController(vsync: this, duration: const Duration(milliseconds: 1400));
  late final AppLifecycleListener _lifecycle;

  CanvasLayout _layout = const CanvasLayout();

  /// The layout no longer answers to what it was made from.
  bool _stale = true;

  /// Where each thing that changed place is travelling from.
  Map<String, Offset> _from = const {};

  /// Where carried things were let go: their way from there starts there.
  final _dropped = <String, Offset>{};
  double _push = 0;

  /// Things that turned up while you watched: each arrives once, after its
  /// turn where it is one of several coming back.
  final _arriving = <String, Duration>{};

  /// Goals and notes that left while you watched, until they have faded.
  final _leaving = <String, _Gone>{};

  /// Each region's name where it has another than its goal's number: one begun
  /// from this phone keeps the name it had on its way.
  Map<String, String> _names = const {};

  /// The notes that were put away as the canvas was last laid out, by turn.
  Map<String, int> _used = const {};

  /// The regions as they were last drawn, by key.
  final _regions = <String, Widget>{};

  final _built = <String, _Built>{};
  final _noted = <String, _Noted>{};
  final _tiles = <String, ({Widget widget, Rect rect})>{};
  final _heights = <(NoteCard, double, String?, List<Media>?, bool), double>{};
  TextScaler _scaler = TextScaler.noScaling;

  /// Every note laid out, by the id it has now.
  Map<String, NoteCard> _cards = const {};
  Set<String> _shown = const {};

  final _carry = ValueNotifier<Offset>(Offset.zero);
  final _marquee = ValueNotifier<Rect?>(null);

  /// Where a finger rests on open canvas and has not yet said what it means.
  final _resting = ValueNotifier<Offset?>(null);

  final _ending = ValueNotifier<EndNotice?>(null);

  /// The agent whose terminate timer a resting finger is running.
  String? _held;

  /// Runs the hold, then how long the bar stays.
  Timer? _endTimer;

  /// The agent this canvas asked to terminate, whose refusal it shows.
  String? _asked;

  /// The corner of a rectangle a finger resting on bare ground may draw.
  Offset? _corner;
  _Carried? _carried;

  /// The camera has been put somewhere.
  bool _placed = false;

  /// It was put there before the log came, and no finger has moved it since.
  bool _provisional = false;
  String? _revealed;
  bool _far = false;
  bool _wasTyping = false;

  /// The field other than the note being typed that had the keyboard as the
  /// finger came down.
  FocusNode? _field;

  /// The touch came down close enough to read what is typed.
  bool _wasNear = false;

  /// Where a tap landed on bare canvas, for as long as a second one would make
  /// a double tap of it.
  Offset? _tappedBare;
  Timer? _tapLapse;

  /// That first tap, where this finger came down soon enough to be the second.
  Offset? _firstTap;

  /// The first finger came down where Android's own Back swipe starts: it only
  /// pans, and the system may yet take it.
  bool _fromEdge = false;

  /// Where the canvas stood as that finger came down.
  Camera _downCamera = const Camera();

  /// The fingers on the canvas: while there is one, only it moves the camera.
  final _fingers = <int>{};

  CanvasController get _controller => widget.controller;
  CanvasDesk get _desk => widget.desk;

  CanvasMetrics get _metrics => CanvasMetrics(textScale: _scaler.scale(10) / 10);

  bool get _still => MediaQuery.disableAnimationsOf(context);

  @override
  void initState() {
    super.initState();
    _controller.camera.addListener(_moved);
    _controller.handover.addListener(_handedOver);
    _desk.addListener(_deskChanged);
    _desk.dropAt = _dropAt;
    _lifecycle = AppLifecycleListener(onHide: _hidden, onShow: _comeBack);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final scaler = MediaQuery.textScalerOf(context);
    if (scaler != _scaler) {
      _scaler = scaler;
      _heights.clear();
      _stale = true;
    }
    _syncLinkMotion();
  }

  @override
  void didUpdateWidget(CanvasSurface old) {
    super.didUpdateWidget(old);
    if (!identical(old.desk, widget.desk)) {
      old.desk.removeListener(_deskChanged);
      widget.desk.addListener(_deskChanged);
      widget.desk.dropAt = _dropAt;
    }
    if (!identical(old.model, widget.model) || !identical(old.aside, widget.aside)) {
      _stale = true;
      _desk.pruneGoals({for (final goal in widget.model.goals) goal.id});
      _syncLinkMotion();
    }
    if (_held case final held? when !canTerminate(widget.state) || widget.state.paneById(held) == null) {
      _held = null;
      _endTimer?.cancel();
      _ending.value = null;
    }
    final now = widget.state.termination;
    if (now is TerminateRefused && now.pane == _asked && !identical(old.state.termination, now)) _refused(now);
  }

  void _syncLinkMotion() {
    final active = widget.model.links.isNotEmpty && !_still;
    if (active) {
      if (!_linkPhase.isAnimating) unawaited(_linkPhase.repeat());
    } else if (_linkPhase.isAnimating) {
      _linkPhase.stop();
    }
  }

  @override
  void dispose() {
    _remember();
    _controller.stop();
    _controller.camera.removeListener(_moved);
    _controller.handover.removeListener(_handedOver);
    _desk.removeListener(_deskChanged);
    if (_desk.dropAt == _dropAt) _desk.dropAt = null;
    _lifecycle.dispose();
    _tapLapse?.cancel();
    _settle.dispose();
    _linkPhase.dispose();
    _carry.dispose();
    _marquee.dispose();
    _resting.dispose();
    _endTimer?.cancel();
    _ending.dispose();
    super.dispose();
  }

  void _deskChanged() => setState(() => _stale = true);

  void _handedOver() {
    final far = _controller.handover.value.isFar;
    if (far && !_far) _desk.offerSort(false);
    _far = far;
  }

  void _remember() {
    if (!_placed) return;
    widget.memory
      ..camera = _controller.camera.value
      ..leftAt = DateTime.now();
  }

  /// A note left open would raise the keyboard again on the way back.
  void _hidden() {
    _desk.leave();
    _remember();
  }

  void _comeBack() {
    if (_placed && widget.memory.resume(DateTime.now()) == null) _controller.jump(_controller.whole);
  }

  String _goalKey(String id) => 'goal ${_names[id] ?? id}';
  static String _agentKey(String id) => 'agent $id';
  static String _thoughtKey(String id) => 'thought $id';
  static String _spineKey(String id) => 'spine $id';

  /// A note keeps one element from the moment it is asked for: its key is the
  /// name it had first.
  String _noteKey(String id) {
    for (final MapEntry(:key, :value) in widget.state.canvasNames.entries) {
      if (value == id) return 'note $key';
    }
    return 'note $id';
  }

  /// The goal columns, with a goal begun here under the number it has now.
  List<List<String>> _columns(List<List<String>> kept) {
    final numbered = {for (final goal in widget.model.goals) ?goal.born: goal.id};
    return [
      for (final column in kept) [for (final id in column) numbered[id] ?? id],
    ];
  }

  /// Where each goal begun from notes stands, by the id its region has.
  Map<String, Offset> get _pins => {
        for (final goal in widget.model.goals) goal.id: ?_desk.places[goalPlace(goal.born ?? goal.id)],
        for (final goal in widget.model.starting) goal.id: ?_desk.places[goalPlace(goal.id)],
      };

  /// A note or thought the host has named keeps where it stood.
  void _rename() {
    final places = _desk.places;
    for (final MapEntry(key: local, value: id) in widget.state.canvasNames.entries) {
      if (places.remove(local) case final at?) places[id] = at;
      if (places.remove(thoughtPlace(local)) case final at?) places[thoughtPlace(id)] = at;
    }
  }

  /// The note being typed or said, which is not the host's yet.
  NoteCard? get _draft {
    final typing = _desk.typing;
    if (typing != null && typing.card == null) {
      return NoteCard(id: draftNote, label: 'you · ${noteStamp(typing.since, DateTime.now())}', text: '', look: NoteLook.mine);
    }
    return _desk.listening == null ? null : const NoteCard(id: draftNote, label: 'you · listening…', text: '', look: NoteLook.mine);
  }

  String? _typingIn(NoteCard card) {
    final typing = _desk.typing;
    if (typing == null) return null;
    return card.id == (typing.card?.id ?? draftNote) ? _desk.text.text : null;
  }

  /// What the note carries while typed; null for one that is not.
  List<Media>? _mediaOf(bool typed) => typed ? _desk.media : null;

  NoteBox _box(NoteCard card, double width) {
    final typing = _typingIn(card);
    final media = _mediaOf(typing != null);
    final listening = card.id == draftNote && _desk.listening != null;
    final height = _heights[(card, width, typing, media, listening)] ??= noteHeight(
      card,
      width,
      _scaler,
      typing: typing,
      media: media,
      listening: listening,
    );
    return (id: card.id, width: width, height: height);
  }

  /// Lays the model out; what stood somewhere else travels to its new place.
  void _place() {
    _stale = false;
    final model = widget.model;
    final aside = widget.aside;
    final was = _layout;
    final metrics = _metrics;
    _rename();
    final draft = _draft;
    final loose = [...aside.loose, ?draft];
    final ground = [...aside.ground, ?draft];
    final drawable = {for (final card in loose) card.id};
    final stoodRegions = {for (final MapEntry(key: id, value: rect) in was.regions.entries) _goalKey(id): rect};
    final kept = _columns(was.columns.isEmpty ? widget.memory.columns : was.columns);
    _names = {for (final goal in model.goals) goal.id: ?goal.born};
    final draftAt = _desk.typing?.card == null ? _desk.typing?.at ?? _desk.listening : null;
    final goalCounts = {
      for (final goal in model.goals) goal.id: canvasRegionCounts(canvasRegionRows(goal.tasks)),
    };
    final next = layoutCanvas(
      goals: [
        for (final goal in model.goals) (id: goal.id, rows: goalCounts[goal.id]!.rows),
        for (final goal in model.starting) (id: goal.id, rows: 0),
      ],
      folds: {
        for (final entry in goalCounts.entries)
          if (entry.value.folds > 0) entry.key: entry.value.folds,
      },
      agents: [for (final pane in model.loose) pane.id],
      kept: kept,
      pins: _pins,
      away: aside.parked,
      metrics: metrics,
      handed: {
        for (final MapEntry(key: goal, value: cards) in aside.handed.entries)
          goal: [for (final card in cards) _box(card, metrics.handedWidth)],
      },
      loose: [
        for (final card in ground)
          _box(card, card.look == NoteLook.agent ? metrics.agentNoteWidth : metrics.noteWidth),
      ],
      held: {for (final card in ground) if (!drawable.contains(card.id)) card.id},
      thoughts: [
        for (final thought in aside.thoughts)
          (
            id: thought.id,
            about: thought.notes,
            seated: thought.by != null,
            failed: thought.state is ThoughtFailed,
            cards: [for (final card in thought.cards) _box(card, metrics.agentNoteWidth)],
          ),
      ],
      places: {..._desk.places, draftNote: ?draftAt},
    );
    for (final MapEntry(key: id, value: seat) in next.thoughts.entries) {
      _desk.places.putIfAbsent(thoughtPlace(id), () => seat.topLeft);
    }
    _layout = next;
    _controller.layout = next;
    final before = _cards;
    _cards = {for (final card in loose.followedBy(aside.cards)) card.id: card};
    final wasUsed = _used;
    _used = aside.used;
    // A first layout made without the log is not worth keeping a goal in.
    if (widget.logged) widget.memory.columns = next.columns;
    final watching = _placed && was.metrics == next.metrics;
    if (!watching || _still) {
      _from = const {};
      _arriving.clear();
      _leaving.clear();
      _dropped.clear();
      _shown = _visible();
      return;
    }
    final from = <String, Offset>{};
    void travel(String key, Rect? old, Rect now) {
      final let = _dropped[key];
      final drawn = let ??
          switch ((_from[key], old)) {
            (final start?, final old?) => Offset.lerp(start, old.topLeft, _settle.value),
            _ => old?.topLeft,
          };
      if (drawn != null && drawn != now.topLeft) from[key] = drawn;
    }

    final regions = <String>{};
    for (final MapEntry(key: id, value: rect) in next.regions.entries) {
      final key = _goalKey(id);
      regions.add(key);
      final old = stoodRegions[key];
      travel(key, old, rect);
      if (old == null) _arriving[key] = Duration.zero;
    }
    for (final MapEntry(key: id, value: rect) in next.agents.entries) {
      travel(_agentKey(id), was.agents[id], rect);
    }
    for (final MapEntry(key: id, value: rect) in next.thoughts.entries) {
      travel(_thoughtKey(id), was.thoughts[id], rect);
    }
    final stood = {for (final id in was.notes.keys) _noteKey(id): was.notes[id]!};
    final stands = <String>{};
    for (final MapEntry(key: id, value: rect) in next.notes.entries) {
      final key = _noteKey(id);
      stands.add(key);
      final old = stood[key];
      travel(key, old, rect);
      // A typed note becomes the board's where it stands.
      final typed = was.notes[draftNote]?.topLeft == rect.topLeft;
      if (old == null && !typed && !_dropped.containsKey(key)) _arriving[key] = _turn(wasUsed[id]);
    }
    for (final MapEntry(:key, value: rect) in stoodRegions.entries) {
      final drawn = _regions[key];
      if (!regions.contains(key) && drawn != null) _leaving[key] = (widget: drawn, rect: rect, delay: Duration.zero, to: _goneTo);
    }
    for (final MapEntry(key: id, value: card) in before.entries) {
      final key = _noteKey(id);
      final drawn = _tiles[key];
      if (id == draftNote || stands.contains(key) || drawn == null) continue;
      final used = aside.used[id];
      _leaving[key] = used == null
          ? (widget: drawn.widget, rect: drawn.rect, delay: Duration.zero, to: _goneTo)
          // Put down before it goes, so it leaves without the gathered mark.
          : (widget: _note(card), rect: drawn.rect, delay: _turn(used), to: _usedTo);
    }
    _leaving.removeWhere((key, _) => stands.contains(key) || regions.contains(key));
    _dropped.clear();
    _from = from;
    if (from.isNotEmpty) {
      _settle.value = 0;
      unawaited(_settle.animateWith(springProgress(_push)).then((_) => _settle.value = 1));
    }
    _push = 0;
    _shown = _visible();
  }

  /// How long a note waits for its turn among those gathered with it.
  static Duration _turn(int? rank) => rank == null ? Duration.zero : AtMotion.tStagger * math.min(rank, _staggered - 1);

  /// A goal just sent that landed out of sight is brought into it.
  void _revealLanded() {
    final lit = widget.lit;
    if (!_placed || lit == null || lit == _revealed) return;
    final rect = _layout.regions[lit];
    if (rect == null) return;
    _revealed = lit;
    final view = Offset.zero & _controller.viewport;
    final drawn = _controller.camera.value.rectToScreen(rect);
    if (view.contains(drawn.topLeft) && view.contains(drawn.topRight)) return;
    final still = _still;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _controller.zoomInto(lit, still: still);
    });
  }

  /// A thinker sits down beside what it was asked about, which on a phone is
  /// often off screen: the canvas goes to it once.
  void _revealThought() {
    final seat = _layout.thoughts[_desk.sought];
    if (!_placed || seat == null) return;
    _desk.sought = null;
    final metrics = _layout.metrics;
    final head = seat.topLeft & Size(metrics.agentNoteWidth, metrics.thoughtHead);
    final drawn = _controller.camera.value.rectToScreen(head);
    final view = Offset.zero & _controller.viewport;
    if (view.contains(drawn.topLeft) && view.contains(drawn.bottomRight)) return;
    final still = _still;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _controller.flyTo(pointCamera(_controller.camera.value, head.center, _controller.viewport, down: 0.2), still: still);
    });
  }

  Rect? get _typedRect {
    final typing = _desk.typing;
    return typing == null ? null : _layout.notes[typing.card?.id ?? draftNote];
  }

  /// The note being typed stays above the keyboard and clear of what stands in
  /// the corner, wherever the layout put it.
  void _keepTyped() {
    final rect = _typedRect;
    if (rect == null) return;
    final still = _still;
    final foot = AtSpace.space3 + widget.under;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _fingers.isNotEmpty) return;
      final camera = _controller.restingAt;
      if (camera == null) return;
      final below = camera.rectToScreen(rect).bottom - (_controller.viewport.height - foot);
      if (below > 0) _controller.flyTo(camera.translated(Offset(0, -below)), still: still);
    });
  }

  /// The things whose place, or the place they travel from, is near the screen.
  Set<String> _visible() {
    if (!_placed) return const {};
    final camera = _controller.camera.value;
    final view = (Offset.zero & _controller.viewport).inflate(_reach);
    bool near(String key, Rect rect) {
      final from = _from[key];
      final swept = from == null ? rect : rect.expandToInclude(from & rect.size);
      return camera.rectToScreen(swept).overlaps(view);
    }

    return {
      for (final MapEntry(key: id, value: rect) in _layout.regions.entries)
        if (near(_goalKey(id), rect)) _goalKey(id),
      for (final MapEntry(key: id, value: rect) in _layout.agents.entries)
        if (near(_agentKey(id), rect)) _agentKey(id),
      for (final MapEntry(key: id, value: rect) in _layout.thoughts.entries)
        if (near(_thoughtKey(id), rect)) _thoughtKey(id),
      for (final MapEntry(key: id, value: rect) in _layout.notes.entries)
        if (near(_noteKey(id), rect)) _noteKey(id),
    };
  }

  void _moved() {
    if (!_placed) return;
    final next = _visible();
    if (!setEquals(next, _shown)) setState(() => _shown = next);
  }

  /// Where the note being typed stood when it was last brought into sight.
  Rect? _typed;

  /// The first sight of the canvas, once its size is known: where you were
  /// after a short gap, else the whole workspace.
  void _arrive(Size viewport) {
    final resized = viewport != _controller.viewport;
    _controller.viewport = viewport;
    if (_stale) {
      _place();
      if (_placed && _provisional && widget.logged) {
        _provisional = false;
        final whole = _controller.whole;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _controller.jump(whole);
        });
      }
      _revealLanded();
      _revealThought();
    }
    if (_placed) {
      final typed = _typedRect;
      if (resized || typed != _typed) _keepTyped();
      _typed = typed;
      _shown = _visible();
      return;
    }
    if (viewport.isEmpty || _layout.isEmpty && !widget.logged) return;
    final resumed = widget.memory.resume(DateTime.now());
    // A note begun before the canvas was shown is what you look at.
    final begun = _desk.typing?.card == null ? _desk.typing?.at ?? _desk.listening : null;
    _controller.jump(
      begun != null
          ? Camera.placing(begun, Offset(viewport.width * 0.5 - 84, viewport.height * 0.35), 1)
          : resumed ?? _controller.whole,
    );
    _provisional = begun == null && resumed == null && !widget.logged;
    _placed = true;
    _far = _controller.handover.value.isFar;
    _shown = _visible();
  }

  // The gesture.

  Camera _anchorCamera = const Camera();
  Offset _anchor = Offset.zero;

  bool _touch(PointerDownEvent event) {
    final caught = _controller.moving;
    if (caught) _desk.catches(event.pointer);
    _controller.stop();
    final edges = MediaQuery.systemGestureInsetsOf(context);
    final x = event.position.dx;
    _fromEdge = x < edges.left || x > MediaQuery.sizeOf(context).width - edges.right;
    final camera = _controller.camera.value;
    _downCamera = caught ? _controller.kept(camera) : camera;
    _wasTyping = _desk.typing != null || _desk.answering != null;
    final focused = FocusManager.instance.primaryFocus;
    final inField = focused?.context?.findAncestorStateOfType<EditableTextState>() != null;
    _field = _desk.typing == null && inField ? focused : null;
    _wasNear = !_controller.handover.value.isFar;
    _firstTap = _tappedBare;
    _forgetTap();
    return caught;
  }

  void _awaitSecondTap(Offset at) {
    _tappedBare = at;
    _tapLapse = Timer(kDoubleTapTimeout, _forgetTap);
  }

  void _forgetTap() {
    _tapLapse?.cancel();
    _tappedBare = null;
  }

  Offset _world(Offset screen) => _controller.camera.value.toWorld(screen);

  String? _noteAt(Offset world) =>
      _layout.notes.entries.toList().reversed.where((note) => note.value.contains(world)).firstOrNull?.key;

  String? _thoughtAt(Offset world) => _layout.thoughts.entries
      .toList()
      .reversed
      .where((thought) => !thought.value.isEmpty && thought.value.contains(world))
      .firstOrNull
      ?.key;

  String? _agentAt(Offset world) =>
      _layout.agents.entries.toList().reversed.where((agent) => agent.value.contains(world)).firstOrNull?.key;

  String? _regionAt(Offset world) =>
      _layout.regions.entries.toList().reversed.where((region) => region.value.contains(world)).firstOrNull?.key;

  bool _bare(Offset world) =>
      _regionAt(world) == null && _agentAt(world) == null && _thoughtAt(world) == null;

  CanvasGrab _grabs(Offset at) {
    final world = _world(at);
    if (_controller.handover.value.isFar) {
      if (!_fromEdge &&
          ((_layout.pileRect?.contains(world) ?? false) || _agentAt(world) != null || _regionAt(world) != null)) {
        return CanvasGrab.item;
      }
      if (_desk.asks() == null) return CanvasGrab.canvas;
      final open = _bare(world) && !(_layout.pileRect?.contains(world) ?? false);
      return !_fromEdge && open ? CanvasGrab.open : CanvasGrab.canvas;
    }
    final card = _cards[_noteAt(world)];
    if (card != null) {
      if (_typingIn(card) != null || _desk.answering == card.id || (card.id == draftNote && _desk.listening != null)) {
        return CanvasGrab.none;
      }
      if (_fromEdge) return CanvasGrab.canvas;
      return _desk.asks() != null && card.gatherable && !(card.said?.asking ?? false)
          ? CanvasGrab.note
          : CanvasGrab.item;
    }
    if (_thoughtAt(world) != null || _agentAt(world) != null || _regionAt(world) != null) {
      return !_fromEdge ? CanvasGrab.item : CanvasGrab.canvas;
    }
    if (_desk.asks() == null) return CanvasGrab.canvas;
    return !_fromEdge && _bare(world) ? CanvasGrab.ground : CanvasGrab.canvas;
  }

  /// Closes what stood open over or beside the canvas; true when something
  /// did, and the tap is spent on that.
  bool _dismisses() {
    final field = _field;
    _field = null;
    field?.unfocus();
    final docked = widget.closeDock();
    return docked || field != null;
  }

  static bool _takesTap(NoteCard card) =>
      !(card.said?.asking ?? false) && (card.gatherable || card.editable || card.unsent);

  bool _spends(Offset at) {
    if (_controller.handover.value.isFar) return false;
    final card = _cards[_noteAt(_world(at))];
    return card != null && _takesTap(card) && (_fromEdge || _dismisses());
  }

  Offset? _dropAt(Offset global) {
    if (!mounted) return null;
    final box = context.findRenderObject();
    if (!_placed || box is! RenderBox) return null;
    final local = box.globalToLocal(global);
    return (Offset.zero & box.size).contains(local) ? _world(local) : null;
  }

  void _anchorAt(Offset focal) {
    _anchorCamera = _controller.camera.value;
    _anchor = focal;
  }

  void _drag(Offset focal, double spread) {
    _provisional = false;
    // A pinch keeps what is under the fingers under them, edge or no edge.
    if (spread != 1) {
      _controller.jump(pinched(_anchorCamera, fromFocal: _anchor, focal: focal, spread: spread));
      return;
    }
    final content = _controller.contentAt(_anchorCamera.scale);
    final view = _controller.viewport;
    final from = unrubbered(_anchorCamera, content, view);
    _controller.jump(rubbered(pinched(from, fromFocal: _anchor, focal: focal), content, view));
  }

  void _release(Offset focal, Offset velocity, bool kept) {
    // The system took it for its own swipe: the canvas was not meant to move.
    if (!kept && _fromEdge) {
      _controller.flyTo(_downCamera, still: _still);
      return;
    }
    // Pinched far out, what was being typed is part of the pile, out of sight.
    if (_wasNear && _controller.handover.value.isFar) {
      _desk.commit();
      if (_desk.answering != null) FocusManager.instance.primaryFocus?.unfocus();
    }
    final camera = _controller.camera.value;
    final held = clampScale(camera, focal);
    if (held != camera) {
      _controller.flyTo(_controller.kept(held), still: _still);
    } else {
      _controller.fling(velocity, still: _still);
    }
  }

  _Carried? _pickCarried(Offset world) {
    if (_controller.handover.value.isFar) {
      if (_layout.pileRect?.contains(world) ?? false) {
        return _CarriedPile(notes: [for (final card in widget.aside.loose) card.id], from: world);
      }
      if (_agentAt(world) case final id?) return _CarriedAgent(id: id, from: world);
      if (_regionAt(world) case final id?) {
        return _CarriedGoal(
          id: id,
          handed: [for (final card in widget.aside.handed[id] ?? const <NoteCard>[]) card.id],
          from: world,
        );
      }
      return null;
    }
    if (_cards[_noteAt(world)] case final card?) {
      final notes = _desk.gathered.contains(card.id) ? _desk.picked : [card];
      return _CarriedNotes(held: card.id, notes: notes, from: world);
    }
    if (_thoughtAt(world) case final id?) {
      final cluster = widget.aside.thoughts.where((thought) => thought.id == id).firstOrNull;
      if (cluster == null) return null;
      return _CarriedThought(id: id, cards: cluster.cards, from: world);
    }
    if (_agentAt(world) case final id?) return _CarriedAgent(id: id, from: world);
    if (_regionAt(world) case final id?) {
      return _CarriedGoal(
        id: id,
        handed: [for (final card in widget.aside.handed[id] ?? const <NoteCard>[]) card.id],
        from: world,
      );
    }
    return null;
  }

  void _lift(Offset from, CanvasGrab grab) {
    _provisional = false;
    unawaited(HapticFeedback.selectionClick());
    if (grab == CanvasGrab.ground || grab == CanvasGrab.open) {
      _corner = grab == CanvasGrab.ground ? from : null;
      if (_desk.canListen) _resting.value = from;
      return;
    }
    final carried = _pickCarried(_world(from));
    if (carried == null) return;
    _carry.value = Offset.zero;
    setState(() => _carried = carried);
    if (carried is _CarriedAgent || carried is _CarriedGoal) _arm(from);
  }

  /// The agent tile at [world], where a region's inside is in sight.
  ({Pane pane, Rect rect})? _tileAt(Offset world) {
    if (_agentAt(world) case final id?) {
      final pane = widget.model.loose.where((pane) => pane.id == id).firstOrNull;
      return pane == null ? null : (pane: pane, rect: _layout.agents[id]!);
    }
    if (_controller.handover.value.isFar) return null;
    final id = _regionAt(world);
    final goal = id == null ? null : widget.model.goal(id);
    final region = _layout.regions[id];
    if (goal == null || region == null) return null;
    for (final (:pane, :rect) in regionTiles(goal, _layout.metrics)) {
      final tile = rect.shift(region.topLeft);
      if (tile.contains(world)) return (pane: pane, rect: tile);
    }
    return null;
  }

  Rect? _tileOf(String pane) {
    if (_layout.agents[pane] case final rect?) return rect;
    for (final goal in widget.model.goals) {
      final region = _layout.regions[goal.id];
      if (region == null) continue;
      for (final tile in regionTiles(goal, _layout.metrics)) {
        if (tile.pane.id == pane) return tile.rect.shift(region.topLeft);
      }
    }
    return null;
  }

  /// A lead has no terminate: it ends when its goal closes.
  bool _terminable(Pane pane) =>
      canTerminate(widget.state) && !widget.model.goals.any((goal) => goal.lead?.id == pane.id);

  /// A finger rested on, past the lift, runs the terminate timer.
  void _arm(Offset at) {
    final pane = _tileAt(_world(at))?.pane;
    if (pane == null || !_terminable(pane)) return;
    final name = _tile(pane).name;
    _endTimer?.cancel();
    setState(() => _held = pane.id);
    _ending.value = EndHolding(name, at);
    _endTimer = Timer(_still ? tTerminateStill : tTerminate, () {
      setState(() {
        _held = null;
        // What was lifted goes back where it was: letting go now moves nothing.
        _carried = null;
        _stale = true;
      });
      _carry.value = Offset.zero;
      _terminate(pane.id, name, at);
    });
  }

  void _disarm() {
    if (_held == null) return;
    _endTimer?.cancel();
    setState(() => _held = null);
    _ending.value = null;
  }

  void _terminate(String pane, String name, Offset at) {
    _endTimer?.cancel();
    if (!canTerminate(widget.state)) {
      _ending.value = null;
      return;
    }
    unawaited(HapticFeedback.mediumImpact());
    _asked = pane;
    _ending.value = EndActing(name, at);
    _endTimer = Timer(endActingFor, () => _ending.value = null);
    widget.onTerminate(pane, name);
  }

  void _refused(TerminateRefused refusal) {
    _asked = null;
    final tile = _tileOf(refusal.pane);
    final at = tile == null ? _ending.value?.at : _controller.camera.value.toScreen(tile.center);
    if (at == null) return;
    _endTimer?.cancel();
    _ending.value = EndRefusal(refusal.reason, at);
    _endTimer = Timer(endRefusedFor, () => _ending.value = null);
  }

  _Ends get _ends => (
        held: _held,
        sent: switch (widget.state.termination) {
          TerminateSent(:final pane) || TerminateDone(:final pane) => pane,
          TerminateRefused() || null => null,
        },
        can: canTerminate(widget.state),
      );

  ({TileEnd end, VoidCallback? terminate}) _end(Pane pane) {
    final ends = _ends;
    return (
      end: ends.sent == pane.id
          ? TileEnd.sent
          : ends.held == pane.id
              ? TileEnd.held
              : TileEnd.none,
      terminate: _terminable(pane)
          ? () {
              final tile = _tileOf(pane.id);
              if (tile == null) return;
              _terminate(pane.id, _tile(pane).name, _controller.camera.value.toScreen(tile.center));
            }
          : null,
    );
  }

  void _gatherHeld(Offset at, bool down) {
    final carried = _carried;
    if (carried is! _CarriedNotes) return;
    // A finger still down saw nothing happen but this: the tick says it did.
    if (down) unawaited(HapticFeedback.selectionClick());
    _desk.toggle(carried.held);
  }

  void _speak(Offset at) {
    _resting.value = null;
    _corner = null;
    _dismisses();
    unawaited(HapticFeedback.selectionClick());
    unawaited(_desk.listen(at: _world(at), still: _still));
  }

  void _said(bool kept) => unawaited(_desk.heard(kept: kept));

  void _twoFingerArm(Offset focal) {
    _provisional = false;
    unawaited(HapticFeedback.selectionClick());
    _resting.value = focal;
  }

  void _twoFingerCancel() {
    _resting.value = null;
  }

  void _twoFingerHold(Offset focal) {
    _resting.value = null;
    _dismisses();
    unawaited(HapticFeedback.selectionClick());
    widget.onTwoFingerHold?.call();
  }

  void _carryTo(Offset at) {
    if (_corner case final corner?) {
      _resting.value = null;
      _marquee.value = Rect.fromPoints(corner, at);
      return;
    }
    _disarm();
    final carried = _carried;
    if (carried == null) return;
    final world = _world(at);
    _carry.value = world - carried.from;
    final over = switch (carried) {
      _CarriedNotes(:final notes) when notes.any((card) => card.failure == null && !card.waiting && !card.unsent) =>
        _regionAt(world),
      _ => null,
    };
    if (over != _desk.over.value) {
      _desk.over.value = over;
      if (over != null) unawaited(HapticFeedback.selectionClick());
    }
  }

  void _drop(Offset at, Offset velocity, bool kept) {
    _disarm();
    _resting.value = null;
    _corner = null;
    if (_marquee.value case final drawn?) {
      _marquee.value = null;
      if (!kept) return;
      final camera = _controller.camera.value;
      final world = Rect.fromPoints(camera.toWorld(drawn.topLeft), camera.toWorld(drawn.bottomRight));
      _desk.gather([
        for (final card in _cards.values)
          if (card.loose && (_layout.notes[card.id]?.overlaps(world) ?? false)) card.id,
      ]);
      return;
    }
    final carried = _carried;
    if (carried == null) return;
    final by = _carry.value;
    final speed = velocity / _controller.camera.value.scale;
    switch (carried) {
      case _CarriedNotes(:final notes):
        final fileable = notes.any((card) => card.failure == null && !card.waiting && !card.unsent);
        final target = kept && fileable ? _regionAt(_world(at)) : null;
        final landed = {
          for (final card in notes)
            if (_layout.notes[card.id] case final rect?) card.id: rect.topLeft + by,
        };
        // The lead note's own speed carries into its way home.
        _push = _speedTowards(speed, notes.first.id, target, landed);
        _dropped.addAll({for (final MapEntry(:key, :value) in landed.entries) _noteKey(key): value});
        _desk.over.value = null;
        setState(() {
          _carried = null;
          _stale = true;
        });
        _carry.value = Offset.zero;
        if (!kept) return;
        if (target != null) {
          _desk.file(notes, target);
          return;
        }
        final handed = [for (final card in notes) if (!card.loose) card];
        _desk.unfile(handed, {for (final card in handed) card.id: ?landed[card.id]});
        _desk.put({
          for (final card in notes)
            if (card.loose) card.id: ?landed[card.id],
        });
      case _CarriedThought(:final id, :final cards):
        final seat = _layout.thoughts[id];
        if (seat != null) {
          _push = _speedBetween(speed, seat.topLeft + by, seat.topLeft);
          _dropped[_thoughtKey(id)] = seat.topLeft + by;
        }
        for (final card in cards) {
          if (_layout.notes[card.id] case final rect?) _dropped[_noteKey(card.id)] = rect.topLeft + by;
        }
        _desk.over.value = null;
        setState(() {
          _carried = null;
          _stale = true;
        });
        _carry.value = Offset.zero;
        if (!kept || seat == null) return;
        _desk.put({
          thoughtPlace(id): seat.topLeft + by,
          for (final card in cards)
            if (_desk.places.containsKey(card.id))
              if (_layout.notes[card.id] case final rect?) card.id: rect.topLeft + by,
        });
      case _CarriedGoal(:final id, :final handed):
        final rect = _layout.regions[id];
        if (rect != null) {
          _push = _speedBetween(speed, rect.topLeft + by, rect.topLeft);
          _dropped[_goalKey(id)] = rect.topLeft + by;
        }
        for (final noteId in handed) {
          if (_layout.notes[noteId] case final noteRect?) _dropped[_noteKey(noteId)] = noteRect.topLeft + by;
        }
        _desk.over.value = null;
        setState(() {
          _carried = null;
          _stale = true;
        });
        _carry.value = Offset.zero;
        if (!kept || rect == null) return;
        if (by == Offset.zero && _desk.asks() != null && widget.model.goal(id) != null) {
          unawaited(HapticFeedback.selectionClick());
          _desk.toggleGoal(id);
          return;
        }
        final moved = <String, Offset>{
          for (final MapEntry(key: other, value: otherRect) in _layout.regions.entries)
            if (other != id && !_desk.places.containsKey(goalPlace(_names[other] ?? other)))
              goalPlace(_names[other] ?? other): otherRect.topLeft,
          goalPlace(_names[id] ?? id): rect.topLeft + by,
        };
        _desk.put(moved);
      case _CarriedAgent(:final id):
        final rect = _layout.agents[id];
        if (rect != null) {
          _push = _speedBetween(speed, rect.topLeft + by, rect.topLeft);
          _dropped[_agentKey(id)] = rect.topLeft + by;
        }
        _desk.over.value = null;
        setState(() {
          _carried = null;
          _stale = true;
        });
        _carry.value = Offset.zero;
        if (!kept || rect == null) return;
        if (by == Offset.zero && _desk.asks() != null && widget.model.goal(id) != null) {
          unawaited(HapticFeedback.selectionClick());
          _desk.toggleGoal(id);
          return;
        }
        final moved = <String, Offset>{
          for (final MapEntry(key: other, value: otherRect) in _layout.agents.entries)
            if (other != id && !_desk.places.containsKey(agentPlace(other))) agentPlace(other): otherRect.topLeft,
          agentPlace(id): rect.topLeft + by,
        };
        _desk.put(moved);
      case _CarriedPile(:final notes):
        _desk.over.value = null;
        setState(() {
          _carried = null;
          _stale = true;
        });
        _carry.value = Offset.zero;
        if (!kept) return;
        _desk.put({
          for (final id in notes)
            if (_layout.notes[id] case final rect?) id: rect.topLeft + by,
        });
    }
  }

  double _speedTowards(Offset velocity, String lead, String? target, Map<String, Offset> landed) {
    final from = landed[lead];
    final home = target == null ? _layout.notes[lead]?.topLeft : _layout.regions[target]?.center;
    if (from == null || home == null) return 0;
    return _speedBetween(velocity, from, home);
  }

  double _speedBetween(Offset velocity, Offset from, Offset home) {
    final way = home - from;
    if (way.distanceSquared < 1) return 0;
    return ((velocity.dx * way.dx + velocity.dy * way.dy) / way.distanceSquared).clamp(0.0, _fastest);
  }

  void _wheel(PointerSignalEvent event) {
    if (event is! PointerScrollEvent) return;
    GestureBinding.instance.pointerSignalResolver.register(event, (_) {
      _controller.stop();
      _provisional = false;
      final camera = _controller.camera.value;
      final keys = HardwareKeyboard.instance;
      if (keys.isControlPressed || keys.isMetaPressed) {
        final scale = (camera.scale * (1 - event.scrollDelta.dy * 0.005)).clamp(minScale, maxScale);
        _controller.jump(Camera.placing(camera.toWorld(event.localPosition), event.localPosition, scale));
      } else {
        _controller.jump(_controller.kept(camera.translated(-event.scrollDelta)));
      }
    });
  }

  double _trackpadFrom = 1;

  void _trackpadStart(PointerPanZoomStartEvent event) {
    _controller.stop();
    _provisional = false;
    _trackpadFrom = _controller.camera.value.scale;
  }

  /// A Mac trackpad sends its two-finger pan and pinch here, not as scrolls.
  void _trackpad(PointerPanZoomUpdateEvent event) {
    final camera = _controller.camera.value;
    if (event.scale == 1) {
      _controller.jump(_controller.kept(camera.translated(event.localPanDelta)));
      return;
    }
    final scale = (_trackpadFrom * event.scale).clamp(minScale, maxScale);
    final focus = event.localPosition + event.localPan;
    _controller.jump(Camera.placing(camera.toWorld(focus - event.localPanDelta), focus, scale));
  }

  /// A tap that landed on nothing: from far away it goes to the goal under it,
  /// else it only puts things down. A second one on the same spot types a
  /// thought there; it is counted here, since a double tap recognizer would
  /// hold back every tap under it.
  void _tapped(TapUpDetails details) {
    // It only closed what was open.
    if (_dismisses() || _wasTyping) return;
    final at = _world(details.localPosition);
    if (_desk.selectedGoals.isNotEmpty) {
      final goal = _regionAt(at);
      if (goal != null && widget.model.goal(goal) != null) {
        unawaited(HapticFeedback.selectionClick());
        _desk.toggleGoal(goal);
      } else if (_bare(at)) {
        _desk.clearGoals();
      }
      return;
    }
    if (_controller.handover.value.isFar) {
      final goal = _regionAt(at);
      if (goal != null) _controller.zoomInto(goal, still: _still);
      return;
    }
    if (!_fromEdge && _desk.asks() != null && _noteAt(at) == null && _agentAt(at) == null && _thoughtAt(at) == null) {
      final goal = _regionAt(at);
      if (goal != null && widget.model.goal(goal) != null) {
        unawaited(HapticFeedback.selectionClick());
        _desk.toggleGoal(goal);
        return;
      }
    }
    if (_fromEdge || !_bare(at) || _noteAt(at) != null) return;
    final first = _firstTap;
    if (_desk.gathered.length > 1) {
      _desk.putDown();
    } else if (first != null && (details.localPosition - first).distance <= kDoubleTapSlop) {
      _desk.startNote(at - const Offset(24, 24), still: _still);
    } else {
      // One note picked by a tap is put down by the next, which may be the
      // first of a double tap.
      _desk.clear();
      _awaitSecondTap(details.localPosition);
    }
  }

  void _scrollBy(Offset share) {
    final size = _controller.viewport;
    final next = _controller.camera.value.translated(Offset(size.width * share.dx, size.height * share.dy));
    _controller.flyTo(_controller.kept(next), still: _still);
  }

  void _head(String goal) {
    if (_desk.selectedGoals.isNotEmpty && widget.model.goal(goal) != null) {
      unawaited(HapticFeedback.selectionClick());
      _desk.toggleGoal(goal);
      return;
    }
    if (_controller.handover.value.isFar) {
      _controller.zoomInto(goal, still: _still);
    } else {
      widget.onOpenGoal(goal);
    }
  }

  Rect? _liveGoalRect(String id) {
    final rect = _layout.regions[id];
    if (rect == null) return null;
    final from = _from[_goalKey(id)];
    final rest = from == null ? rect.topLeft : Offset.lerp(from, rect.topLeft, _settle.value)!;
    final carried = _carried;
    final at = carried is _CarriedGoal && carried.id == id ? rest + _carry.value : rest;
    return at & rect.size;
  }

  void _task(String goalId, CanvasTask task) {
    final goal = widget.model.goal(goalId);
    if (goal == null) return;
    if (task.question != null) {
      widget.onAsk(goalId, task.id);
    } else {
      widget.onSteer(goal, task);
    }
  }

  TileAgent _tile(Pane pane, {String? leads}) => tileAgent(widget.state, pane, leads: leads);

  Widget _region(CanvasGoal goal) {
    final unread = widget.unread(goal.id);
    final lit = widget.lit == goal.id;
    final stale = agentsStale(widget.state);
    final metrics = _layout.metrics;
    final ends = _ends;
    final built = _built[goal.id];
    if (built != null &&
        identical(built.goal, goal) &&
        built.metrics == metrics &&
        built.unread == unread &&
        built.lit == lit &&
        built.stale == stale &&
        built.ends == ends) {
      return built.widget;
    }
    final region = RepaintBoundary(
      child: LensDim(
        handover: _controller.handover,
        lens: _controller.lens,
        shows: (lens) => lensShows(lens, widget.model.goal(goal.id)?.state ?? goal.state),
        child: _Outlined(
          goal: goal.id,
          desk: _desk,
          child: GoalRegion(
            goal: goal,
            metrics: metrics,
            handover: _controller.handover,
            tile: _tile,
            unread: unread,
            lit: lit,
            onHead: () => _head(goal.id),
            onTask: (task) => _task(goal.id, task),
            onFold: (fold) => unawaited(
              showGoalTasksSheet(context, goal: goal, fold: fold, onTask: (task) => _task(goal.id, task)),
            ),
            onAgent: (pane) => widget.onOpenAgent(pane),
            end: _end,
          ),
        ),
      ),
    );
    _built[goal.id] =
        (goal: goal, metrics: metrics, unread: unread, lit: lit, stale: stale, ends: ends, widget: region);
    return region;
  }

  Widget _starting(StartingGoal goal) => RepaintBoundary(
        child: LensDim(
          handover: _controller.handover,
          lens: _controller.lens,
          shows: (lens) => lensShows(lens, CanvasGoalState.working),
          child: StartingRegion(
            goal: goal,
            metrics: _layout.metrics,
            handover: _controller.handover,
            onRetry: () => widget.onRetryPost(goal.post),
            onDelete: () => widget.onDeletePost(goal.post),
          ),
        ),
      );

  bool _noteLifted(String id) => switch (_carried) {
        _CarriedNotes(:final notes) => notes.any((note) => note.id == id),
        _CarriedThought(:final cards) => cards.any((note) => note.id == id),
        _CarriedGoal(:final handed) => handed.contains(id),
        _ => false,
      };

  Widget _note(NoteCard card) {
    final goal = card.goal;
    final typing = _typingIn(card) != null;
    final media = _mediaOf(typing);
    final marked = typing ? _desk.marked : null;
    final going = typing ? _desk.going : null;
    final lifted = _noteLifted(card.id);
    final saying = card.id == draftNote && _desk.listening != null;
    final gathered = _desk.gathered.contains(card.id);
    final was = _noted[card.id];
    if (was != null &&
        identical(was.card, card) &&
        was.gathered == gathered &&
        was.lifted == lifted &&
        was.typing == typing &&
        identical(was.media, media) &&
        identical(was.marked, marked) &&
        identical(was.going, going) &&
        was.saying == saying) {
      return was.widget;
    }
    final asking = card.said?.asking ?? false;
    final tile = NoteTile(
      card: card,
      gathered: gathered,
      lifted: lifted,
      field: typing
          ? (
              text: _desk.text,
              focus: _desk.focus,
              done: _desk.commit,
              media: _desk.media,
              marked: marked,
              going: going,
              pick: _desk.mark,
              carriedFocus: _desk.carriedFocus,
              remove: _desk.remove,
              removeFocus: _desk.removeFocus,
              attach: () => unawaited(_desk.attach()),
              attachFocus: _desk.attachFocus,
              draw: () => unawaited(_desk.draw(() => showDrawPad(context))),
              drawFocus: _desk.drawFocus,
            )
          : null,
      wave: saying ? _desk.dictation.levels : null,
      onTap: !card.gatherable && !card.editable && !card.unsent ? null : () => _tapNote(card.id),
      onGather: card.gatherable ? () => _desk.toggle(card.id) : null,
      onAction: card.action == null ? null : () => _desk.act(card),
      onSay: asking ? (words) => _desk.answer(card, words) : null,
      onRetry: card.failure == null ? null : () => _desk.retry(card),
      onAnswering: asking ? (on) => _desk.answers(card.id, on) : null,
      caught: _desk.caughtBy,
    );
    final built = RepaintBoundary(
      child: _Detail(
        handover: _controller.handover,
        lens: _controller.lens,
        inside: goal != null,
        shows: (lens) => switch (lens) {
          CanvasLens.all => true,
          CanvasLens.loose => goal == null,
          CanvasLens.needsYou => asking || _stateShows(goal, lens),
          CanvasLens.active => _stateShows(goal, lens),
        },
        child: tile,
      ),
    );
    _noted[card.id] =
        (
      card: card,
      gathered: gathered,
      lifted: lifted,
      typing: typing,
      media: media,
      marked: marked,
      going: going,
      saying: saying,
      widget: built,
    );
    return built;
  }

  bool _stateShows(String? goal, CanvasLens lens) {
    final state = goal == null ? null : widget.model.goal(goal)?.state;
    return state != null && lensShows(lens, state);
  }

  void _tapNote(String id) {
    final card = _cards[id];
    final rect = _layout.notes[id];
    if (card != null && rect != null) _desk.tap(card, rect.topLeft);
  }

  Widget _thoughtTile(ThoughtCluster thought) {
    final by = thought.by!;
    final name = authorName(widget.state, by);
    final thinking = thought.state is ThoughtThinking;
    final agent = TileAgent(
      id: thought.id,
      name: name,
      harness: switch (by) {
        AgentAuthor(:final profile) => profile.split('-').first,
        YouAuthor() || SomeoneAuthor() => 'agent',
      },
      status: thinking ? AgentStatus.working : AgentStatus.done,
    );
    final gatherable = [for (final card in thought.cards) if (card.gatherable) card.id];
    final canGather = _desk.asks() != null && gatherable.isNotEmpty;
    final allGathered = canGather && gatherable.every(_desk.gathered.contains);
    void tap() {
      unawaited(HapticFeedback.selectionClick());
      _desk.toggleThought(thought.id);
    }

    final square = Center(child: AgentSquare(agent, size: AtSizes.hit));
    return _Detail(
      handover: _controller.handover,
      lens: _controller.lens,
      inside: false,
      shows: (lens) => lens == CanvasLens.all || lens == CanvasLens.loose || lens == CanvasLens.active && thinking,
      child: canGather
          ? Semantics(
              container: true,
              button: true,
              toggled: allGathered,
              label: allGathered
                  ? 'Clear ${gatherable.length} notes from $name'
                  : 'Gather all ${gatherable.length} notes from $name',
              excludeSemantics: true,
              onTap: tap,
              child: FocusRing(
                onActivate: tap,
                child: Pressable(onTap: tap, child: square),
              ),
            )
          : Semantics(
              container: true,
              label: agent.said,
              child: square,
            ),
    );
  }

  List<Widget> _items() {
    final children = <Widget>[
      for (final MapEntry(:key, value: leaving) in _leaving.entries)
        CanvasItem(
          key: ValueKey('leaving $key'),
          rect: leaving.rect,
          child: _Leave(
            delay: leaving.delay,
            to: leaving.to,
            onGone: () => setState(() => _leaving.remove(key)),
            child: leaving.widget,
          ),
        ),
    ];
    final on = <Widget>[];
    final carried = _carried;
    Widget arriving(String key, Widget child) =>
        _Arrive(delay: _arriving[key], onDone: () => _arriving.remove(key), child: child);
    void region(String id, Widget Function() build, {List<CanvasTask> tasks = const []}) {
      final key = _goalKey(id);
      final rect = _layout.regions[id];
      final held = carried is _CarriedGoal && carried.id == id;
      if (rect == null || !_shown.contains(key) && !held) return;
      final drawn = _regions[key] = build();
      (held ? on : children).add(CanvasItem(
        key: ValueKey(key),
        rect: rect,
        from: _from[key],
        lifted: held,
        child: arriving(key, _Lifted(lifted: held, child: drawn)),
      ));
      if (_spine(id, rect, tasks, lifted: held) case final spine?) (held ? on : children).add(spine);
    }

    for (final goal in widget.model.goals) {
      region(goal.id, () => _region(goal), tasks: goal.tasks);
    }
    for (final goal in widget.model.starting) {
      region(goal.id, () => _starting(goal));
    }
    for (final pane in widget.model.loose) {
      final key = _agentKey(pane.id);
      final rect = _layout.agents[pane.id];
      final held = carried is _CarriedAgent && carried.id == pane.id;
      if (rect == null || !_shown.contains(key) && !held) continue;
      final waits = pane.shown == AgentStatus.blocked;
      final ending = _end(pane);
      (held ? on : children).add(CanvasItem(
        key: ValueKey(key),
        rect: rect,
        from: _from[key],
        lifted: held,
        child: _Lifted(
          lifted: held,
          child: RepaintBoundary(
            child: LensDim(
              handover: _controller.handover,
              lens: _controller.lens,
              shows: (lens) => switch (lens) {
                CanvasLens.all || CanvasLens.loose => true,
                CanvasLens.needsYou => waits,
                CanvasLens.active => pane.shown == AgentStatus.working,
              },
              child: StripTile(
                agent: _tile(pane),
                onTap: () => widget.onOpenAgent(pane),
                end: ending.end,
                onTerminate: ending.terminate,
              ),
            ),
          ),
        ),
      ));
    }
    for (final thought in widget.aside.thoughts) {
      final key = _thoughtKey(thought.id);
      final rect = _layout.thoughts[thought.id];
      final held = carried is _CarriedThought && carried.id == thought.id;
      if (rect == null || thought.by == null || !_shown.contains(key) && !held) continue;
      (held ? on : children).add(CanvasItem(
        key: ValueKey(key),
        rect: rect,
        from: _from[key],
        lifted: held,
        child: _Lifted(lifted: held, child: _thoughtTile(thought)),
      ));
    }
    final typing = _desk.typing == null ? null : _desk.typing!.card?.id ?? draftNote;
    final drawn = <String, ({Widget widget, Rect rect})>{};
    for (final MapEntry(key: id, value: rect) in _layout.notes.entries) {
      final card = _cards[id];
      final key = _noteKey(id);
      final held = _noteLifted(id);
      // A field with the keyboard and what a finger holds stay built wherever
      // they are.
      if (card == null || !_shown.contains(key) && !held && id != typing && id != _desk.answering) continue;
      final note = _note(card);
      drawn[key] = (widget: note, rect: rect);
      // A typed note draws over its neighbours: it may have grown under them.
      (held || id == typing ? on : children).add(CanvasItem(
        key: ValueKey(key),
        rect: rect,
        from: _from[key],
        lifted: held,
        child: arriving(key, note),
      ));
    }
    _tiles
      ..clear()
      ..addAll(drawn);
    if (_layout.pileRect case final rect?) {
      final held = carried is _CarriedPile;
      (held ? on : children).add(CanvasItem(
        key: const ValueKey('pile'),
        rect: rect,
        lifted: held,
        child: _Lifted(
          lifted: held,
          child: _Pile(
            handover: _controller.handover,
            lens: _controller.lens,
            size: _layout.metrics.pile,
            child: LoosePile(
              count: widget.aside.loose.length,
              onTap: () {
                _controller.toPile(still: _still);
                _desk.offerSort(true);
              },
            ),
          ),
        ),
      ));
    }
    _built.removeWhere((id, _) => !_layout.regions.containsKey(id));
    _regions.removeWhere((key, _) => !_layout.regions.keys.any((id) => _goalKey(id) == key));
    _noted.removeWhere((id, _) => !_layout.notes.containsKey(id));
    return children..addAll(on);
  }

  /// The hairline down a region from its lead to what was handed to it, broken
  /// around its steps' agent tiles so it never runs through one.
  Widget? _spine(String goal, Rect region, List<CanvasTask> tasks, {bool lifted = false}) {
    final notes = [for (final card in widget.aside.handed[goal] ?? const <NoteCard>[]) ?_layout.notes[card.id]];
    if (notes.isEmpty) return null;
    final metrics = _layout.metrics;
    final key = _spineKey(goal);
    final from = metrics.headHeight + metrics.leadHeight;
    final ties = [for (final note in notes) note.top - region.top + math.min(note.height / 2, 24)];
    final displayed = canvasRegionRows(tasks);
    final isFold = [for (final item in displayed) item is CanvasFoldRow];
    final holders = [
      for (final (i, item) in displayed.indexed)
        if (item case CanvasTaskRow(:final task) when task.agent != null)
          metrics.rowAt(isFold, i).center.dy - AtSizes.hit / 2,
    ];
    final rect = Rect.fromLTWH(region.left, region.top, metrics.inset, region.height);
    return CanvasItem(
      key: ValueKey(key),
      rect: rect,
      from: _from[_goalKey(goal)],
      lifted: lifted,
      child: _Detail(
        handover: _controller.handover,
        lens: _controller.lens,
        inside: true,
        shows: (lens) => _stateShows(goal, lens),
        child: IgnorePointer(
          child: CustomPaint(
            painter: _Spine(
              color: AtColors.dim,
              x: metrics.tileX + AtSizes.tileSize / 2,
              runs: spineRuns(from, ties.last, holders, tall: AtSizes.hit),
              ties: ties,
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
        builder: (context, constraints) {
          _arrive(constraints.biggest);
          return Semantics(
            container: true,
            explicitChildNodes: true,
            label: 'Workspace canvas. Drag to move around, pinch to zoom.',
            onScrollUp: () => _scrollBy(const Offset(0, -_page)),
            onScrollDown: () => _scrollBy(const Offset(0, _page)),
            onScrollLeft: () => _scrollBy(const Offset(-_page, 0)),
            onScrollRight: () => _scrollBy(const Offset(_page, 0)),
            child: ClipRect(
              child: !_placed
                  ? const SizedBox.expand()
                  : Stack(
                      fit: StackFit.expand,
                      children: [
                        Listener(
                          onPointerDown: (event) => _fingers.add(event.pointer),
                          onPointerUp: (event) => _fingers.remove(event.pointer),
                          onPointerCancel: (event) => _fingers.remove(event.pointer),
                          onPointerSignal: _wheel,
                          onPointerPanZoomStart: _trackpadStart,
                          onPointerPanZoomUpdate: _trackpad,
                          child: RawGestureDetector(
                            behavior: HitTestBehavior.opaque,
                            excludeFromSemantics: true,
                            gestures: <Type, GestureRecognizerFactory>{
                              CanvasGesture: GestureRecognizerFactoryWithHandlers<CanvasGesture>(
                                CanvasGesture.new,
                                (gesture) => gesture
                                  ..hold = AtMotion.tHold
                                  ..onTouch = _touch
                                  ..grabs = _grabs
                                  ..spends = _spends
                                  ..onAnchor = _anchorAt
                                  ..onMove = _drag
                                  ..onRelease = _release
                                  ..onGather = _gatherHeld
                                  ..onLift = _lift
                                  ..onCarry = _carryTo
                                  ..onDrop = _drop
                                  ..speaks = (() => _desk.canListen)
                                  ..onVoice = _speak
                                  ..onSaid = _said
                                  ..canTwoFingerHold = (() => widget.onTwoFingerHold != null && _desk.typing == null)
                                  ..onTwoFingerArm = _twoFingerArm
                                  ..onTwoFingerCancel = _twoFingerCancel
                                  ..onTwoFingerHold = _twoFingerHold,
                              ),
                              TapGestureRecognizer: GestureRecognizerFactoryWithHandlers<TapGestureRecognizer>(
                                TapGestureRecognizer.new,
                                (tap) => tap.onTapUp = _tapped,
                              ),
                            },
                            child: Stack(
                              fit: StackFit.expand,
                              children: [
                                RepaintBoundary(
                                  child: CustomPaint(painter: CanvasGrid(_controller.camera, AtColors.line)),
                                ),
                                if (widget.model.links.isNotEmpty)
                                  RepaintBoundary(
                                    child: IgnorePointer(
                                      child: CustomPaint(
                                        painter: GoalLinksPainter(
                                          links: widget.model.links,
                                          rectOf: _liveGoalRect,
                                          stateOf: (id) => widget.model.goal(id)?.state,
                                          camera: _controller.camera,
                                          settle: _settle,
                                          carry: _carry,
                                          phase: _linkPhase,
                                          handover: _controller.handover,
                                          lens: _controller.lens,
                                          color: AtColors.acc,
                                          still: _still,
                                        ),
                                      ),
                                    ),
                                  ),
                                CanvasWorld(
                                  camera: _controller.camera,
                                  settle: _settle,
                                  carry: _carry,
                                  children: _items(),
                                ),
                              ],
                            ),
                          ),
                        ),
                        IgnorePointer(child: CustomPaint(painter: _Marquee(_marquee, AtColors.ink))),
                        IgnorePointer(child: ExcludeSemantics(child: HoldRing(at: _resting))),
                        IgnorePointer(child: EndBar(notice: _ending)),
                        Positioned(
                          top: AtSpace.space3 + widget.over,
                          left: 0,
                          right: 0,
                          child: Center(child: _Lens(controller: _controller)),
                        ),
                      ],
                    ),
            ),
          );
        },
      );
}

/// A goal outlined while a carried note is over it, and for a beat after
/// something landed in it.
class _Lifted extends StatelessWidget {
  const _Lifted({required this.lifted, required this.child});

  final bool lifted;
  final Widget child;

  @override
  Widget build(BuildContext context) => AnimatedScale(
        scale: lifted && !MediaQuery.disableAnimationsOf(context) ? 1.03 : 1,
        duration: AtMotion.tPress,
        curve: AtMotion.easeOut,
        child: child,
      );
}

class _Outlined extends StatelessWidget {
  const _Outlined({required this.goal, required this.desk, required this.child});

  final String goal;
  final CanvasDesk desk;
  final Widget child;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: Listenable.merge([desk, desk.over, desk.flashed]),
        builder: (context, child) {
          final selected = desk.selectedGoals.contains(goal);
          final highlighted = desk.over.value == goal || desk.flashed.value == goal;
          return DecoratedBox(
            position: DecorationPosition.foreground,
            decoration: selected
                ? BoxDecoration(
                    borderRadius: BorderRadius.circular(AtGlassRadii.region),
                    border: Border.all(color: AtColors.acc, width: 2),
                  )
                : highlighted
                    ? BoxDecoration(
                        borderRadius: BorderRadius.circular(AtGlassRadii.region),
                        border: Border.all(color: AtColors.ink, width: 1.5),
                      )
                    : const BoxDecoration(),
            child: child,
          );
        },
        child: child,
      );
}

/// What is read close up: gone from far away, where it takes no tap.
class _Detail extends StatelessWidget {
  const _Detail({
    required this.handover,
    required this.lens,
    required this.inside,
    required this.shows,
    required this.child,
  });

  final ValueListenable<Handover> handover;
  final ValueListenable<CanvasLens> lens;

  /// Inside a goal it goes with the goal's inside; loose, as the pile comes.
  final bool inside;
  final bool Function(CanvasLens) shows;
  final Widget child;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: Listenable.merge([handover, lens]),
        builder: (context, child) {
          final now = handover.value;
          final seen = inside ? now.inside : 1 - now.far;
          return IgnorePointer(
            ignoring: now.isFar,
            child: ExcludeSemantics(
              excluding: now.isFar,
              child: Opacity(opacity: seen * (now.isFar && !shows(lens.value) ? lensDim : 1), child: child),
            ),
          );
        },
        child: child,
      );
}

/// The pile comes up with the pinch and grows with the goals' heads.
class _Pile extends StatelessWidget {
  const _Pile({required this.handover, required this.lens, required this.size, required this.child});

  final ValueListenable<Handover> handover;
  final ValueListenable<CanvasLens> lens;
  final Size size;
  final Widget child;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: Listenable.merge([handover, lens]),
        builder: (context, child) {
          final now = handover.value;
          final looked = lens.value == CanvasLens.all || lens.value == CanvasLens.loose;
          return IgnorePointer(
            ignoring: !now.isFar,
            child: ExcludeSemantics(
              excluding: !now.isFar,
              child: ExcludeFocus(
                excluding: !now.isFar,
                child: Opacity(
                  opacity: now.far * (looked ? 1 : lensDim),
                  child: Align(
                    alignment: Alignment.topLeft,
                    child: Transform.scale(
                      scale: now.headScale,
                      alignment: Alignment.topLeft,
                      child: SizedBox.fromSize(size: size, child: child),
                    ),
                  ),
                ),
              ),
            ),
          );
        },
        child: child,
      );
}

class _Spine extends CustomPainter {
  _Spine({required this.color, required this.x, required this.runs, required this.ties});

  final Color color;
  final double x;

  /// The stretches of the hairline drawn, from top to bottom.
  final List<(double, double)> runs;

  /// How far down each note's tie reaches.
  final List<double> ties;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()..color = color;
    for (final (top, bottom) in runs) {
      canvas.drawRect(Rect.fromLTRB(x, top, x + 1, bottom), paint);
    }
    for (final y in ties) {
      canvas.drawRect(Rect.fromLTWH(x, y, size.width - x, 1), paint);
    }
  }

  @override
  bool shouldRepaint(_Spine old) =>
      old.color != color || old.x != x || !listEquals(old.runs, runs) || !listEquals(old.ties, ties);
}

/// The rectangle a resting finger gathers with, over the canvas.
class _Marquee extends CustomPainter {
  _Marquee(this.drawn, this.color) : super(repaint: drawn);

  final ValueListenable<Rect?> drawn;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = drawn.value;
    if (rect == null) return;
    canvas.drawRect(rect, Paint()..color = color.withValues(alpha: 0.06));
    canvas.drawRect(
      rect,
      Paint()
        ..color = color
        ..style = PaintingStyle.stroke,
    );
  }

  @override
  bool shouldRepaint(_Marquee old) => old.drawn != drawn || old.color != color;
}

/// What to look for from far away. It comes up with the pinch and is only
/// there to tap once the canvas is far.
class _Lens extends StatelessWidget {
  const _Lens({required this.controller});

  final CanvasController controller;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: Listenable.merge([controller.handover, controller.lens]),
        builder: (context, _) {
          final now = controller.handover.value;
          return IgnorePointer(
            ignoring: !now.isFar,
            child: ExcludeFocus(
              excluding: !now.isFar,
              child: Opacity(
                opacity: now.far,
                child: Semantics(
                  container: true,
                  explicitChildNodes: true,
                  label: 'Show',
                  child: AtGlass(
                    borderRadius: AtGlassRadii.pill,
                    strong: true,
                    padding: const EdgeInsets.all(4),
                    // Large text takes a second row rather than run past the edge.
                    child: Wrap(
                      spacing: 2,
                      runSpacing: 2,
                      children: [for (final lens in CanvasLens.values) _choice(context, lens)],
                    ),
                  ),
                ),
              ),
            ),
          );
        },
      );

  Widget _choice(BuildContext context, CanvasLens lens) {
    final on = controller.lens.value == lens;
    void pick() => controller.lens.value = lens;
    return Semantics(
      container: true,
      button: true,
      inMutuallyExclusiveGroup: true,
      checked: on,
      label: lens.word,
      onTap: pick,
      excludeSemantics: true,
      child: FocusRing(
        onActivate: pick,
        child: Pressable(
          onTap: pick,
          child: AnimatedContainer(
            duration: MediaQuery.disableAnimationsOf(context) ? Duration.zero : AtMotion.tPress,
            curve: AtMotion.easeOut,
            constraints: const BoxConstraints(minHeight: AtSizes.hit),
            decoration: BoxDecoration(
              color: on ? AtColors.ink : const Color(0x00000000),
              borderRadius: BorderRadius.circular(AtGlassRadii.pill),
            ),
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: Center(
              widthFactor: 1,
              heightFactor: 1,
              child: DefaultTextStyle(
                style: AtText.mono.copyWith(color: on ? AtColors.paper : AtColors.mu),
                child: Text(lens.word),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// A goal or a note that turned up while you watched: it fades in from 0.96,
/// once, after [delay]; null where there is nothing to play.
class _Arrive extends StatefulWidget {
  const _Arrive({required this.delay, required this.onDone, required this.child});

  final Duration? delay;
  final VoidCallback onDone;
  final Widget child;

  @override
  State<_Arrive> createState() => _ArriveState();
}

/// [part] eased, once [delay] of the whole is over.
CurvedAnimation _after(AnimationController run, Duration delay, Duration part) => CurvedAnimation(
      parent: run,
      curve: Interval(delay.inMicroseconds / (delay + part).inMicroseconds, 1, curve: AtMotion.easeOut),
    );

class _ArriveState extends State<_Arrive> with SingleTickerProviderStateMixin {
  late final _delay = widget.delay ?? Duration.zero;
  late final _in = AnimationController(vsync: this, duration: _delay + AtMotion.tEnter, value: widget.delay == null ? 1 : 0);
  late final _eased = _after(_in, _delay, AtMotion.tEnter);
  late final _scale = Tween<double>(begin: _usedTo, end: 1).animate(_eased);

  @override
  void initState() {
    super.initState();
    if (widget.delay != null) unawaited(_in.forward().then((_) => widget.onDone()));
  }

  @override
  void dispose() {
    _eased.dispose();
    _in.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => FadeTransition(
        opacity: _eased,
        child: ScaleTransition(scale: _scale, child: widget.child),
      );
}

/// Something that is over leaves the canvas, quicker than it came.
class _Leave extends StatefulWidget {
  const _Leave({required this.delay, required this.to, required this.onGone, required this.child});

  final Duration delay;

  /// What it has shrunk to once gone.
  final double to;
  final VoidCallback onGone;
  final Widget child;

  @override
  State<_Leave> createState() => _LeaveState();
}

class _LeaveState extends State<_Leave> with SingleTickerProviderStateMixin {
  late final _out = AnimationController(vsync: this, duration: widget.delay + AtMotion.tExit);
  late final _eased = _after(_out, widget.delay, AtMotion.tExit);
  late final _opacity = Tween<double>(begin: 1, end: 0).animate(_eased);
  late final _scale = Tween<double>(begin: 1, end: widget.to).animate(_eased);

  @override
  void initState() {
    super.initState();
    unawaited(_out.forward().then((_) {
      if (mounted) widget.onGone();
    }));
  }

  @override
  void dispose() {
    _eased.dispose();
    _out.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => IgnorePointer(
        child: ExcludeSemantics(
          child: FadeTransition(opacity: _opacity, child: ScaleTransition(scale: _scale, child: widget.child)),
        ),
      );
}
