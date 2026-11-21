/// Terminal: the breadcrumb, the zen view of the conversation, the composer and
/// the raw view (libghostty-vt's grid via at_native).
library;

import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:at_native/at_native.dart';
import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/physics.dart' show SpringDescription, SpringSimulation;
import 'package:flutter/rendering.dart'
    show
        ClipRectLayer,
        CustomSemanticsAction,
        RenderAbstractViewport,
        RenderBox,
        RenderProxyBox,
        RenderRepaintBoundary,
        ScrollDirection;
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../design/style.dart';
import '../design/layout.dart';
import '../design/pane.dart';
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
import '../voice/voice_model.dart';
import 'attach_menu.dart';
import 'home.dart' show AgentTile;
import 'insets.dart';
import 'markdown_view.dart';
import 'media_sheet.dart';
import 'media_tiles.dart';
import 'menu_parts.dart' show BlurIn;
import 'pane_switcher.dart';
import 'question_controls.dart';
import 'slash_list.dart';
import 'two_fingers.dart';

class TerminalScreen extends StatefulWidget {
  const TerminalScreen({
    required this.state,
    required this.paneId,
    required this.native,
    required this.initialView,
    required this.openRaw,
    required this.onSend,
    required this.onResend,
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
    this.pickMedia = _mediaSheet,
    this.pickFiles = pickPhoneFiles,
    this.onWorkspaceMenu,
    this.onAgentMenu,
    this.onNext,
    this.skipped = const {},
    this.priority = const {},
    this.switcherActive = false,
    this.onSwitcherActive,
    this.turned = false,
    this.voice,
    this.onVoiceSettings,
    this.zoomFor,
    super.key,
  });

  /// Decision BB: a view carried sideways fades with the share of its width
  /// it moved, gone at the full width.
  static double slideFade(double share) => (1 - share.abs()).clamp(0.0, 1.0);

  static const viewFadeKey = ValueKey('view fade');
  static const ghostFadeKey = ValueKey('old view fade');
  static const viewSwitchKey = ValueKey('switch view');
  static const paneGlyphKey = ValueKey('pane switcher glyph');

  final AppState state;
  final String paneId;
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
  final void Function(Answer) onAnswer;

  /// Interrupts the agent's running turn.
  final VoidCallback onStop;
  final VoidCallback onBack;
  final VoidCallback onRetry;

  /// Opens another pane in place of this one.
  final void Function(Pane) onSwitch;

  /// Held in the pane switcher: a workspace heading opens its menu, an agent
  /// row opens that agent's menu, as on Home. Without them nothing holds.
  final ValueChanged<Workspace>? onWorkspaceMenu;
  final ValueChanged<Pane>? onAgentMenu;

  /// The ready agent after this one, tapped in the foot's next row: opens it
  /// here (decision AG). Without it the row is not drawn.
  final void Function(Pane)? onNext;

  /// Agents left through that row with their question open, from the controller.
  final Map<String, int> skipped;

  /// Folders marked priority (decision AP): their agents lead the next row,
  /// and the next row and the switcher carry their mark.
  final Set<String> priority;

  /// The switcher hides resting agents and shells (decision AZ); the phone keeps the pick.
  final bool switcherActive;
  final ValueChanged<bool>? onSwitcherActive;

  /// This terminal replaced one through Next, so its title and chat come in
  /// like a page turning (decision AI).
  final bool turned;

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

Future<List<Attachment>?> _mediaSheet(BuildContext context, List<Attachment> attached) =>
    openMediaSheet(context, attached: attached);

/// Where each pane's conversation was left, for this run of the app: null is
/// "at the latest turn", a number is the scroll offset from the top.
final Map<String, double?> _scrollMemory = {};

class _TerminalScreenState extends State<TerminalScreen> with TickerProviderStateMixin {
  final _log = ScrollController();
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
  bool _newBelow = false;

  /// Catching up on this agent (decision AH): the divider and the folded runs
  /// until you send or answer, then never again on this screen.
  late bool _since;
  final _sinceKey = GlobalKey();

  /// The view sticks to the latest turn until the user scrolls away from it,
  /// and again once they scroll back. Decided by what the user did, not by
  /// geometry: the keyboard or a lazy-list estimate moves the end on its own.
  bool _follow = true;
  bool _unsent = false;

  /// Decision AN: `connected` stays on the connection line for a moment after a drop.
  bool _back = false;
  Timer? _backTimer;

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
      if (status.isDismissed && mounted) setState(() {});
    });
  late final _keysCurve = CurvedAnimation(
    parent: _keys,
    curve: AtMotion.easeOut,
    reverseCurve: AtMotion.reverseEaseOut,
  );
  double _trayFrom = 0;
  double _trayDrag = 0;
  bool _hinted = false;

  /// Decisions X, BA: the background strip starts folded to its counts.
  bool _subsOpen = false;

  /// The camera beside Enter, slid out by a right-to-left swipe on the message box.
  late final _attach = AnimationController(
    vsync: this,
    duration: AtMotion.tEnter,
    reverseDuration: AtMotion.tExit,
  );
  late final _attachCurve = CurvedAnimation(
    parent: _attach,
    curve: AtMotion.easeOut,
    reverseCurve: AtMotion.reverseEaseOut,
  );
  bool _attachOpen = false;
  Offset? _swipeFrom;

  /// Where a finger landed on the zen message box (decision AR).
  Offset _composerFrom = Offset.zero;

  /// Photos, videos and files riding in the message box until the next Enter
  /// (decisions AB, AY). Files come after the media.
  List<Attachment> _attached = const [];

  /// The first file a pick left out for being over [fileMax]; the ink note
  /// above the box says so until the strip changes or the message is sent.
  String? _fileNote;

  /// Decision AF: the composer row turning into the listening row, 0 to 1.
  /// It enters over 260 ms and leaves as the entrance played backwards in
  /// 180 ms, starting fast like every exit in the app.
  late final _listen = AnimationController(
    vsync: this,
    duration: AtMotion.tEnter,
    reverseDuration: AtMotion.tExit,
  );
  late final _listenCurve = CurvedAnimation(
    parent: _listen,
    curve: AtMotion.easeOut,
    reverseCurve: AtMotion.reverseEaseOut,
  );
  _Voice _voice = _Voice.idle;
  _VoiceNote? _voiceNote;

  /// What the box held when listening started; the words join it.
  String _voiceDraft = '';

  /// Waiting on the mic (its permission prompt can take a while): taps on it do nothing.
  bool _voiceStarting = false;

  /// The listening row's clock; only the time redraws each second.
  final _voiceSeconds = ValueNotifier<int>(0);
  Timer? _voiceClock;
  Timer? _voiceTick;
  final _voiceLevels = ValueNotifier<List<double>>(_quietWave);
  final _voiceFocus = FocusNode();

  /// Transcribed words land muted and settle to ink, so they read as new.
  late final _landed = AnimationController(
    vsync: this,
    duration: AtMotion.tFade,
    value: 1,
  );
  late final _landedCurve = CurvedAnimation(parent: _landed, curve: Curves.ease);

  /// Your messages the agent just took, by [youKey], with the label their
  /// outline had: each sweeps to ink once. One whose row was off screen goes
  /// stale rather than sweeping when it is scrolled back to.
  final _inking = <String, ({String from, DateTime at})>{};

  /// Prompts just sent from here, by when they left: each fades in once while
  /// the conversation glides up to make room.
  final _arriving = <int, DateTime>{};

  /// Set before layout, so the longer list does not snap to its end mid-glide.
  bool _gliding = false;

  /// Only the latest glide's end may settle the list: a second send replaces
  /// the first glide, whose future still completes.
  int _glides = 0;

  static bool _fresh(DateTime at) => DateTime.now().difference(at) < AtMotion.tEnter * 2;

  /// Decision Z: how much of the pane switcher shows, 0 hidden to 1 open;
  /// past 1 while two fingers pull beyond the top.
  late final _switcher = AnimationController.unbounded(vsync: this);
  final _switcherKey = GlobalKey();

  /// Settled or settling open: Back and the scrim close it.
  bool _switcherOpen = false;
  bool _pulling = false;
  double _pullFrom = 0;
  double _pulled = 0;
  double _dragFrom = 0;

  /// Decision BD: at an expanded window the switcher is a supporting pane on
  /// the right, so it slides in from the window's edge instead of up from the
  /// foot, and it does not bounce ([_moveDock]).
  late final _dock = AnimationController(
    vsync: this,
    duration: AtMotion.tEnter,
    reverseDuration: AtMotion.tExit,
  );
  bool _draggingDock = false;
  double _dockDragFrom = 0;
  double _dockDragDx = 0;

  static const _dockSwipeDistance = 140.0;
  static const _dockSwipeTarget = 44.0;

  /// Whether the window the last build saw has room for a pane: it needs width
  /// *and* height (decision BD), so a phone in landscape keeps its sheet.
  /// Crossing that line opens or shuts the switcher, settled, because a
  /// rotation changes what is already open and never what a gesture means.
  bool? _docks;

  /// The switcher is a supporting pane, not a sheet (decision BD).
  bool get _docked => _docks ?? false;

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

  /// A pull past this share of the sheet, or a flick, opens it.
  static const _openAt = 0.4;
  static const _flick = 500.0;
  static const _elastic = 0.2;

  /// Two fingers let go past this share of the width, or flicked this fast
  /// (px/s) the way they moved, switch the view.
  static const _slideAt = 0.4;
  static const _slideFlick = 500.0;


  /// Shortest swipe that moves the tray, as in the design.
  static const _swipe = 24.0;

  /// How far up a slow swipe goes to open the key tray (decision M's firm swipe);
  /// a flick opens it from any distance.
  static const _firm = 72.0;
  static const _flickKeys = 300.0;

  bool get _atBottom {
    if (!_log.hasClients) return true;
    final position = _log.position;
    return position.maxScrollExtent - position.pixels <= 8;
  }

  Pane? get _pane => widget.state.paneById(widget.paneId);

  @override
  void initState() {
    super.initState();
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
    _log.addListener(_onScroll);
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
  void didChangeDependencies() {
    super.didChangeDependencies();
    final size = MediaQuery.sizeOf(context);
    final docks = atDocksBeside(size.width, size.height);
    if (docks == _docks) return;
    final firstLayout = _docks == null;
    _docks = docks;
    if (firstLayout) {
      _switcherOpen = docks;
      _dock.value = docks ? 1 : 0;
      return;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _settleWindow();
    });
  }

  /// Decision BD: the switcher is a supporting pane at an expanded window and
  /// a shut sheet below it. A rotation opens or shuts it at once, since it
  /// changes what is already open and never what a gesture means.
  void _settleWindow() {
    final docked = _docked;
    final at = docked ? 1.0 : 0.0;
    _draggingDock = false;
    if (_switcherOpen == docked && _switcher.value == 0 && _dock.value == at) return;
    setState(() => _switcherOpen = docked);
    _switcher.value = 0;
    _dock.value = at;
  }

  @override
  void didUpdateWidget(TerminalScreen old) {
    super.didUpdateWidget(old);
    _noteBack(old.state.connection, widget.state.connection);
    if (_voice == _Voice.listening && (!_canListen || widget.voice == null)) _dropVoice(old.voice);
    // a half-typed secret must not show in clear once its prompt has gone
    if (_secretIn(old.state) != null && _secret == null) _rawInput.clear();
    final before = _turns(old.state);
    final now = _turns(widget.state);
    final pendingBefore = _pending(old.state);
    final pendingNow = _pending(widget.state);
    if (identical(before, now) && identical(pendingBefore, pendingNow)) return;
    if (before.isEmpty && pendingBefore.isEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _restore());
      return;
    }
    final delivered = justDelivered(old.state, widget.state, widget.paneId);
    if (delivered.isNotEmpty || _inking.isNotEmpty) {
      _inking.removeWhere((_, ink) => !_fresh(ink.at));
      final at = DateTime.now();
      for (final (:turn, :wasQueued) in delivered) {
        _inking[youKey(turn)] = (from: wasQueued ? 'you · queued' : 'you · sending …', at: at);
      }
    }
    // A reply growing in place changes the tail without adding a turn.
    final tailChanged = now.length != before.length ||
        pendingNow.length != pendingBefore.length ||
        (now.isNotEmpty &&
            before.isNotEmpty &&
            jsonEncode(now.last.toJson()) != jsonEncode(before.last.toJson()));
    // Measured before the new turns are laid out: afterwards the list is longer
    // and nobody looks at the bottom any more (decision J).
    final follow = _follow || _atBottom;
    // Your own message: the conversation rises to make room for it instead of jumping.
    final sent = follow && !MediaQuery.disableAnimationsOf(context)
        ? [
            for (final p in pendingNow)
              if (!pendingBefore.any(p.sameAs)) p.at,
          ]
        : const <int>[];
    final glide = sent.isNotEmpty;
    if (glide) {
      _gliding = true;
      _arriving.removeWhere((_, at) => !_fresh(at));
      final at = DateTime.now();
      for (final p in sent) {
        _arriving[p] = at;
      }
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (follow) {
        _toBottom(glide: glide);
      } else if (tailChanged && !_newBelow) {
        setState(() => _newBelow = true);
      }
    });
  }

  void _noteBack(Connection before, Connection now) {
    final dropped = before == Connection.reconnecting || before == Connection.offline;
    if (now == Connection.live && dropped) {
      _backTimer?.cancel();
      _back = true;
      _backTimer = Timer(_ConnectionLine.backFor, () {
        if (mounted) setState(() => _back = false);
      });
    } else if (now != Connection.live && _back) {
      _backTimer?.cancel();
      _back = false;
    }
  }

  void _onComposer() {
    final typed = _composer.text.trim().isNotEmpty;
    if (typed != _typed) setState(() => _typed = typed);
  }

  void _stop() {
    widget.onStop();
    _composerFocus.requestFocus();
  }

  // Saved on every move: by dispose the list has already let go of its position.
  void _onScroll() {
    _remember();
    if (_newBelow && _atBottom) setState(() => _newBelow = false);
  }

  void _remember() {
    if (_view != TerminalView.zen || !_log.hasClients) return;
    _scrollMemory[widget.paneId] = _follow ? null : _log.position.pixels;
  }

  /// Only user scrolls report a direction; [_settle]'s jumps stay idle.
  bool _onUserScroll(UserScrollNotification notification) {
    if (notification.depth != 0) return false;
    if (notification.direction == ScrollDirection.idle) {
      _follow = _atBottom;
      _remember();
    } else {
      _follow = false;
    }
    return false;
  }

  /// The keyboard or a re-estimated list moved the end: stay on it.
  bool _onMetrics(ScrollMetricsNotification notification) {
    if (notification.depth == 0 && _follow && !_gliding && !_atBottom) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _follow && !_gliding) _toBottom();
      });
    }
    return false;
  }

  /// Farther than this from the end, a send jumps there: a long glide over a
  /// lazy list would aim at an estimate.
  static const _glideReach = 480.0;

  void _restore() {
    if (_since) return _openAtDivider();
    final saved = _scrollMemory[widget.paneId];
    _follow = saved == null;
    if (saved == null) {
      _toBottom();
    } else {
      _settle((_) => saved);
    }
  }

  /// The list builds lazily, so its length is an estimate until the rows near
  /// the target are laid out; jump again each frame until the target holds.
  void _settle(
    double Function(ScrollPosition position) target, {
    int round = 0,
    VoidCallback? onSettled,
  }) {
    if (!mounted || !_log.hasClients) return;
    final position = _log.position;
    final want = math.min(target(position), position.maxScrollExtent);
    if ((position.pixels - want).abs() > 0.5) position.jumpTo(want);
    if (round >= 20) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_log.hasClients) return;
      final next = _log.position;
      final settled =
          (next.pixels - math.min(target(next), next.maxScrollExtent)).abs() <=
          0.5;
      if (settled) {
        onSettled?.call();
      } else {
        _settle(target, round: round + 1, onSettled: onSettled);
      }
    });
    WidgetsBinding.instance.scheduleFrame();
  }

  /// Decision AH: the view opens with the divider at the top. Until its row is
  /// laid out the divider has no offset, so the jump goes to the end first (the
  /// list is an estimate until then) and [_settle] takes it from there.
  void _openAtDivider() {
    _follow = false;
    _settle(_dividerOffset, onSettled: () {
      if (!mounted) return;
      final more = !_atBottom;
      if (more != _newBelow) setState(() => _newBelow = more);
      _follow = !more;
    });
  }

  double _dividerOffset(ScrollPosition position) {
    final box = _sinceKey.currentContext?.findRenderObject();
    if (box is! RenderBox) return position.maxScrollExtent;
    return RenderAbstractViewport.of(box).getOffsetToReveal(box, 0).offset;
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
    _log.dispose();
    _composer.dispose();
    _composerFocus.dispose();
    _rawInput.dispose();
    _rawFocus.dispose();
    _attachCurve.dispose();
    _attach.dispose();
    _keysCurve.dispose();
    _keys.dispose();
    if (_voice == _Voice.listening) unawaited(widget.voice?.cancel());
    _voiceClock?.cancel();
    _voiceTick?.cancel();
    _backTimer?.cancel();
    _voiceLevels.dispose();
    _voiceSeconds.dispose();
    _voiceFocus.dispose();
    _listenCurve.dispose();
    _listen.dispose();
    _landedCurve.dispose();
    _landed.dispose();
    _switcher.dispose();
    _dock.dispose();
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

  /// With [glide], the end is near and you just sent: get there over
  /// [AtMotion.tEnter] rather than in one frame.
  void _toBottom({bool glide = false}) {
    _follow = true;
    if (_newBelow) setState(() => _newBelow = false);
    final position = _log.hasClients ? _log.position : null;
    if (glide && position != null && position.maxScrollExtent - position.pixels <= _glideReach) {
      final id = ++_glides;
      unawaited(
        position
            .animateTo(position.maxScrollExtent, duration: AtMotion.tEnter, curve: AtMotion.easeOut)
            .whenComplete(() {
              if (id != _glides) return;
              _gliding = false;
              // A finger on the list stops the glide and keeps its place.
              if (mounted && _follow) _toBottom();
            }),
      );
      return;
    }
    _gliding = false;
    _settle((position) => position.maxScrollExtent);
  }

  double get _sheetHeight =>
      _switcherKey.currentContext?.size?.height ?? MediaQuery.sizeOf(context).height * 0.6;

  /// Fingers on the switcher (one swiping up from the message box, two
  /// elsewhere, or one on its head): from
  /// here it follows them 1:1 and can be caught while it settles.
  void _pullStart() {
    _switcher.stop();
    _pullFrom = _switcher.value.clamp(0.0, 1.0);
    _pulled = _pullFrom;
    // The keyboard would cover the sheet.
    FocusManager.instance.primaryFocus?.unfocus();
    setState(() => _pulling = true);
  }

  void _pullTo(double up) {
    final p = _pullFrom + up / _sheetHeight;
    _pulled = p;
    _switcher.value = p <= 1 ? math.max(0, p) : 1 + (p - 1) * _elastic;
  }

  void _pullEnd(double velocityUp, {required bool opening}) {
    final open = opening
        ? _pulled >= _openAt || velocityUp >= _flick
        : 1 - _pulled < _openAt && velocityUp > -_flick;
    setState(() {
      _pulling = false;
      _switcherOpen = open;
    });
    _settleSwitcher(open ? 1 : 0, velocityUp / _sheetHeight);
  }

  /// Released by a gesture: a spring seeded with the fingers' speed, a little
  /// bounce when it opens, none when it drops back.
  void _settleSwitcher(double to, double velocity) => _springTo(
    _switcher,
    to,
    velocity,
    to == 1
        ? SpringDescription.withDampingRatio(mass: 1, stiffness: 420, ratio: 0.82)
        : SpringDescription.withDampingRatio(mass: 1, stiffness: 700, ratio: 1),
  );

  /// A gesture's release: [spring] from where the fingers left [controller],
  /// at their speed; at once under reduced motion.
  void _springTo(AnimationController controller, double to, double velocity, SpringDescription spring) {
    if (MediaQuery.disableAnimationsOf(context)) {
      controller.value = to;
      return;
    }
    unawaited(
      controller
          .animateWith(SpringSimulation(spring, controller.value, to, velocity))
          .then((_) => controller.value = to),
    );
  }

  void _slideStart() {
    _viewWidth = math.max(_viewKey.currentContext?.size?.width ?? 1, 1);
    _slide.stop();
    _slideFrom = _slide.value;
    _slideArmed = _slide.value.abs() >= _slideAt * _viewWidth;
  }

  void _slideTo(double dx) {
    _slide.value = _slideFrom + dx;
    // One tick where letting go starts to switch, so the fingers know before they lift.
    final armed = _slide.value.abs() >= _slideAt * _viewWidth;
    if (armed && !_slideArmed) HapticFeedback.selectionClick();
    _slideArmed = armed;
  }

  /// Released: past the switch point or on a flick the way they moved, the
  /// views crossfade; otherwise a critically damped spring seeded with the
  /// fingers' speed brings the view back.
  void _slideEnd(double velocity) {
    final x = _slide.value;
    final flicked = x != 0 && velocity.abs() >= _slideFlick && velocity.sign == x.sign;
    if (_slideArmed || flicked) {
      _crossfade();
      return;
    }
    _slideBack(velocity);
  }

  void _slideBack(double velocity) => _springTo(
    _slide,
    0,
    velocity,
    SpringDescription.withDampingRatio(mass: 1, stiffness: 500, ratio: 1),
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
    if (_voice == _Voice.listening) _dropVoice(widget.voice);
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

  /// Opened without a gesture (the breadcrumb's accessibility action, or the
  /// header glyph at an expanded window): no force was applied, so no bounce.
  void _openSwitcher() {
    FocusManager.instance.primaryFocus?.unfocus();
    setState(() => _switcherOpen = true);
    if (_docked) {
      _moveDock(to: 1);
      return;
    }
    _moveSwitcher(1, AtMotion.tEnter, AtMotion.easeDrawer);
  }

  void _closeSwitcher() {
    setState(() => _switcherOpen = false);
    if (_docked) {
      _moveDock(to: 0);
      return;
    }
    _moveSwitcher(0, AtMotion.tExit, AtMotion.easeOut);
  }

  void _toggleSwitcher() => _switcherOpen ? _closeSwitcher() : _openSwitcher();

  void _moveDock({required double to}) {
    _draggingDock = false;
    if (MediaQuery.disableAnimationsOf(context)) {
      _dock.value = to;
      return;
    }
    unawaited(to == 1
        ? _dock.animateTo(1, curve: AtMotion.easeOut)
        : _dock.animateBack(0, curve: AtMotion.easeOut));
  }

  void _startDockDrag() {
    _dock.stop();
    _draggingDock = true;
    _dockDragFrom = _dock.value;
    _dockDragDx = 0;
  }

  void _updateDockDrag(double dx, double width) {
    if (!_draggingDock) return;
    _dockDragDx += dx;
    _dock.value = _dockDragFrom - _dockDragDx / width;
  }

  void _endDockDrag(double velocity, double width) {
    if (!_draggingDock) return;
    final flicked = velocity.abs() >= _flick && velocity.sign == _dockDragDx.sign;
    final open = flicked
        ? velocity < 0
        : _switcherOpen
            ? (1 - _dock.value) * width <= _dockSwipeDistance
            : _dock.value * width > _dockSwipeDistance;
    _settleDockDrag(open, -velocity / width);
  }

  void _settleDockDrag(bool open, double velocity) {
    if (!_draggingDock) return;
    _draggingDock = false;
    if (_switcherOpen != open) {
      if (open) FocusManager.instance.primaryFocus?.unfocus();
      setState(() => _switcherOpen = open);
    }
    final target = open ? 1.0 : 0.0;
    if (_dock.value == target) return;
    _springTo(
      _dock,
      target,
      velocity,
      SpringDescription.withDampingRatio(mass: 1, stiffness: 700, ratio: 1),
    );
  }

  void _moveSwitcher(double to, Duration duration, Curve curve) {
    if (MediaQuery.disableAnimationsOf(context)) {
      _switcher.value = to;
      return;
    }
    unawaited(_switcher.animateTo(to, duration: duration, curve: curve));
  }

  void _pick(Pane pane) {
    if (pane.id == widget.paneId) {
      _closeSwitcher();
      return;
    }
    if (_docked) {
      // The switcher is navigation at an expanded window, so it stays out
      // across the change; no sheet to drop (decision BD).
      widget.onSwitch(pane);
      return;
    }
    _switcher.value = 0;
    setState(() => _switcherOpen = false);
    widget.onSwitch(pane);
  }

  Widget _switcherLayer() => _docked ? _dockedPane() : _sheetLayer();

  Widget _dockedPane() {
    final windowWidth = MediaQuery.sizeOf(context).width;
    final width = atPaneWidth(windowWidth);
    final backInset = MediaQuery.systemGestureInsetsOf(context).right;
    return AnimatedBuilder(
      animation: _dock,
      child: SizedBox(
        width: width,
        height: double.infinity,
        child: DecoratedBox(
          decoration: const BoxDecoration(
            color: AtColors.paper,
            border: Border(left: BorderSide(color: AtColors.line)),
          ),
          child: SafeArea(
            left: false,
            child: PaneSwitcher(
              state: widget.state,
              currentPaneId: widget.paneId,
              onPick: _pick,
              onClose: _closeSwitcher,
              onWorkspaceMenu: widget.onWorkspaceMenu,
              onAgentMenu: widget.onAgentMenu,
              priority: widget.priority,
              activeOnly: widget.switcherActive,
              onActiveOnly: widget.onSwitcherActive,
              docked: true,
            ),
          ),
        ),
      ),
      builder: (context, child) {
        final progress = _dock.value;
        final seam = windowWidth - progress * width;
        return Stack(
          fit: StackFit.expand,
          children: [
            if (progress > 0)
              IgnorePointer(
                ignoring: !_switcherOpen,
                child: Align(
                  alignment: Alignment.centerRight,
                  child: FractionalTranslation(
                    translation: Offset(1 - progress, 0),
                    child: child,
                  ),
                ),
              ),
            Positioned(
              // Follow the moving seam so a swipe can catch it. At the window
              // edge, leave Android's system Back gesture its own strip.
              left: math.min(seam, windowWidth - backInset - _dockSwipeTarget),
              width: _dockSwipeTarget,
              top: 0,
              bottom: 0,
              child: GestureDetector(
                behavior: HitTestBehavior.translucent,
                excludeFromSemantics: true,
                onHorizontalDragStart: (_) => _startDockDrag(),
                onHorizontalDragUpdate: (details) => _updateDockDrag(details.delta.dx, width),
                onHorizontalDragEnd: (details) => _endDockDrag(details.velocity.pixelsPerSecond.dx, width),
                onHorizontalDragCancel: () => _settleDockDrag(_switcherOpen, 0),
              ),
            ),
          ],
        );
      },
    );
  }

  Widget _sheetLayer() => AnimatedBuilder(
    animation: _switcher,
    builder: (context, _) {
      final v = _switcher.value;
      if (v <= 0 && !_pulling) return const SizedBox.shrink();
      return IgnorePointer(
        // While it drops back, taps reach the terminal again.
        ignoring: !_switcherOpen && !_pulling,
        child: Stack(
          children: [
            Positioned.fill(
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: _closeSwitcher,
                child: Opacity(
                  opacity: v.clamp(0.0, 1.0),
                  child: const ColoredBox(color: AtColors.scrim),
                ),
              ),
            ),
            Positioned(
              left: 0,
              right: 0,
              bottom: 0,
              child: Center(
                child: ConstrainedBox(
                  // The sheet rides on the column under it (decision BD).
                  constraints: BoxConstraints(maxWidth: atColumnMax(MediaQuery.sizeOf(context).width)),
                  child: FractionalTranslation(
                translation: Offset(0, 1 - v),
                child: GestureDetector(
                  // One finger drags it back down from its head; the list keeps its own scroll.
                  onVerticalDragStart: (d) {
                    _dragFrom = d.globalPosition.dy;
                    _pullStart();
                  },
                  onVerticalDragUpdate: (d) => _pullTo(_dragFrom - d.globalPosition.dy),
                  onVerticalDragEnd: (d) => _pullEnd(-(d.primaryVelocity ?? 0), opening: false),
                  child: DecoratedBox(
                    // Paper below the sheet fills the gap a pull past the top opens.
                    decoration: const BoxDecoration(
                      boxShadow: [BoxShadow(color: AtColors.paper, offset: Offset(0, 120))],
                    ),
                    child: KeyedSubtree(
                      key: _switcherKey,
                      child: PaneSwitcher(
                        state: widget.state,
                        currentPaneId: widget.paneId,
                        onPick: _pick,
                        onClose: _closeSwitcher,
                        onWorkspaceMenu: widget.onWorkspaceMenu,
                        onAgentMenu: widget.onAgentMenu,
                        priority: widget.priority,
                        activeOnly: widget.switcherActive,
                        onActiveOnly: widget.onSwitcherActive,
                      ),
                    ),
                  ),
                ),
              ),
              ),
              ),
            ),
          ],
        ),
      );
    },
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
    setState(() {
      _slashText = text;
      _slashSel = 0;
      if (text != _slashDismissed) _slashDismissed = null;
    });
  }

  void _pickSlash(SlashCommand command) {
    final text = '/${command.name} ';
    _input.value = TextEditingValue(text: text, selection: TextSelection.collapsed(offset: text.length));
  }

  /// Hardware keys while the list is open: ↑ ↓ move, Tab picks, Escape closes.
  /// Enter picks through the field's own submit, like the phone keyboard's.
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
    if (key == LogicalKeyboardKey.tab) {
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
    final name = RegExp(r'^/(\S+)').firstMatch(text)?.group(1);
    if (used == null || name == null) return;
    if (widget.commands.any((c) => c.name == name)) used(name);
  }

  void _sendComposer() {
    if (_voice != _Voice.idle) return;
    if (_submitSlash()) return;
    final text = _composer.text.trim();
    final media = _attached;
    final sendMedia = widget.onSendMedia;
    if (media.isNotEmpty && sendMedia != null) {
      if (!sendMedia(text, media)) {
        setState(() => _unsent = true);
        return;
      }
      setState(() {
        _attached = const [];
        _fileNote = null;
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
      if (!_gliding) _toBottom();
    });
  }

  void _setAttach(bool open) {
    if (open == _attachOpen) return;
    setState(() => _attachOpen = open);
    if (MediaQuery.disableAnimationsOf(context)) {
      _attach.value = open ? 1 : 0;
    } else if (open) {
      _attach.forward();
    } else {
      _attach.reverse();
    }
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

  void _swipeEnd(PointerUpEvent event) {
    final from = _swipeFrom;
    _swipeFrom = null;
    if (from == null) return;
    final d = event.position - from;
    if (d.dx.abs() < _swipe || d.dx.abs() <= d.dy.abs()) return;
    // Left to right on the listening row cancels, like closing the tray.
    if (_voice == _Voice.listening) {
      if (d.dx > 0) unawaited(_cancelVoice());
      return;
    }
    if (_voice != _Voice.idle) return;
    _setAttach(d.dx < 0);
  }

  /// A message can go to this pane now: connected, zen, and not blocked on a question.
  bool get _canListen =>
      widget.state.connection == Connection.live &&
      _view == TerminalView.zen &&
      _pane?.agent?.status != AgentStatus.blocked;

  Future<void> _startVoice() async {
    final voice = widget.voice;
    if (voice == null || _voice != _Voice.idle || _voiceStarting || !_canListen) return;
    _voiceStarting = true;
    VoiceRefusal? refusal;
    try {
      refusal = await voice.start();
    } on Object {
      refusal = VoiceRefusal.micBlocked;
    } finally {
      _voiceStarting = false;
    }
    if (!mounted) {
      if (refusal == null) unawaited(voice.cancel());
      return;
    }
    if (refusal != null || _voice != _Voice.idle || !_canListen) {
      if (refusal == null) unawaited(voice.cancel());
      setState(() {
        _voiceNote = switch (refusal) {
          VoiceRefusal.noModel => _VoiceNote.noModel,
          VoiceRefusal.micBlocked => _VoiceNote.micBlocked,
          null => _voiceNote,
        };
      });
      _setAttach(false);
      return;
    }
    final still = MediaQuery.disableAnimationsOf(context);
    _voiceDraft = _composer.text;
    _composerFocus.unfocus();
    _voiceSeconds.value = 0;
    setState(() {
      _voice = _Voice.listening;
      _voiceNote = null;
    });
    _setAttach(false);
    // Reduced motion: the wave holds a still shape and only the time moves.
    _voiceLevels.value = still ? _stillWave : _quietWave;
    _voiceClock = Timer.periodic(const Duration(seconds: 1), (_) => _voiceSeconds.value++);
    if (!still) {
      _voiceTick = Timer.periodic(_waveTick, (_) {
        _voiceLevels.value = [..._voiceLevels.value.skip(1), voice.level];
      });
    }
    _voiceFocus.requestFocus();
    if (still) {
      _listen.value = 1;
    } else {
      unawaited(_listen.forward(from: 0));
    }
  }

  void _stopVoiceTimers() {
    _voiceClock?.cancel();
    _voiceTick?.cancel();
    _voiceClock = _voiceTick = null;
  }

  /// Plays the entrance backwards, then hands the row back to the composer.
  Future<void> _leaveListening() async {
    if (MediaQuery.disableAnimationsOf(context)) {
      _listen.value = 0;
      return;
    }
    await _listen.reverse().orCancel.catchError((Object _) {});
  }

  /// ✕, Escape or a swipe: the draft is back as it was.
  Future<void> _cancelVoice() async {
    if (_voice != _Voice.listening) return;
    _stopVoiceTimers();
    setState(() => _voice = _Voice.leaving);
    unawaited(widget.voice?.cancel());
    await _leaveListening();
    if (!mounted) return;
    setState(() => _voice = _Voice.idle);
    _composerFocus.requestFocus();
  }

  /// The pane can't take a message any more: stop [voice] at once, keep the draft.
  void _dropVoice(VoiceInput? voice) {
    _stopVoiceTimers();
    unawaited(voice?.cancel());
    _listen.value = 0;
    _voice = _Voice.idle;
  }

  /// ✓: Enter stays grey while the box reads `transcribing…`, then the words
  /// join what was typed, ready to check. They never send on their own.
  Future<void> _finishVoice() async {
    final voice = widget.voice;
    if (voice == null || _voice != _Voice.listening) return;
    _stopVoiceTimers();
    setState(() => _voice = _Voice.finishing);
    final words = voice.finish();
    await _leaveListening();
    if (!mounted) return;
    setState(() => _voice = _Voice.transcribing);
    String said;
    try {
      // A model that never answers must not leave the box locked.
      said = await words.timeout(_transcribeAtMost);
    } on Object {
      said = '';
      if (mounted) setState(() => _voiceNote = _VoiceNote.failed);
    }
    if (!mounted) return;
    final text = [_voiceDraft.trim(), said].where((part) => part.isNotEmpty).join(' ');
    setState(() => _voice = _Voice.idle);
    if (said.isNotEmpty) {
      _composer.value = TextEditingValue(
        text: text,
        selection: TextSelection.collapsed(offset: text.length),
      );
      if (MediaQuery.disableAnimationsOf(context)) {
        _landed.value = 1;
      } else {
        unawaited(_landed.forward(from: 0));
      }
    }
    _composerFocus.requestFocus();
  }

  KeyEventResult _onVoiceKey(FocusNode node, KeyEvent event) {
    if (_voice == _Voice.listening &&
        event is KeyDownEvent &&
        event.logicalKey == LogicalKeyboardKey.escape) {
      unawaited(_cancelVoice());
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  String _agentName(Pane pane) =>
      '${pane.agent?.harness.name ?? 'agent'} ${agentNumbers(widget.state)[pane.id] ?? ''}'.trim();

  /// The + in the box and in the tray: a short menu, Media or Files.
  Future<void> _openAttach() async {
    if (_pane == null || widget.onSendMedia == null) return;
    final choice = await showAttachMenu(context);
    if (!mounted || choice == null) return;
    // The pop resolves as the menu starts leaving; the next sheet waits for it to go.
    if (!MediaQuery.disableAnimationsOf(context)) await Future<void>.delayed(AtMotion.tExit);
    if (!mounted) return;
    if (choice == AttachChoice.media) {
      await _openMedia();
    } else {
      await _openFiles();
    }
  }

  /// The sheet only picks; what it attached waits in the box for Enter.
  Future<void> _openMedia() async {
    if (_pane == null || widget.onSendMedia == null) return;
    _composerFocus.unfocus();
    final picked = await widget.pickMedia(context, _attached);
    if (!mounted) return;
    _setAttach(false);
    if (picked != null && picked.isNotEmpty) {
      setState(() {
        _attached = [...picked, ..._attached.where((a) => a.file != null)];
        _fileNote = null;
      });
    }
    _composerFocus.requestFocus();
  }

  /// Android's picker, multi-select. Files that fit join the box after the
  /// media; the first one over 25 MB stays out and the ink note says why.
  Future<void> _openFiles() async {
    if (_pane == null || widget.onSendMedia == null) return;
    _composerFocus.unfocus();
    final FilePick pick;
    try {
      final picked = await widget.pickFiles();
      if (picked == null || picked.isEmpty) {
        if (mounted) _composerFocus.requestFocus();
        return;
      }
      pick = await attachFiles(picked);
    } on Object catch (error) {
      debugPrint('file pick failed: $error');
      if (!mounted) return;
      setState(() => _fileNote = '// that file could not be read · try again');
      _composerFocus.requestFocus();
      return;
    }
    if (!mounted) return;
    _setAttach(false);
    final held = {for (final a in _attached) a.id};
    setState(() {
      _attached = [..._attached, ...pick.attached.where((a) => held.add(a.id))];
      _fileNote = switch (pick.tooBig) {
        final big? => '// ${big.name} is ${fileSize(big.size).replaceAll(' ', '\u00a0')} · files go up to ${fileMax ~/ 1000000}\u00a0MB',
        null => null,
      };
    });
    _composerFocus.requestFocus();
  }

  void _unattach(Attachment item) {
    setState(() {
      _attached = [for (final a in _attached) if (a.id != item.id) a];
      _fileNote = null;
    });
  }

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
      return ColoredBox(
        color: AtColors.bg,
        child: SafeArea(
          child: Padding(
            padding: const EdgeInsets.all(AtSpace.edgeSheet),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Lbl('// pane'),
                const SizedBox(height: 12),
                Text('This pane is gone.', style: AtText.display),
                const SizedBox(height: 16),
                AtButton(
                  label: 'Back',
                  look: ButtonLook.ghost,
                  onPressed: widget.onBack,
                ),
              ],
            ),
          ),
        ),
      );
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
        localDocked: _docked && _switcherOpen,
        child: AtColumn(
        child: SafeArea(
        bottom: false,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _top(pane, trouble, twoViews),
            _pageTurn(_head(pane)),
            Expanded(
              child: _sliding(
                // The foot gets at most the whole view, so a tall question
                // shrinks to fit instead of pushing its answers under the keyboard.
                LayoutBuilder(builder: (context, box) => Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Expanded(
                      child: Listener(
                        onPointerDown: (_) => _setAttach(false),
                        child: Stack(
                          children: [
                            Positioned.fill(
                              child: _pageTurn(_view == TerminalView.raw ? _raw(pane) : _zen(pane)),
                            ),
                            if (_newBelow)
                              Align(
                                alignment: Alignment.bottomCenter,
                                child: Padding(
                                  padding: const EdgeInsets.only(bottom: 12),
                                  child: Pressable(
                                    onTap: _toBottom,
                                    child: Container(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 14,
                                        vertical: 12,
                                      ),
                                      color: AtColors.ink,
                                      child: Text(
                                        'new below ↓',
                                        style: AtText.label.copyWith(
                                          color: AtColors.paper,
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                          ],
                        ),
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
      canPop: !_switcherOpen,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _closeSwitcher();
      },
      child: RawGestureDetector(
        gestures: {
          // A docked pane keeps the fingers: two going sideways still switch
          // the view beside it, and the pull has nothing left to open.
          if (!_switcherOpen || _docked)
            TwoFingers: GestureRecognizerFactoryWithHandlers<TwoFingers>(
              () => TwoFingers(debugOwner: this),
              (r) => r
                ..canSide = twoViews
                ..canZoom = _view == TerminalView.raw && _session != null
                ..canSwipe = !_docked && !_composing(pane, agent)
                ..onSwipeStart = _pullStart
                ..onSwipeUpdate = _pullTo
                ..onSideStart = _slideStart
                ..onSideUpdate = _slideTo
                ..onSideEnd = _slideEnd
                ..onSideCancel = (() => _slideBack(0))
                ..onZoomStart = _rawZoom.pinchStart
                ..onZoomUpdate = _rawZoom.pinchUpdate
                ..onZoomEnd = _rawZoom.pinchEnd
                ..onSwipeEnd = (velocity) => _pullEnd(velocity, opening: true),
            ),
        },
        child: Stack(
          children: [
            Positioned.fill(
              // A sheet covers the log, so its voice goes with it; a docked
              // pane sits beside it and both stay readable (decision BD).
              child: ExcludeSemantics(excluding: _switcherOpen && !_docked, child: screen),
            ),
            _switcherLayer(),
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
              onTap: _openSwitcher,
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
                          child: Text(
                            panePath(widget.state, pane),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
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
                actions: {ActivateIntent: CallbackAction<ActivateIntent>(onInvoke: (_) => _crossfade())},
                child: const SizedBox.shrink(),
              ),
            ),
          if (_docked)
            // Decision BD: the pane is out with the screen, and a gesture
            // alone leaves a keyboard with no way back to it, so the header
            // carries the control that shuts and reopens it.
            FocusableActionDetector(
              actions: {ActivateIntent: CallbackAction<ActivateIntent>(onInvoke: (_) => _toggleSwitcher())},
              child: Semantics(
                key: TerminalScreen.paneGlyphKey,
                container: true,
                button: true,
                expanded: _switcherOpen,
                label: 'Show or hide the pane switcher',
                child: SizedBox(
                  width: 44,
                  height: 44,
                  child: Pressable(
                    onTap: _toggleSwitcher,
                    child: const Center(child: Glyph(GlyphShape.pane, size: 20)),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  /// Decision AI: the terminal Next opened comes in from 16 px right, title and
  /// chat together, like turning a page; the foot stays where it is.
  Widget _pageTurn(Widget child) {
    if (!widget.turned) return child;
    return TweenAnimationBuilder<double>(
      tween: Tween(begin: 0, end: 1),
      duration: MediaQuery.disableAnimationsOf(context) ? Duration.zero : AtMotion.tFlip,
      curve: AtMotion.easeOut,
      builder: (context, t, child) => Opacity(
        opacity: t,
        child: Transform.translate(offset: Offset(16 * (1 - t), 0), child: child),
      ),
      child: child,
    );
  }

  Widget _head(Pane pane) => Container(
    padding: const EdgeInsets.fromLTRB(
      AtSpace.edgeSheet,
      10,
      AtSpace.edgeSheet,
      14,
    ),
    decoration: const BoxDecoration(
      border: Border(bottom: BorderSide(color: AtColors.line)),
    ),
    child: Text(pane.displayTitle, style: AtText.title),
  );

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
      return const Padding(
        padding: EdgeInsets.fromLTRB(AtSpace.edgeSheet, 24, AtSpace.edgeSheet, 20),
        child: Lbl('// fetching the conversation …'),
      );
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
            const SizedBox(height: 12),
            Text(
              '${pane.agent?.harness.name ?? 'This pane'} was not captured as a conversation. '
              'The raw view shows what is on its screen.',
              style: AtText.bodySoft,
            ),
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
    final lastAgent = turns.lastIndexWhere((t) => t is AgentTurn);
    final rows = (_since ? catchUpRows(turns, now: DateTime.now()) : null) ??
        [for (var i = 0; i < turns.length; i++) TurnRow(i)];
    final list = ListView.builder(
      controller: _log,
      padding: const EdgeInsets.fromLTRB(
        AtSpace.edgeSheet,
        4,
        AtSpace.edgeSheet,
        20,
      ),
      itemCount: rows.length + pending.length,
      itemBuilder: (context, i) {
        if (i >= rows.length) {
          final prompt = pending[i - rows.length];
          final retry = prompt.delivery == Delivery.unconfirmed || prompt.delivery == Delivery.failed;
          final sentAt = _arriving[prompt.at];
          return _YouBlock(
            label: switch (prompt.delivery) {
              Delivery.unconfirmed => 'you · not confirmed · tap to resend',
              Delivery.failed => switch (prompt.reason) {
                  final reason? => 'you · not sent · $reason · tap to resend',
                  null => 'you · not sent · tap to resend',
                },
              _ when prompt.media.isNotEmpty && prompt.uploaded < 1 =>
                'you · sending ${(prompt.uploaded * 100).floor()}%',
              _ => 'you · sending …',
            },
            text: prompt.text,
            media: [for (final item in prompt.media) item.media],
            outlined: true,
            onTap: retry ? () => widget.onResend(prompt) : null,
            onArrived: sentAt != null && _fresh(sentAt) ? () => _arriving.remove(prompt.at) : null,
          );
        }
        final row = rows[i];
        return switch (row) {
          DividerRow(:final ago) => _SinceLine(key: _sinceKey, ago: ago),
          RunRow() => _FoldedRun(turns: row.tools, digest: row.digest),
          TurnRow(:final index) => _turn(turns[index], index, lastAgent),
        };
      },
    );
    return NotificationListener<ScrollMetricsNotification>(
      onNotification: _onMetrics,
      child: NotificationListener<UserScrollNotification>(
        onNotification: _onUserScroll,
        child: SelectionArea(child: list),
      ),
    );
  }

  Widget _turn(Turn turn, int index, int lastAgent) {
    switch (turn) {
      case YouTurn():
        final ink = _inking.isEmpty ? null : _inking[youKey(turn)];
        final from = ink != null && _fresh(ink.at) ? ink.from : null;
        return _YouBlock.turn(
          turn,
          context,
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
        return _ReplyBlock(
          turn: turn,
          foldable: index < lastAgent && turn.complete,
        );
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
        onResize: session is PhoneSizedSession ? session.resize : null,
      ),
    );
  }

  /// The agent waiting after this one (decision AG): the queue without this
  /// pane, its head as the row that heads the zen foot.
  Widget? _nextRow() {
    final onNext = widget.onNext;
    if (onNext == null) return null;
    final queue = readyQueue(widget.state, exclude: widget.paneId, skipped: widget.skipped, priority: widget.priority);
    if (queue.isEmpty) return null;
    final next = queue.first;
    final workspace = widget.state.workspaceOf(next.id);
    return _NextRow(
      pane: next,
      name: _agentName(next),
      folder: workspace?.label ?? '',
      priority: isPriority(widget.priority, workspace),
      more: queue.length - 1,
      onTap: () => onNext(next),
    );
  }

  /// The zen message box is the foot: no raw view, and no question to answer.
  bool _composing(Pane pane, AgentKind? agent) =>
      _view == TerminalView.zen && widget.hasRawPath && _question(pane, agent) == null;

  Question? _question(Pane pane, AgentKind? agent) =>
      agent?.status == AgentStatus.blocked ? widget.state.questionFor(pane.id) : null;

  /// Decision AR: one finger swiped up from the message box pulls the switcher
  /// up 1:1, as two fingers do elsewhere. Down or sideways is left alone.
  void _composerPullStart(DragStartDetails details) {
    final moved = details.globalPosition - _composerFrom;
    if (_voice != _Voice.idle || moved.dy >= 0 || moved.dy.abs() <= moved.dx.abs()) return;
    _dragFrom = details.globalPosition.dy;
    _pullStart();
  }

  Widget _foot(Pane pane, AgentKind? agent, bool trouble) {
    if (_view == TerminalView.raw || !widget.hasRawPath) {
      return _rawFoot(pane, trouble);
    }

    final question = _question(pane, agent);
    if (question != null) {
      return Container(
        decoration: const BoxDecoration(
          border: Border(top: BorderSide(color: AtColors.line)),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _NextSlot(row: _nextRow()),
            ?_connectionLine(),
            Flexible(
              child: Padding(
              padding: EdgeInsets.fromLTRB(
                AtSpace.edgeSheet,
                0,
                AtSpace.edgeSheet,
                bottomGap(context, base: 16),
              ),
              child: QuestionControls(
                question: question,
                agent: agent?.harness.name ?? 'the agent',
                live: !trouble,
                onAnswer: (answer) {
                  _dropCatchUp();
                  widget.onAnswer(answer);
                },
                padding: const EdgeInsets.only(top: 14),
              ),
            )),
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
    final voicing = switch (_voice) {
      _Voice.listening || _Voice.leaving || _Voice.finishing => true,
      _Voice.idle || _Voice.transcribing => false,
    };
    final idle = _voice == _Voice.idle;
    // Enter's look; while words are on their way it is grey and takes nothing.
    final waiting = _voice == _Voice.finishing || _voice == _Voice.transcribing;
    final empty = !_typed && _attached.isEmpty;
    final Widget enter = _EnterSlot(
      stop: working && empty && !waiting,
      name: name,
      onStop: _stop,
      onSend: trouble || waiting || empty ? null : _sendComposer,
    );
    final box = Container(
      constraints: const BoxConstraints(minHeight: 44, maxHeight: 120),
      decoration: BoxDecoration(
        color: AtColors.tile,
        border: Border.all(color: AtColors.line),
      ),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 11),
      child: AnimatedBuilder(
        animation: _landedCurve,
        builder: (context, _) => TextField(
          controller: _composer,
          focusNode: _composerFocus,
          minLines: 1,
          maxLines: 4,
          readOnly: !idle,
          textInputAction: TextInputAction.send,
          // Nothing goes while devbox is away, so the keyboard stays up with the text.
          onEditingComplete: () {
            if (!trouble) _keepFocusForSlash(_composerFocus);
          },
          onSubmitted: (_) => _sendComposer(),
          style: AtText.body.copyWith(
            color: Color.lerp(AtColors.mu, AtColors.ink, _landedCurve.value),
          ),
          cursorColor: AtColors.ink,
          cursorWidth: 1.5,
          cursorRadius: Radius.zero,
          decoration: InputDecoration.collapsed(
            hintText: switch (_voice) {
              _Voice.listening || _Voice.leaving => 'listening…',
              _Voice.finishing || _Voice.transcribing => 'transcribing…',
              _Voice.idle => '',
            },
            hintStyle: AtText.body.copyWith(color: AtColors.mu),
          ),
        ),
      ),
    );
    // The listening row is the composer row with three parts opened up, so
    // the box never jumps: ✕ on the left, the time beside Enter, and Enter's
    // square turned into done. They have no width while the row is idle.
    final row = Row(
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          _ListenSlot(
            animation: _listenCurve,
            child: Padding(
              padding: const EdgeInsets.only(right: 4),
              child: Semantics(
                button: true,
                label: 'Cancel dictation',
                excludeSemantics: true,
                child: Pressable(
                  onTap: _voice == _Voice.listening ? _cancelVoice : null,
                  child: const SizedBox(
                    width: AtSizes.hit,
                    height: AtSizes.hit,
                    child: Center(child: Glyph(GlyphShape.close, size: 20)),
                  ),
                ),
              ),
            ),
          ),
          Expanded(
            // One shape whether listening or not, so the field is never rebuilt.
            child: Semantics(
              liveRegion: voicing ? true : null,
              label: _voice == _Voice.listening ? 'Listening. What you already typed is kept.' : null,
              child: Stack(
                children: [
                  box,
                  if (voicing)
                    Positioned(
                      left: 12,
                      right: 12,
                      bottom: 0,
                      height: _EdgeWave.height,
                      child: _EdgeWave(levels: _voiceLevels, reveal: _listenCurve),
                    ),
                ],
              ),
            ),
          ),
          if (tray)
            _AttachTray(
              animation: _attachCurve,
              open: _attachOpen,
              onAttach: !camera || trouble ? null : _openAttach,
              onMic: !mic || trouble ? null : _startVoice,
              attach: camera,
              mic: mic,
            ),
          const SizedBox(width: AtSpace.space2),
          _ListenSlot(
            animation: _listenCurve,
            child: Container(
              height: AtSizes.hit,
              constraints: const BoxConstraints(minWidth: 32),
              margin: const EdgeInsets.only(right: 8),
              alignment: Alignment.centerRight,
              child: ExcludeSemantics(
                child: ValueListenableBuilder(
                  valueListenable: _voiceSeconds,
                  builder: (context, seconds, _) => Text(
                    '${seconds ~/ 60}:${(seconds % 60).toString().padLeft(2, '0')}',
                    style: AtText.mono.copyWith(
                      fontSize: 12,
                      color: AtColors.ink,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                ),
              ),
            ),
          ),
          if (voicing)
            _DoneSquare(
              animation: _listenCurve,
              onTap: _voice == _Voice.listening ? _finishVoice : null,
              child: enter,
            )
          else
            enter,
        ],
      );
    final pullable = GestureDetector(
      onVerticalDragDown: (details) => _composerFrom = details.globalPosition,
      onVerticalDragStart: _composerPullStart,
      onVerticalDragUpdate: (details) {
        if (_pulling) _pullTo(_dragFrom - details.globalPosition.dy);
      },
      onVerticalDragEnd: (details) {
        if (_pulling) _pullEnd(-(details.primaryVelocity ?? 0), opening: true);
      },
      child: row,
    );
    final note = _voiceNote;
    // Nothing on screen hints at the swipes; screen readers get them as actions.
    // The strip sits in a Column that is always there, so the box keeps its focus.
    final composer = _withUnsentNote(!tray
        ? pullable
        : Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (_attached.isNotEmpty)
                _AttachedStrip(
                  media: _attached,
                  onRemove: _unattach,
                  onAdd: trouble ? null : _openAttach,
                ),
              if (_fileNote case final note?)
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: BlurIn(key: ValueKey(note), child: _FileNote(text: note)),
                ),
              if (note != null)
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: _VoiceNoteLine(note: note, onSettings: widget.onVoiceSettings),
                ),
              Semantics(
                customSemanticsActions: trouble || !idle
                    ? null
                    : {
                        if (camera) const CustomSemanticsAction(label: 'Attach media or files'): _openAttach,
                        if (mic) const CustomSemanticsAction(label: 'Dictate a message'): _startVoice,
                      },
                child: Focus(
                  focusNode: _voiceFocus,
                  onKeyEvent: _onVoiceKey,
                  child: Listener(
                    onPointerDown: (event) => _swipeFrom = event.position,
                    onPointerUp: _swipeEnd,
                    onPointerCancel: (_) => _swipeFrom = null,
                    child: pullable,
                  ),
                ),
              ),
            ],
          ));
    final subagents = trouble ? null : widget.state.subagents[pane.id];
    final processes = trouble ? null : widget.state.processes[pane.id];
    final background = subagents != null || processes != null;
    return _footWith(
      next: _nextRow(),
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

  /// The foot: the next row (decision AG), then the working line (zen, while
  /// the agent works), the slash list when open, then the input. One keyed
  /// Column, so the input keeps its state and focus while the row, the line
  /// and the list come and go.
  Widget _footWith({required Widget input, Widget? lead, Widget? next}) {
    final rows = widget.state.connection == Connection.live ? _slashRows : null;
    return Container(
      decoration: const BoxDecoration(
        border: Border(top: BorderSide(color: AtColors.line)),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _NextSlot(row: next),
          ?lead,
          if (rows != null)
            Padding(
              key: const ValueKey('slash'),
              padding: EdgeInsets.only(top: lead == null ? 0 : 8),
              child: SlashList(
                rows: rows,
                query: slashQuery(_input.text) ?? '',
                selected: _slashSel.clamp(0, rows.length - 1),
                onPick: _pickSlash,
                ruleAbove: lead != null,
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
  Widget? _connectionLine() {
    final connection = widget.state.connection;
    if (connection == Connection.live && !_back) return null;
    return Padding(
      padding: const EdgeInsets.fromLTRB(AtSpace.edgeInput, 6, AtSpace.edgeInput, 0),
      child: _ConnectionLine(
        connection: connection,
        nextTry: widget.state.nextTry,
        onRetry: widget.onRetry,
      ),
    );
  }

  /// The composer keeps a prompt that never left the phone; this says why.
  Widget _withUnsentNote(Widget composer) {
    if (!_unsent) return composer;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const Padding(
          padding: EdgeInsets.only(bottom: 8),
          child: Lbl('// not sent: no connection, your text is kept'),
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
            ExcludeSemantics(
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
                      child: Wrap(
                        spacing: 4,
                        runSpacing: 4,
                        children: [
                          for (final (label, key) in keys)
                            SizedBox(
                              width: (412 - 24 - 12) / 4,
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
                      ),
                    ),
                  ),
                ),
              ),
            ),
          Row(
            children: [
              Expanded(
                child: GestureDetector(
                  // Measured from the finger's landing: the drag only starts past the slop.
                  onVerticalDragDown: (details) => _trayFrom = details.globalPosition.dy,
                  onVerticalDragUpdate: (details) => _trayDrag = details.globalPosition.dy - _trayFrom,
                  onVerticalDragEnd: _trayDragEnd,
                  child: Container(
                    constraints: const BoxConstraints(minHeight: 44),
                    decoration: BoxDecoration(
                      color: AtColors.tile,
                      border: Border.all(color: AtColors.line),
                    ),
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    alignment: Alignment.centerLeft,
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
      ...?subagents?.shown.map(_SubagentRow.new),
      ...?processes?.shown.map(_ProcessRow.new),
    ];
    return DecoratedBox(
      decoration: const BoxDecoration(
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
            excludeSemantics: true,
            child: Pressable(
              onTap: rows.isEmpty ? null : onToggle,
              child: Container(
                constraints: const BoxConstraints(minHeight: 40),
                padding: const EdgeInsets.symmetric(horizontal: 14),
                child: Row(
                  children: [
                    const StatusDot(color: AtColors.stWorking),
                    const SizedBox(width: 8),
                    Expanded(child: Lbl(counts.join(' · '), color: AtColors.ink)),
                    if (rows.isNotEmpty)
                      RotatedBox(
                        quarterTurns: open ? 2 : 0,
                        child: const Glyph(GlyphShape.chevronDown, size: 14, color: AtColors.mu),
                      ),
                  ],
                ),
              ),
            ),
          ),
          if (open && rows.isNotEmpty)
            ConstrainedBox(
              constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * 0.34),
              child: ListView.separated(
                shrinkWrap: true,
                padding: const EdgeInsets.fromLTRB(14, 0, 14, 10),
                itemCount: rows.length,
                separatorBuilder: (_, _) => const ColoredBox(color: AtColors.line, child: SizedBox(height: 1)),
                itemBuilder: (_, i) => rows[i],
              ),
            ),
        ],
      ),
    );
  }
}

class _SubagentRow extends StatelessWidget {
  const _SubagentRow(this.subagent);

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
  const _ProcessRow(this.process);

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
          const Padding(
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
                      Lbl(workingClock(elapsed)),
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
        child: Row(
          children: [
            const StatusDot(color: AtColors.stWorking),
            const SizedBox(width: 8),
            Lbl(working?.busy.verb ?? 'working', color: AtColors.ink),
            if (elapsed != null) ...[
              const SizedBox(width: 8),
              const Lbl('·'),
              const SizedBox(width: 8),
              Lbl(workingClock(elapsed)),
            ],
            const SizedBox(width: 12),
            Expanded(child: Lbl(extras.join(' · '), align: TextAlign.right)),
          ],
        ),
      ),
    );
  }
}

/// Decision AN: the working line's place while devbox is away. Retry now
/// keeps its place while an attempt runs, so nothing jumps.
class _ConnectionLine extends StatelessWidget {
  const _ConnectionLine({required this.connection, required this.nextTry, required this.onRetry});

  /// How long `connected` stays once devbox answers again.
  static const backFor = Duration(milliseconds: 1600);

  final Connection connection;
  final Duration? nextTry;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    final waiting = connection == Connection.offline;
    final word = switch (connection) {
      Connection.live => 'connected',
      Connection.connecting => 'connecting …',
      Connection.reconnecting => 'reconnecting …',
      Connection.offline => 'offline',
    };
    final next = nextTry;
    return SizedBox(
      height: AtSizes.hit,
      child: Row(
        children: [
          // The working line's own 2px inset, so both lines start on one edge.
          Padding(
            padding: const EdgeInsets.only(left: 2),
            child: Semantics(
              liveRegion: true,
              label: waiting && next != null ? 'Offline. Next try in ${next.inSeconds} seconds' : word,
              excludeSemantics: true,
              child: Row(
                children: [
                  connection == Connection.live
                      ? const StatusDot(color: AtColors.stDone)
                      : const StatusDot(hollow: true),
                  const SizedBox(width: 8),
                  Lbl(word, color: AtColors.ink),
                  if (waiting && next != null) ...[
                    const SizedBox(width: 8),
                    const Lbl('·'),
                    const SizedBox(width: 8),
                    Lbl('next try ${next.inSeconds}s'),
                  ],
                ],
              ),
            ),
          ),
          const Spacer(),
          Visibility(
            visible: waiting,
            maintainSize: true,
            maintainAnimation: true,
            maintainState: true,
            child: AtButton(
              label: 'Retry now',
              small: true,
              expand: false,
              look: ButtonLook.ghost,
              onPressed: waiting ? onRetry : null,
            ),
          ),
        ],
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

/// Enter's slot (decisions U, AO): stop while the agent works and the box is
/// empty, ↵ once you type. One slot holds both: the ↵ fill sweeps in from the
/// box side over the outlined stop and draws back the same way, so a letter
/// typed and deleted at once reverses mid-way instead of jumping.
class _EnterSlot extends StatefulWidget {
  const _EnterSlot({
    required this.stop,
    required this.name,
    required this.onStop,
    required this.onSend,
  });

  final bool stop;
  final String name;
  final VoidCallback onStop;

  /// Null while ↵ can't send: the fill is grey.
  final VoidCallback? onSend;

  @override
  State<_EnterSlot> createState() => _EnterSlotState();
}

class _EnterSlotState extends State<_EnterSlot> with SingleTickerProviderStateMixin {
  late final AnimationController _fill;

  @override
  void initState() {
    super.initState();
    _fill = AnimationController(vsync: this, value: widget.stop ? 0 : 1);
  }

  /// Reduced motion turned on mid-sweep lands it at once.
  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_fill.isAnimating && MediaQuery.disableAnimationsOf(context)) _fill.value = widget.stop ? 0 : 1;
  }

  @override
  void didUpdateWidget(_EnterSlot old) {
    super.didUpdateWidget(old);
    if (old.stop == widget.stop) return;
    if (MediaQuery.disableAnimationsOf(context)) {
      _fill.value = widget.stop ? 0 : 1;
    } else if (widget.stop) {
      _fill.animateBack(0, duration: AtMotion.tExit, curve: AtMotion.easeOut);
    } else {
      _fill.animateTo(1, duration: AtMotion.tFade, curve: AtMotion.easeOut);
    }
  }

  @override
  void dispose() {
    _fill.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final stop = widget.stop;
    // Under the fill it changes at once, so no in-between colour shows.
    final ring = stop ? AtColors.ink : widget.onSend == null ? AtColors.line : AtColors.acc;
    final outline = DecoratedBox(
      decoration: BoxDecoration(border: Border.all(color: ring, width: 1.5)),
      child: const Center(child: SizedBox.square(dimension: 12, child: ColoredBox(color: AtColors.ink))),
    );
    return SizedBox(
      width: 48,
      height: AtSizes.hit,
      child: Stack(
        fit: StackFit.expand,
        children: [
          if (stop)
            Semantics(
              container: true,
              button: true,
              label: 'Stop ${widget.name}',
              excludeSemantics: true,
              child: Pressable(onTap: widget.onStop, child: outline),
            )
          else
            outline,
          AnimatedBuilder(
            animation: _fill,
            builder: (context, fill) => stop && _fill.value == 0
                ? const SizedBox.shrink()
                : SweepClip(part: _fill.value, child: fill),
            child: IgnorePointer(
              ignoring: stop,
              child: ExcludeSemantics(
                excluding: stop,
                child: AtButton(label: '↵', small: true, onPressed: widget.onSend),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Paints the left [part] (0 to 1) of its child. Unlike a [ClipRect] it
/// clips no taps, so ↵ takes one from the first frame of its sweep.
class SweepClip extends SingleChildRenderObjectWidget {
  const SweepClip({required this.part, required super.child, super.key});

  final double part;

  @override
  RenderObject createRenderObject(BuildContext context) => RenderSweepClip(part);

  @override
  void updateRenderObject(BuildContext context, RenderSweepClip renderObject) => renderObject.part = part;
}

class RenderSweepClip extends RenderProxyBox {
  RenderSweepClip(this._part);

  double _part;

  set part(double value) {
    if (value == _part) return;
    _part = value;
    markNeedsPaint();
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    layer = context.pushClipRect(
      needsCompositing,
      offset,
      Offset.zero & Size(size.width * _part.clamp(0, 1), size.height),
      super.paint,
      oldLayer: layer as ClipRectLayer?,
    );
  }
}

/// The agent waiting after this one, heading the foot (decision AG): `next`,
/// its tile, `codex 01`, `devices · finished`, `+N`, `›`.
class _NextRow extends StatelessWidget {
  const _NextRow({
    required this.pane,
    required this.name,
    required this.folder,
    required this.more,
    required this.onTap,
    this.priority = false,
  });

  final Pane pane;
  final String name;
  final String folder;

  /// [folder] is marked priority: its mark follows the name.
  final bool priority;

  /// How many agents wait behind this one.
  final int more;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final word = pane.shown?.word ?? '';
    return Pressable(
      onTap: onTap,
      child: Semantics(
        button: true,
        label: 'Next: $name, $folder${priority ? ', priority' : ''}, $word${more > 0 ? ', then $more more' : ''}',
        excludeSemantics: true,
        child: Container(
          constraints: const BoxConstraints(minHeight: 52),
          padding: const EdgeInsets.symmetric(horizontal: 14),
          decoration: const BoxDecoration(
            color: AtColors.paper,
            border: Border(bottom: BorderSide(color: AtColors.line)),
          ),
          child: Row(
            children: [
              const SizedBox(width: 38, child: Lbl('next')),
              AgentTile(pane: pane, size: 30, glyph: 16, corner: 7),
              const SizedBox(width: 10),
              Expanded(
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.baseline,
                  textBaseline: TextBaseline.alphabetic,
                  children: [
                    Text(name, maxLines: 1, softWrap: false, style: AtText.ui),
                    const SizedBox(width: 8),
                    Expanded(
                      child: priority
                          ? Text.rich(
                              TextSpan(children: [TextSpan(text: folder), priorityMarkSpan, TextSpan(text: ' · $word')]),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: AtText.label.copyWith(color: AtColors.mu),
                            )
                          : Lbl('$folder · $word'),
                    ),
                  ],
                ),
              ),
              if (more > 0) ...[const SizedBox(width: 10), Lbl('+$more')],
              const SizedBox(width: 10),
              Text('›', style: AtText.mono.copyWith(fontSize: 16, color: AtColors.ink)),
            ],
          ),
        ),
      ),
    );
  }
}

/// The next row's place in the foot (decision AI): simply there when the
/// terminal opens; when an agent turns ready while you watch it grows in with
/// its words 60 ms behind, and when the queue empties the words go at once and
/// the space closes on the ease-in-out. A row naming another agent just changes.
class _NextSlot extends StatefulWidget {
  const _NextSlot({required this.row});

  /// Null closes the slot.
  final Widget? row;

  @override
  State<_NextSlot> createState() => _NextSlotState();
}

class _NextSlotState extends State<_NextSlot> with SingleTickerProviderStateMixin {
  late final _open = AnimationController(
    vsync: this,
    duration: AtMotion.tEnter,
    reverseDuration: AtMotion.tClose,
  )..addStatusListener((status) {
      if (status.isDismissed && mounted) setState(() {});
    });
  late final _size = CurvedAnimation(
    parent: _open,
    curve: AtMotion.easeOut,
    reverseCurve: const FlippedCurve(AtMotion.easeInOut),
  );

  /// 60 ms into the 260 coming in; gone in the first 120 of the 220 going out.
  late final _words = CurvedAnimation(
    parent: _open,
    curve: const Interval(0.23, 1, curve: AtMotion.easeOut),
    reverseCurve: const Interval(0.45, 1),
  );

  /// The row the slot keeps drawing while it closes.
  Widget? _last;

  @override
  void initState() {
    super.initState();
    if (widget.row != null) _open.value = 1;
  }

  @override
  void didUpdateWidget(_NextSlot old) {
    super.didUpdateWidget(old);
    if ((widget.row == null) == (old.row == null)) return;
    if (MediaQuery.disableAnimationsOf(context)) {
      _open.value = widget.row == null ? 0 : 1;
    } else if (widget.row == null) {
      _open.reverse();
    } else {
      _open.forward();
    }
  }

  @override
  void dispose() {
    _words.dispose();
    _size.dispose();
    _open.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final row = _last = widget.row ?? _last;
    if (row == null || widget.row == null && _open.isDismissed) return const SizedBox.shrink();
    return SizeTransition(
      sizeFactor: _size,
      alignment: Alignment.topCenter,
      child: AnimatedBuilder(
        animation: _words,
        builder: (context, child) {
          final t = _words.value;
          final blur = _open.status == AnimationStatus.forward ? 2 * (1 - t) : 0.0;
          return Opacity(
            opacity: t,
            child: Transform.translate(
              offset: Offset(0, blur * 2),
              child: blur > 0.05
                  ? ImageFiltered(imageFilter: ui.ImageFilter.blur(sigmaX: blur, sigmaY: blur), child: child)
                  : child,
            ),
          );
        },
        child: row,
      ),
    );
  }
}

/// The tray beside Enter: the + (attach media or files), and the mic when voice
/// input is on. No width while closed, so the message box keeps the row.
class _AttachTray extends StatelessWidget {
  const _AttachTray({
    required this.animation,
    required this.open,
    required this.attach,
    required this.mic,
    required this.onAttach,
    required this.onMic,
  });

  final Animation<double> animation;
  final bool open;
  final bool attach;
  final bool mic;
  final VoidCallback? onAttach;
  final VoidCallback? onMic;

  @override
  Widget build(BuildContext context) => ExcludeSemantics(
        excluding: !open,
        child: IgnorePointer(
          ignoring: !open,
          child: SizeTransition(
            sizeFactor: animation,
            axis: Axis.horizontal,
            alignment: AlignmentDirectional.centerStart,
            child: FadeTransition(
              opacity: animation,
              child: Padding(
                padding: const EdgeInsets.only(left: AtSpace.space2),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (attach) _TrayButton(label: 'Attach media or files', shape: GlyphShape.plus, onTap: onAttach),
                    if (mic) _TrayButton(label: 'Dictate a message', shape: GlyphShape.mic, onTap: onMic),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
}

class _TrayButton extends StatelessWidget {
  const _TrayButton({required this.label, required this.shape, required this.onTap});

  final String label;
  final GlyphShape shape;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) => Semantics(
        button: true,
        label: label,
        excludeSemantics: true,
        child: Pressable(
          onTap: onTap,
          child: SizedBox(
            width: AtSizes.hit,
            height: AtSizes.hit,
            child: Center(child: Glyph(shape, size: 22)),
          ),
        ),
      );
}

/// Where the composer is in dictation (decision AF). [leaving] follows ✕,
/// [finishing] follows ✓ while the row folds back; [transcribing] is the
/// composer again, waiting for the words.
/// The old view while the views crossfade: a still image, drawn where the
/// fingers left it and as faded.
typedef _Ghost = ({ui.Image image, double dx, double opacity});

enum _Voice { idle, listening, leaving, finishing, transcribing }

/// The one line above the box when the mic couldn't be used.
enum _VoiceNote { noModel, micBlocked, failed }

const _transcribeAtMost = Duration(minutes: 2);

const _waveBars = 40;
const _waveTick = Duration(milliseconds: 70);
const _waveRest = 0.04;
final _quietWave = List<double>.filled(_waveBars, _waveRest, growable: false);

/// A still shape that reads as speech, for reduced motion.
final _stillWave = List<double>.generate(_waveBars, (k) {
  final s = k * 0.09 + 2;
  final syllable = (math.sin(s * 7.3 + math.sin(s * 1.9) * 2)).abs();
  return math.max(_waveRest, 0.14 + syllable * 0.6);
}, growable: false);

/// A part of the listening row that opens from no width: its column widens
/// with the entrance and its content fades in a beat later.
class _ListenSlot extends StatelessWidget {
  const _ListenSlot({required this.animation, required this.child});

  final Animation<double> animation;
  final Widget child;

  static const _fade = Interval(0.23, 1);

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
        animation: animation,
        builder: (context, child) {
          final t = animation.value;
          if (t <= 0) return const SizedBox.shrink();
          return ClipRect(
            child: Align(
              alignment: AlignmentDirectional.centerEnd,
              widthFactor: t,
              child: Opacity(opacity: _fade.transform(t.clamp(0.0, 1.0)), child: child),
            ),
          );
        },
        child: child,
      );
}

/// The edge wave: short ink bars rising from the box's bottom edge, newest
/// on the right, drawing out from the centre of the edge as the row enters.
/// Each bar eases toward its sample over about 90 ms, so the 70 ms samples
/// read as motion rather than steps.
class _EdgeWave extends StatefulWidget {
  const _EdgeWave({required this.levels, required this.reveal});

  final ValueListenable<List<double>> levels;
  final Animation<double> reveal;

  static const height = 8.0;

  @override
  State<_EdgeWave> createState() => _EdgeWaveState();
}

class _EdgeWaveState extends State<_EdgeWave> with SingleTickerProviderStateMixin {
  late final _shown = ValueNotifier<List<double>>(List.of(widget.levels.value));
  late final _ticker = createTicker(_onTick);
  Duration _last = Duration.zero;

  static const _follow = 90.0;

  @override
  void initState() {
    super.initState();
    widget.levels.addListener(_wake);
  }

  @override
  void dispose() {
    widget.levels.removeListener(_wake);
    _ticker.dispose();
    _shown.dispose();
    super.dispose();
  }

  void _wake() {
    if (!_ticker.isActive) {
      _last = Duration.zero;
      unawaited(_ticker.start());
    }
  }

  void _onTick(Duration elapsed) {
    final dt = (elapsed - _last).inMicroseconds / 1000;
    _last = elapsed;
    final k = (dt / _follow).clamp(0.0, 1.0);
    final target = widget.levels.value;
    final shown = _shown.value;
    final next = List<double>.generate(target.length, (i) {
      final from = i < shown.length ? shown[i] : target[i];
      return from + (target[i] - from) * k;
    }, growable: false);
    _shown.value = next;
    var settled = true;
    for (var i = 0; i < next.length; i++) {
      if ((target[i] - next[i]).abs() > 0.005) settled = false;
    }
    if (settled) _ticker.stop();
  }

  @override
  Widget build(BuildContext context) => IgnorePointer(
        child: ExcludeSemantics(
          child: RepaintBoundary(
            child: CustomPaint(
              painter: _WavePainter(levels: _shown, reveal: widget.reveal),
              size: Size.infinite,
            ),
          ),
        ),
      );
}

class _WavePainter extends CustomPainter {
  _WavePainter({required this.levels, required this.reveal})
      : super(repaint: Listenable.merge([levels, reveal]));

  final ValueListenable<List<double>> levels;
  final Animation<double> reveal;

  static const _bar = 2.0;

  @override
  void paint(Canvas canvas, Size size) {
    final bars = levels.value;
    final r = reveal.value.clamp(0.0, 1.0);
    if (r <= 0 || bars.length < 2) return;
    final paint = Paint()..color = AtColors.ink;
    final step = (size.width - _bar) / (bars.length - 1);
    final centre = size.width / 2;
    for (var i = 0; i < bars.length; i++) {
      final x = centre + (i * step - centre) * r;
      final h = size.height * bars[i].clamp(0.1, 1.0);
      canvas.drawRect(Rect.fromLTWH(x, size.height - h, _bar * r, h), paint);
    }
  }

  @override
  bool shouldRepaint(_WavePainter old) => old.levels != levels || old.reveal != reveal;
}

/// Enter's square while listening: it fills ink as its ✓ fades and scales in
/// a beat after, then plays back to Enter on the way out. Ink, never orange.
class _DoneSquare extends StatelessWidget {
  const _DoneSquare({required this.animation, required this.onTap, required this.child});

  final Animation<double> animation;
  final VoidCallback? onTap;

  /// The Enter it grows out of; it sets the square's size and takes no taps.
  final Widget child;

  static const _mark = Interval(0.38, 1);

  @override
  Widget build(BuildContext context) => Semantics(
        button: true,
        enabled: onTap != null,
        label: 'Stop and transcribe',
        excludeSemantics: true,
        child: Pressable(
          onTap: onTap,
          child: Stack(
            alignment: Alignment.center,
            children: [
              // Gone once the square is ink, so no orange edge shows around it.
              IgnorePointer(child: FadeTransition(opacity: ReverseAnimation(animation), child: child)),
              Positioned.fill(
                child: FadeTransition(
                  opacity: animation,
                  child: const ColoredBox(color: AtColors.ink),
                ),
              ),
              AnimatedBuilder(
                animation: animation,
                builder: (context, mark) {
                  final t = _mark.transform(animation.value.clamp(0.0, 1.0));
                  return Opacity(
                    opacity: t,
                    child: Transform.scale(scale: 0.6 + 0.4 * t, child: mark),
                  );
                },
                child: const Glyph(GlyphShape.check, size: 18, color: AtColors.paper),
              ),
            ],
          ),
        ),
      );
}

class _VoiceNoteLine extends StatelessWidget {
  const _VoiceNoteLine({required this.note, required this.onSettings});

  final _VoiceNote note;
  final VoidCallback? onSettings;

  @override
  Widget build(BuildContext context) {
    final style = AtText.label.copyWith(color: AtColors.ink);
    return Semantics(
      liveRegion: true,
      child: switch (note) {
        _VoiceNote.noModel => Text.rich(
            TextSpan(
              style: style,
              children: [
                const TextSpan(text: '// no voice model on this phone yet · '),
                if (onSettings case final open?)
                  WidgetSpan(
                    alignment: PlaceholderAlignment.baseline,
                    baseline: TextBaseline.alphabetic,
                    child: Semantics(
                      link: true,
                      child: GestureDetector(
                        onTap: open,
                        child: Text(
                          'download ${parakeet.name} in Settings',
                          style: style.copyWith(decoration: TextDecoration.underline),
                        ),
                      ),
                    ),
                  )
                else
                  TextSpan(text: 'download ${parakeet.name} in Settings'),
              ],
            ),
          ),
        _VoiceNote.micBlocked => Text(
            '// mic blocked · allow the microphone for Redil in Android settings, then try again',
            style: style,
          ),
        _VoiceNote.failed => Text("// couldn't transcribe that · try again", style: style),
      },
    );
  }
}

/// What the message box carries (decision AB): a thumbnail per item with a
/// remove ✕ on its corner, then a + that opens the media sheet again. Each cell
/// leaves room above and right of its thumbnail for the ✕'s whole hit area,
/// since a Stack takes no taps outside its own box.
class _AttachedStrip extends StatelessWidget {
  const _AttachedStrip({required this.media, required this.onRemove, required this.onAdd});

  final List<Attachment> media;
  final ValueChanged<Attachment> onRemove;
  final VoidCallback? onAdd;

  static const _side = 72.0;
  static const _fileWidth = 156.0;
  static const _overhang = 11.0;
  static const _cell = _side + _overhang;

  @override
  Widget build(BuildContext context) => Semantics(
        container: true,
        label: 'Attached to your message',
        child: Padding(
          padding: const EdgeInsets.only(bottom: 10),
          child: Wrap(
            children: [
              for (final item in media) _thumb(item),
              SizedBox.square(
                dimension: _cell,
                child: Align(
                  alignment: Alignment.bottomLeft,
                  child: Semantics(
                    button: true,
                    label: 'Add more media or files',
                    excludeSemantics: true,
                    child: Pressable(
                      onTap: onAdd,
                      child: Container(
                        width: _side,
                        height: _side,
                        decoration: BoxDecoration(border: Border.all(color: AtColors.line)),
                        child: const Center(child: Glyph(GlyphShape.plus, size: 22, color: AtColors.mu)),
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      );

  Widget _thumb(Attachment item) {
    final file = item.file;
    if (file != null) return _fileThumb(item, file);
    final video = item.kind == MediaKind.video;
    final preview = item.preview;
    return SizedBox.square(
      dimension: _cell,
      child: Stack(
        children: [
          Positioned(
            left: 0,
            bottom: 0,
            width: _side,
            height: _side,
            child: Semantics(
              image: true,
              label: video ? 'Video' : 'Photo',
              child: MediaTile(kind: item.kind, bytes: preview?.bytes, seconds: preview?.seconds),
            ),
          ),
          _removeButton(label: 'Remove ${video ? 'video' : 'photo'}', onTap: () => onRemove(item)),
        ],
      ),
    );
  }

  Widget _fileThumb(Attachment item, FileInfo file) => SizedBox(
        width: _fileWidth + _overhang,
        height: _cell,
        child: Stack(
          children: [
            Positioned(
              left: 0,
              bottom: 0,
              width: _fileWidth,
              height: _side,
              child: FileTile(file: file, ext: item.ext),
            ),
            _removeButton(label: 'Remove ${file.name}', onTap: () => onRemove(item)),
          ],
        ),
      );

  /// The ✕ on a cell's top right corner; the cell leaves it room for its whole hit area.
  Widget _removeButton({required String label, required VoidCallback onTap}) => Positioned(
        top: 0,
        right: 0,
        child: Semantics(
          button: true,
          label: label,
          excludeSemantics: true,
          child: Pressable(
            onTap: onTap,
            child: SizedBox.square(
              dimension: AtSizes.hit,
              child: Center(
                child: Container(
                  width: 22,
                  height: 22,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: AtColors.ink,
                    border: Border.all(color: AtColors.paper, width: 2),
                  ),
                  child: const Center(child: Glyph(GlyphShape.close, size: 12, color: AtColors.paper)),
                ),
              ),
            ),
          ),
        ),
      );
}

/// The ink line above the box when a pick left a file out (decision AY): over
/// [fileMax], or unreadable. Sizes keep their unit on the line they start.
class _FileNote extends StatelessWidget {
  const _FileNote({required this.text});

  final String text;

  @override
  Widget build(BuildContext context) => Semantics(
        liveRegion: true,
        child: Text(text, style: AtText.label.copyWith(color: AtColors.ink)),
      );
}

class _YouBlock extends StatelessWidget {
  const _YouBlock({
    required this.label,
    required this.text,
    required this.outlined,
    this.media = const [],
    this.onTap,
    this.inkFrom,
    this.onInked,
    this.onArrived,
  });

  /// A message that has not reached the agent yet is outlined, not filled.
  factory _YouBlock.turn(
    YouTurn turn,
    BuildContext context, {
    String? inkFrom,
    VoidCallback? onInked,
  }) {
    final at = turn.at;
    final time = at == null
        ? ''
        : ' · ${TimeOfDay.fromDateTime(DateTime.fromMillisecondsSinceEpoch(at * 1000)).format(context)}';
    return _YouBlock(
      label: turn.queued
          ? 'you · queued'
          : 'you${turn.answered ? ' · answered' : ''}$time',
      text: turn.text,
      media: turn.media,
      outlined: turn.queued,
      inkFrom: inkFrom,
      onInked: onInked,
    );
  }

  final String label;
  final String text;
  final bool outlined;

  /// Above the text, the full frame when alone.
  final List<Media> media;
  final VoidCallback? onTap;

  /// The agent just took this message: ink sweeps over its outline from the
  /// right edge (decision AK), which still reads this label, then [onInked].
  final String? inkFrom;
  final VoidCallback? onInked;

  /// Just sent from here: fades in once, then [onArrived].
  final VoidCallback? onArrived;

  @override
  Widget build(BuildContext context) {
    final from = inkFrom;
    final face = _face(outlined: outlined, label: label);
    final content = from == null
        ? face
        : _PlayOnce(
            onDone: onInked,
            build: (progress) => progress.isCompleted
                ? face
                : ExcludeFocus(
                    child: IgnorePointer(
                      child: Stack(
                        children: [
                          _face(outlined: true, label: from),
                          Positioned.fill(
                            child: ExcludeSemantics(
                              child: ClipRect(clipper: _Wipe(progress), child: face),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
          );
    final block = Padding(
      padding: const EdgeInsets.only(top: 20, left: 56),
      // Your message ends where its text ends and stops at 78% / 480 (decision
      // BD): a block that always filled the row read as a fixed black stripe.
      child: LayoutBuilder(builder: (context, box) {
        final cap = math.min(box.maxWidth * 0.78, AtSizes.msgYouMax);
        return Align(
          alignment: Alignment.centerRight,
          child: ConstrainedBox(constraints: BoxConstraints(maxWidth: cap), child: content),
        );
      }),
    );
    final arrived = onArrived;
    final shown = arrived == null
        ? block
        : _PlayOnce(onDone: arrived, build: (progress) => FadeTransition(opacity: progress, child: block));
    final tap = onTap;
    return tap == null ? shown : Pressable(onTap: tap, child: shown);
  }

  /// The outline is drawn over the box, not around it, so the message keeps
  /// its size when it turns ink.
  Widget _face({required bool outlined, required String label}) => Container(
    padding: const EdgeInsets.fromLTRB(14, 12, 14, 14),
    decoration: outlined ? null : const BoxDecoration(color: AtColors.ink),
    foregroundDecoration: outlined ? BoxDecoration(border: Border.all(color: AtColors.ink)) : null,
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          label,
          style: AtText.label.copyWith(
            color: outlined ? AtColors.mu : AtColors.muInv,
          ),
        ),
        const SizedBox(height: 6),
        if (media.isNotEmpty) MessageMedia(media: media),
        if (media.isNotEmpty && text.isNotEmpty) const SizedBox(height: 10),
        if (text.isNotEmpty)
          _withCommand(
            text,
            AtText.body.copyWith(
              color: outlined ? AtColors.ink : AtColors.paper,
            ),
          ),
      ],
    ),
  );
}

/// [onDone] also runs when it leaves the screen early, so it comes back
/// finished instead of playing again.
class _PlayOnce extends StatefulWidget {
  const _PlayOnce({required this.build, this.onDone});

  final Widget Function(Animation<double> progress) build;
  final VoidCallback? onDone;

  @override
  State<_PlayOnce> createState() => _PlayOnceState();
}

class _PlayOnceState extends State<_PlayOnce> with SingleTickerProviderStateMixin {
  late final _play = AnimationController(vsync: this, duration: AtMotion.tEnter)
    ..addStatusListener((status) {
      if (status == AnimationStatus.completed) {
        widget.onDone?.call();
        if (mounted) setState(() {});
      }
    });
  late final _curve = CurvedAnimation(parent: _play, curve: AtMotion.easeOut);

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_play.status != AnimationStatus.dismissed) return;
    if (MediaQuery.disableAnimationsOf(context)) {
      _play.value = 1;
    } else {
      unawaited(_play.forward());
    }
  }

  @override
  void dispose() {
    widget.onDone?.call();
    _curve.dispose();
    _play.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.build(_curve);
}

class _Wipe extends CustomClipper<Rect> {
  _Wipe(this.progress) : super(reclip: progress);

  final Animation<double> progress;

  @override
  Rect getClip(Size size) => Rect.fromLTRB(size.width * (1 - progress.value), 0, size.width, size.height);

  @override
  bool shouldReclip(_Wipe oldClipper) => oldClipper.progress != progress;
}

/// A message that starts with a slash command shows the command in mono.
Widget _withCommand(String text, TextStyle style) {
  final command = RegExp(r'^/\S+').firstMatch(text);
  return InlineText(style: style, runs: [
    if (command != null)
      InlineRun(
        command.group(0)!,
        style: AtText.mono.copyWith(fontSize: (style.fontSize ?? AtType.textBody) * 0.88, color: style.color),
      ),
    ...linkRuns(command == null ? text : text.substring(command.end)),
  ]);
}

class _NoteLine extends StatelessWidget {
  const _NoteLine({required this.turn});

  final NoteTurn turn;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(top: 14),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(
          width: 52,
          child: Text(
            'note',
            style: AtText.mono.copyWith(fontSize: 12, color: AtColors.mu),
          ),
        ),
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
      child: Row(
        children: [
          const Expanded(
            child: Divider(height: 1, thickness: 1, color: AtColors.line),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10),
            child: Lbl('// context compacted$time'),
          ),
          const Expanded(
            child: Divider(height: 1, thickness: 1, color: AtColors.line),
          ),
        ],
      ),
    );
  }
}

/// `since you left · 52 min` between two hairlines, over the message you last
/// sent (decision AH). A divider, not a card.
class _SinceLine extends StatelessWidget {
  const _SinceLine({required this.ago, super.key});

  final String? ago;

  @override
  Widget build(BuildContext context) {
    final ago = this.ago;
    return Padding(
      padding: const EdgeInsets.only(top: 18),
      child: Semantics(
        excludeSemantics: true,
        label: ago == null ? 'Since you left' : 'Since you left, $ago ago',
        child: Row(
          children: [
            const Expanded(child: Rule()),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10),
              child: Lbl(ago == null ? 'since you left' : 'since you left · $ago'),
            ),
            const Expanded(child: Rule()),
          ],
        ),
      ),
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
        SizedBox(
          width: 52,
          child: Text(
            turn.verb,
            style: AtText.mono.copyWith(fontSize: 12, color: AtColors.mu),
          ),
        ),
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
  );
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
    if (_run.status == AnimationStatus.reverse) return const Interval(0.45, 1).transform(_run.value);
    return Interval(math.min(i, 5) * AtMotion.tStagger.inMilliseconds / AtMotion.tEnter.inMilliseconds, 1, curve: AtMotion.easeOut).transform(_run.value);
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
                    SizedBox(
                      width: 52,
                      child: Text('did', style: style.copyWith(color: AtColors.mu)),
                    ),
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
      imageFilter: ui.ImageFilter.blur(sigmaX: 2 * (1 - on), sigmaY: 2 * (1 - on)),
      child: Text(word, style: style.copyWith(color: AtColors.mu)),
    ),
  );
}

class _ReplyBlock extends StatefulWidget {
  const _ReplyBlock({required this.turn, required this.foldable});

  final AgentTurn turn;

  /// Only a finished reply that a newer reply follows is folded (decision O).
  final bool foldable;

  @override
  State<_ReplyBlock> createState() => _ReplyBlockState();
}

class _ReplyBlockState extends State<_ReplyBlock> {
  bool _open = false;

  static const _capLines = 12;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(top: 20),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final lines = estimateMarkdownLines(
            widget.turn.text,
            constraints.maxWidth,
          );
          final fold = widget.foldable && lines > _capLines + 3 && !_open;
          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (fold)
                ConstrainedBox(
                  constraints: BoxConstraints(
                    maxHeight: AtType.textBody * AtType.leadingBody * _capLines,
                  ),
                  child: ClipRect(child: MarkdownView(widget.turn.text)),
                )
              else
                MarkdownView(widget.turn.text),
              if (widget.foldable && lines > _capLines + 3)
                SelectionContainer.disabled(
                  child: Pressable(
                    onTap: () => setState(() => _open = !_open),
                    child: Padding(
                      padding: const EdgeInsets.only(top: 10),
                      child: SizedBox(
                        height: 44,
                        child: Align(
                          alignment: Alignment.centerLeft,
                          child: Text(
                            _open
                                ? 'show less'
                                : '+ ${lines - _capLines} more lines',
                            style: AtText.label.copyWith(
                              color: AtColors.ink,
                              decoration: TextDecoration.underline,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
            ],
          );
        },
      ),
    );
  }
}
