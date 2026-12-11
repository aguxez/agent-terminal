/// Terminal: the breadcrumb, the zen view of the conversation, the composer and
/// the raw view (libghostty-vt's grid via at_native).
library;

import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:at_native/at_native.dart';
import 'package:flutter/rendering.dart'
    show
        CustomSemanticsAction,
        RenderRepaintBoundary;
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../design/style.dart';
import '../design/layout.dart';
import '../design/pane.dart';
import '../diag/desk_diag.dart';
import '../design/tokens.dart';
import '../native/phone_sized_session.dart';
import '../proto/messages.dart';
import '../state/app_state.dart';
import '../state/attach_files.dart';
import '../state/derive.dart';
import '../state/media.dart';
import '../state/settings.dart';
import '../state/since_left.dart';
import '../voice/voice_input.dart';
import 'agent_peek_of.dart' show askTaskOf;
import 'attach_menu.dart' show pickPhoneFiles;
import 'box_attach.dart';
import 'composer.dart';
import 'conversation.dart';
import '../design/focus_ring.dart';
import 'frame_safe.dart';
import 'send_options.dart';
import 'insets.dart';
import 'menu_parts.dart' show BlurIn;
import 'page_turn.dart';
import 'question_block.dart';
import 'receiver_line.dart';
import 'slash_list.dart';
import 'switcher_layer.dart';
import 'two_fingers.dart';

final _sentCommand = RegExp(r'^/(\S+)');

class TerminalScreen extends StatefulWidget {
  const TerminalScreen({
    this.diag,
    required this.state,
    required this.paneId,
    required this.native,
    required this.initialView,
    required this.openRaw,
    required this.onSend,
    required this.onResend,
    required this.onDelete,
    required this.onAnswer,
    required this.onStop,
    required this.onBack,
    required this.onRetry,
    required this.onSwitch,
    this.commands = const [],
    this.recentCommands = const [],
    this.onCommandUsed,
    this.hasRawPath = true,
    this.startedIn,
    this.sinceLeft = false,
    this.onSendMedia,
    this.pickMedia = sheetMedia,
    this.pickFiles = pickPhoneFiles,
    this.onWorkspaceMenu,
    this.onAgentPeek,
    this.onOpenGoal,
    this.onTellLead,
    this.switcherActive = false,
    this.onSwitcherActive,
    this.voice,
    this.onVoiceSettings,
    this.zoomFor,
    super.key,
  });

  /// Decision BB: a view carried sideways fades with the share of its width
  /// it moved, gone at the full width.
  static double slideFade(double share) => sideFade(share);

  static const viewFadeKey = ValueKey('view fade');
  static const ghostFadeKey = ValueKey('old view fade');
  static const viewSwitchKey = ValueKey('switch view');

  final AppState state;
  final String paneId;
  final DeskDiag? diag;
  final AtNative native;

  /// The raw view's text size for a pane, kept by the app while it runs
  /// (decision BB). Without it the size lasts as long as this screen.
  final TerminalZoom Function(String paneId)? zoomFor;
  final TerminalView initialView;

  /// Opens (or reuses) the osewa session that mirrors this pane.
  final Future<RawSession> Function(Pane) openRaw;
  /// False when the prompt never left the phone.
  final bool Function(String text) onSend;

  /// Sends a message with photos and videos; false when it never left the
  /// phone. Without it the message box offers no attachments.
  final bool Function(String text, List<Attachment> media)? onSendMedia;

  /// Picks what the message box carries, replacing what it holds; null keeps it.
  final Future<List<Attachment>?> Function(BuildContext context, List<Attachment> attached) pickMedia;

  /// The phone's document picker (decision AY); null when the user cancels.
  final Future<List<PickedFile>?> Function() pickFiles;
  final void Function(PendingPrompt) onResend;

  /// Takes a prompt that will not finish sending off this phone (decision CF).
  final void Function(PendingPrompt) onDelete;
  final void Function(Answer) onAnswer;

  /// Interrupts the agent's running turn.
  final VoidCallback onStop;
  final VoidCallback onBack;
  final VoidCallback onRetry;

  /// Opens another pane in place of this one.
  final void Function(Pane) onSwitch;

  /// Held in the pane switcher: a workspace heading opens its menu, an agent
  /// row opens that agent's peek (decision CJ). Without them nothing holds.
  /// The peek answers true when it asked for this screen's own terminal.
  final ValueChanged<Workspace>? onWorkspaceMenu;
  final Future<bool> Function(Pane)? onAgentPeek;

  /// The head's goal chip (decision CH), by the goal's number; null draws none.
  final ValueChanged<String>? onOpenGoal;

  /// `wasn't told · retry` under your message (decision CN), by notice id.
  final ValueChanged<String>? onTellLead;

  /// The switcher hides resting agents and shells (decision AZ); the phone keeps the pick.
  final bool switcherActive;
  final ValueChanged<bool>? onSwitcherActive;

  /// What this agent's harness accepts after a `/`; empty for shells and unknown harnesses.
  final List<SlashCommand> commands;

  /// Its slash commands used last, most recent first.
  final List<String> recentCommands;

  /// A message starting with one of [commands] was sent.
  final void Function(String name)? onCommandUsed;

  /// False until the host has said how to start a mirror session.
  final bool hasRawPath;

  /// The folder this agent was just started in; its chat has no turns yet, so
  /// the zen view says where it runs and the composer takes the first prompt.
  final String? startedIn;

  /// It was ready (needs you, or finished and unseen) when you opened it, so
  /// the zen view starts at the `since you left` divider (decision AH).
  final bool sinceLeft;

  /// Dictation in the message box (decision AF); without it the tray has no mic.
  final VoiceInput? voice;

  /// Opens Settings, where the voice model is downloaded.
  final VoidCallback? onVoiceSettings;

  @override
  State<TerminalScreen> createState() => _TerminalScreenState();
}

/// Where each pane's conversation was left, for this run of the app: null is
/// "at the latest turn", a number is the scroll offset from the top.
class _TerminalScreenState extends State<TerminalScreen> with TickerProviderStateMixin, BoxAttach<TerminalScreen>, ConversationScroll<TerminalScreen>, PaneSwitcherHost<TerminalScreen>, FrameSafeState<TerminalScreen> {
  final _composer = TextEditingController();
  final _composerFocus = FocusNode();
  final _rawInput = TextEditingController();
  final _rawFocus = FocusNode();
  final _history = <String>[];

  /// The highlighted slash row, and the text Escape closed the list for.
  int _slashSel = 0;
  String? _slashDismissed;
  String _slashText = '';
  late TerminalView _view;
  RawSession? _session;

  /// Catching up on this agent (decision AH): the divider and the folded runs
  /// until you send or answer, then never again on this screen.
  late bool _since;
  final _sinceKey = GlobalKey();

  /// The turn the log is centered on, fixed when it opens (see [lazyLog]).
  int? _centerTurn;
  final _center = UniqueKey();

  bool _unsent = false;

  /// Decision AN: `connected` stays on the connection line for a moment after a drop.
  late final _beat = ConnectionBeat(() {
    if (mounted) setState(() {});
  });

  @override
  String? get scrollKey => _view == TerminalView.zen ? widget.paneId : null;

  /// The composer holds text: Enter's slot shows ↵, not stop.
  bool _typed = false;
  bool _ctrl = false;
  bool _tray = false;

  /// The raw key tray making room for itself, so the pane is not shoved.
  late final _keys = AnimationController(
    vsync: this,
    duration: AtMotion.tEnter,
    reverseDuration: AtMotion.tExit,
  )..addStatusListener((status) {
      if (status.isAnimating || !mounted) return;
      // After the last frame's layout has had its say about the grid.
      WidgetsBinding.instance.addPostFrameCallback((_) => scheduleMicrotask(_sendHeldGrid));
      if (status.isDismissed) setState(() {});
    });

  /// The grid the raw view asked for while the key tray moved: the program
  /// hears one resize when the tray lands, not one per row on the way.
  ({PhoneSizedSession session, int cols, int rows})? _heldGrid;

  void _resizeRaw(PhoneSizedSession session, int cols, int rows) {
    if (_keys.isAnimating) {
      _heldGrid = (session: session, cols: cols, rows: rows);
      return;
    }
    _heldGrid = null;
    session.resize(cols, rows);
  }

  void _sendHeldGrid() {
    final held = _heldGrid;
    if (held == null || !mounted || _keys.isAnimating || held.session != _session) return;
    _heldGrid = null;
    held.session.resize(held.cols, held.rows);
  }

  late final _keysCurve = CurvedAnimation(
    parent: _keys,
    curve: AtMotion.easeOut,
    reverseCurve: AtMotion.reverseEaseOut,
  );
  double _trayFrom = 0;
  double _trayDrag = 0;
  bool _trayArmed = false;
  bool _hinted = false;

  /// Decisions X, BA: the background strip starts folded to its counts.
  bool _subsOpen = false;

  /// Decision AF: dictation in the box — the listening row, its clock and
  /// wave, the words landing — shared with a goal's box.
  late final _dictation = Dictation(
    vsync: this,
    voice: () => widget.voice,
    controller: _composer,
    boxFocus: _composerFocus,
    reduceMotion: () => MediaQuery.disableAnimationsOf(context),
    canListen: () => _canListen,
  )..addListener(_dictationChanged);

  @override
  Dictation get dictation => _dictation;
  @override
  FocusNode get boxFocus => _composerFocus;
  @override
  Future<List<Attachment>?> pickMedia(BuildContext context, List<Attachment> attached) =>
      widget.pickMedia(context, attached);
  @override
  Future<List<PickedFile>?> pickFiles() => widget.pickFiles();
  @override
  bool get canAttach => _pane != null && widget.onSendMedia != null;

  /// The row's phase shows in Enter's slot, so a change repaints the foot.
  void _dictationChanged() => redraw();

  /// Your messages the agent just took, by [youKey], with the label their
  /// outline had: each sweeps to ink once. One whose row was off screen goes
  /// stale rather than sweeping when it is scrolled back to.
  final _inking = <String, ({String from, DateTime at})>{};

  /// Prompts just sent from here, by when they left: each fades in once while
  /// the conversation glides up to make room.
  final _arriving = <int, DateTime>{};

  /// Which prompts on their way have waited long enough to say "sending".
  final _slow = SlowSends();

  static bool _fresh(DateTime at) => DateTime.now().difference(at) < AtMotion.tEnter * 2;

  /// Decision BB: how far, in pixels, two fingers moved sideways carry the
  /// view while they switch it. Its opacity is read from the same value, so
  /// the two never drift apart.
  late final _slide = AnimationController.unbounded(vsync: this);
  double _slideFrom = 0;
  bool _slideArmed = false;
  double _viewWidth = 1;
  final _zooms = <String, TerminalZoom>{};

  /// The crossfade after a switch: the other view fading in, 0 to 1, and the
  /// old view's image fading out over it.
  late final _arrive = AnimationController(vsync: this, duration: AtMotion.tEnter, value: 1);
  late final _arriveCurve = CurvedAnimation(
    parent: _arrive,
    curve: AtMotion.easeOut,
    reverseCurve: AtMotion.reverseEaseOut,
  );
  late final _leave = AnimationController(vsync: this, duration: AtMotion.tExit)
    ..addStatusListener(_ghostGone);
  late final _leaveCurve = CurvedAnimation(
    parent: _leave,
    curve: AtMotion.easeOut,
    reverseCurve: AtMotion.reverseEaseOut,
  );
  late final _viewMotion = Listenable.merge([_slide, _arriveCurve]);
  final _viewKey = GlobalKey();
  final _viewSwitchFocus = FocusNode(debugLabel: 'switch view');
  _Ghost? _ghost;
  bool _crossfading = false;

  /// Shortest swipe that moves the tray, as in the design.
  static const _swipe = 24.0;

  /// How far up a slow swipe goes to open the key tray (decision M's firm swipe);
  /// a flick opens it from any distance.
  static const _firm = 72.0;
  static const _flickKeys = 300.0;

  Pane? get _pane => widget.state.paneById(widget.paneId);

  @override
  AppState get switcherState => widget.state;
  @override
  String get switcherCurrent => widget.paneId;
  @override
  void switcherOpens(Pane pane) => widget.onSwitch(pane);
  @override
  ValueChanged<Workspace>? get switcherWorkspaceMenu => widget.onWorkspaceMenu;
  @override
  Future<bool> Function(Pane)? get switcherAgentPeek => widget.onAgentPeek;
  @override
  bool get switcherActiveOnly => widget.switcherActive;
  @override
  ValueChanged<bool>? get switcherOnActiveOnly => widget.onSwitcherActive;
  @override
  bool get switcherCanPull => _dictation.idle;

  /// Turns and prompts the zen log held when it was last built.
  var _builtRows = (turns: 0, pending: 0);

  TerminalDrawn _drawn() => (
        pane: widget.paneId,
        view: _view.name,
        turns: _builtRows.turns,
        pending: _builtRows.pending,
        scroll: log.hasClients && log.position.hasContentDimensions
            ? '${log.position.pixels.round()}/${log.position.maxScrollExtent.round()} follow=$follow'
            : 'unscrolled',
      );

  @override
  void initState() {
    super.initState();
    widget.diag?.terminal = _drawn;
    _view = widget.initialView;
    _rawLifecycle = AppLifecycleListener(
      onPause: () {
        _foreground = false;
        if (_session is PhoneSizedSession) setState(_closePhoneRaw);
      },
      onResume: () {
        _foreground = true;
        if (_view == TerminalView.raw) unawaited(_ensureSession());
      },
    );
    _since = widget.sinceLeft && _view == TerminalView.zen;
    if (_view == TerminalView.raw) unawaited(_ensureSession());
    _composer.addListener(_onComposer);
    _composer.addListener(_onInputText);
    _rawInput.addListener(_onInputText);
    _composerFocus.onKeyEvent = _onSlashKey;
    _rawFocus.onKeyEvent = _onSlashKey;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _restore();
      if (widget.startedIn != null && _view == TerminalView.zen) {
        _composerFocus.requestFocus();
      }
    });
  }

  @override
  void didUpdateWidget(TerminalScreen old) {
    super.didUpdateWidget(old);
    _beat.note(old.state.connection, widget.state.connection);
    if (_dictation.voicing && (!_canListen || widget.voice == null)) {
      _dictation.drop();
      if (widget.voice == null) unawaited(old.voice?.cancel());
    }
    // a half-typed secret must not show in clear once its prompt has gone
    if (_secretIn(old.state) != null && _secret == null) _rawInput.clear();
    final before = _turns(old.state);
    final now = _turns(widget.state);
    final pendingBefore = _pending(old.state);
    final pendingNow = _pending(widget.state);
    if (identical(before, now) && identical(pendingBefore, pendingNow)) {
      // A line under your message makes the log longer without a new turn.
      if (!identical(old.state.notices, widget.state.notices) && following) {
        arrived(wasFollowing: true, tailChanged: false);
      }
      return;
    }
    _slow.keep({for (final p in pendingNow) p.id});
    if (before.isEmpty && pendingBefore.isEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _restore());
      return;
    }
    final delivered = justDelivered(old.state, widget.state, widget.paneId);
    if (delivered.isNotEmpty || _inking.isNotEmpty) {
      _inking.removeWhere((_, ink) => !_fresh(ink.at));
      final at = DateTime.now();
      // A prompt draws as sent from the tap (decision 75), so only one the
      // harness held in its queue sweeps to ink as it is taken.
      for (final (:turn, :wasQueued) in delivered) {
        if (wasQueued) _inking[youKey(turn)] = (from: 'you · queued', at: at);
      }
    }
    // A reply growing in place changes the tail without adding a turn.
    final tailChanged = now.length != before.length ||
        pendingNow.length != pendingBefore.length ||
        (now.isNotEmpty &&
            before.isNotEmpty &&
            jsonEncode(now.last.toJson()) != jsonEncode(before.last.toJson()));
    // Measured before the new turns are laid out (decision J).
    final wasFollowing = following;
    // Your own message: the conversation rises to make room for it instead of jumping.
    final sent = wasFollowing && !MediaQuery.disableAnimationsOf(context)
        ? [
            for (final p in pendingNow)
              if (!pendingBefore.any(p.sameAs)) p.at,
          ]
        : const <int>[];
    final glide = sent.isNotEmpty;
    if (glide) {
      _arriving.removeWhere((_, at) => !_fresh(at));
      final at = DateTime.now();
      for (final p in sent) {
        _arriving[p] = at;
      }
    }
    arrived(wasFollowing: wasFollowing, tailChanged: tailChanged, glide: glide);
  }

  void _onComposer() {
    final typed = _composer.text.trim().isNotEmpty;
    if (typed == _typed) return;
    _typed = typed;
    redraw();
  }

  void _restore() {
    if (!_since) return restoreScroll();
    final rows = catchUpRows(_turns(widget.state), now: DateTime.now());
    final at = rows?.indexWhere((row) => row is DividerRow) ?? -1;
    openAtDivider(_sinceKey, index: math.max(at, 0), count: rows?.length ?? 0);
  }

  /// Sending or answering ends the catch-up: from here you are watching, not
  /// coming back to it (decision AH).
  void _dropCatchUp() {
    if (_since) setState(() => _since = false);
  }

  List<Turn> _turns(AppState state) => state.turns[widget.paneId] ?? const [];

  List<PendingPrompt> _pending(AppState state) =>
      state.pending[widget.paneId] ?? const [];

  @override
  void dispose() {
    // Another terminal may have taken its place already.
    if (widget.diag?.terminal == _drawn) widget.diag?.terminal = null;
    _composer.dispose();
    _composerFocus.dispose();
    _rawInput.dispose();
    _rawFocus.dispose();
    _keysCurve.dispose();
    _keys.dispose();
    _dictation.dispose();
    _beat.dispose();
    _slow.dispose();
    _slide.dispose();
    _arriveCurve.dispose();
    _arrive.dispose();
    _leaveCurve.dispose();
    _leave.dispose();
    _ghost?.image.dispose();
    _viewSwitchFocus.dispose();
    _rawLifecycle.dispose();
    _session?.close();
    super.dispose();
  }

  bool _openingRaw = false;
  bool _foreground = true;
  late final AppLifecycleListener _rawLifecycle;

  void _closePhoneRaw() {
    final session = _session;
    if (session is PhoneSizedSession) {
      _session = null;
      session.close();
    }
  }

  Future<void> _ensureSession() async {
    if (_session != null || _openingRaw || !_foreground) return;
    final pane = _pane;
    if (pane == null) return;
    _openingRaw = true;
    try {
      final session = await widget.openRaw(pane);
      if (!mounted ||
          (session is PhoneSizedSession && (_view != TerminalView.raw || !_foreground))) {
        session.close();
        return;
      }
      setState(() => _session = session);
    } finally {
      _openingRaw = false;
    }
  }

  void _slideStart() {
    _viewWidth = math.max(_viewKey.currentContext?.size?.width ?? 1, 1);
    _slide.stop();
    _slideFrom = _slide.value;
    _slideArmed = _slide.value.abs() >= sideArmAt * _viewWidth;
  }

  void _slideTo(double dx) {
    _slide.value = _slideFrom + dx;
    // One tick where letting go starts to switch, so the fingers know before they lift.
    final armed = _slide.value.abs() >= sideArmAt * _viewWidth;
    if (armed && !_slideArmed) HapticFeedback.selectionClick();
    _slideArmed = armed;
  }

  /// Released: past the switch point or on a flick the way they moved, the
  /// views crossfade; otherwise a critically damped spring seeded with the
  /// fingers' speed brings the view back.
  void _slideEnd(double velocity) {
    final x = _slide.value;
    final flicked = x != 0 && velocity.abs() >= sideFlick && velocity.sign == x.sign;
    if (_slideArmed || flicked) {
      _crossfade();
      return;
    }
    _slideBack(velocity);
  }

  void _slideBack(double velocity) => springTo(
    _slide,
    0,
    velocity,
    sideSpring,
  );

  TerminalZoom get _rawZoom =>
      widget.zoomFor?.call(widget.paneId) ?? _zooms.putIfAbsent(widget.paneId, TerminalZoom.new);

  /// The switch (decision BB, AJ's crossfade): a still image of the old view,
  /// where the fingers left it and as faded, fades out over the other view
  /// fading in. The image is taken after the next paint, so it is never stale.
  void _crossfade() {
    if (_crossfading) return;
    _slide.stop();
    if (MediaQuery.disableAnimationsOf(context)) {
      _slide.value = 0;
      _switchView();
      return;
    }
    // Under a fade at 0.7 to 1 scale, 2x is as sharp as the screen's own ratio.
    final pixelRatio = math.min(MediaQuery.devicePixelRatioOf(context), 2.0);
    _crossfading = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _crossfading = false;
      if (!mounted) return;
      final boundary = _viewKey.currentContext?.findRenderObject();
      final image = boundary is RenderRepaintBoundary ? boundary.toImageSync(pixelRatio: pixelRatio) : null;
      _dropGhost();
      if (image != null) _ghost = (image: image, dx: _slide.value, opacity: _viewOpacity);
      _slide.value = 0;
      _switchView();
      unawaited(_leave.forward(from: 0));
      unawaited(_arrive.forward(from: 0));
    });
    WidgetsBinding.instance.scheduleFrame();
  }

  /// A switch with no motion: a key is not a gesture to follow.
  void _switchAtOnce() {
    if (_crossfading) return;
    _slide.stop();
    _slide.value = 0;
    _leave.stop();
    _arrive.value = 1;
    _dropGhost();
    _switchView();
  }

  void _ghostGone(AnimationStatus status) {
    if (status == AnimationStatus.completed && _ghost != null) setState(_dropGhost);
  }

  /// The ghost's image is released after the frame that stops drawing it.
  void _dropGhost() {
    final ghost = _ghost;
    _ghost = null;
    if (ghost != null) WidgetsBinding.instance.addPostFrameCallback((_) => ghost.image.dispose());
  }

  void _switchView() {
    final next = _view == TerminalView.zen ? TerminalView.raw : TerminalView.zen;
    _dictation.drop();
    setState(() {
      _view = next;
      if (next == TerminalView.zen) _closePhoneRaw();
    });
    if (next == TerminalView.raw) unawaited(_ensureSession());
    if (next == TerminalView.zen) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _restore());
    }
  }

  /// The sideways fade times the arriving fade, so two fingers caught while
  /// the view fades in jump nowhere.
  double get _viewOpacity => TerminalScreen.slideFade(_slide.value / _viewWidth) * _arriveCurve.value;

  /// Decision BB: the log and the foot as one view, carried and faded by two
  /// fingers moved sideways, with the old view's image over it while they
  /// crossfade. Always the same widgets, so nothing inside remounts when the
  /// fingers land.
  Widget _sliding(Widget view) => Stack(
    fit: StackFit.expand,
    children: [
      AnimatedBuilder(
        animation: _viewMotion,
        builder: (context, child) => Opacity(
          key: TerminalScreen.viewFadeKey,
          opacity: _viewOpacity,
          child: Transform.translate(offset: Offset(_slide.value, 0), child: child),
        ),
        child: RepaintBoundary(
          key: _viewKey,
          // The image must carry its own ground, or the new view shows through it.
          child: ColoredBox(color: AtColors.bg, child: view),
        ),
      ),
      if (_ghost case final ghost?)
        IgnorePointer(
          child: AnimatedBuilder(
            animation: _leaveCurve,
            builder: (context, child) => Opacity(
              key: TerminalScreen.ghostFadeKey,
              opacity: ghost.opacity * (1 - _leaveCurve.value),
              child: child,
            ),
            child: Transform.translate(
              offset: Offset(ghost.dx, 0),
              child: RawImage(image: ghost.image, fit: BoxFit.fill, filterQuality: FilterQuality.low),
            ),
          ),
        ),
    ],
  );

  TextEditingController get _input => _view == TerminalView.raw ? _rawInput : _composer;

  /// The masked prompt the pane is blocked on, if any (decision Y).
  SecretQuestion? get _secret => _secretIn(widget.state);

  SecretQuestion? _secretIn(AppState state) {
    if (state.paneById(widget.paneId)?.status != AgentStatus.blocked) return null;
    final kind = state.questionFor(widget.paneId)?.kind;
    return kind is SecretQuestion ? kind : null;
  }

  /// The slash rows for what the input holds now, or null when the list is closed.
  List<SlashRow>? get _slashRows {
    if (widget.commands.isEmpty) return null;
    // a secret typed in raw is never matched against commands, nor shown in the list
    if (_view == TerminalView.raw && _secret != null) return null;
    final text = _input.text;
    final query = slashQuery(text);
    if (query == null || text == _slashDismissed) return null;
    final rows = slashRows(query: query, commands: widget.commands, recent: widget.recentCommands);
    return rows.isEmpty ? null : rows;
  }

  // Controllers also notify on caret moves; only a text change resets the highlight.
  void _onInputText() {
    final text = _input.text;
    if (text == _slashText) return;
    _slashText = text;
    _slashSel = 0;
    if (text != _slashDismissed) _slashDismissed = null;
    redraw();
  }

  void _pickSlash(SlashCommand command) {
    final text = '/${command.name} ';
    _input.value = TextEditingValue(text: text, selection: TextSelection.collapsed(offset: text.length));
  }

  /// Hardware keys while the list is open: ↑ ↓ move, Enter and Tab pick, Escape closes.
  /// The list takes the key before the box does ([ComposerRow.enter]).
  KeyEventResult _onSlashKey(FocusNode node, KeyEvent event) {
    final rows = _slashRows;
    if (rows == null || event is KeyUpEvent) return KeyEventResult.ignored;
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.arrowDown || key == LogicalKeyboardKey.arrowUp) {
      final step = key == LogicalKeyboardKey.arrowDown ? 1 : -1;
      setState(() => _slashSel = (_slashSel + step) % rows.length);
      return KeyEventResult.handled;
    }
    if (event is KeyRepeatEvent) return KeyEventResult.ignored;
    if (key == LogicalKeyboardKey.tab || key == LogicalKeyboardKey.enter || key == LogicalKeyboardKey.numpadEnter) {
      _pickSlash(rows[_slashSel.clamp(0, rows.length - 1)].command);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.escape) {
      setState(() => _slashDismissed = _input.text);
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  /// Enter with the list open picks the highlighted row; the next Enter sends.
  bool _submitSlash() {
    final rows = _slashRows;
    if (rows == null) return false;
    _pickSlash(rows[_slashSel.clamp(0, rows.length - 1)].command);
    return true;
  }

  void _noteCommand(String text) {
    final used = widget.onCommandUsed;
    final name = _sentCommand.firstMatch(text)?.group(1);
    if (used == null || name == null) return;
    if (widget.commands.any((c) => c.name == name)) used(name);
  }

  void _sendComposer() {
    if (!_dictation.idle) return;
    if (_submitSlash()) return;
    final text = _composer.text.trim();
    final media = attached;
    final sendMedia = widget.onSendMedia;
    if (media.isNotEmpty && sendMedia != null) {
      if (!sendMedia(text, media)) {
        setState(() => _unsent = true);
        return;
      }
      setState(() {
        attached = const [];
        fileNote = null;
      });
    } else {
      if (text.isEmpty) return;
      if (!widget.onSend(text)) {
        setState(() => _unsent = true);
        return;
      }
      _noteCommand(text);
    }
    _composer.clear();
    if (_unsent) setState(() => _unsent = false);
    _dropCatchUp();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!gliding) toBottom();
    });
  }

  void _setTray(bool open) {
    if (open == _tray) return;
    setState(() {
      _tray = open;
      _hinted = true;
    });
    if (MediaQuery.disableAnimationsOf(context)) {
      _keys.value = open ? 1 : 0;
    } else if (open) {
      _keys.forward();
    } else {
      _keys.reverse();
    }
  }

  void _trayDragStart(double moved) {
    _trayDrag = 0;
    _trayArmed = false;
    _trayDragBy(moved);
  }

  void _trayDragBy(double dy) {
    _trayDrag += dy;
    // One tick where letting go, without a flick, would move the tray.
    final armed = _tray ? _trayDrag >= _swipe : _trayDrag <= -_firm;
    if (armed && !_trayArmed) unawaited(HapticFeedback.selectionClick());
    _trayArmed = armed;
  }

  void _trayDragEnd(DragEndDetails details) {
    final velocity = details.primaryVelocity ?? 0;
    final moved = _trayDrag;
    _trayDrag = 0;
    if (velocity < -_flickKeys || moved <= -_firm) {
      _setTray(true);
    } else if (velocity > _flickKeys || moved >= _swipe) {
      _setTray(false);
    }
  }

  /// A message can go to this pane now: connected, zen, and not blocked on a question.
  bool get _canListen =>
      widget.state.connection == Connection.live &&
      _view == TerminalView.zen &&
      _pane?.agent?.status != AgentStatus.blocked;

  String _agentName(Pane pane) =>
      '${pane.agent?.harness.name ?? 'agent'} ${agentNumbers(widget.state)[pane.id] ?? ''}'.trim();

  void _sendRaw() {
    if (_submitSlash()) return;
    final session = _session;
    if (session == null) return;
    final text = _rawInput.text;
    final secret = _secret != null;
    if (!secret) _noteCommand(text);
    // An empty line still sends Enter: confirming a menu or a prompt needs it.
    if (text.isNotEmpty) {
      if (!secret) _history.add(text);
      session.send(Uint8List.fromList(utf8.encode(text)));
    }
    _pressRaw(RawKey.enter);
    _rawInput.clear();
    _dropCatchUp();
  }

  void _pressRaw(RawKey key) {
    final session = _session;
    if (session == null) return;
    session.send(session.terminal.encodeKey(key, ctrl: _ctrl));
    if (_ctrl && key != RawKey.enter) setState(() => _ctrl = false);
    if (!_hinted) setState(() => _hinted = true);
  }

  @override
  Widget build(BuildContext context) {
    final pane = _pane;
    if (pane == null) {
      return GoneScreen(label: '// pane', text: 'This pane is gone.', onBack: widget.onBack);
    }
    final agent = pane.agent;
    // Only agents have a zen view to switch to (decisions AJ, BB).
    final twoViews = agent != null;
    // Until the gateway is live there is nothing to send a prompt down.
    final trouble = widget.state.connection != Connection.live;

    final screen = ColoredBox(
      color: AtColors.bg,
      // A docked pane takes its column from the screen, and a medium window
      // draws one column, header and foot included (decision BD).
      child: AtPaneSeat(
        localDocked: switcherDocked && switcherOpen,
        still: switcherColumnSnaps,
        child: AtColumn(
        child: SafeArea(
        bottom: false,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _top(pane, trouble, twoViews),
            _head(pane),
            Expanded(
              child: _sliding(
                // The foot gets at most the whole view, so a tall question
                // shrinks to fit instead of pushing its answers under the keyboard.
                LayoutBuilder(builder: (context, box) => Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Expanded(
                      child: Listener(
                        onPointerDown: (_) => setAttach(false),
                        child: withNewBelow(_view == TerminalView.raw ? _raw(pane) : _zen(pane)),
                      ),
                    ),
                    ConstrainedBox(
                      constraints: BoxConstraints(maxHeight: box.maxHeight),
                      child: _foot(pane, agent, trouble),
                    ),
                  ],
                )),
              ),
            ),
          ],
        ),
      ),
      ),
      ),
    );

    return PopScope(
      canPop: !switcherOpen,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) closeSwitcher();
      },
      child: RawGestureDetector(
        gestures: {
          // A docked pane keeps the fingers: two going sideways still switch
          // the view beside it, and the pull has nothing left to open.
          if (!switcherOpen || switcherDocked)
            TwoFingers: GestureRecognizerFactoryWithHandlers<TwoFingers>(
              () => TwoFingers(debugOwner: this),
              (r) => r
                ..canSide = twoViews
                ..canZoom = _view == TerminalView.raw && _session != null
                ..canSwipe = !switcherDocked && !_composing(pane, agent)
                ..onSwipeStart = pullStart
                ..onSwipeUpdate = pullTo
                ..onSideStart = _slideStart
                ..onSideUpdate = _slideTo
                ..onSideEnd = _slideEnd
                ..onSideCancel = (() => _slideBack(0))
                ..onZoomStart = _rawZoom.pinchStart
                ..onZoomUpdate = _rawZoom.pinchUpdate
                ..onZoomEnd = _rawZoom.pinchEnd
                ..onSwipeEnd = (velocity) => pullEnd(velocity, opening: true),
            ),
        },
        child: Stack(
          children: [
            Positioned.fill(
              // A sheet covers the log, so its voice goes with it; a docked
              // pane sits beside it and both stay readable (decision BD).
              child: ExcludeSemantics(excluding: switcherOpen && !switcherDocked, child: screen),
            ),
            switcherLayer(),
          ],
        ),
      ),
    );
  }

  Widget _top(Pane pane, bool trouble, bool twoViews) {
    final connection = widget.state.connection;
    // Live but the chat is not confirmed current: say so, never look settled.
    final syncing = connection == Connection.live && _view == TerminalView.zen && isSyncing(widget.state, pane.id);
    // Decision AN: a drop is told by the foot's connection line and the hollow dot, so this keeps the machine's name.
    final first = syncing ? '// syncing …' : '// ${widget.state.host} [ ${widget.state.session} ]';
    final dot = switch (connection) {
      Connection.live => StatusDot(
        blocked: pane.shown == AgentStatus.blocked,
        color: switch (pane.shown) {
          AgentStatus.working => AtColors.stWorking,
          AgentStatus.done => AtColors.stDone,
          _ => AtColors.stIdle,
        },
      ),
      _ => const StatusDot(hollow: true),
    };
    return Padding(
      padding: const EdgeInsets.fromLTRB(AtSpace.edgeInput, 6, AtSpace.edgeInput, 0),
      child: Row(
        children: [
          SizedBox(
            width: 44,
            height: 44,
            child: Pressable(
              onTap: widget.onBack,
              child: const Center(child: Glyph(GlyphShape.back, size: 20)),
            ),
          ),
          Expanded(
            // Decision Z: a label, not a control. A swipe up from the message box
            // (two fingers where there is none) opens the switcher; screen readers
            // get the action, and the view switch (decision BB) beside it.
            child: Semantics(
              button: true,
              label: 'Switch pane. Now on ${panePath(widget.state, pane)}',
              excludeSemantics: true,
              onTap: openSwitcher,
              customSemanticsActions: {
                if (twoViews)
                  CustomSemanticsAction(
                    label: _view == TerminalView.zen ? 'Show the raw terminal' : 'Show the zen view',
                  ): _crossfade,
              },
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      first,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: AtText.label.copyWith(
                        color: syncing ? AtColors.ink : AtColors.accText,
                      ),
                    ),
                    const SizedBox(height: 3),
                    Row(
                      children: [
                        dot,
                        const SizedBox(width: 7),
                        Expanded(
                          child: HeadCut(
                            head: widget.state.workspaceOf(pane.id)?.label ?? '',
                            tail: TextSpan(text: paneTail(widget.state, pane)),
                            style: AtText.mono.copyWith(fontSize: 12.5),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ),
          if (twoViews)
            // Keyboards keep a way between the views; it draws nothing, as
            // two fingers moved sideways are the visible way (decision BB).
            ExcludeSemantics(
              child: FocusableActionDetector(
                key: TerminalScreen.viewSwitchKey,
                focusNode: _viewSwitchFocus,
                actions: {ActivateIntent: CallbackAction<ActivateIntent>(onInvoke: (_) => _switchAtOnce())},
                child: const SizedBox.shrink(),
              ),
            ),
          if (_pane?.member?.goal case final goal?)
            if (widget.onOpenGoal case final open?) _GoalChip(goal: goal, onTap: () => open(goal)),
          if (switcherDocked) switcherGlyph(),
        ],
      ),
    );
  }

  /// The title is the harness's own and has no limit: past its share of the
  /// room above the keyboard it scrolls inside, as a long thread head does
  /// (decision BL), and the log and the box keep theirs.
  Widget _head(Pane pane) {
    final room = MediaQuery.sizeOf(context).height - MediaQuery.viewInsetsOf(context).bottom;
    return Container(
      constraints: BoxConstraints(maxHeight: math.max(0, room * 0.25)),
      decoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: AtColors.line)),
      ),
      child: SingleChildScrollView(
        primary: false,
        padding: const EdgeInsets.fromLTRB(
          AtSpace.edgeSheet,
          10,
          AtSpace.edgeSheet,
          14,
        ),
        child: SizedBox(width: double.infinity, child: Text(pane.displayTitle, style: AtText.title)),
      ),
    );
  }

  Widget _zen(Pane pane) {
    final turns = _turns(widget.state);
    final pending = _pending(widget.state);
    if (turns.isEmpty && pending.isEmpty && widget.startedIn != null) {
      // Just started, so it has nothing to say yet: say where it runs instead.
      return Padding(
        padding: const EdgeInsets.fromLTRB(AtSpace.edgeSheet, 24, AtSpace.edgeSheet, 20),
        child: Lbl('// started in ${widget.startedIn}'),
      );
    }
    if (turns.isEmpty && pending.isEmpty && isSyncing(widget.state, pane.id)) {
      // Not "no conversation": its turns just haven't arrived yet.
      return const SizedBox.expand(child: ColoredBox(color: Color(0x00000000)));
    }
    if (turns.isEmpty && pending.isEmpty) {
      return SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(
          AtSpace.edgeSheet,
          24,
          AtSpace.edgeSheet,
          20,
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Lbl('// no turns in this snapshot'),
            const SizedBox(height: 16),
            AtButton(
              label: 'Show raw',
              look: ButtonLook.ghost,
              expand: false,
              onPressed: _crossfade,
            ),
          ],
        ),
      );
    }
    _builtRows = (turns: turns.length, pending: pending.length);
    final notices = _directNotices(turns, pending);
    final lastAgent = turns.lastIndexWhere((t) => t is AgentTurn);
    final rows = (_since ? catchUpRows(turns, now: DateTime.now()) : null) ??
        [for (var i = 0; i < turns.length; i++) TurnRow(i)];
    if (turns.isNotEmpty) _centerTurn ??= int.tryParse(savedAnchor ?? '') ?? math.max(0, turns.length - logTail);
    final first = _centerTurn ?? 0;
    centerAnchor = '$first';
    if (!_since) openInPlace();
    final list = LazyLog(
      controller: log,
      padding: const EdgeInsets.fromLTRB(
        AtSpace.edgeSheet,
        4,
        AtSpace.edgeSheet,
        20,
      ),
      count: rows.length + pending.length,
      center: math.min(firstRowFrom(rows, first), rows.length),
      centerKey: _center,
      rowAt: (i) {
        if (i >= rows.length) {
          final prompt = pending[i - rows.length];
          final retry = prompt.delivery == Delivery.unconfirmed || prompt.delivery == Delivery.failed;
          final sentAt = _arriving[prompt.at];
          final arriving = sentAt != null && _fresh(sentAt);
          final sending = prompt.delivery == Delivery.sending;
          Widget draw() {
            final uploading = prompt.media.isNotEmpty && prompt.uploaded < 1;
            final stuck = sending && _slow.stuck(prompt.id, prompt.at) && !uploading;
            final actions = retry || stuck
                ? SendActions(again: () => widget.onResend(prompt), delete: () => widget.onDelete(prompt))
                : null;
            void options() {
              if (actions != null) unawaited(openSendOptions(context, actions));
            }

            final label = switch (prompt.delivery) {
              Delivery.unconfirmed => 'you · not confirmed · tap to resend',
              Delivery.failed => switch (prompt.reason) {
                  final reason? => 'you · not sent · $reason · tap to resend',
                  null => 'you · not sent · tap to resend',
                },
              Delivery.checking => 'you · sending …',
              Delivery.sending => sendingLabel(
                  context,
                  at: prompt.at,
                  slow: _slow.slow(prompt.id, prompt.at),
                  stuck: stuck,
                  uploading: uploading,
                  uploaded: prompt.uploaded,
                ),
            };
            return _heardUnder(
              YouBlock(
                label: label,
                text: prompt.text,
                media: [for (final item in prompt.media) item.media],
                outlined: !sending,
                onTap: retry ? () => widget.onResend(prompt) : (stuck ? options : null),
                onLongPress: retry ? options : null,
                actions: actions,
                inkFrom: sending && arriving ? label : null,
                onArrived: arriving ? () => _arriving.remove(prompt.at) : null,
              ),
              leadHeard(widget.state, notices.pending[prompt.id]),
            );
          }

          return sending ? ListenableBuilder(listenable: _slow, builder: (_, _) => draw()) : draw();
        }
        final row = rows[i];
        return switch (row) {
          DividerRow(:final ago) => SinceLine(key: _sinceKey, ago: ago),
          RunRow() => _FoldedRun(turns: row.tools, digest: row.digest),
          TurnRow(:final index) => _turn(turns[index], index, lastAgent, leadHeard(widget.state, notices.turns[index])),
        };
      },
    );
    return followed(SelectionArea(child: list));
  }

  /// Which of your messages a goal's lead hears of, read again only when the
  /// conversation or the notices change.
  ({List<Turn> turns, List<PendingPrompt> pending, Map<String, LeadNotice> notices, DirectNotices read})? _noticed;

  DirectNotices _directNotices(List<Turn> turns, List<PendingPrompt> pending) {
    final notices = widget.state.notices;
    final held = _noticed;
    if (held != null &&
        identical(held.turns, turns) &&
        identical(held.pending, pending) &&
        identical(held.notices, notices)) {
      return held.read;
    }
    final read = directNotices(widget.state, widget.paneId);
    _noticed = (turns: turns, pending: pending, notices: notices, read: read);
    return read;
  }

  /// [message], with what its goal's lead heard of it under it (decision CN).
  Widget _heardUnder(Widget message, LeadHeard? heard) {
    if (heard == null) return message;
    final tell = widget.onTellLead;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        message,
        LeadHeardLine(
          heard: heard,
          onRetry: tell == null || widget.state.connection != Connection.live ? null : () => tell(heard.notice),
        ),
      ],
    );
  }

  /// Rows as last built, by place in the conversation. Every state change
  /// rebuilds the screen, and a turn that did not change is handed back as the
  /// same widget, so its row is neither rebuilt nor laid out again.
  final _built = <int, ({Turn turn, bool foldable, LeadHeard? heard, bool live, Widget row})>{};

  Widget _turn(Turn turn, int index, int lastAgent, LeadHeard? heard) {
    final foldable = turn is AgentTurn && index < lastAgent && turn.complete;
    // A message being inked changes as it plays, so it is built fresh each time.
    if (turn is YouTurn && _inking.containsKey(youKey(turn))) {
      _built.remove(index);
      return _heardUnder(_drawTurn(turn, foldable), heard);
    }
    final live = widget.state.connection == Connection.live;
    final held = _built[index];
    if (held != null &&
        identical(held.turn, turn) &&
        held.foldable == foldable &&
        held.heard == heard &&
        (heard == null || held.live == live)) {
      return held.row;
    }
    final row = _heardUnder(_drawTurn(turn, foldable), heard);
    _built[index] = (turn: turn, foldable: foldable, heard: heard, live: live, row: row);
    return row;
  }

  Widget _drawTurn(Turn turn, bool foldable) {
    switch (turn) {
      case YouTurn():
        final ink = _inking.isEmpty ? null : _inking[youKey(turn)];
        final from = ink != null && _fresh(ink.at) ? ink.from : null;
        return YouBlock(
          label: turn.queued ? 'you · queued' : youLabel(context, at: turn.at, answered: turn.answered),
          text: turn.text,
          media: turn.media,
          outlined: turn.queued,
          inkFrom: from,
          onInked: from == null ? null : () => _inking.remove(youKey(turn)),
        );
      case ToolTurn():
        return _ToolLine(turn: turn);
      case NoteTurn():
        return _NoteLine(turn: turn);
      case CompactedTurn():
        return _CompactedMark(turn: turn);
      case AgentTurn():
        return _ReplyBlock(turn: turn, foldable: foldable);
    }
  }

  Widget _raw(Pane pane) {
    final session = _session;
    if (session == null) {
      return const Center(child: Lbl('// opening the pane'));
    }
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 14),
      child: widget.native.terminalView(
        session.terminal,
        onSend: session.send,
        zoom: _rawZoom,
        onResize: session is PhoneSizedSession ? (cols, rows) => _resizeRaw(session, cols, rows) : null,
      ),
    );
  }

  /// Who gets what the box sends (decision CH). [told] only in zen: the raw
  /// box types into the pane past the host, which can then tell nobody.
  Widget _receiverLine(Pane pane, {({String goal, String lead, String name})? told}) => Padding(
    key: const ValueKey('receiver'),
    padding: const EdgeInsets.only(bottom: AtSpace.space2),
    child: ReceiverLine(
      AgentReceiver(_agentName(pane), told: told == null ? null : (lead: told.name, goal: told.goal)),
    ),
  );

  /// The zen message box is the foot: no raw view, and no question to answer.
  bool _composing(Pane pane, AgentKind? agent) =>
      _view == TerminalView.zen && widget.hasRawPath && _question(pane, agent) == null;

  Question? _question(Pane pane, AgentKind? agent) =>
      agent?.status == AgentStatus.blocked ? widget.state.questionFor(pane.id) : null;

  Widget _foot(Pane pane, AgentKind? agent, bool trouble) {
    if (_view == TerminalView.raw || !widget.hasRawPath) {
      return _rawFoot(pane, trouble);
    }

    final question = _question(pane, agent);
    if (question != null) {
      void answer(Answer answer) {
        _dropCatchUp();
        widget.onAnswer(answer);
      }

      return Container(
        decoration: BoxDecoration(
          border: Border(top: BorderSide(color: AtColors.line)),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            ?_connectionLine(),
            Flexible(
              child: Padding(
                padding: EdgeInsets.fromLTRB(
                  AtSpace.edgeInput,
                  AtSpace.space2,
                  AtSpace.edgeInput,
                  bottomGap(context),
                ),
                child: QuestionBlock(
                  arrivalKey: (question.episode, question.text),
                  agent: _agentName(pane),
                  ask: PaneAsk(question),
                  task: askTaskOf(widget.state, pane),
                  typeSecret: true,
                  live: !trouble,
                  onAnswer: answer,
                  // The pane itself is where an unread question is answered.
                  trailing: question.kind is UnreadableQuestion
                      ? AtButton(label: 'Show raw', look: ButtonLook.ghost, onPressed: trouble ? null : _crossfade)
                      : null,
                ),
              ),
            ),
          ],
        ),
      );
    }

    // Decision U: the bar and stop only where the host has an adapter for the harness.
    final working = !trouble &&
        agent?.status == AgentStatus.working &&
        hasTurns(widget.state, pane.id);
    final name = _agentName(pane);
    final camera = agent != null && widget.onSendMedia != null;
    final mic = agent != null && widget.voice != null;
    final tray = camera || mic;
    final idle = _dictation.idle;
    // Enter's look; while words are on their way it is grey and takes nothing.
    final waiting = _dictation.waiting;
    final empty = !_typed && attached.isEmpty;
    final enter = EnterSlot(
      stop: working && empty && !waiting,
      name: name,
      onStop: widget.onStop,
      onSend: trouble || waiting || empty ? null : _sendComposer,
    );
    final row = ComposerRow(
      controller: _composer,
      focus: _composerFocus,
      enter: enter,
      dictation: _dictation,
      tray: tray ? attachCurve : null,
      trayOpen: attachOpen,
      attach: camera,
      mic: mic,
      onAttach: !camera || trouble ? null : openAttach,
      onInsert: !camera || trouble ? null : insertContent,
      onMic: !mic || trouble ? null : startVoice,
      wrapper: switcherPullable,
    );
    final note = _dictation.note;
    final receiver = agent == null ? null : _receiverLine(pane, told: leadToTell(widget.state, pane.id));
    // Nothing on screen hints at the swipes; screen readers get them as actions.
    // The strip sits in a Column that is always there, so the box keeps its focus.
    final composer = _withUnsentNote(!tray && receiver == null
        ? row
        : Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (attached.isNotEmpty)
                AttachedStrip(
                  media: attached,
                  onRemove: unattach,
                  onAdd: trouble ? null : openAttach,
                ),
              if (fileNote case final note?)
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: BlurIn(key: ValueKey(note), child: FileNote(text: note)),
                ),
              if (note != null)
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: VoiceNoteLine(note: note, onSettings: widget.onVoiceSettings),
                ),
              ?receiver,
              Semantics(
                customSemanticsActions: trouble || !idle || !tray
                    ? null
                    : {
                        if (camera) const CustomSemanticsAction(label: 'Attach media or files'): openAttach,
                        if (mic) const CustomSemanticsAction(label: 'Dictate a message'): startVoice,
                      },
                child: Focus(
                  focusNode: _dictation.focusNode,
                  child: Listener(
                    onPointerDown: (event) => swipeFrom = event.position,
                    onPointerUp: swipeEnd,
                    onPointerCancel: (_) => swipeFrom = null,
                    child: row,
                  ),
                ),
              ),
            ],
          ));
    final subagents = trouble ? null : widget.state.subagents[pane.id];
    final processes = trouble ? null : widget.state.processes[pane.id];
    final background = subagents != null || processes != null;
    return _footWith(
      lead: _connectionLine() ?? (working || background
          ? Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (background)
                  _BackgroundStrip(
                    subagents: subagents,
                    processes: processes,
                    open: _subsOpen,
                    onToggle: () => setState(() => _subsOpen = !_subsOpen),
                  ),
                if (working)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(AtSpace.edgeInput, 10, AtSpace.edgeInput, 0),
                    child: _WorkingLine(name: name, working: widget.state.working[pane.id]),
                  ),
              ],
            )
          : null),
      input: composer,
    );
  }

  /// Picking from the list keeps the keyboard up; a real send closes it as before.
  void _keepFocusForSlash(FocusNode focus) {
    if (_slashRows == null) focus.unfocus();
  }

  /// The foot: the working line (zen, while the agent works), the slash list when open, then the input. One keyed
  /// Column, so the input keeps its state and focus while the row, the line
  /// and the list come and go.
  Widget _footWith({required Widget input, Widget? lead}) {
    final rows = widget.state.connection == Connection.live ? _slashRows : null;
    return Container(
      decoration: BoxDecoration(
        border: Border(top: BorderSide(color: AtColors.line)),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          ?lead,
          // With the keyboard up the list gives way, never the box under it.
          if (rows != null)
            Flexible(
              key: const ValueKey('slash'),
              child: Padding(
                padding: EdgeInsets.only(top: lead == null ? 0 : 8),
                child: SlashList(
                  rows: rows,
                  query: slashQuery(_input.text) ?? '',
                  selected: _slashSel.clamp(0, rows.length - 1),
                  onPick: _pickSlash,
                  ruleAbove: lead != null,
                ),
              ),
            ),
          Padding(
            key: const ValueKey('input'),
            padding: EdgeInsets.fromLTRB(AtSpace.edgeInput, lead != null && rows == null ? 6 : 10, AtSpace.edgeInput, bottomGap(context)),
            child: input,
          ),
        ],
      ),
    );
  }

  /// Decision AN: while devbox is away (and a moment after), one line above
  /// the input says so; the input itself never changes.
  Widget? _connectionLine() => connectionLineFor(widget.state, _beat, widget.onRetry);

  /// The composer keeps a prompt that never left the phone; this says why.
  Widget _withUnsentNote(Widget composer) {
    if (!_unsent) return composer;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const Padding(
          padding: EdgeInsets.only(bottom: 8),
          child: unsentNote,
        ),
        composer,
      ],
    );
  }

  Widget _rawFoot(Pane pane, bool trouble) {
    const keys = [
      ('Esc', RawKey.escape),
      ('Tab', RawKey.tab),
      ('Ctrl', null),
      ('↑', RawKey.up),
      ('↓', RawKey.down),
      ('←', RawKey.left),
      ('→', RawKey.right),
      ('↵', RawKey.enter),
    ];
    final secret = _secret;
    return _footWith(
      lead: _connectionLine(),
      input: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (secret != null)
            Padding(
              padding: const EdgeInsets.only(bottom: 6, left: 2),
              child: Lbl('// ${secret.need} · hidden', color: AtColors.ink),
            ),
          if (!_hinted)
            Padding(
              padding: const EdgeInsets.only(bottom: 6, left: 2, right: 2),
              child: Align(
                alignment: Alignment.centerRight,
                child: Lbl(
                  _tray ? 'swipe down to hide keys' : 'swipe up for keys',
                  color: AtColors.ink,
                ),
              ),
            ),
          if (!_keys.isDismissed)
            ExcludeFocus(excluding: !_tray, child: ExcludeSemantics(
              excluding: !_tray,
              child: IgnorePointer(
                ignoring: !_tray,
                child: SizeTransition(
                  sizeFactor: _keysCurve,
                  alignment: Alignment.bottomCenter,
                  child: FadeTransition(
                    opacity: _keysCurve,
                    child: Padding(
                      padding: const EdgeInsets.only(bottom: 8),
                      child: LayoutBuilder(builder: (context, box) => Wrap(
                        spacing: 4,
                        runSpacing: 4,
                        children: [
                          for (final (label, key) in keys)
                            SizedBox(
                              // Four to a row, never wider than the design's.
                              width: math.min((412 - 24 - 12) / 4, (box.maxWidth - 12) / 4),
                              height: AtSizes.keyH,
                              child: Pressable(
                                onTap: trouble
                                    ? null
                                    : () {
                                        if (key == null) {
                                          setState(() => _ctrl = !_ctrl);
                                        } else {
                                          _pressRaw(key);
                                        }
                                      },
                                child: Container(
                                  alignment: Alignment.center,
                                  decoration: BoxDecoration(
                                    color: (key == null && _ctrl)
                                        ? AtColors.ink
                                        : AtColors.paper,
                                    border: Border.all(color: AtColors.line),
                                  ),
                                  child: Text(
                                    label,
                                    style: AtText.mono.copyWith(
                                      fontSize: 12,
                                      color: (key == null && _ctrl)
                                          ? AtColors.paper
                                          : AtColors.ink,
                                    ),
                                  ),
                                ),
                              ),
                            ),
                        ],
                      )),
                    ),
                  ),
                ),
              ),
            )),
          if (pane.agent != null && secret == null) _receiverLine(pane),
          Row(
            children: [
              Expanded(
                child: GestureDetector(
                  // Measured from the finger's landing, the drag only starting past
                  // the slop, then summed from movement, so a second finger that
                  // takes the drag over adds no distance of its own.
                  onVerticalDragDown: (details) => _trayFrom = details.globalPosition.dy,
                  onVerticalDragStart: (details) => _trayDragStart(details.globalPosition.dy - _trayFrom),
                  onVerticalDragUpdate: (details) => _trayDragBy(details.delta.dy),
                  onVerticalDragEnd: _trayDragEnd,
                  child: Container(
                    constraints: const BoxConstraints(minHeight: 44),
                    decoration: BoxDecoration(
                      color: AtColors.tile,
                      border: Border.all(color: AtColors.line),
                    ),
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    alignment: Alignment.centerLeft,
                    child: KeyboardFocusGuard(
                      focus: _rawFocus,
                      child: TextField(
                        controller: _rawInput,
                        focusNode: _rawFocus,
                        obscureText: secret != null,
                        enableIMEPersonalizedLearning: secret == null,
                        textInputAction: TextInputAction.send,
                        onEditingComplete: () {
                          if (!trouble) _keepFocusForSlash(_rawFocus);
                        },
                        onSubmitted: (_) {
                          if (!trouble) _sendRaw();
                        },
                        style: AtText.mono.copyWith(fontSize: 16),
                        cursorColor: AtColors.ink,
                        cursorWidth: 1.5,
                        cursorRadius: Radius.zero,
                        autocorrect: false,
                        enableSuggestions: false,
                        decoration: InputDecoration.collapsed(
                          hintText: '',
                          hintStyle: AtText.mono.copyWith(
                            fontSize: 16,
                            color: AtColors.mu,
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: AtSpace.space2),
              AtButton(
                label: '↵',
                small: true,
                expand: false,
                onPressed: trouble ? null : _sendRaw,
              ),
            ],
          ),
        ],
      ),
    );
  }
}

/// The goal the agent works on, as `#23 ›` in the head (decision CH).
class _GoalChip extends StatelessWidget {
  const _GoalChip({required this.goal, required this.onTap});

  final String goal;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Semantics(
    container: true,
    button: true,
    label: 'Open goal $goal',
    onTap: onTap,
    excludeSemantics: true,
    child: FocusRing(
      onActivate: onTap,
      child: Pressable(
        onTap: onTap,
        child: Container(
          constraints: const BoxConstraints(minHeight: AtSizes.hit, minWidth: AtSizes.hit),
          padding: const EdgeInsets.symmetric(horizontal: AtSpace.space3),
          decoration: BoxDecoration(border: Border.all(color: AtColors.line)),
          child: Center(widthFactor: 1, heightFactor: 1, child: Text('#$goal ›', style: AtText.mono)),
        ),
      ),
    ),
  );
}

/// Decisions X, BA: the agent's subagents and the shell commands it left
/// running, at the top of the zen foot. Folded it says only how many of each
/// run (one activity could not say whose it is); open, one row per subagent
/// with its task, then one per process with its command, each with its clock
/// and what it is doing.
class _BackgroundStrip extends StatelessWidget {
  const _BackgroundStrip({required this.subagents, required this.processes, required this.open, required this.onToggle});

  final Subagents? subagents;
  final Processes? processes;
  final bool open;
  final VoidCallback onToggle;

  @override
  Widget build(BuildContext context) {
    final subagents = this.subagents;
    final processes = this.processes;
    final counts = [
      if (subagents != null) subagentCount(subagents.live),
      if (processes != null) processCount(processes.live),
    ];
    final rows = <Widget>[
      // Keyed by what it runs, so a row keeps its own clock's room.
      ...?subagents?.shown.map((s) => _SubagentRow(s, key: ValueKey('subagent ${s.goal}'))),
      ...?processes?.shown.map((p) => _ProcessRow(p, key: ValueKey('process ${p.command}'))),
    ];
    return DecoratedBox(
      decoration: BoxDecoration(
        color: AtColors.paper,
        border: Border(bottom: BorderSide(color: AtColors.line)),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Semantics(
            button: true,
            expanded: open,
            label: '${counts.join(' and ')} running',
            onTap: rows.isEmpty ? null : onToggle,
            excludeSemantics: true,
            child: Pressable(
              onTap: rows.isEmpty ? null : onToggle,
              child: Container(
                constraints: const BoxConstraints(minHeight: 40),
                padding: const EdgeInsets.symmetric(horizontal: 14),
                child: Row(
                  children: [
                    StatusDot(color: AtColors.stWorking),
                    const SizedBox(width: 8),
                    Expanded(child: Lbl(counts.join(' · '), color: AtColors.ink)),
                    if (rows.isNotEmpty)
                      AnimatedRotation(
                        turns: open ? 0.5 : 0,
                        duration: MediaQuery.disableAnimationsOf(context) ? Duration.zero : AtMotion.tFade,
                        curve: AtMotion.easeOut,
                        child: Glyph(GlyphShape.chevronDown, size: 14, color: AtColors.mu),
                      ),
                  ],
                ),
              ),
            ),
          ),
          if (open && rows.isNotEmpty)
            ConstrainedBox(
              constraints: BoxConstraints(
                maxHeight: math.max(0, (MediaQuery.sizeOf(context).height - MediaQuery.viewInsetsOf(context).bottom) * 0.34),
              ),
              child: ListView.separated(
                shrinkWrap: true,
                padding: const EdgeInsets.fromLTRB(14, 0, 14, 10),
                itemCount: rows.length,
                separatorBuilder: (_, _) => ColoredBox(color: AtColors.line, child: SizedBox(height: 1)),
                itemBuilder: (_, i) => rows[i],
              ),
            ),
        ],
      ),
    );
  }
}

class _SubagentRow extends StatelessWidget {
  const _SubagentRow(this.subagent, {super.key});

  final Subagent subagent;

  @override
  Widget build(BuildContext context) => _StripRow(
        title: Text(
          subagent.goal,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: AtText.body.copyWith(fontSize: 14, height: 1.35),
        ),
        elapsed: subagent.elapsed,
        activity: subagent.activity,
      );
}

/// A process's command is code, so it reads in mono like a code tile.
class _ProcessRow extends StatelessWidget {
  const _ProcessRow(this.process, {super.key});

  final BackgroundProcess process;

  @override
  Widget build(BuildContext context) => _StripRow(
        title: Text(
          process.command,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: AtText.mono.copyWith(color: AtColors.ink),
        ),
        elapsed: process.elapsed,
        activity: process.activity,
      );
}

class _StripRow extends StatelessWidget {
  const _StripRow({required this.title, required this.elapsed, required this.activity});

  final Widget title;
  final int? elapsed;
  final String? activity;

  @override
  Widget build(BuildContext context) {
    final elapsed = this.elapsed;
    final activity = this.activity;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: EdgeInsets.only(top: 6),
            child: StatusDot(color: AtColors.stWorking),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(child: title),
                    if (elapsed != null) ...[
                      const SizedBox(width: 10),
                      _RowClock(workingClock(elapsed)),
                    ],
                  ],
                ),
                if (activity != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: Lbl('↳ $activity'),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// A strip row's clock. It keeps the widest room it has taken: `1m 10s` back
/// to `2m 0s` would otherwise rewrap the words beside it once a minute.
class _RowClock extends StatefulWidget {
  const _RowClock(this.words);

  final String words;

  @override
  State<_RowClock> createState() => _RowClockState();
}

class _RowClockState extends State<_RowClock> {
  var _widest = 0.0;

  @override
  Widget build(BuildContext context) {
    _widest = math.max(_widest, lineWidth(context, widget.words, AtText.label).ceilToDouble());
    return ConstrainedBox(
      constraints: BoxConstraints(minWidth: _widest),
      child: Lbl(widget.words, align: TextAlign.right),
    );
  }
}

/// The harness's status bar, calmed: its word, the turn's clock counting each
/// second on the phone, and its extras. No spinner; only the seconds change.
class _WorkingLine extends StatefulWidget {
  const _WorkingLine({required this.name, required this.working});

  final String name;

  /// Null until the host's first read of the bar: the line still says working.
  final Working? working;

  @override
  State<_WorkingLine> createState() => _WorkingLineState();
}

class _WorkingLineState extends State<_WorkingLine> {
  Timer? _tick;

  @override
  void initState() {
    super.initState();
    _tick = Timer.periodic(const Duration(seconds: 1), (_) {
      if (widget.working?.busy.elapsed != null) setState(() {});
    });
  }

  @override
  void dispose() {
    _tick?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final working = widget.working;
    final elapsed = working?.elapsedAt(DateTime.now());
    final extras = working?.busy.extras ?? const <String>[];
    return Semantics(
      label: '${widget.name} is working',
      excludeSemantics: true,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 2),
        child: LayoutBuilder(
          builder: (context, box) {
            final clock = elapsed == null ? null : workingClock(elapsed);
            // The dot, the two gaps beside the clock and the one before the extras.
            final held = clock == null
                ? 28.0
                : 44 + lineWidth(context, '·', AtText.label) + lineWidth(context, clock, AtText.label);
            return Row(
              children: [
                StatusDot(color: AtColors.stWorking),
                const SizedBox(width: 8),
                // The harness's own word has no limit: it gets half the line at
                // most, so the clock beside it is never pushed off.
                ConstrainedBox(
                  constraints: BoxConstraints(maxWidth: math.max(0, math.min(box.maxWidth / 2, box.maxWidth - held))),
                  child: Lbl(working?.busy.verb ?? 'working', color: AtColors.ink),
                ),
                if (clock != null) ...[
                  const SizedBox(width: 8),
                  const Lbl('·'),
                  const SizedBox(width: 8),
                  Lbl(clock),
                ],
                const SizedBox(width: 12),
                Expanded(child: Lbl(extras.join(' · '), align: TextAlign.right)),
              ],
            );
          },
        ),
      ),
    );
  }
}

/// Hermes's own clock shape: `14s`, `10m 3s`, `1h 2m`.
String workingClock(int seconds) {
  if (seconds < 60) return '${seconds}s';
  if (seconds < 3600) return '${seconds ~/ 60}m ${seconds % 60}s';
  return '${seconds ~/ 3600}h ${seconds ~/ 60 % 60}m';
}

/// The old view while the views crossfade: a still image, drawn where the
/// fingers left it and as faded.
typedef _Ghost = ({ui.Image image, double dx, double opacity});

/// The one line above the box when the mic couldn't be used.
class _NoteLine extends StatelessWidget {
  const _NoteLine({required this.turn});

  final NoteTurn turn;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(top: 14),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _Verb('note', AtText.mono.copyWith(fontSize: 12, color: AtColors.mu)),
        const SizedBox(width: 8),
        Expanded(
          child: Text(
            turn.text,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: AtText.mono.copyWith(fontSize: 12, color: AtColors.mu),
          ),
        ),
      ],
    ),
  );
}

class _CompactedMark extends StatelessWidget {
  const _CompactedMark({required this.turn});

  final CompactedTurn turn;

  @override
  Widget build(BuildContext context) {
    final at = turn.at;
    final time = at == null
        ? ''
        : ' · ${TimeOfDay.fromDateTime(DateTime.fromMillisecondsSinceEpoch(at * 1000)).format(context)}';
    return Padding(
      padding: const EdgeInsets.only(top: 24, bottom: 4),
      child: RuledLabel('// context compacted$time'),
    );
  }
}

/// The tool line's verb column: the design's `6ch` track at the phone's text
/// size. A verb up to eight columns runs into the gap as drawn; a longer one,
/// such as a tool no adapter names, takes its own room rather than break.
class _Verb extends StatelessWidget {
  const _Verb(this.verb, this.style);

  static const _columns = 52.0;
  static const _intoGap = 8;

  final String verb;
  final TextStyle style;

  @override
  Widget build(BuildContext context) {
    final track = MediaQuery.textScalerOf(context).scale(12) / 12 * _columns;
    final text = Text(
      verb,
      maxLines: 1,
      softWrap: false,
      overflow: verb.length <= _intoGap ? TextOverflow.visible : TextOverflow.ellipsis,
      style: style,
    );
    if (verb.length <= _intoGap) return SizedBox(width: track, child: text);
    return ConstrainedBox(
      constraints: BoxConstraints(minWidth: track, maxWidth: track * 2),
      child: text,
    );
  }
}

class _ToolLine extends StatelessWidget {
  const _ToolLine({required this.turn});

  final ToolTurn turn;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(top: 14),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _Verb(turn.verb, AtText.mono.copyWith(fontSize: 12, color: AtColors.mu)),
        const SizedBox(width: 8),
        Expanded(
          child: Text(
            turn.title,
            style: AtText.mono.copyWith(fontSize: 12, color: AtColors.inkSoft),
          ),
        ),
      ],
    ),
  );
}

/// A run of two or more tool lines folded to one count line in the tool line's
/// own grid (decision AH). A tap opens the lines under it in place and a second
/// folds them again (decision AI): 260 ms out with the lines 30 ms apart, 220 ms
/// back with the lines leaving at once, so the count line answers the tap.
class _FoldedRun extends StatefulWidget {
  const _FoldedRun({required this.turns, required this.digest});

  final List<ToolTurn> turns;
  final String digest;

  @override
  State<_FoldedRun> createState() => _FoldedRunState();
}

class _FoldedRunState extends State<_FoldedRun> with SingleTickerProviderStateMixin {
  /// Opening, each line starts 30 ms after the one above (the first five) and
  /// all land with the run; folding, they leave at once in the first 120 ms.
  static const _fold = AtMotion.tClose;

  bool _open = false;
  late final _run = AnimationController(
    vsync: this,
    duration: AtMotion.tEnter,
    reverseDuration: _fold,
  )..addStatusListener((status) {
      // Folded, the lines leave the tree.
      if (status.isDismissed && mounted) setState(() {});
    });

  /// Where the run and each of its lines stood at the last tap, so a run caught
  /// moving goes on from there.
  double _from = 0;
  List<double> _held = const [];
  late final _size = CurvedAnimation(
    parent: _run,
    curve: AtMotion.easeOut,
    // 1 → 0: closing is a morph on screen, so it runs the ease-in-out mirrored.
    reverseCurve: const FlippedCurve(AtMotion.easeInOut),
  );

  @override
  void dispose() {
    _size.dispose();
    _run.dispose();
    super.dispose();
  }

  void _toggle() {
    _held = [for (var i = 0; i < widget.turns.length; i++) _settled(i)];
    _from = _run.value;
    setState(() => _open = !_open);
    if (MediaQuery.disableAnimationsOf(context)) {
      _run.value = _open ? 1 : 0;
    } else if (_open) {
      _run.forward();
    } else {
      _run.reverse();
    }
  }

  /// How far line [i] has settled in: 0 at its start, 1 once it is home.
  double _settled(int i) {
    final target = _open ? 1.0 : 0.0;
    final span = (target - _from).abs();
    final done = span == 0 ? 1.0 : ((_run.value - _from).abs() / span).clamp(0.0, 1.0);
    final curve = _open
        ? Interval(math.min(i, 5) * AtMotion.tStagger.inMilliseconds / AtMotion.tEnter.inMilliseconds, 1, curve: AtMotion.easeOut)
        : const Interval(0, 0.55);
    final held = i < _held.length ? _held[i] : 1 - target;
    return held + (target - held) * curve.transform(done);
  }

  @override
  Widget build(BuildContext context) {
    final style = AtText.mono.copyWith(fontSize: 12);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SelectionContainer.disabled(
          child: Semantics(
            button: true,
            expanded: _open,
            child: Pressable(
              onTap: _toggle,
              child: Padding(
                padding: const EdgeInsets.only(top: 14),
                child: Row(
                  children: [
                    _Verb('did', style.copyWith(color: AtColors.mu)),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        widget.digest,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: style.copyWith(color: AtColors.inkSoft),
                      ),
                    ),
                    const SizedBox(width: 8),
                    ExcludeSemantics(child: _showHide(style)),
                  ],
                ),
              ),
            ),
          ),
        ),
        SizeTransition(
          alignment: Alignment.topCenter,
          sizeFactor: _size,
          child: ExcludeSemantics(
            excluding: !_open,
            child: Column(
              children: [
                if (_open || !_run.isDismissed)
                  for (var i = 0; i < widget.turns.length; i++) _lineOf(i),
              ],
            ),
          ),
        ),
      ],
    );
  }

  Widget _lineOf(int i) => AnimatedBuilder(
    animation: _run,
    builder: (context, child) {
      final settled = _settled(i);
      return Opacity(
        opacity: settled,
        child: Transform.translate(offset: Offset(0, -4 * (1 - settled)), child: child),
      );
    },
    child: _ToolLine(turn: widget.turns[i]),
  );

  /// `show` ⇄ `hide` through a 2 px blur, 200 ms `ease`.
  Widget _showHide(TextStyle style) => TweenAnimationBuilder<double>(
    tween: Tween(end: _open ? 1.0 : 0.0),
    duration: MediaQuery.disableAnimationsOf(context)
        ? Duration.zero
        : AtMotion.tFade,
    curve: Curves.ease,
    builder: (context, hide, _) => Stack(
      children: [
        _blurred('show', 1 - hide, style),
        _blurred('hide', hide, style),
      ],
    ),
  );

  Widget _blurred(String word, double on, TextStyle style) => Opacity(
    opacity: on,
    child: ImageFiltered(
      enabled: on > 0 && on < 1,
      imageFilter: ui.ImageFilter.blur(sigmaX: 2 * (1 - on), sigmaY: 2 * (1 - on)),
      child: Text(word, style: style.copyWith(color: AtColors.mu)),
    ),
  );
}

class _ReplyBlock extends StatelessWidget {
  const _ReplyBlock({required this.turn, required this.foldable});

  final AgentTurn turn;

  /// Only a finished reply that a newer reply follows is folded (decision O).
  final bool foldable;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(top: 20),
    child: ReplyText(text: turn.text, foldable: foldable, media: turn.media),
  );
}
