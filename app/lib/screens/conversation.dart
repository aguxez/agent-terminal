/// What a zen conversation and a goal's conversation share (decision BI): how the
/// log follows, remembers and rises for your message, `new below ↓`, your
/// message's block and its ink, and the connection line's `connected` beat.
/// Both screens build from these, so a change here reaches both.
library;

import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/semantics.dart' show CustomSemanticsAction;
import 'package:flutter/rendering.dart'
    show OverflowBoxFit, RenderAbstractViewport, RenderProxyBox, RenderProxySliver, ScrollDirection, SliverGeometry;
import 'package:material_ui/material_ui.dart';

import '../design/glass.dart';
import '../design/style.dart';
import '../design/tokens.dart';
import '../proto/messages.dart';
import '../state/app_state.dart';
import '../state/derive.dart' show LeadHeard;
import 'connection_line.dart';
import '../design/focus_ring.dart';
import 'markdown_view.dart';
import 'media_tiles.dart';
import 'send_options.dart';

/// Where each log was left, by [ConversationScroll.scrollKey]: null means at
/// the end. It outlives the screen, so coming back lands where you were.
final Map<String, double?> _scrollMemory = {};

/// The row each saved position was measured from ([ConversationScroll.centerAnchor]).
final Map<String, String?> _anchorMemory = {};

/// What a screen shows when the workspace or pane it was opened on is gone.
class GoneScreen extends StatelessWidget {
  const GoneScreen({required this.label, required this.text, required this.onBack, super.key});

  final String label;
  final String text;
  final VoidCallback onBack;

  @override
  Widget build(BuildContext context) => ColoredBox(
        color: AtColors.bg,
        child: SafeArea(
          child: Padding(
            padding: const EdgeInsets.all(AtSpace.edgeSheet),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Lbl(label),
                const SizedBox(height: AtSpace.space3),
                Text(text, style: AtText.display),
                const SizedBox(height: AtSpace.space4),
                AtButton(label: 'Back', look: ButtonLook.ghost, onPressed: onBack),
              ],
            ),
          ),
        ),
      );
}

/// How many rows before its end a log is centered when it opens. A lazy list
/// lays out every row between its first and where it is put, so opening a
/// thousand-row log at its end would build them all; the rows before the
/// center grow upwards from it and are built only as they are scrolled to.
const logTail = 40;

/// The log's slivers: [count] rows of [rowAt], those before [center] growing
/// upwards from it and the rest downwards. Offset 0 is the center's first row,
/// so rows landing above it move nothing you read. [above] counts the entries
/// in the pages above the center: growing, a page landed, and the messages it
/// adds to the run that opens the center are taken off the offset in the
/// layout that grew it (decision BN), so no frame shows a jump.
class LazyLog extends StatefulWidget {
  const LazyLog({
    required this.controller,
    required this.padding,
    required this.count,
    required this.center,
    required this.centerKey,
    required this.rowAt,
    this.above = 0,
    this.indexOf,
    super.key,
  });

  final ScrollController controller;
  final EdgeInsets padding;
  final int count;
  final int center;
  final Key centerKey;
  final int above;
  final Widget Function(int row) rowAt;

  /// The row a keyed row now sits at. A `Column` finds a keyed child wherever
  /// it moved and keeps its state; a lazy list matches by place unless it is
  /// told, so a row that moves (a hold answered in place) would start afresh.
  final int? Function(Key key)? indexOf;

  @override
  State<LazyLog> createState() => _LazyLogState();
}

class _LazyLogState extends State<LazyLog> {
  final _landed = _Landed();

  @override
  Widget build(BuildContext context) {
    final padding = widget.padding;
    final center = widget.center;
    final sides = EdgeInsets.only(left: padding.left, right: padding.right);
    final indexOf = widget.indexOf;
    int? before(Key key) {
      final row = indexOf?.call(key);
      return row == null || row >= center ? null : center - 1 - row;
    }

    int? after(Key key) {
      final row = indexOf?.call(key);
      return row == null || row < center ? null : row - center;
    }

    return CustomScrollView(
      controller: widget.controller,
      center: widget.centerKey,
      slivers: [
        if (center > 0)
          SliverPadding(
            padding: sides + EdgeInsets.only(top: padding.top),
            sliver: SliverList(
              delegate: SliverChildBuilderDelegate(
                (context, i) => widget.rowAt(center - 1 - i),
                childCount: center,
                findChildIndexCallback: indexOf == null ? null : before,
              ),
            ),
          ),
        _SliverHold(
          key: widget.centerKey,
          landed: _landed,
          child: SliverPadding(
            padding: sides + EdgeInsets.only(top: center > 0 ? 0 : padding.top, bottom: padding.bottom),
            sliver: SliverList(
              delegate: SliverChildBuilderDelegate(
                (context, i) => i == 0
                    ? _HoldFromEnd(landed: _landed, above: widget.above, child: widget.rowAt(center))
                    : widget.rowAt(center + i),
                childCount: widget.count - center,
                findChildIndexCallback: indexOf == null ? null : after,
              ),
            ),
          ),
        ),
      ],
    );
  }
}

/// What a page landing above added to the run that opens the center, for
/// [_SliverHold] to take off the scroll offset in the layout that grew it.
class _Landed {
  double grew = 0;
}

class _HoldFromEnd extends SingleChildRenderObjectWidget {
  const _HoldFromEnd({required this.landed, required this.above, required super.child});

  final _Landed landed;
  final int above;

  @override
  _RenderHoldFromEnd createRenderObject(BuildContext context) => _RenderHoldFromEnd(landed, above);

  @override
  void updateRenderObject(BuildContext context, _RenderHoldFromEnd renderObject) {
    renderObject
      ..landed = landed
      ..above = above;
  }
}

class _RenderHoldFromEnd extends RenderProxyBox {
  _RenderHoldFromEnd(this.landed, this._above) : _laidAbove = _above;

  _Landed landed;
  int _above;
  int _laidAbove;

  set above(int value) {
    if (value == _above) return;
    _above = value;
    markNeedsLayout();
  }

  @override
  void performLayout() {
    final before = hasSize ? size.height : null;
    super.performLayout();
    final fresh = _above > _laidAbove;
    _laidAbove = _above;
    if (!fresh || before == null) return;
    final grew = size.height - before;
    if (grew > 0) landed.grew += grew;
  }
}

/// The center's sliver: a viewport takes a correction to its offset from a
/// sliver's geometry and lays out again with it.
class _SliverHold extends SingleChildRenderObjectWidget {
  const _SliverHold({required this.landed, required super.child, super.key});

  final _Landed landed;

  @override
  _RenderSliverHold createRenderObject(BuildContext context) => _RenderSliverHold(landed);

  @override
  void updateRenderObject(BuildContext context, _RenderSliverHold renderObject) {
    renderObject.landed = landed;
  }
}

class _RenderSliverHold extends RenderProxySliver {
  _RenderSliverHold(this.landed);

  _Landed landed;

  @override
  void performLayout() {
    super.performLayout();
    final grew = landed.grew;
    landed.grew = 0;
    if (grew > 0) geometry = SliverGeometry(scrollOffsetCorrection: grew);
  }
}

/// A log's offset, able to be put in place by the layout that first has its
/// rows. A jump after that frame leaves the frame itself drawn from the row the
/// lazy list is centred on.
class LogController extends ScrollController {
  ValueGetter<double?>? _open;
  var _opening = false;

  /// The first layout after this puts the log at [offset], or at its end for
  /// null.
  void openAt(ValueGetter<double?> offset) {
    _open = offset;
    _opening = true;
  }

  @override
  ScrollPosition createScrollPosition(ScrollPhysics physics, ScrollContext context, ScrollPosition? oldPosition) =>
      _LogPosition(this, physics: physics, context: context, oldPosition: oldPosition);
}

class _LogPosition extends ScrollPositionWithSingleContext {
  _LogPosition(this.log, {required super.physics, required super.context, super.oldPosition});

  /// A lazy list's length is an estimate until its end is laid out; a viewport
  /// gives up on a position that never agrees.
  static const _tries = 8;

  final LogController log;
  var _tried = 0;

  @override
  bool applyContentDimensions(double minScrollExtent, double maxScrollExtent) {
    if (log._opening) {
      final want = (log._open?.call() ?? maxScrollExtent).clamp(minScrollExtent, math.max(minScrollExtent, maxScrollExtent)).toDouble();
      if ((pixels - want).abs() > 0.5 && _tried++ < _tries) {
        correctPixels(want);
        return false;
      }
      log._opening = false;
    }
    return super.applyContentDimensions(minScrollExtent, maxScrollExtent);
  }
}

/// Whether whoever reads the log above is at its end, for a row about to
/// change its own height. Read, never depended on.
class _Reader extends InheritedWidget {
  const _Reader({required this.atEnd, required super.child});

  final ValueGetter<bool> atEnd;

  static bool scrolledUp(BuildContext context) => context.getInheritedWidgetOfExactType<_Reader>()?.atEnd() == false;

  @override
  bool updateShouldNotify(_Reader old) => false;
}

/// The scroll rule of every conversation (decision J): follow at the end,
/// stay put when scrolled up and say `new below ↓`, rise to your own message,
/// and come back where you left it.
mixin ConversationScroll<T extends StatefulWidget> on State<T> {
  final log = LogController();

  /// The log sticks to its end until the user scrolls away from it, and again
  /// once they scroll back. Decided by what the user did, not by geometry:
  /// the keyboard or a lazy-list estimate moves the end on its own.
  bool follow = true;
  bool newBelow = false;

  /// Set before layout, so the longer log does not snap to its end mid-glide.
  bool gliding = false;

  /// Only the latest glide's end may settle the log: a second send replaces
  /// the first glide, whose future still completes.
  int _glides = 0;

  /// The memory slot for this log; null keeps nothing.
  String? get scrollKey;

  /// The row this log is centered on: the offset is measured from it, so it is
  /// kept with the saved position and the log comes back on the same row.
  String? centerAnchor;

  /// Where the log being opened is centered: the row it was left on when it
  /// was left away from its end, else null for a fresh one.
  String? get savedAnchor {
    final key = scrollKey;
    return key == null || _scrollMemory[key] == null ? null : _anchorMemory[key];
  }

  /// Farther than this from the end, a send jumps there: a long glide over a
  /// lazy list would aim at an estimate.
  static const glideReach = 480.0;

  bool get atBottom {
    if (!log.hasClients) return true;
    final position = log.position;
    return position.maxScrollExtent - position.pixels <= 8;
  }

  /// Measured before new entries are laid out: afterwards the log is longer
  /// and nobody looks at the bottom any more.
  bool get following => follow || atBottom;

  @override
  void initState() {
    super.initState();
    log.addListener(_onScroll);
  }

  @override
  void dispose() {
    log.dispose();
    super.dispose();
  }

  // Saved on every move: by dispose the log has already let go of its position.
  void _onScroll() {
    remember();
    if (newBelow && atBottom) setState(() => newBelow = false);
  }

  void remember() {
    final key = scrollKey;
    if (key == null || !log.hasClients) return;
    _scrollMemory[key] = follow ? null : log.position.pixels;
    _anchorMemory[key] = follow ? null : centerAnchor;
  }

  var _landed = false;

  /// Called as a log is first built with its rows, unless it opens at a
  /// divider: its first frame is already where it was left.
  void openInPlace() {
    if (_landed) return;
    _landed = true;
    final key = scrollKey;
    final saved = key == null ? null : _scrollMemory[key];
    log.openAt(() => saved);
  }

  /// Back where this log was left, or at its end.
  void restoreScroll() {
    final key = scrollKey;
    final saved = key == null ? null : _scrollMemory[key];
    follow = saved == null;
    if (saved == null) {
      toBottom();
    } else {
      settle((_) => saved);
    }
  }

  /// The log changed under the reader. [wasFollowing] is [following] read
  /// before the change was laid out; [glide] rises to it rather than jumping.
  void arrived({required bool wasFollowing, required bool tailChanged, bool glide = false}) {
    if (glide) gliding = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (wasFollowing) {
        toBottom(glide: glide);
      } else if (tailChanged && !newBelow) {
        setState(() => newBelow = true);
      }
    });
  }

  /// Only user scrolls report a direction; [settle]'s jumps stay idle.
  bool _onUserScroll(UserScrollNotification notification) {
    if (notification.depth != 0) return false;
    if (notification.direction == ScrollDirection.idle) {
      follow = atBottom;
      remember();
    } else {
      follow = false;
    }
    return false;
  }

  /// A lazy log re-estimates its length as it is scrolled and as output
  /// streams, which reports new metrics on most frames: one return to the end
  /// is asked for at a time, not one per report.
  bool _endAsked = false;

  /// The keyboard or a re-estimated log moved the end: stay on it.
  bool _onMetrics(ScrollMetricsNotification notification) {
    if (notification.depth == 0 && follow && !gliding && !_endAsked && !atBottom) {
      _endAsked = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _endAsked = false;
        if (mounted && follow && !gliding) toBottom();
      });
    }
    return false;
  }

  /// The log's scrollable, listened to for what the user and the keyboard do.
  Widget followed(Widget scrollable) => _Reader(
    atEnd: () => following,
    child: NotificationListener<ScrollMetricsNotification>(
      onNotification: _onMetrics,
      child: NotificationListener<UserScrollNotification>(onNotification: _onUserScroll, child: scrollable),
    ),
  );

  /// The settle that is running; a newer one replaces it, so the chains that
  /// repeated asks start do not pile up frames.
  int _settles = 0;

  /// A lazy list's length is an estimate until the rows near the target are
  /// laid out; jump again each frame until the target holds.
  void settle(
    double Function(ScrollPosition position) target, {
    int round = 0,
    int? chain,
    VoidCallback? onSettled,
  }) {
    if (!mounted || !log.hasClients) return;
    final id = chain ?? ++_settles;
    if (id != _settles) return;
    final position = log.position;
    double reach(ScrollPosition at) => target(at).clamp(at.minScrollExtent, math.max(at.minScrollExtent, at.maxScrollExtent));
    final want = reach(position);
    if ((position.pixels - want).abs() > 0.5) position.jumpTo(want);
    if (round >= 20) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !log.hasClients || id != _settles) return;
      final next = log.position;
      if ((next.pixels - reach(next)).abs() <= 0.5) {
        onSettled?.call();
      } else {
        settle(target, round: round + 1, chain: id, onSettled: onSettled);
      }
    });
    WidgetsBinding.instance.scheduleFrame();
  }

  /// Decision AH: the view opens with [divider] at the top. Until its row is
  /// laid out the divider has no offset, so the jump aims at where the row
  /// [index] of [count] should be and [settle] takes it from there.
  void openAtDivider(GlobalKey divider, {int index = 0, int count = 0}) {
    follow = false;
    settle((position) => _revealOffset(divider, position, index: index, count: count), onSettled: () {
      if (!mounted) return;
      final more = !atBottom;
      if (more != newBelow) setState(() => newBelow = more);
      follow = !more;
    });
  }

  static double _revealOffset(
    GlobalKey row,
    ScrollPosition position, {
    required int index,
    required int count,
    double alignment = 0,
  }) {
    final box = row.currentContext?.findRenderObject();
    if (box is RenderBox) return RenderAbstractViewport.of(box).getOffsetToReveal(box, alignment).offset;
    // Not laid out: aim where the row would be were every row the average one
    // (the end, with no row to aim at).
    if (count <= 0) return position.maxScrollExtent;
    final length = position.maxScrollExtent - position.minScrollExtent + position.viewportDimension;
    return position.minScrollExtent + length * index / count - position.viewportDimension * alignment;
  }

  /// With [glide], the end is near and you just sent: get there over
  /// [AtMotion.tEnter] rather than in one frame.
  void toBottom({bool glide = false}) {
    follow = true;
    if (newBelow) setState(() => newBelow = false);
    final position = log.hasClients ? log.position : null;
    if (glide && position != null && position.maxScrollExtent - position.pixels <= glideReach) {
      final id = ++_glides;
      unawaited(
        position.animateTo(position.maxScrollExtent, duration: AtMotion.tEnter, curve: AtMotion.easeOut).whenComplete(
          () {
            if (id != _glides) return;
            gliding = false;
            // A finger on the log stops the glide and keeps its place.
            if (mounted && follow) toBottom();
          },
        ),
      );
      return;
    }
    gliding = false;
    settle((position) => position.maxScrollExtent);
  }

  /// The log with `new below ↓` over its foot while there is more below.
  Widget withNewBelow(Widget logView, {double bottomOffset = 12}) => Stack(
    children: [
      Positioned.fill(child: logView),
      Align(
        alignment: Alignment.bottomCenter,
        child: Padding(
          padding: EdgeInsets.only(bottom: bottomOffset),
          child: _RiseOut(
            shown: newBelow,
            child: Pressable(
              onTap: toBottom,
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                decoration: BoxDecoration(
                  color: AtColors.ink,
                  borderRadius: BorderRadius.circular(AtGlassRadii.pill),
                  boxShadow: AtGlassTokens.ambientShadow(elevated: false),
                ),
                child: Text('new below ↓', style: AtText.label.copyWith(color: AtColors.paper)),
              ),
            ),
          ),
        ),
      ),
    ],
  );
}

/// `new below ↓` (decision BS): comes up 8px over [AtMotion.tEnter] and goes
/// back down the way it came over [AtMotion.tExit]. Gone once it has left.
class _RiseOut extends StatefulWidget {
  const _RiseOut({required this.shown, required this.child});

  final bool shown;
  final Widget child;

  @override
  State<_RiseOut> createState() => _RiseOutState();
}

class _RiseOutState extends State<_RiseOut> with SingleTickerProviderStateMixin {
  late final _run = AnimationController(vsync: this, duration: AtMotion.tEnter, reverseDuration: AtMotion.tExit)
    ..addStatusListener((status) {
      if (status.isDismissed && mounted) setState(() {});
    });
  late final _curve = CurvedAnimation(
    parent: _run,
    curve: AtMotion.easeOut,
    reverseCurve: const FlippedCurve(AtMotion.easeIn),
  );

  @override
  void initState() {
    super.initState();
    if (widget.shown) _run.value = 1;
  }

  @override
  void didUpdateWidget(_RiseOut oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.shown == oldWidget.shown) return;
    if (MediaQuery.disableAnimationsOf(context)) {
      _run.value = widget.shown ? 1 : 0;
    } else if (widget.shown) {
      unawaited(_run.forward());
    } else {
      unawaited(_run.reverse());
    }
  }

  @override
  void dispose() {
    _curve.dispose();
    _run.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!widget.shown && _run.isDismissed) return const SizedBox.shrink();
    return ExcludeFocus(excluding: !widget.shown, child: IgnorePointer(
      ignoring: !widget.shown,
      child: AnimatedBuilder(
        animation: _curve,
        builder: (context, child) => Opacity(
          opacity: _curve.value,
          child: Transform.translate(offset: Offset(0, 8 * (1 - _curve.value)), child: child),
        ),
        child: widget.child,
      ),
    ));
  }
}

/// Decision O's link under a folded text: `+ N more lines`, `show less` once
/// open. Zen folds a long reply with it and a thread its long description
/// (decision BL).
class FoldLink extends StatelessWidget {
  const FoldLink({required this.open, required this.more, required this.onTap, super.key});

  final bool open;

  /// The lines the fold hides, counted from the drawn text.
  final int more;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => SelectionContainer.disabled(
    child: Semantics(
      button: true,
      expanded: open,
      child: Pressable(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.only(top: 10),
          child: SizedBox(
            height: 44,
            child: Align(
              alignment: Alignment.centerLeft,
              child: Text(
                open ? 'show less' : '+ $more more lines',
                style: AtText.label.copyWith(color: AtColors.ink, decoration: TextDecoration.underline),
              ),
            ),
          ),
        ),
      ),
    ),
  );
}

/// An agent's reply, folded past 12 lines once a newer one follows it
/// (decision O). Zen and a goal's conversation draw replies with this.
class ReplyText extends StatefulWidget {
  const ReplyText({required this.text, required this.foldable, this.media = const [], super.key});

  final String text;
  final bool foldable;
  final List<Media> media;

  @override
  State<ReplyText> createState() => _ReplyTextState();
}

class _ReplyTextState extends State<ReplyText> {
  bool _open = false;

  /// A newer reply came while you were scrolled up. Folding then would move
  /// what you read (decision J), so this one stays whole until its row is
  /// built again.
  bool _held = false;

  static const _capLines = 12;

  @override
  void didUpdateWidget(ReplyText old) {
    super.didUpdateWidget(old);
    // A row that now draws other words starts afresh.
    if (!widget.foldable || !widget.text.startsWith(old.text)) {
      _held = false;
    } else if (!old.foldable) {
      _held = _Reader.scrolledUp(context);
    }
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      // Only a foldable reply is measured: the one streaming at the end
      // never folds, and measuring it laid its text out on every update.
      final scaler = MediaQuery.textScalerOf(context);
      final foldable = widget.foldable && !_held;
      final lines = foldable ? estimateMarkdownLines(widget.text, constraints.maxWidth, scaler) : 0;
      final long = foldable && lines > _capLines + 3;
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (long && !_open)
            ConstrainedBox(
              constraints: BoxConstraints(maxHeight: scaler.scale(AtType.textBody) * AtType.leadingBody * _capLines),
              // Laid out whole and cut here: a column squeezed into the fold would report an overflow.
              child: ClipRect(
                child: OverflowBox(
                  alignment: Alignment.topLeft,
                  fit: OverflowBoxFit.deferToChild,
                  maxHeight: double.infinity,
                  child: MarkdownView(widget.text),
                ),
              ),
            )
          else if (widget.text.isNotEmpty)
            MarkdownView(widget.text),
          if (long) FoldLink(open: _open, more: lines - _capLines, onTap: () => setState(() => _open = !_open)),
          if (widget.media.isNotEmpty) ReplyMedia(media: widget.media, hasText: widget.text.trim().isNotEmpty),
        ],
      );
    },
  );
}

/// `since you left · 52 min` between two hairlines, where catching up starts
/// (decisions AH, BK). A divider, not a card.
class SinceLine extends StatelessWidget {
  const SinceLine({required this.ago, super.key});

  final String? ago;

  @override
  Widget build(BuildContext context) {
    final ago = this.ago;
    return Padding(
      padding: const EdgeInsets.only(top: 18),
      child: Semantics(
        excludeSemantics: true,
        label: ago == null ? 'Since you left' : 'Since you left, $ago ago',
        child: RuledLabel(ago == null ? 'since you left' : 'since you left · $ago'),
      ),
    );
  }
}

/// A divider's words between two hairlines. Words too long for the line wrap,
/// the rules keeping a stub each, so a time is never cut off.
class RuledLabel extends StatelessWidget {
  const RuledLabel(this.text, {super.key});

  static const _stub = 16.0;
  static const _gap = 10.0;

  final String text;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, box) => Row(
      children: [
        const Expanded(child: Rule()),
        ConstrainedBox(
          constraints: BoxConstraints(maxWidth: math.max(0, box.maxWidth - 2 * _stub)),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: _gap),
            child: Lbl(text, maxLines: 2, align: TextAlign.center),
          ),
        ),
        const Expanded(child: Rule()),
      ],
    ),
  );
}

/// Decision AN's `connected`: once the link comes back the line stays a
/// moment before it goes. [showing] is true while the line is drawn.
class ConnectionBeat {
  ConnectionBeat(this._changed);

  final VoidCallback _changed;
  bool _back = false;
  Timer? _timer;

  bool showing(Connection connection) => connection != Connection.live || _back;

  void note(Connection before, Connection now) {
    final dropped = before == Connection.reconnecting || before == Connection.offline;
    if (now == Connection.live && dropped) {
      _timer?.cancel();
      _back = true;
      _timer = Timer(ConnectionLine.backFor, () {
        _back = false;
        _changed();
      });
    } else if (now != Connection.live && _back) {
      _timer?.cancel();
      _back = false;
    }
  }

  void dispose() => _timer?.cancel();
}

/// A message you sent draws as sent at once (decision 75); only one the host
/// has not shown [after] after it left says "sending", and one still not
/// shown [stuckAfter] after it left offers Send again and Delete (decision
/// CF). Each one's wait is a timer set when a screen first draws it, so the
/// clock is read once per message, never per frame; it notifies when one
/// turns slow or stuck, so only the blocks on their way redraw, not the log
/// (docs/workloop/PERFORMANCE.md).
class SlowSends extends ChangeNotifier {
  static const after = Duration(seconds: 2);
  static const stuckAfter = Duration(seconds: 5);

  late final _slow = _Waits(after, notifyListeners);
  late final _stuck = _Waits(stuckAfter, notifyListeners);

  /// Whether mutation [id], sent at [at] (Unix seconds, the phone's clock),
  /// has waited long enough to say so. One with no time known says so at once.
  bool slow(int id, int? at) => _slow.passed(id, at);

  /// Whether it has waited long enough to offer its options.
  bool stuck(int id, int? at) => _stuck.passed(id, at);

  /// Forgets every message but [pending], the ones still on their way.
  void keep(Set<int> pending) {
    _slow.keep(pending);
    _stuck.keep(pending);
  }

  @override
  void dispose() {
    _slow.dispose();
    _stuck.dispose();
    super.dispose();
  }
}

/// One wait of [SlowSends]: which messages have been out for [after].
class _Waits {
  _Waits(this.after, this.onPassed);

  final Duration after;
  final VoidCallback onPassed;
  final _waiting = <int, Timer>{};
  final _passed = <int>{};

  bool passed(int id, int? at) {
    if (_passed.contains(id)) return true;
    if (_waiting.containsKey(id)) return false;
    // [at] is whole seconds: one sent this second can read up to 1 s old.
    const grain = Duration(seconds: 1);
    final waited = at == null
        ? after + grain
        : DateTime.now().difference(DateTime.fromMillisecondsSinceEpoch(at * 1000));
    if (waited >= after + grain) {
      _passed.add(id);
      return true;
    }
    _waiting[id] = Timer(waited < grain ? after : after + grain - waited, () {
      _waiting.remove(id);
      _passed.add(id);
      onPassed();
    });
    return false;
  }

  void keep(Set<int> pending) {
    _passed.removeWhere((id) => !pending.contains(id));
    _waiting.removeWhere((id, timer) {
      if (pending.contains(id)) return false;
      timer.cancel();
      return true;
    });
  }

  void dispose() {
    for (final timer in _waiting.values) {
      timer.cancel();
    }
  }
}

/// The connection line above a conversation's box, or null while it is live.
Widget? connectionLineFor(AppState state, ConnectionBeat beat, VoidCallback onRetry) {
  if (!beat.showing(state.connection)) return null;
  return Padding(
    padding: const EdgeInsets.fromLTRB(AtSpace.edgeInput, 6, AtSpace.edgeInput, 0),
    child: ConnectionLine(connection: state.connection, nextTry: state.nextTry, onRetry: onRetry),
  );
}

/// The page before what a log holds did not come (decision BN).
class OlderFailedLine extends StatelessWidget {
  const OlderFailedLine({required this.onRetry, super.key});

  final VoidCallback? onRetry;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(top: 11),
        child: Row(
          children: [
            Flexible(child: Text("earlier messages didn't load · ", style: AtText.monoSmall.copyWith(color: AtColors.mu))),
            const SizedBox(width: 8),
            AtButton(label: 'retry', small: true, expand: false, look: ButtonLook.ghost, onPressed: onRetry),
          ],
        ),
      );
}

/// The shortest sideways swipe on the box that slides its tray (the design's).
const boxSwipe = 24.0;

/// The box kept a message that never left the phone; this says why.
const unsentNote = Lbl('// not sent · text kept');

/// `you`, then `answered` once it answered a question, then the time.
String youLabel(BuildContext context, {int? at, bool answered = false}) {
  final time = at == null
      ? ''
      : ' · ${TimeOfDay.fromDateTime(DateTime.fromMillisecondsSinceEpoch(at * 1000)).format(context)}';
  return 'you${answered ? ' · answered' : ''}$time';
}

/// The label of a message still [Delivery.sending], drawn filled as sent
/// (decision 75): what the host's row will read, until [slow], or while its
/// media uploads (which wins over [stuck], decision CF).
String sendingLabel(
  BuildContext context, {
  required int? at,
  required bool slow,
  required bool stuck,
  required bool uploading,
  required double uploaded,
}) {
  if (uploading) return 'you · sending ${(uploaded * 100).floor()}%';
  if (stuck) return 'you · still sending · tap for options';
  if (slow) return 'you · sending …';
  return youLabel(context, at: at);
}

/// Your message: the ink block (decision N). One on its way is ink from the
/// tap (decision 75); one that failed or may not have arrived is outlined,
/// not filled.
class YouBlock extends StatelessWidget {
  const YouBlock({
    required this.label,
    required this.text,
    required this.outlined,
    this.media = const [],
    this.onTap,
    this.onLongPress,
    this.actions,
    this.inkFrom,
    this.onInked,
    this.onArrived,
    super.key,
  });

  final String label;
  final String text;
  final bool outlined;

  /// Above the text, the full frame when alone.
  final List<Media> media;
  final VoidCallback? onTap;

  /// Holding it: a failed or unconfirmed message's sheet (decision CF).
  final VoidCallback? onLongPress;

  /// What a screen reader can do with a message that will not finish
  /// sending: the same two rows the sheet has.
  final SendActions? actions;

  /// It just left or was just taken: ink sweeps over its outline from the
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
        : PlayOnce(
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
                              child: ClipRect(clipper: InkWipe(progress), child: face),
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
      child: LayoutBuilder(
        builder: (context, box) {
          final cap = math.min(box.maxWidth * 0.78, AtSizes.msgYouMax);
          return Align(
            alignment: Alignment.centerRight,
            child: ConstrainedBox(
              constraints: BoxConstraints(maxWidth: cap),
              child: content,
            ),
          );
        },
      ),
    );
    final arrived = onArrived;
    final shown = arrived == null
        ? block
        : PlayOnce(
            onDone: arrived,
            build: (progress) => FadeTransition(opacity: progress, child: block),
          );
    final tap = onTap;
    if (tap == null) return shown;
    final pressable = Pressable(onTap: tap, onLongPress: onLongPress, child: shown);
    final actions = this.actions;
    if (actions == null) return pressable;
    return Semantics(
      customSemanticsActions: {
        const CustomSemanticsAction(label: SendActions.againLabel): actions.again,
        const CustomSemanticsAction(label: SendActions.deleteLabel): actions.delete,
      },
      child: pressable,
    );
  }

  /// The outline is drawn over the box, not around it, so the message keeps
  /// its size when it turns ink.
  Widget _face({required bool outlined, required String label}) {
    const radius = BorderRadius.only(
      topLeft: Radius.circular(AtGlassRadii.card),
      topRight: Radius.circular(AtGlassRadii.card),
      bottomLeft: Radius.circular(AtGlassRadii.card),
      bottomRight: Radius.circular(6),
    );
    return Container(
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 14),
      decoration: outlined ? null : BoxDecoration(color: AtColors.ink, borderRadius: radius),
      foregroundDecoration: outlined
          ? BoxDecoration(border: Border.all(color: AtColors.ink), borderRadius: radius)
          : null,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(label, style: AtText.label.copyWith(color: outlined ? AtColors.mu : AtColors.muInv)),
          const SizedBox(height: 6),
          if (media.isNotEmpty) MessageMedia(media: media),
          if (media.isNotEmpty && text.isNotEmpty) const SizedBox(height: 10),
          if (text.isNotEmpty) _withCommand(text, AtText.body.copyWith(color: outlined ? AtColors.ink : AtColors.paper)),
        ],
      ),
    );
  }
}

/// Under your message to a worker (decision CN): `hermes 01 was told`, or that
/// it wasn't, where a tap tells it again. The worker is sent nothing.
class LeadHeardLine extends StatelessWidget {
  const LeadHeardLine({required this.heard, required this.onRetry, super.key});

  final LeadHeard heard;

  /// Null while there is no link to ask over.
  final VoidCallback? onRetry;

  @override
  Widget build(BuildContext context) {
    if (!heard.failed) {
      return Padding(
        padding: const EdgeInsets.only(top: AtSpace.space2),
        child: Align(alignment: Alignment.centerRight, child: Lbl('${heard.lead} was told', maxLines: 2)),
      );
    }
    final words = "${heard.lead} wasn't told · retry";
    return Align(
      alignment: Alignment.centerRight,
      // Its own press, never part of a selection over the log.
      child: SelectionContainer.disabled(
        child: Semantics(
          container: true,
          button: true,
          enabled: onRetry != null,
          label: words,
          onTap: onRetry,
          excludeSemantics: true,
          child: FocusRing(
            onActivate: onRetry,
            child: Pressable(
              onTap: onRetry,
              child: ConstrainedBox(
                constraints: const BoxConstraints(minHeight: AtSizes.hit),
                child: Align(widthFactor: 1, heightFactor: 1, child: Lbl(words, maxLines: 2, color: AtColors.ink)),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// The photos and videos an agent's reply names, drawn as a sent message's are
/// (decision BF) and 10px under the reply's text, in zen and in a goal
/// alike. They are not part of the text, so a folded reply keeps them.
class ReplyMedia extends StatelessWidget {
  const ReplyMedia({required this.media, required this.hasText, super.key});

  final List<Media> media;
  final bool hasText;

  @override
  Widget build(BuildContext context) => Padding(
        padding: EdgeInsets.only(top: hasText ? 10 : 0),
        child: Align(
          alignment: Alignment.centerLeft,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: AtSizes.msgYouMax),
            child: MessageMedia(media: media),
          ),
        ),
      );
}

/// Plays [build]'s progress once. [onDone] also runs when it leaves the
/// screen early, so it comes back finished instead of playing again.
class PlayOnce extends StatefulWidget {
  const PlayOnce({required this.build, this.onDone, super.key});

  final Widget Function(Animation<double> progress) build;
  final VoidCallback? onDone;

  @override
  State<PlayOnce> createState() => _PlayOnceState();
}

class _PlayOnceState extends State<PlayOnce> with SingleTickerProviderStateMixin {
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

/// The ink's edge, moving in from the right.
class InkWipe extends CustomClipper<Rect> {
  InkWipe(this.progress) : super(reclip: progress);

  final Animation<double> progress;

  @override
  Rect getClip(Size size) => Rect.fromLTRB(size.width * (1 - progress.value), 0, size.width, size.height);

  @override
  bool shouldReclip(InkWipe oldClipper) => oldClipper.progress != progress;
}

final _leadingCommand = RegExp(r'^/\S+');

/// A message that starts with a slash command shows the command in mono.
Widget _withCommand(String text, TextStyle style) {
  final command = _leadingCommand.firstMatch(text);
  return InlineText(
    style: style,
    runs: [
      if (command != null)
        InlineRun(
          command.group(0)!,
          style: AtText.mono.copyWith(fontSize: (style.fontSize ?? AtType.textBody) * 0.88, color: style.color),
        ),
      ...linkRuns(command == null ? text : text.substring(command.end)),
    ],
  );
}
