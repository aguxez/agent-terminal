/// Terminal: the breadcrumb, the zen view of the conversation, the composer and
/// the raw view (libghostty-vt's grid via at_native).
library;

import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:at_native/at_native.dart';
import 'package:flutter/physics.dart' show SpringDescription, SpringSimulation;
import 'package:flutter/rendering.dart' show CustomSemanticsAction, ScrollDirection;
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../design/style.dart';
import '../design/tokens.dart';
import '../proto/messages.dart';
import '../state/app_state.dart';
import '../state/derive.dart';
import '../state/media.dart';
import '../state/settings.dart';
import 'insets.dart';
import 'markdown_view.dart';
import 'media_sheet.dart';
import 'media_tiles.dart';
import 'pane_switcher.dart';
import 'question_controls.dart';
import 'slash_list.dart';
import 'two_finger_swipe.dart';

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
    this.onSendMedia,
    this.pickMedia = _mediaSheet,
    this.onWorkspaceMenu,
    this.onAgentMenu,
    super.key,
  });

  final AppState state;
  final String paneId;
  final AtNative native;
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

  /// The view sticks to the latest turn until the user scrolls away from it,
  /// and again once they scroll back. Decided by what the user did, not by
  /// geometry: the keyboard or a lazy-list estimate moves the end on its own.
  bool _follow = true;
  bool _unsent = false;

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

  /// Decision X: the subagent strip starts folded to its count.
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

  /// Photos and videos riding in the message box until the next Enter (decision AB).
  List<Attachment> _attached = const [];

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

  /// A pull past this share of the sheet, or a flick, opens it.
  static const _openAt = 0.4;
  static const _flick = 500.0;
  static const _elastic = 0.2;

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
  void didUpdateWidget(TerminalScreen old) {
    super.didUpdateWidget(old);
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
    // A reply growing in place changes the tail without adding a turn.
    final tailChanged = now.length != before.length ||
        pendingNow.length != pendingBefore.length ||
        (now.isNotEmpty &&
            before.isNotEmpty &&
            jsonEncode(now.last.toJson()) != jsonEncode(before.last.toJson()));
    // Measured before the new turns are laid out: afterwards the list is longer
    // and nobody looks at the bottom any more (decision J).
    final follow = _follow || _atBottom;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (follow) {
        _toBottom();
      } else if (tailChanged && !_newBelow) {
        setState(() => _newBelow = true);
      }
    });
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
    if (notification.depth == 0 && _follow && !_atBottom) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _follow) _toBottom();
      });
    }
    return false;
  }

  void _restore() {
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
    double Function(ScrollPosition position) target, [
    int round = 0,
  ]) {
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
      if (!settled) _settle(target, round + 1);
    });
    WidgetsBinding.instance.scheduleFrame();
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
    _switcher.dispose();
    _session?.close();
    super.dispose();
  }

  Future<void> _ensureSession() async {
    if (_session != null) return;
    final pane = _pane;
    if (pane == null) return;
    final session = await widget.openRaw(pane);
    if (!mounted) {
      session.close();
      return;
    }
    setState(() => _session = session);
  }

  void _toBottom() {
    _follow = true;
    if (_newBelow) setState(() => _newBelow = false);
    _settle((position) => position.maxScrollExtent);
  }

  double get _sheetHeight =>
      _switcherKey.currentContext?.size?.height ?? MediaQuery.sizeOf(context).height * 0.6;

  /// Fingers down on the switcher (two swiping up, or one on its head): from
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
  void _settleSwitcher(double to, double velocity) {
    if (MediaQuery.disableAnimationsOf(context)) {
      _switcher.value = to;
      return;
    }
    final spring = to == 1
        ? SpringDescription.withDampingRatio(mass: 1, stiffness: 420, ratio: 0.82)
        : SpringDescription.withDampingRatio(mass: 1, stiffness: 700, ratio: 1);
    unawaited(
      _switcher
          .animateWith(SpringSimulation(spring, _switcher.value, to, velocity))
          .then((_) => _switcher.value = to),
    );
  }

  /// Opened without a gesture (the breadcrumb's accessibility action): no
  /// force was applied, so no bounce.
  void _openSwitcher() {
    FocusManager.instance.primaryFocus?.unfocus();
    setState(() => _switcherOpen = true);
    _moveSwitcher(1, AtMotion.tEnter, AtMotion.easeDrawer);
  }

  void _closeSwitcher() {
    setState(() => _switcherOpen = false);
    _moveSwitcher(0, AtMotion.tExit, AtMotion.easeOut);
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
    _switcher.value = 0;
    setState(() => _switcherOpen = false);
    widget.onSwitch(pane);
  }

  Widget _switcherLayer() => AnimatedBuilder(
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
    if (_submitSlash()) return;
    final text = _composer.text.trim();
    final media = _attached;
    final sendMedia = widget.onSendMedia;
    if (media.isNotEmpty && sendMedia != null) {
      if (!sendMedia(text, media)) {
        setState(() => _unsent = true);
        return;
      }
      setState(() => _attached = const []);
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
    WidgetsBinding.instance.addPostFrameCallback((_) => _toBottom());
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
    _setAttach(d.dx < 0);
  }

  String _agentName(Pane pane) =>
      '${pane.agent?.harness.name ?? 'agent'} ${agentNumbers(widget.state)[pane.id] ?? ''}'.trim();

  /// The sheet only picks; what it attached waits in the box for Enter.
  Future<void> _openMedia() async {
    if (_pane == null || widget.onSendMedia == null) return;
    _composerFocus.unfocus();
    final picked = await widget.pickMedia(context, _attached);
    if (!mounted) return;
    _setAttach(false);
    if (picked != null && picked.isNotEmpty) setState(() => _attached = picked);
    _composerFocus.requestFocus();
  }

  void _unattach(Attachment item) {
    setState(() => _attached = [for (final a in _attached) if (a.id != item.id) a]);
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
    // Until the gateway is live there is nothing to send a prompt down.
    final trouble = widget.state.connection != Connection.live;

    final screen = ColoredBox(
      color: AtColors.bg,
      child: SafeArea(
        bottom: false,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _top(pane, trouble, agent != null),
            _head(pane),
            Expanded(
              child: Listener(
                onPointerDown: (_) => _setAttach(false),
                child: Stack(
                  children: [
                    Positioned.fill(
                      child: _view == TerminalView.raw ? _raw(pane) : _zen(pane),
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
            _foot(pane, agent, trouble),
          ],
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
          if (!_switcherOpen)
            TwoFingerSwipeUp: GestureRecognizerFactoryWithHandlers<TwoFingerSwipeUp>(
              () => TwoFingerSwipeUp(debugOwner: this),
              (r) => r
                ..onStart = _pullStart
                ..onUpdate = _pullTo
                ..onEnd = (velocity) => _pullEnd(velocity, opening: true),
            ),
        },
        child: Stack(
          children: [
            Positioned.fill(
              child: ExcludeSemantics(excluding: _switcherOpen, child: screen),
            ),
            _switcherLayer(),
          ],
        ),
      ),
    );
  }

  Widget _top(Pane pane, bool trouble, bool isAgent) {
    final connection = widget.state.connection;
    // Live but the chat is not confirmed current: say so, never look settled.
    final syncing = _view == TerminalView.zen && isSyncing(widget.state, pane.id);
    final first = switch (connection) {
      Connection.live when syncing => '// syncing …',
      Connection.live => '// ${widget.state.host} [ ${widget.state.session} ]',
      Connection.connecting => '// connecting …',
      Connection.reconnecting => '// reconnecting …',
      Connection.offline => '// offline',
    };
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
      padding: const EdgeInsets.fromLTRB(12, 6, 12, 0),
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
            // Decision Z: a label, not a control. Two fingers swiped up open the
            // switcher; screen readers, whose two-finger swipe scrolls, get the action.
            child: Semantics(
              button: true,
              label: 'Switch pane. Now on ${panePath(widget.state, pane)}',
              excludeSemantics: true,
              onTap: _openSwitcher,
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
                        color: connection == Connection.live && !syncing
                            ? AtColors.accText
                            : AtColors.ink,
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
          if (isAgent)
            Pressable(
              onTap: () {
                final next = _view == TerminalView.zen
                    ? TerminalView.raw
                    : TerminalView.zen;
                setState(() => _view = next);
                if (next == TerminalView.raw) unawaited(_ensureSession());
                if (next == TerminalView.zen) {
                  WidgetsBinding.instance.addPostFrameCallback(
                    (_) => _restore(),
                  );
                }
              },
              child: Container(
                constraints: const BoxConstraints(minWidth: 52, minHeight: 44),
                alignment: Alignment.center,
                padding: const EdgeInsets.symmetric(horizontal: 12),
                decoration: BoxDecoration(
                  border: Border.all(color: AtColors.line),
                ),
                child: Lbl(
                  _view == TerminalView.zen ? 'raw' : 'zen',
                  color: AtColors.ink,
                ),
              ),
            ),
        ],
      ),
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
              onPressed: () {
                setState(() => _view = TerminalView.raw);
                unawaited(_ensureSession());
              },
            ),
          ],
        ),
      );
    }
    final lastAgent = turns.lastIndexWhere((t) => t is AgentTurn);
    final list = ListView.builder(
      controller: _log,
      padding: const EdgeInsets.fromLTRB(
        AtSpace.edgeSheet,
        4,
        AtSpace.edgeSheet,
        20,
      ),
      itemCount: turns.length + pending.length,
      itemBuilder: (context, i) {
        if (i >= turns.length) {
          final prompt = pending[i - turns.length];
          final retry = prompt.delivery == Delivery.unconfirmed || prompt.delivery == Delivery.failed;
          return _YouBlock(
            label: switch (prompt.delivery) {
              Delivery.unconfirmed => 'you · not confirmed · tap to resend',
              Delivery.failed => 'you · not sent · tap to resend',
              _ when prompt.media.isNotEmpty && prompt.uploaded < 1 =>
                'you · sending ${(prompt.uploaded * 100).floor()}%',
              _ => 'you · sending …',
            },
            text: prompt.text,
            media: [for (final item in prompt.media) item.media],
            outlined: true,
            onTap: retry ? () => widget.onResend(prompt) : null,
          );
        }
        final turn = turns[i];
        switch (turn) {
          case YouTurn():
            return _YouBlock.turn(turn, context);
          case ToolTurn():
            return _ToolLine(turn: turn);
          case NoteTurn():
            return _NoteLine(turn: turn);
          case CompactedTurn():
            return _CompactedMark(turn: turn);
          case AgentTurn():
            return _ReplyBlock(
              turn: turn,
              foldable: i < lastAgent && turn.complete,
            );
        }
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

  Widget _raw(Pane pane) {
    final session = _session;
    if (session == null) {
      return const Center(child: Lbl('// opening the pane'));
    }
    return widget.native.terminalView(session.terminal, onSend: session.send);
  }

  Widget _foot(Pane pane, AgentKind? agent, bool trouble) {
    final connection = widget.state.connection;
    if (connection == Connection.offline) {
      final next = widget.state.nextTry;
      return _FootShell(
        child: Row(
          children: [
            Expanded(
              child: AtButton(
                label: 'Retry now',
                look: ButtonLook.ghost,
                onPressed: widget.onRetry,
              ),
            ),
            const SizedBox(width: 12),
            Lbl('next try ${next?.inSeconds ?? 0}s'),
          ],
        ),
      );
    }
    if (_view == TerminalView.raw || !widget.hasRawPath) {
      return _rawFoot(pane, trouble);
    }

    final question = widget.state.questionFor(pane.id);
    if (question != null && agent?.status == AgentStatus.blocked) {
      return Container(
        decoration: const BoxDecoration(
          border: Border(top: BorderSide(color: AtColors.line)),
        ),
        child: SingleChildScrollView(
          padding: EdgeInsets.fromLTRB(
            AtSpace.edgeSheet,
            0,
            AtSpace.edgeSheet,
            bottomGap(context, base: 16),
          ),
          child: QuestionControls(
            question: question,
            agent: agent?.harness.name ?? 'the agent',
            onAnswer: widget.onAnswer,
            padding: const EdgeInsets.only(top: 14),
          ),
        ),
      );
    }

    // Decision U: the bar and stop only where the host has an adapter for the harness.
    final working = !trouble &&
        agent?.status == AgentStatus.working &&
        hasTurns(widget.state, pane.id);
    final name = _agentName(pane);
    final attach = agent != null && widget.onSendMedia != null;
    final row = Row(
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          Expanded(
            child: Container(
              constraints: const BoxConstraints(minHeight: 44, maxHeight: 120),
              decoration: BoxDecoration(
                color: AtColors.tile,
                border: Border.all(color: AtColors.line),
              ),
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 11),
              child: TextField(
                controller: _composer,
                focusNode: _composerFocus,
                minLines: 1,
                maxLines: 4,
                enabled: !trouble,
                textInputAction: TextInputAction.send,
                onEditingComplete: () => _keepFocusForSlash(_composerFocus),
                onSubmitted: (_) => _sendComposer(),
                style: AtText.body,
                cursorColor: AtColors.ink,
                cursorWidth: 1.5,
                cursorRadius: Radius.zero,
                decoration: InputDecoration.collapsed(
                  hintText: trouble ? 'reconnecting …' : '',
                  hintStyle: AtText.body.copyWith(color: AtColors.mu),
                ),
              ),
            ),
          ),
          if (attach)
            _AttachTray(
              animation: _attachCurve,
              open: _attachOpen,
              onTap: trouble ? null : _openMedia,
            ),
          const SizedBox(width: AtSpace.space2),
          if (working && !_typed && _attached.isEmpty)
            _StopButton(name: name, onTap: _stop)
          else
            AtButton(
              label: '↵',
              small: true,
              expand: false,
              look: ButtonLook.ghost,
              onPressed: trouble ? null : _sendComposer,
            ),
        ],
      );
    // Nothing on screen hints at the swipe; screen readers get it as an action.
    // The strip sits in a Column that is always there, so the box keeps its focus.
    final composer = _withUnsentNote(!attach
        ? row
        : Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (_attached.isNotEmpty)
                _AttachedStrip(
                  media: _attached,
                  onRemove: _unattach,
                  onAdd: trouble ? null : _openMedia,
                ),
              Semantics(
                customSemanticsActions: trouble
                    ? null
                    : {const CustomSemanticsAction(label: 'Add a photo or video'): _openMedia},
                child: Listener(
                  onPointerDown: (event) => _swipeFrom = event.position,
                  onPointerUp: _swipeEnd,
                  onPointerCancel: (_) => _swipeFrom = null,
                  child: row,
                ),
              ),
            ],
          ));
    final subagents = trouble ? null : widget.state.subagents[pane.id];
    return _footWith(
      lead: working || subagents != null
          ? Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (subagents != null)
                  _SubagentStrip(
                    subagents: subagents,
                    open: _subsOpen,
                    onToggle: () => setState(() => _subsOpen = !_subsOpen),
                  ),
                if (working)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(12, 10, 12, 0),
                    child: _WorkingLine(name: name, working: widget.state.working[pane.id]),
                  ),
              ],
            )
          : null,
      input: composer,
    );
  }

  /// Picking from the list keeps the keyboard up; a real send closes it as before.
  void _keepFocusForSlash(FocusNode focus) {
    if (_slashRows == null) focus.unfocus();
  }

  /// The foot: the working line (zen, while the agent works), then the slash
  /// list when open, then the input. One keyed Column, so the input keeps its
  /// state and focus while the line and the list come and go.
  Widget _footWith({required Widget input, Widget? lead}) {
    final rows = widget.state.connection == Connection.live ? _slashRows : null;
    return Container(
      decoration: const BoxDecoration(
        border: Border(top: BorderSide(color: AtColors.line)),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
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
            padding: EdgeInsets.fromLTRB(12, lead != null && rows == null ? 6 : 10, 12, bottomGap(context)),
            child: input,
          ),
        ],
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
                      enabled: !trouble,
                      obscureText: secret != null,
                      enableIMEPersonalizedLearning: secret == null,
                      textInputAction: TextInputAction.send,
                      onEditingComplete: () => _keepFocusForSlash(_rawFocus),
                      onSubmitted: (_) => _sendRaw(),
                      style: AtText.mono.copyWith(fontSize: 16),
                      cursorColor: AtColors.ink,
                      cursorWidth: 1.5,
                      cursorRadius: Radius.zero,
                      autocorrect: false,
                      enableSuggestions: false,
                      decoration: InputDecoration.collapsed(
                        hintText: trouble ? 'reconnecting …' : '',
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
                look: ButtonLook.ghost,
                onPressed: trouble ? null : _sendRaw,
              ),
            ],
          ),
        ],
      ),
    );
  }
}

/// Decision X: the agent's subagents at the top of the zen foot. Folded it
/// says only how many run (one activity could not say whose it is); open, one
/// row per subagent with its task, its clock and what it is doing.
class _SubagentStrip extends StatelessWidget {
  const _SubagentStrip({required this.subagents, required this.open, required this.onToggle});

  final Subagents subagents;
  final bool open;
  final VoidCallback onToggle;

  @override
  Widget build(BuildContext context) {
    final count = subagentCount(subagents.live);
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
            label: '$count running',
            excludeSemantics: true,
            child: Pressable(
              onTap: subagents.shown.isEmpty ? null : onToggle,
              child: Container(
                constraints: const BoxConstraints(minHeight: 40),
                padding: const EdgeInsets.symmetric(horizontal: 14),
                child: Row(
                  children: [
                    const StatusDot(color: AtColors.stWorking),
                    const SizedBox(width: 8),
                    Expanded(child: Lbl(count, color: AtColors.ink)),
                    if (subagents.shown.isNotEmpty)
                      RotatedBox(
                        quarterTurns: open ? 2 : 0,
                        child: const Glyph(GlyphShape.chevronDown, size: 14, color: AtColors.mu),
                      ),
                  ],
                ),
              ),
            ),
          ),
          if (open && subagents.shown.isNotEmpty)
            ConstrainedBox(
              constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * 0.34),
              child: ListView.separated(
                shrinkWrap: true,
                padding: const EdgeInsets.fromLTRB(14, 0, 14, 10),
                itemCount: subagents.shown.length,
                separatorBuilder: (_, _) => const ColoredBox(color: AtColors.line, child: SizedBox(height: 1)),
                itemBuilder: (_, i) => _SubagentRow(subagents.shown[i]),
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
  Widget build(BuildContext context) {
    final elapsed = subagent.elapsed;
    final activity = subagent.activity;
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
                    Expanded(
                      child: Text(
                        subagent.goal,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: AtText.body.copyWith(fontSize: 14, height: 1.35),
                      ),
                    ),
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

/// Hermes's own clock shape: `14s`, `10m 3s`, `1h 2m`.
String workingClock(int seconds) {
  if (seconds < 60) return '${seconds}s';
  if (seconds < 3600) return '${seconds ~/ 60}m ${seconds % 60}s';
  return '${seconds ~/ 3600}h ${seconds ~/ 60 % 60}m';
}

/// Enter's slot while the agent works and the box is empty. Ink outline, not
/// orange: stopping is not the app's main action.
class _StopButton extends StatelessWidget {
  const _StopButton({required this.name, required this.onTap});

  final String name;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Semantics(
    button: true,
    label: 'Stop $name',
    excludeSemantics: true,
    child: Pressable(
      onTap: onTap,
      child: Container(
        height: 44,
        padding: const EdgeInsets.symmetric(horizontal: 16),
        alignment: Alignment.center,
        decoration: BoxDecoration(border: Border.all(color: AtColors.ink, width: 1.5)),
        child: const SizedBox(width: 12, height: 12, child: ColoredBox(color: AtColors.ink)),
      ),
    ),
  );
}

class _FootShell extends StatelessWidget {
  const _FootShell({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) => Container(
    decoration: const BoxDecoration(
      border: Border(top: BorderSide(color: AtColors.line)),
    ),
    padding: EdgeInsets.fromLTRB(12, 10, 12, bottomGap(context)),
    child: child,
  );
}

/// The camera beside Enter: no width while closed, so the message box keeps the row.
class _AttachTray extends StatelessWidget {
  const _AttachTray({required this.animation, required this.open, required this.onTap});

  final Animation<double> animation;
  final bool open;
  final VoidCallback? onTap;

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
                child: Semantics(
                  button: true,
                  label: 'Add a photo or video',
                  excludeSemantics: true,
                  child: Pressable(
                    onTap: onTap,
                    child: const SizedBox(
                      width: AtSizes.hit,
                      height: AtSizes.hit,
                      child: Center(child: Glyph(GlyphShape.camera, size: 22)),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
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
                    label: 'Add more photos or videos',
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
    final video = item.kind == MediaKind.video;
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
              child: MediaTile(kind: item.kind, bytes: item.preview.bytes, seconds: item.preview.seconds),
            ),
          ),
          Positioned(
            top: 0,
            right: 0,
            child: Semantics(
              button: true,
              label: 'Remove ${video ? 'video' : 'photo'}',
              excludeSemantics: true,
              child: Pressable(
                onTap: () => onRemove(item),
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
          ),
        ],
      ),
    );
  }
}

class _YouBlock extends StatelessWidget {
  const _YouBlock({
    required this.label,
    required this.text,
    required this.outlined,
    this.media = const [],
    this.onTap,
  });

  /// A message that has not reached the agent yet is outlined, not filled.
  factory _YouBlock.turn(YouTurn turn, BuildContext context) {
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
    );
  }

  final String label;
  final String text;
  final bool outlined;

  /// Above the text, the full frame when alone.
  final List<Media> media;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final block = Padding(
      padding: const EdgeInsets.only(top: 20, left: 56),
      child: Container(
        padding: const EdgeInsets.fromLTRB(14, 12, 14, 14),
        decoration: outlined
            ? BoxDecoration(border: Border.all(color: AtColors.ink))
            : const BoxDecoration(color: AtColors.ink),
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
      ),
    );
    final tap = onTap;
    return tap == null ? block : Pressable(onTap: tap, child: block);
  }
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
