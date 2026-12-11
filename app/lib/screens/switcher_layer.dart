/// The pane switcher as a layer over the terminal (decisions Z, AR, BD): the
/// pull from the message box, the sheet with its springs and scrim, and the
/// docked pane at an expanded window.
library;

import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/physics.dart' show SpringDescription, SpringSimulation;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../design/focus_ring.dart';
import '../design/layout.dart';
import '../design/style.dart';
import '../design/tokens.dart';
import '../proto/messages.dart';
import '../state/app_state.dart';
import 'page_turn.dart' show sideFlick, sideSpring;
import 'pane_switcher.dart';
import 'surface.dart';

const paneSwitcherGlyphKey = ValueKey('pane switcher glyph');

mixin PaneSwitcherHost<T extends StatefulWidget> on State<T>, TickerProvider {
  /// What the switcher lists.
  AppState get switcherState;

  /// The pane the screen shows, marked current.
  String get switcherCurrent;

  /// Another pane was picked: the screen opens it.
  void switcherOpens(Pane pane);

  ValueChanged<Workspace>? get switcherWorkspaceMenu;
  /// A held agent row's peek; true when it asked for the pane this screen
  /// shows, so the switcher gets out of its way.
  Future<bool> Function(Pane)? get switcherAgentPeek;
  bool get switcherActiveOnly;
  ValueChanged<bool>? get switcherOnActiveOnly;

  /// The box may pull the switcher now: not while dictating.
  bool get switcherCanPull;

  /// Decision Z: how much of the pane switcher shows, 0 hidden to 1 open;
  /// past 1 while two fingers pull beyond the top.
  late final switcherMotion = AnimationController.unbounded(vsync: this);
  final _switcherKey = GlobalKey();

  /// Settled or settling open: Back and the scrim close it.
  bool switcherOpen = false;
  bool switcherPulling = false;
  double _pullFrom = 0;
  double _pulled = 0;
  bool _pullOpening = true;
  bool _pullArmed = false;
  double _dragFrom = 0;
  double _headUp = 0;

  /// Where a finger landed on the message box (decision AR).
  Offset _composerFrom = Offset.zero;

  /// Decision BD: at an expanded window the switcher is a supporting pane on
  /// the right, so it slides in from the window's edge instead of up from the
  /// foot, and it does not bounce ([_moveDock]).
  late final _dock = AnimationController(
    vsync: this,
    duration: AtMotion.tEnter,
    reverseDuration: AtMotion.tExit,
  );
  bool _draggingDock = false;
  double _dockDragDx = 0;

  /// A swipe shut it: the column goes back at once, under the leaving pane,
  /// rather than laying the screen out again on every frame of the spring.
  bool switcherColumnSnaps = false;

  static const _dockSwipeDistance = 140.0;
  static const _dockSwipeTarget = 44.0;

  /// Whether the window the last build saw has room for a pane: it needs width
  /// *and* height (decision BD), so a phone in landscape keeps its sheet.
  /// Crossing that line opens or shuts the switcher, settled, because a
  /// rotation changes what is already open and never what a gesture means.
  bool? _docks;

  /// The switcher is a supporting pane, not a sheet (decision BD).
  bool get switcherDocked => _docks ?? false;

  /// A pull past this share of the sheet, or a flick, opens it.
  static const _openAt = 0.4;
  static const _flick = 500.0;
  static const _elastic = 0.2;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final size = MediaQuery.sizeOf(context);
    final docks = atDocksBeside(size.width, size.height);
    if (docks == _docks) return;
    final firstLayout = _docks == null;
    _docks = docks;
    if (firstLayout) {
      switcherOpen = docks;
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
    final docked = switcherDocked;
    final at = docked ? 1.0 : 0.0;
    _draggingDock = false;
    if (switcherOpen == docked && switcherMotion.value == 0 && _dock.value == at) return;
    setState(() {
      switcherOpen = docked;
      switcherColumnSnaps = false;
    });
    switcherMotion.value = 0;
    _dock.value = at;
  }

  @override
  void dispose() {
    switcherMotion.dispose();
    _dock.dispose();
    super.dispose();
  }

  double get _sheetHeight =>
      _switcherKey.currentContext?.size?.height ?? MediaQuery.sizeOf(context).height * 0.6;

  /// Fingers on the switcher (one swiping up from the message box, two
  /// elsewhere, or one on its head): from
  /// here it follows them 1:1 and can be caught while it settles.
  void pullStart() {
    switcherMotion.stop();
    _pullFrom = switcherMotion.value.clamp(0.0, 1.0);
    _pulled = _pullFrom;
    _pullOpening = _pullFrom < 0.5;
    _pullArmed = _pullCounts();
    // The keyboard would cover the sheet.
    FocusManager.instance.primaryFocus?.unfocus();
    setState(() => switcherPulling = true);
  }

  void pullTo(double up) {
    final p = _pullFrom + up / _sheetHeight;
    _pulled = p;
    switcherMotion.value = p <= 1 ? math.max(0, p) : 1 + (p - 1) * _elastic;
    final armed = _pullCounts();
    if (armed && !_pullArmed) unawaited(HapticFeedback.selectionClick());
    _pullArmed = armed;
  }

  /// Letting go here, without a flick, would open a shut sheet or shut an open one.
  bool _pullCounts() => _pullOpening ? _pulled >= _openAt : 1 - _pulled >= _openAt;

  void pullEnd(double velocityUp, {required bool opening}) {
    final open = opening
        ? _pulled >= _openAt || velocityUp >= _flick
        : 1 - _pulled < _openAt && velocityUp > -_flick;
    setState(() {
      switcherPulling = false;
      switcherOpen = open;
    });
    _settleSwitcher(open ? 1 : 0, velocityUp / _sheetHeight);
  }

  /// Released by a gesture: a spring seeded with the fingers' speed, a little
  /// bounce when it opens, none when it drops back.
  void _settleSwitcher(double to, double velocity) => springTo(
    switcherMotion,
    to,
    velocity,
    to == 1
        ? SpringDescription.withDampingRatio(mass: 1, stiffness: 420, ratio: 0.82)
        : SpringDescription.withDampingRatio(mass: 1, stiffness: 700, ratio: 1),
  );

  /// A gesture's release: [spring] from where the fingers left [controller],
  /// at their speed; at once under reduced motion.
  void springTo(AnimationController controller, double to, double velocity, SpringDescription spring) {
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

  /// Opened without a gesture (the breadcrumb's accessibility action, or the
  /// header glyph at an expanded window): no force was applied, so no bounce.
  void openSwitcher() {
    FocusManager.instance.primaryFocus?.unfocus();
    setState(() => switcherOpen = true);
    if (switcherDocked) {
      _moveDock(to: 1);
      return;
    }
    _moveSwitcher(1, AtMotion.tEnter, AtMotion.easeDrawer);
  }

  void closeSwitcher() {
    setState(() => switcherOpen = false);
    if (switcherDocked) {
      _moveDock(to: 0);
      return;
    }
    _moveSwitcher(0, AtMotion.tExit, AtMotion.easeOut);
  }

  void toggleSwitcher() => switcherOpen ? closeSwitcher() : openSwitcher();

  void _moveDock({required double to}) {
    _draggingDock = false;
    switcherColumnSnaps = false;
    if (MediaQuery.disableAnimationsOf(context)) {
      _dock.value = to;
      return;
    }
    unawaited(to == 1
        ? _dock.animateTo(1, curve: AtMotion.easeOut)
        : _dock.animateBack(0, curve: AtMotion.easeOut));
  }

  SurfaceGesture _dockCarry(double width) {
    _dock.stop();
    _draggingDock = true;
    _dockDragDx = 0;
    return _DockCarry(
      carried: (1 - _dock.value) * width,
      onUpdate: (travel, dx) {
        if (!_draggingDock) return;
        _dockDragDx = dx;
        _dock.value = 1 - travel / width;
      },
      onSettle: (velocity) => _endDockDrag(velocity, width),
      onCancel: () => _settleDockDrag(switcherOpen, 0),
    );
  }

  /// Whether letting go [travel] px right of open, without a flick, leaves
  /// the pane open.
  bool _dockOpensAt(double travel, double width) => switcherOpen
      ? travel <= _dockSwipeDistance
      : width - travel > _dockSwipeDistance;

  void _endDockDrag(double velocity, double width) {
    if (!_draggingDock) return;
    final flicked = velocity.abs() >= sideFlick && velocity.sign == _dockDragDx.sign;
    final open = flicked ? velocity < 0 : _dockOpensAt((1 - _dock.value) * width, width);
    _settleDockDrag(open, -velocity / width);
  }

  void _settleDockDrag(bool open, double velocity) {
    if (!_draggingDock) return;
    _draggingDock = false;
    if (switcherOpen != open) {
      if (open) FocusManager.instance.primaryFocus?.unfocus();
      setState(() {
        switcherOpen = open;
        switcherColumnSnaps = !open;
      });
    }
    final target = open ? 1.0 : 0.0;
    if (_dock.value == target) return;
    springTo(_dock, target, velocity, sideSpring);
  }

  void _moveSwitcher(double to, Duration duration, Curve curve) {
    if (MediaQuery.disableAnimationsOf(context)) {
      switcherMotion.value = to;
      return;
    }
    unawaited(switcherMotion.animateTo(to, duration: duration, curve: curve));
  }

  Future<void> _peek(Future<bool> Function(Pane) peek, Pane pane) async {
    if (await peek(pane) && mounted && !switcherDocked) closeSwitcher();
  }

  void _pick(Pane pane) {
    if (pane.id == switcherCurrent) {
      closeSwitcher();
      return;
    }
    if (switcherDocked) {
      // The switcher is navigation at an expanded window, so it stays out
      // across the change; no sheet to drop (decision BD).
      switcherOpens(pane);
      return;
    }
    switcherMotion.value = 0;
    setState(() => switcherOpen = false);
    switcherOpens(pane);
  }

  /// Decision AR: one finger swiped up from the message box pulls the switcher
  /// up 1:1, as two fingers do elsewhere. Down or sideways is left alone.
  void _composerPullStart(DragStartDetails details) {
    final moved = details.globalPosition - _composerFrom;
    if (!switcherCanPull || moved.dy >= 0 || moved.dy.abs() <= moved.dx.abs()) return;
    _dragFrom = details.globalPosition.dy;
    pullStart();
  }

  /// The message box's row, wrapped so one finger up from it pulls the
  /// switcher 1:1 (decision AR).
  /// A docked pane is beside the box, not under it, so the box pulls nothing
  /// there (decision BD).
  Widget switcherPullable(Widget row) => switcherDocked
      ? row
      : GestureDetector(
          onVerticalDragDown: (details) => _composerFrom = details.globalPosition,
          onVerticalDragStart: _composerPullStart,
          onVerticalDragUpdate: (details) {
            if (switcherPulling) pullTo(_dragFrom - details.globalPosition.dy);
          },
          onVerticalDragEnd: (details) {
            if (switcherPulling) pullEnd(-(details.primaryVelocity ?? 0), opening: true);
          },
          child: row,
        );

  /// Decision BD: the pane is out with the screen, and a gesture alone
  /// leaves a keyboard with no way back to it, so the header carries the
  /// control that shuts and reopens it.
  Widget switcherGlyph() => FocusRing(
        onActivate: toggleSwitcher,
        child: Semantics(
          key: paneSwitcherGlyphKey,
          container: true,
          button: true,
          expanded: switcherOpen,
          label: 'Show or hide the pane switcher',
          child: SizedBox(
            width: 44,
            height: 44,
            child: Pressable(
              onTap: toggleSwitcher,
              child: const Center(child: Glyph(GlyphShape.pane, size: 20)),
            ),
          ),
        ),
      );

  Widget switcherLayer() => switcherDocked ? _dockedPane() : _sheetLayer();

  PaneSwitcher _switcher({bool docked = false}) => PaneSwitcher(
        state: switcherState,
        currentPaneId: switcherCurrent,
        onPick: _pick,
        onClose: closeSwitcher,
        onWorkspaceMenu: switcherWorkspaceMenu,
        onAgentPeek: switch (switcherAgentPeek) {
          final peek? => (pane) => unawaited(_peek(peek, pane)),
          null => null,
        },
        activeOnly: switcherActiveOnly,
        onActiveOnly: switcherOnActiveOnly,
        docked: docked,
      );

  Widget _dockedPane() {
    final windowWidth = MediaQuery.sizeOf(context).width;
    final width = atPaneWidth(windowWidth);
    final backInset = MediaQuery.systemGestureInsetsOf(context).right;
    // A frame of a drag or a spring repaints the pane's layer, never the
    // screen beside it or the list inside it.
    return RepaintBoundary(child: AnimatedBuilder(
      animation: _dock,
      child: RepaintBoundary(
        child: SizedBox(
          width: width,
          height: double.infinity,
          child: DecoratedBox(
            decoration: BoxDecoration(
              color: AtColors.paper,
              border: Border(left: BorderSide(color: AtColors.line)),
            ),
            child: SafeArea(
              left: false,
              child: _switcher(docked: true),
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
              ExcludeFocus(excluding: !switcherOpen, child: IgnorePointer(
                ignoring: !switcherOpen,
                child: Align(
                  alignment: Alignment.centerRight,
                  child: FractionalTranslation(
                    translation: Offset(1 - progress, 0),
                    child: child,
                  ),
                ),
              )),
            Positioned(
              // Follow the moving seam so a swipe can catch it. At the window
              // edge, leave Android's system Back gesture its own strip.
              left: math.min(seam, windowWidth - backInset - _dockSwipeTarget),
              width: _dockSwipeTarget,
              top: 0,
              bottom: 0,
              child: RawGestureDetector(
                behavior: HitTestBehavior.translucent,
                excludeFromSemantics: true,
                gestures: <Type, GestureRecognizerFactory>{
                  SurfaceSwipe: GestureRecognizerFactoryWithHandlers<SurfaceSwipe>(
                    // A mouse drags the edge too: there is no text under it to select.
                    () => SurfaceSwipe(dir: 1, eitherWay: true, supportedDevices: PointerDeviceKind.values.toSet()),
                    (swipe) => swipe
                      ..begin = (() => _dockCarry(width))
                      ..width = (() => width)
                      ..armedAt = ((travel) => _dockOpensAt(travel, width) != switcherOpen),
                  ),
                },
              ),
            ),
          ],
        );
      },
    ));
  }

  Widget _sheetLayer() => AnimatedBuilder(
    animation: switcherMotion,
    // Built once per screen build, not once per frame of a pull or a spring.
    child: RepaintBoundary(
      child: DecoratedBox(
        // Paper below the sheet fills the gap a pull past the top opens.
        decoration: BoxDecoration(
          boxShadow: [BoxShadow(color: AtColors.paper, offset: Offset(0, 120))],
        ),
        child: KeyedSubtree(
          key: _switcherKey,
          child: Builder(builder: (_) => _switcher()),
        ),
      ),
    ),
    builder: (context, sheet) {
      final v = switcherMotion.value;
      if (v <= 0 && !switcherPulling) return const SizedBox.shrink();
      return ExcludeFocus(excluding: !switcherOpen && !switcherPulling, child: IgnorePointer(
        // While it drops back, taps reach the screen again.
        ignoring: !switcherOpen && !switcherPulling,
        child: Stack(
          children: [
            Positioned.fill(
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: closeSwitcher,
                child: Opacity(
                  opacity: v.clamp(0.0, 1.0),
                  child: ColoredBox(color: AtColors.scrim),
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
                      onVerticalDragStart: (_) {
                        _headUp = 0;
                        pullStart();
                      },
                      // Summed from movement: a second finger takes the drag
                      // over from where it landed, and must not throw the sheet.
                      onVerticalDragUpdate: (d) => pullTo(_headUp -= d.delta.dy),
                      onVerticalDragEnd: (d) => pullEnd(-(d.primaryVelocity ?? 0), opening: false),
                      child: sheet,
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      ));
    },
  );
}

/// A finger on the docked pane's edge.
class _DockCarry implements SurfaceGesture {
  _DockCarry({required this.carried, required this.onUpdate, required this.onSettle, required this.onCancel});

  @override
  final double carried;

  /// Px right of open, and how far of that this finger has gone.
  final void Function(double travel, double dx) onUpdate;
  final ValueChanged<double> onSettle;
  final VoidCallback onCancel;

  @override
  void update(double travel) => onUpdate(travel, travel - carried);

  @override
  void settle({required bool lands, required double velocity}) => onSettle(velocity);

  @override
  void cancel() => onCancel();
}
