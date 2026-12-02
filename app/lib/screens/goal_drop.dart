/// Decision 71 (Open Design BT, revised): the goals' drop. Pulling the member
/// strip down lays a list over the log, under a scrim: the channel's goals by
/// what they ask of you, and inside a goal that goal's tasks. The pull and
/// the rows' swipes follow the finger 1:1, lock their axis on the first 8px,
/// decide by 40% of the distance or a flick of 0.5 px/ms and return on BB's
/// spring. Only transform and opacity move.
library;

import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/physics.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../design/style.dart';
import '../design/tokens.dart';
import '../proto/messages.dart';
import '../state/goal_drop.dart';
import 'page_turn.dart';
import 'surface.dart' show surfaceLock;

/// A drag that claims its touch once it has moved [surfaceLock] px along
/// [axis] in a direction [accepts] allows; any other first 8px leave the
/// touch to taps and scrolls.
class LockedDrag extends OneSequenceGestureRecognizer {
  LockedDrag({required this.axis, super.debugOwner});

  final Axis axis;

  /// Whether a drag going this way (+1 right or down, -1 left or up) may start.
  bool Function(int sign) accepts = (_) => true;

  /// The drag locked: its first travel along the axis follows at once.
  VoidCallback? onStart;

  /// Px along the axis from where the finger came down.
  ValueChanged<double>? onUpdate;

  /// The finger let go going this many px/s along the axis.
  ValueChanged<double>? onEnd;
  VoidCallback? onCancel;

  int? _pointer;
  Offset _from = Offset.zero;
  bool _locked = false;
  final _samples = <(Duration, double)>[];

  double _along(Offset at) => axis == Axis.vertical ? at.dy : at.dx;

  @override
  void addAllowedPointer(PointerDownEvent event) {
    if (_pointer != null) return;
    startTrackingPointer(event.pointer, event.transform);
    _pointer = event.pointer;
    _from = event.position;
    _locked = false;
    _samples
      ..clear()
      ..add((event.timeStamp, _along(event.position)));
  }

  @override
  void handleEvent(PointerEvent event) {
    if (event.pointer != _pointer) return;
    if (event is PointerMoveEvent) {
      _samples.add((event.timeStamp, _along(event.position)));
      if (_samples.length > 12) _samples.removeAt(0);
      final moved = event.position - _from;
      if (!_locked) {
        if (math.max(moved.dx.abs(), moved.dy.abs()) < surfaceLock) return;
        final along = _along(moved);
        final across = axis == Axis.vertical ? moved.dx : moved.dy;
        if (along.abs() <= across.abs() || !accepts(along.sign.toInt())) {
          _release(GestureDisposition.rejected);
          return;
        }
        _locked = true;
        resolve(GestureDisposition.accepted);
        onStart?.call();
      }
      onUpdate?.call(_along(moved));
    } else if (event is PointerUpEvent) {
      final locked = _locked;
      // A finger that rested before lifting is not flicking.
      final rested = event.timeStamp - _samples.last.$1 > const Duration(milliseconds: 100);
      final speed = rested ? 0.0 : _speed();
      _release(
        locked ? GestureDisposition.accepted : GestureDisposition.rejected,
      );
      if (locked) onEnd?.call(speed);
    } else if (event is PointerCancelEvent) {
      final locked = _locked;
      _release(GestureDisposition.rejected);
      if (locked) onCancel?.call();
    }
  }

  void _release(GestureDisposition disposition) {
    final pointer = _pointer;
    if (pointer != null) stopTrackingPointer(pointer);
    _pointer = null;
    _locked = false;
    if (disposition == GestureDisposition.rejected) resolve(disposition);
  }

  /// The last 100 ms of the finger's travel, in px/s.
  double _speed() {
    if (_samples.length < 2) return 0;
    final last = _samples.last;
    final first = _samples.firstWhere(
      (s) => (last.$1 - s.$1).inMilliseconds <= 100,
      orElse: () => _samples.first,
    );
    final dt = (last.$1 - first.$1).inMicroseconds / 1e6;
    return dt <= 0 ? 0 : (last.$2 - first.$2) / dt;
  }

  @override
  String get debugDescription => 'locked drag';

  @override
  void didStopTrackingLastPointer(int pointer) {}
}

/// The open and shut of the drop: how far down it is (0 shut, 1 open), and
/// the pull that moves it.
final class GoalDropController extends ChangeNotifier {
  GoalDropController(TickerProvider vsync)
    : position = AnimationController.unbounded(vsync: vsync);

  /// 0 shut, 1 open; the finger and the spring may pass either end a little.
  final AnimationController position;

  @override
  void dispose() {
    position.dispose();
    super.dispose();
  }

  /// Reduced motion lands every change at once; the drags still track.
  bool reduced = false;

  /// The sheet's height in px, which 1:1 is the travel of the whole pull.
  double height = 1;

  bool _open = false;
  double _from = 0;
  double _p0 = 0;
  bool _ticked = false;

  /// Settled or settling open: Back, the scrim and the grab bar close it.
  bool get open => _open;

  double get shown => position.value.clamp(0.0, 1.0);

  /// What a pull going [sign] (+1 down) may do: down opens a shut list, up shuts an open one.
  bool pulls(int sign) => sign == (_open ? -1 : 1);

  void toggle() => settle(!_open);

  /// A straight move on `--ease-out`: `--t-enter` opening, `--t-exit` shutting.
  void settle(bool open) {
    _open = open;
    notifyListeners();
    final to = open ? 1.0 : 0.0;
    if (reduced) {
      position
        ..stop()
        ..value = to;
      return;
    }
    unawaited(
      position.animateTo(
        to,
        duration: open ? AtMotion.tEnter : AtMotion.tExit,
        curve: AtMotion.easeOut,
      ),
    );
  }

  /// Shut at once, with no motion: another level took the screen.
  void snapClosed() {
    position
      ..stop()
      ..value = 0;
    if (!_open) return;
    _open = false;
    notifyListeners();
  }

  void pullStart() {
    position.stop();
    _from = _open ? 1 : 0;
    _p0 = position.value;
    _ticked = false;
  }

  void pullUpdate(double dy) {
    final p = (_p0 + dy / math.max(height, 1)).clamp(0.0, 1.0);
    final past = _from == 0 ? p >= sideArmAt : 1 - p >= sideArmAt;
    if (past && !_ticked) unawaited(HapticFeedback.selectionClick());
    _ticked = past;
    position.value = p;
  }

  /// Let go going [velocity] px/s down: past 40% of the height or a flick of
  /// 0.5 px/ms decides; an early release returns on BB's spring.
  void pullEnd(double velocity) {
    final p = position.value;
    final open = _from == 0
        ? p >= sideArmAt || velocity >= sideFlick
        : !(1 - p >= sideArmAt || velocity <= -sideFlick);
    _land(open, velocity);
  }

  void pullCancel() => _land(_from == 1, 0);

  void _land(bool open, double velocity) {
    _open = open;
    notifyListeners();
    final to = open ? 1.0 : 0.0;
    if (reduced) {
      position.value = to;
      return;
    }
    unawaited(
      position
          .animateWith(
            SpringSimulation(
              sideSpring,
              position.value,
              to,
              velocity / math.max(height, 1),
            ),
          )
          .then((_) => position.value = to),
    );
  }
}

/// [child] pulled down to open the drop, and up to shut it.
class DropPull extends StatelessWidget {
  const DropPull({
    required this.controller,
    required this.child,
    this.enabled = true,
    super.key,
  });

  final GoalDropController controller;
  final bool enabled;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    if (!enabled) return child;
    return RawGestureDetector(
      behavior: HitTestBehavior.translucent,
      gestures: {
        LockedDrag: GestureRecognizerFactoryWithHandlers<LockedDrag>(
          () => LockedDrag(axis: Axis.vertical),
          (drag) => drag
            ..accepts = controller.pulls
            ..onStart = controller.pullStart
            ..onUpdate = controller.pullUpdate
            ..onEnd = controller.pullEnd
            ..onCancel = controller.pullCancel,
        ),
      },
      child: child,
    );
  }
}

/// The strip's right end: `4 goals ↓`, the yellow dot while one needs you. A
/// button for those who do not pull.
class DropCount extends StatelessWidget {
  const DropCount({
    required this.controller,
    required this.count,
    required this.needs,
    required this.goals,
    super.key,
  });

  final GoalDropController controller;
  final int count;
  final int needs;
  final bool goals;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: controller,
    builder: (context, _) {
      final many = dropCount(count, goals: goals);
      final open = controller.open;
      return Semantics(
        button: true,
        excludeSemantics: true,
        expanded: open,
        label:
            '$many${needs > 0 ? ', $needs needs you' : ''}, ${open ? 'close the list' : 'open the list'}',
        child: Pressable(
          onTap: controller.toggle,
          child: ConstrainedBox(
            constraints: const BoxConstraints(
              minWidth: AtSizes.hit,
              minHeight: AtSizes.hit,
            ),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: AtSpace.space3),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  if (needs > 0) ...[
                    const StatusDot(blocked: true),
                    const SizedBox(width: 6),
                  ],
                  Lbl(many, color: AtColors.ink),
                  const SizedBox(width: 6),
                  Lbl(open ? '↑' : '↓', color: AtColors.ink),
                ],
              ),
            ),
          ),
        ),
      );
    },
  );
}

/// The scrim over what the sheet does not cover (the box, below the log).
class DropScrim extends StatelessWidget {
  const DropScrim({required this.controller, super.key});

  final GoalDropController controller;

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: controller.position,
    builder: (context, _) {
      final p = controller.shown;
      return IgnorePointer(
        ignoring: p <= 0,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () => controller.settle(false),
          child: Opacity(
            opacity: p,
            child: SizedBox.expand(
              child: ColoredBox(color: AtColors.scrim),
            ),
          ),
        ),
      );
    },
  );
}

/// The drop over the log: a scrim and the sheet, from [top] (the strip's
/// bottom edge) down. It takes its rows' swipes before the surface behind it.
class GoalDropLayer extends StatefulWidget {
  const GoalDropLayer({
    required this.controller,
    required this.top,
    required this.level,
    required this.label,
    required this.rows,
    required this.onOpen,
    this.docked = false,
    super.key,
  });

  final GoalDropController controller;

  /// An expanded window keeps the list in a pane beside the log, always
  /// open: no scrim, no pull, no count.
  final bool docked;

  /// The strip's bottom edge, measured by the screen.
  final ValueListenable<double> top;

  /// What the rows are the rows of (`channel`, `goal 23`): what `later` and the
  /// folded `done` are remembered under.
  final String level;
  final String label;
  final List<DropRow> rows;
  final ValueChanged<DropRow> onOpen;

  @override
  State<GoalDropLayer> createState() => _GoalDropLayerState();
}

class _GoalDropLayerState extends State<GoalDropLayer> {
  final _later = <String, List<String>>{};
  final _doneOpen = <String, bool>{};

  void _sent(String id) {
    final list = _later.putIfAbsent(widget.level, () => []);
    setState(
      () => list
        ..remove(id)
        ..add(id),
    );
  }

  void _toggleDone() => setState(
    () => _doneOpen[widget.level] = !(_doneOpen[widget.level] ?? false),
  );

  @override
  Widget build(BuildContext context) {
    widget.controller.reduced = MediaQuery.disableAnimationsOf(context);
    if (widget.docked) {
      return Semantics(
        container: true,
        label: widget.label,
        child: _Sheet(
          controller: widget.controller,
          rows: widget.rows,
          later: _later[widget.level] ?? const [],
          doneOpen: _doneOpen[widget.level] ?? false,
          maxHeight: double.infinity,
          docked: true,
          onOpen: widget.onOpen,
          onLater: _sent,
          onToggleDone: _toggleDone,
        ),
      );
    }
    return LayoutBuilder(
      builder: (context, box) => ValueListenableBuilder<double>(
        valueListenable: widget.top,
        builder: (context, top, _) {
          final sheet = _Sheet(
            controller: widget.controller,
            rows: widget.rows,
            later: _later[widget.level] ?? const [],
            doneOpen: _doneOpen[widget.level] ?? false,
            maxHeight: math.max(box.maxHeight - top - 40, 1),
            onOpen: widget.onOpen,
            onLater: _sent,
            onToggleDone: _toggleDone,
          );
          return Stack(
            children: [
              Positioned(
                top: top,
                left: 0,
                right: 0,
                bottom: 0,
                child: AnimatedBuilder(
                  animation: widget.controller.position,
                  child: RepaintBoundary(child: sheet),
                  builder: (context, sheet) {
                    final p = widget.controller.shown;
                    return Offstage(
                      offstage: p <= 0,
                      child: Semantics(
                        container: true,
                        label: widget.label,
                        child: Stack(
                          children: [
                            Positioned.fill(
                              child: GestureDetector(
                                behavior: HitTestBehavior.opaque,
                                onTap: () => widget.controller.settle(false),
                                child: Opacity(
                                  opacity: p,
                                  child: SizedBox.expand(
                                    child: ColoredBox(color: AtColors.scrim),
                                  ),
                                ),
                              ),
                            ),
                            ClipRect(
                              child: Align(
                                alignment: Alignment.topCenter,
                                child: FractionalTranslation(
                                  translation: Offset(
                                    0,
                                    widget.controller.position.value.clamp(
                                          0.0,
                                          1.0,
                                        ) -
                                        1,
                                  ),
                                  child: sheet,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    );
                  },
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}

sealed class _Item {
  const _Item();

  String get key;
}

final class _Head extends _Item {
  const _Head(this.group, this.count);

  final DropGroup group;
  final int count;

  @override
  String get key => 'h-${group.name}';
}

final class _Fold extends _Item {
  const _Fold(this.count, this.open);

  final int count;
  final bool open;

  @override
  String get key => 'fold';
}

final class _Entry extends _Item {
  const _Entry(this.row);

  final DropRow row;

  @override
  String get key => 'r-${row.id}';
}

List<_Item> _flatten(List<DropRow> rows, List<String> later, bool doneOpen) => [
  for (final section in dropSections(rows, later)) ...[
    if (section.group == DropGroup.done)
      _Fold(section.rows.length, doneOpen)
    else
      _Head(section.group, section.rows.length),
    if (section.group != DropGroup.done || doneOpen)
      for (final row in section.rows) _Entry(row),
  ],
];

bool _sameShape(List<_Item> a, List<_Item> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i].key != b[i].key) return false;
  }
  return true;
}

class _Sheet extends StatefulWidget {
  const _Sheet({
    required this.controller,
    required this.rows,
    required this.later,
    required this.doneOpen,
    required this.maxHeight,
    required this.onOpen,
    required this.onLater,
    required this.onToggleDone,
    this.docked = false,
  });

  final GoalDropController controller;
  final List<DropRow> rows;
  final List<String> later;
  final bool doneOpen;
  final double maxHeight;
  final bool docked;
  final ValueChanged<DropRow> onOpen;
  final ValueChanged<String> onLater;
  final VoidCallback onToggleDone;

  @override
  State<_Sheet> createState() => _SheetState();
}

class _SheetState extends State<_Sheet> {
  late List<_Item> _items = _flatten(
    widget.rows,
    widget.later,
    widget.doneOpen,
  );
  var _list = GlobalKey<AnimatedListState>();

  @override
  void didUpdateWidget(_Sheet old) {
    super.didUpdateWidget(old);
    final next = _flatten(widget.rows, widget.later, widget.doneOpen);
    if (!_sameShape(_items, next)) _list = GlobalKey<AnimatedListState>();
    _items = next;
  }

  /// A row sent later goes to the back of its group: the face has left, the
  /// rest glide over `--t-enter`, and it comes back from 16px right in `--t-flip`.
  void _later(DropRow row) {
    final state = _list.currentState;
    final moved = _flatten(widget.rows, [
      ...widget.later.where((id) => id != row.id),
      row.id,
    ], widget.doneOpen);
    final from = _items.indexWhere((i) => i.key == 'r-${row.id}');
    final to = moved.indexWhere((i) => i.key == 'r-${row.id}');
    if (state == null || from < 0 || to < 0 || widget.controller.reduced) {
      widget.onLater(row.id);
      return;
    }
    final gone = _items[from];
    _items.removeAt(from);
    state.removeItem(
      from,
      (context, animation) => _transition(gone, animation, leaving: true),
      duration: AtMotion.tEnter,
    );
    _items = moved;
    state.insertItem(to, duration: AtMotion.tFlip);
    widget.onLater(row.id);
  }

  Widget _transition(
    _Item item,
    Animation<double> animation, {
    bool leaving = false,
  }) {
    // A leaving row's animation runs 1 to 0, so its ease-out is the flipped curve.
    final eased = animation.drive(CurveTween(curve: leaving ? AtMotion.reverseEaseOut : AtMotion.easeOut));
    final child = switch (item) {
      _Head(:final group, :final count) => _HeadLine(
        '// ${group.word} · $count',
      ),
      _Fold(:final count, :final open) => _FoldLine(
        count: count,
        open: open,
        onTap: widget.onToggleDone,
      ),
      _Entry(:final row) => _RowTile(
        key: ValueKey(row.id),
        row: row,
        controller: widget.controller,
        onOpen: () => widget.onOpen(row),
        onLater: () => _later(row),
        gone: leaving,
      ),
    };
    if (item is! _Entry) return child;
    return SizeTransition(
      sizeFactor: eased,
      alignment: Alignment.topCenter,
      child: AnimatedBuilder(
        animation: eased,
        child: child,
        builder: (context, child) => Opacity(
          opacity: leaving ? 0 : eased.value,
          child: Transform.translate(
            offset: Offset(leaving ? 0 : 16 * (1 - eased.value), 0),
            child: child,
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    SchedulerBinding.instance.addPostFrameCallback((_) {
      final size = context.mounted ? context.size : null;
      if (size != null) widget.controller.height = size.height;
    });
    final list = AnimatedList(
      key: _list,
      shrinkWrap: !widget.docked,
      padding: EdgeInsets.zero,
      initialItemCount: _items.length,
      itemBuilder: (context, index, animation) {
        if (index >= _items.length) return const SizedBox.shrink();
        return _transition(_items[index], animation);
      },
    );
    if (widget.docked) {
      return DecoratedBox(
        decoration: BoxDecoration(
          color: AtColors.paper,
          border: Border(left: BorderSide(color: AtColors.line)),
        ),
        child: list,
      );
    }
    return ConstrainedBox(
      constraints: BoxConstraints(maxHeight: widget.maxHeight),
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: AtColors.paper,
          border: Border(bottom: BorderSide(color: AtColors.line)),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Flexible(child: list),
            DropPull(
              controller: widget.controller,
              child: Semantics(
                button: true,
                label: 'Close the list',
                excludeSemantics: true,
                onTap: () => widget.controller.settle(false),
                child: SizedBox(
                  height: 28,
                  child: Center(
                    child: Container(
                      width: 36,
                      height: 3,
                      color: AtColors.line,
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _HeadLine extends StatelessWidget {
  const _HeadLine(this.text);

  final String text;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(AtSpace.space5, 14, AtSpace.space5, 6),
    child: Lbl(text),
  );
}

class _FoldLine extends StatelessWidget {
  const _FoldLine({
    required this.count,
    required this.open,
    required this.onTap,
  });

  final int count;
  final bool open;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Semantics(
    button: true,
    expanded: open,
    excludeSemantics: true,
    label: 'done, $count',
    child: Pressable(
      onTap: onTap,
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: AtSizes.hit),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(
            AtSpace.space5,
            18,
            AtSpace.space5,
            10,
          ),
          child: Align(
            alignment: Alignment.centerLeft,
            child: Lbl('// done · $count ${open ? '↑' : '↓'}'),
          ),
        ),
      ),
    ),
  );
}

Widget _stateDot(TaskState state) => switch (state) {
  TaskState.blocked => const StatusDot(blocked: true),
  TaskState.failed => StatusDot(color: AtColors.stFailed),
  TaskState.working => StatusDot(color: AtColors.stWorking),
  TaskState.done => StatusDot(color: AtColors.stDone),
  TaskState.waiting ||
  TaskState.ready ||
  TaskState.canceled => const StatusDot(),
};

/// A row: `#6 title`, a state line and what it needs or how far it got. A
/// swipe right opens its thread, a swipe left sends a row that asks something
/// of you to the back of its group; a tap opens as the swipe does.
class _RowTile extends StatefulWidget {
  const _RowTile({
    super.key,
    required this.row,
    required this.controller,
    required this.onOpen,
    required this.onLater,
    required this.gone,
  });

  final DropRow row;
  final GoalDropController controller;
  final VoidCallback onOpen;
  final VoidCallback onLater;
  final bool gone;

  @override
  State<_RowTile> createState() => _RowTileState();
}

class _RowTileState extends State<_RowTile>
    with SingleTickerProviderStateMixin {
  late final AnimationController _x = AnimationController.unbounded(
    vsync: this,
  );
  double _width = 1;
  bool _ticked = false;
  double _dx = 0;

  /// The finger's travel the row already stood at when this drag caught it.
  double _caught = 0;

  bool get _canLater => widget.row.group.later;

  @override
  void dispose() {
    _x.dispose();
    super.dispose();
  }

  /// 1:1 to 40% of the row's width, then a quarter of the finger's distance.
  static double _pos(double dx, double w) {
    final a = dx.abs(), end = w * sideArmAt;
    return dx.sign * (a <= end ? a : end + (a - end) * 0.25);
  }

  bool _allowed(double dx) => dx > 0 || _canLater;

  /// The finger travel that puts the row at [x]: [_pos] and the stiff side, undone.
  double _travelAt(double x) {
    if (!_allowed(x)) return x * 4;
    final a = x.abs(), end = _width * sideArmAt;
    return x.sign * (a <= end ? a : end + (a - end) * 4);
  }

  void _catch() {
    // Only a row still moving is caught: one that flew off and stayed starts over.
    _caught = _x.isAnimating ? _travelAt(_x.value) : 0;
    _x.stop();
    _ticked = _allowed(_caught) && _caught.abs() >= _width * sideArmAt;
  }

  void _update(double travel) {
    final dx = _caught + travel;
    _dx = dx;
    _x.value = _allowed(dx) ? _pos(dx, _width) : dx.sign * dx.abs() * 0.25;
    final past = _allowed(dx) && dx.abs() >= _width * sideArmAt;
    if (past && !_ticked) unawaited(HapticFeedback.selectionClick());
    _ticked = past;
  }

  void _end(double velocity) {
    final dir = _dx.sign;
    final commit =
        _allowed(_dx) &&
        (_dx.abs() >= _width * sideArmAt || velocity * dir >= sideFlick);
    if (commit) {
      _fly(dir);
    } else {
      _back(velocity);
    }
  }

  void _back(double velocity) {
    if (widget.controller.reduced) {
      _x.value = 0;
      return;
    }
    unawaited(
      _x
          .animateWith(SpringSimulation(sideSpring, _x.value, 0, velocity))
          .then((_) => _x.value = 0),
    );
  }

  void _fly(double dir) {
    void land() => dir > 0 ? widget.onOpen() : widget.onLater();
    if (widget.controller.reduced) {
      _x.value = dir * _width;
      land();
      return;
    }
    unawaited(
      _x
          .animateTo(
            dir * _width,
            duration: AtMotion.tExit,
            curve: AtMotion.easeOut,
          )
          .then((_) {
            if (mounted) land();
          }),
    );
  }

  @override
  Widget build(BuildContext context) {
    final row = widget.row;
    final titleColor = switch (row.state) {
      TaskState.blocked || TaskState.failed => AtColors.ink,
      TaskState.waiting || TaskState.done || TaskState.canceled => AtColors.mu,
      _ => AtColors.inkSoft,
    };
    final face = Padding(
      padding: const EdgeInsets.symmetric(
        horizontal: AtSpace.space5,
        vertical: 10,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Text(
                '#${row.id}',
                style: AtText.mono.copyWith(fontSize: 12, color: AtColors.mu),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  row.title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: AtText.ui.copyWith(
                    color: titleColor,
                    letterSpacing: AtType.trackingUi * AtType.textUi,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 3),
          Row(
            children: [
              _stateDot(row.state),
              const SizedBox(width: 6),
              Flexible(child: Lbl(row.meta)),
            ],
          ),
          if (row.line.isNotEmpty) ...[
            const SizedBox(height: 4),
            Text(
              row.line,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: AtText.small.copyWith(color: AtColors.mu, height: 1.4),
            ),
          ],
        ],
      ),
    );
    return Semantics(
      button: true,
      label: row.label,
      excludeSemantics: true,
      onTap: widget.onOpen,
      customSemanticsActions: {
        const CustomSemanticsAction(label: 'Open'): widget.onOpen,
        if (_canLater)
          const CustomSemanticsAction(label: 'Later'): widget.onLater,
      },
      child: DecoratedBox(
        decoration: BoxDecoration(
          border: Border(top: BorderSide(color: AtColors.line)),
        ),
        child: LayoutBuilder(
          builder: (context, box) {
            _width = box.maxWidth;
            return RawGestureDetector(
              behavior: HitTestBehavior.translucent,
              gestures: {
                LockedDrag: GestureRecognizerFactoryWithHandlers<LockedDrag>(
                  () => LockedDrag(axis: Axis.horizontal),
                  (drag) => drag
                    ..onStart = _catch
                    ..onUpdate = _update
                    ..onEnd = _end
                    ..onCancel = () => _back(0),
                ),
              },
              child: ClipRect(
                child: Stack(
                  children: [
                    Positioned.fill(
                      child: AnimatedBuilder(
                        animation: _x,
                        builder: (context, _) => _x.value == 0 || (_x.value < 0 && !_canLater)
                            ? const SizedBox.shrink()
                            : _Under(open: _x.value > 0),
                      ),
                    ),
                    AnimatedBuilder(
                      animation: _x,
                      child: ColoredBox(
                        color: AtColors.paper,
                        child: Pressable(onTap: widget.onOpen, child: face),
                      ),
                      builder: (context, child) => Transform.translate(
                        offset: Offset(_x.value, 0),
                        child: child,
                      ),
                    ),
                  ],
                ),
              ),
            );
          },
        ),
      ),
    );
  }
}

/// What shows under a row's face: `open ›` in ink to the right, `later` in
/// `--line` to the left.
class _Under extends StatelessWidget {
  const _Under({required this.open});

  final bool open;

  @override
  Widget build(BuildContext context) => ColoredBox(
    color: open ? AtColors.ink : AtColors.line,
    child: Align(
      alignment: open ? Alignment.centerLeft : Alignment.centerRight,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: AtSpace.space5),
        child: Text(
          open ? 'open ›' : 'later',
          style: AtText.mono.copyWith(
            color: open ? AtColors.paper : AtColors.ink,
          ),
        ),
      ),
    ),
  );
}

/// Tells [into] how tall [child] is, once it is laid out and each time it
/// changes: where the strip ends, which is where the drop starts.
class MeasureHeight extends StatefulWidget {
  const MeasureHeight({required this.into, required this.child, super.key});

  final ValueNotifier<double> into;
  final Widget child;

  @override
  State<MeasureHeight> createState() => _MeasureHeightState();
}

class _MeasureHeightState extends State<MeasureHeight> {
  void _report() {
    SchedulerBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final height = context.size?.height ?? 0;
      if (widget.into.value != height) widget.into.value = height;
    });
  }

  @override
  Widget build(BuildContext context) {
    _report();
    return NotificationListener<SizeChangedLayoutNotification>(
      onNotification: (_) {
        _report();
        return false;
      },
      child: SizeChangedLayoutNotifier(child: widget.child),
    );
  }
}
