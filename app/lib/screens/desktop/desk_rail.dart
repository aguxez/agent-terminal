/// The desk's rail (decision CQ): Home's rows, the open workspace's goals under
/// its row, and an edge that drags it between marks and full.
library;

import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/physics.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../design/focus_ring.dart';
import '../../design/glass.dart';
import '../../design/style.dart';
import '../../design/tokens.dart';
import '../../proto/messages.dart';
import '../../state/app_state.dart';
import '../../state/derive.dart';
import '../../state/workspace_goals.dart';
import 'desk_model.dart';
import 'desk_physics.dart';

/// Puts a tooltip on [child]; `side` asks for it beside rather than below.
typedef DeskTipWrap = Widget Function(Widget child, {String? tip, String? tip2, String? keys, bool side});

typedef _Ask = ({WorkspaceGoal goal, WaitingQuestion question});

const _none = Color(0x00000000);

class DeskRail extends StatefulWidget {
  const DeskRail({
    required this.state,
    required this.selectedWorkspaceId,
    required this.openPane,
    required this.collapsed,
    required this.width,
    required this.focusedItemKey,
    required this.onSelectWorkspace,
    required this.onOpenGoal,
    required this.onOpenOldestAsk,
    required this.onSearch,
    required this.onToggleRail,
    required this.onNextNeed,
    required this.onOpenKeys,
    required this.onOpenSettings,
    required this.onSessionMenu,
    required this.onWorkspaceContextMenu,
    required this.onGoalContextMenu,
    this.onDragRailStart,
    this.onDragRailWidth,
    this.onDragRailEnd,
    this.wrapTip,
    super.key,
  });

  /// The names [focusedItemKey] takes.
  static String workspaceKey(String workspaceId) => 'ws-$workspaceId';
  static String askKey(String workspaceId) => 'need-$workspaceId';
  static String goalKey(String workspaceId, String goalId) => 'goal-$workspaceId-$goalId';
  static String moreKey(String workspaceId) => 'more-$workspaceId';

  final AppState state;
  final String? selectedWorkspaceId;
  final DeskPane? openPane;
  final bool collapsed;

  /// The width at rest; a drag of the edge takes over until it lands.
  final double width;
  final String? focusedItemKey;

  final ValueChanged<String> onSelectWorkspace;
  final void Function(String workspaceId, String goalId, {required bool pointer}) onOpenGoal;
  final void Function(String workspaceId, String goalId, String task, {required bool pointer}) onOpenOldestAsk;
  final void Function({String initialQuery}) onSearch;
  final VoidCallback onToggleRail;
  final void Function({required bool pointer}) onNextNeed;
  final VoidCallback onOpenKeys;
  final void Function({required bool pointer}) onOpenSettings;
  final void Function(Rect anchor, {required bool fromKeyboard}) onSessionMenu;
  final void Function(Workspace workspace, Offset globalPos, {required bool fromKeyboard}) onWorkspaceContextMenu;
  final void Function(Workspace workspace, WorkspaceGoal goal, Offset globalPos, {required bool fromKeyboard})
      onGoalContextMenu;
  final VoidCallback? onDragRailStart;

  /// Every width the edge passes through, under the pointer and on the spring.
  final ValueChanged<double>? onDragRailWidth;

  /// Where the edge landed.
  final void Function({required bool collapsed})? onDragRailEnd;
  final DeskTipWrap? wrapTip;

  @override
  State<DeskRail> createState() => _DeskRailState();
}

class _DeskRailState extends State<DeskRail> with SingleTickerProviderStateMixin {
  final _scroll = ScrollController();
  final _focused = GlobalKey();
  late final AnimationController _spring = AnimationController.unbounded(
    vsync: this,
    animationBehavior: AnimationBehavior.preserve,
  )..addListener(() => _setLive(_spring.value));

  double? _live;
  int? _pointer;
  double _fromX = 0;
  double _fromWidth = 0;
  bool _moved = false;
  bool _caught = false;
  var _velocity = DeskVelocity();

  @override
  void didUpdateWidget(DeskRail old) {
    super.didUpdateWidget(old);
    if (old.focusedItemKey == widget.focusedItemKey || widget.focusedItemKey == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final context = _focused.currentContext;
      if (context != null && context.mounted) {
        Scrollable.ensureVisible(context, alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtEnd);
        Scrollable.ensureVisible(context, alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtStart);
      }
    });
  }

  @override
  void dispose() {
    _spring.dispose();
    _scroll.dispose();
    super.dispose();
  }

  void _setLive(double width) {
    setState(() => _live = width);
    widget.onDragRailWidth?.call(width);
  }

  void _down(PointerDownEvent event) {
    if (_pointer != null || event.buttons != kPrimaryButton) return;
    _caught = _spring.isAnimating;
    _spring.stop();
    _pointer = event.pointer;
    _fromX = event.position.dx;
    _fromWidth = _live ?? widget.width;
    _moved = false;
    _velocity = DeskVelocity()..add(event.timeStamp, event.position.dx);
  }

  void _move(PointerMoveEvent event) {
    if (event.pointer != _pointer) return;
    _velocity.add(event.timeStamp, event.position.dx);
    if (!_moved) {
      if ((event.position.dx - _fromX).abs() <= 2) return;
      _moved = true;
      widget.onDragRailStart?.call();
    }
    final want = _fromWidth + event.position.dx - _fromX;
    _setLive(want > deskRailMax
        ? deskRailMax + deskRubber(want - deskRailMax, 80)
        : want < deskRailMin
            ? deskRailMin - deskRubber(deskRailMin - want, 40)
            : want);
  }

  void _up(PointerEvent event) {
    if (event.pointer != _pointer) return;
    _pointer = null;
    if (!_moved && !_caught) return;
    final from = _live ?? widget.width;
    final velocity = _moved ? _velocity.at(event.timeStamp) : 0.0;
    final open = deskRailSnapsOpen(width: from, velocity: velocity);
    final to = open ? deskRailMax : deskRailMin;
    void landed() {
      _setLive(to);
      setState(() => _live = null);
      widget.onDragRailEnd?.call(collapsed: !open);
    }

    if (MediaQuery.disableAnimationsOf(context)) {
      landed();
      return;
    }
    _spring.value = from;
    _spring
        .animateWith(SpringSimulation(deskSpring, from, to, velocity, tolerance: deskTolerance))
        .then((_) => landed());
  }

  Widget _tip(Widget child, {String? tip, String? tip2, String? keys, bool side = false}) =>
      widget.wrapTip?.call(child, tip: tip, tip2: tip2, keys: keys, side: side) ?? child;

  String get _searchKeys =>
      defaultTargetPlatform == TargetPlatform.macOS || defaultTargetPlatform == TargetPlatform.iOS ? '⌘ K' : 'Ctrl K';

  @override
  Widget build(BuildContext context) {
    final width = _live ?? widget.width;
    final mini = _live == null ? widget.collapsed : width < deskRailMid;
    final models = {for (final workspace in widget.state.workspaces) workspace.id: workspaceModel(widget.state, workspace.id)};
    // Workspaces sharing a channel list the same goals.
    final waiting = {
      for (final workspace in widget.state.workspaces)
        for (final goal in models[workspace.id]!.needsYou)
          for (final question in goal.questions) (workspace.channel?.id, goal.id, question.task),
    }.length;
    final innerMin = deskRailMin - 14;
    final innerWidth = math.max(innerMin, width - 14);
    return SizedBox(
      width: width,
      child: Stack(
        children: [
          Positioned.fill(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(10, 12, 4, 12),
              child: AtGlass(
                borderRadius: AtGlassRadii.chrome,
                // Pulled past its narrowest, the rail is cut rather than squeezed.
                child: ClipRect(
                  child: OverflowBox(
                    alignment: Alignment.topLeft,
                    minWidth: innerWidth,
                    maxWidth: innerWidth,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        _header(mini),
                        _search(mini),
                        if (!mini)
                          const Padding(
                            padding: EdgeInsets.fromLTRB(AtSpace.space4, AtSpace.space1, AtSpace.space4, AtSpace.space1),
                            child: Lbl('// workspaces'),
                          ),
                        Expanded(child: _rows(mini, models)),
                        _foot(mini, waiting),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
          Positioned(
            top: 0,
            bottom: 0,
            right: 0,
            width: 9,
            child: _tip(
              _Hover(
                cursor: SystemMouseCursors.resizeLeftRight,
                builder: (hovered) => GestureDetector(
                  key: const Key('desk-rail-edge'),
                  behavior: HitTestBehavior.opaque,
                  onDoubleTap: widget.onToggleRail,
                  child: Listener(
                    behavior: HitTestBehavior.opaque,
                    onPointerDown: _down,
                    onPointerMove: _move,
                    onPointerUp: _up,
                    onPointerCancel: _up,
                    child: Align(
                      alignment: Alignment.centerRight,
                      child: Container(
                        width: 1,
                        color: _pointer != null ? AtColors.ink : (hovered ? AtColors.mu : _none),
                      ),
                    ),
                  ),
                ),
              ),
              tip: 'Drag to collapse or expand',
              keys: '[',
              side: true,
            ),
          ),
        ],
      ),
    );
  }

  Widget _header(bool mini) {
    final collapse = _tip(
      DeskIconButton(
        key: const Key('desk-rail-toggle'),
        label: mini ? 'Expand the rail' : 'Collapse the rail',
        shape: DeskShape.rail,
        onPressed: ({required pointer}) => widget.onToggleRail(),
      ),
      tip: mini ? 'Expand rail' : 'Collapse rail',
      keys: '[',
      side: mini,
    );
    if (mini) {
      return Padding(
        padding: const EdgeInsets.only(top: AtSpace.space3, bottom: AtSpace.space2),
        child: Center(child: collapse),
      );
    }
    final host = Lbl('// ${widget.state.host}', color: AtColors.accText, size: AtType.textMono);
    final session = Lbl('[ ${widget.state.session} ]', color: AtColors.accText, size: AtType.textMono);
    return Padding(
      padding: const EdgeInsets.fromLTRB(AtSpace.space3, AtSpace.space3, AtSpace.space2, AtSpace.space2),
      child: Row(
        children: [
          Expanded(
            child: Builder(
              builder: (context) {
                void open({required bool fromKeyboard}) {
                  final box = context.findRenderObject()! as RenderBox;
                  widget.onSessionMenu(box.localToGlobal(Offset.zero) & box.size, fromKeyboard: fromKeyboard);
                }

                return _tip(
                  _Act(
                    key: const Key('desk-session'),
                    label: 'Session ${widget.state.session} on ${widget.state.host}',
                    onTap: () => open(fromKeyboard: false),
                    onKeyboard: () => open(fromKeyboard: true),
                    builder: (hovered) => Container(
                      constraints: const BoxConstraints(minHeight: 36),
                      decoration: BoxDecoration(
                        color: hovered ? AtColors.tile : AtGlassTokens.tonalWell(),
                        borderRadius: BorderRadius.circular(AtGlassRadii.pill),
                        border: Border.all(color: AtGlassTokens.border()),
                      ),
                      padding: const EdgeInsets.symmetric(horizontal: AtSpace.space3),
                      child: Row(
                        children: [
                          Flexible(child: host),
                          const SizedBox(width: AtSpace.space2),
                          Flexible(child: session),
                        ],
                      ),
                    ),
                  ),
                  tip: 'Session',
                );
              },
            ),
          ),
          const SizedBox(width: AtSpace.space1),
          collapse,
        ],
      ),
    );
  }

  Widget _search(bool mini) {
    final button = _tip(
      _Act(
        key: const Key('desk-search'),
        label: 'Search workspaces, goals and agents',
        onTap: widget.onSearch,
        builder: (hovered) {
          final color = hovered ? AtColors.ink : AtColors.mu;
          return Container(
            width: mini ? 40 : null,
            height: 40,
            decoration: BoxDecoration(
              color: hovered ? AtColors.tile : AtGlassTokens.tonalWell(),
              borderRadius: BorderRadius.circular(AtGlassRadii.pill),
              border: Border.all(color: hovered ? AtColors.mu : AtGlassTokens.border()),
            ),
            padding: mini ? null : const EdgeInsets.only(left: AtSpace.space3, right: AtSpace.space2),
            child: mini
                ? Center(child: DeskGlyph(DeskShape.search, size: 16, color: color))
                : Row(
                    children: [
                      DeskGlyph(DeskShape.search, size: 16, color: color),
                      const SizedBox(width: AtSpace.space2),
                      Expanded(
                        child: Text('Search', maxLines: 1, overflow: TextOverflow.ellipsis, style: AtText.small.copyWith(color: color)),
                      ),
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
                        decoration: BoxDecoration(
                          color: AtColors.paper,
                          borderRadius: BorderRadius.circular(6),
                          border: Border.all(color: AtGlassTokens.border()),
                        ),
                        child: Lbl(_searchKeys),
                      ),
                    ],
                  ),
          );
        },
      ),
      tip: 'Search',
      keys: _searchKeys,
      side: mini,
    );
    return Padding(
      padding: EdgeInsets.fromLTRB(mini ? AtSpace.space1 : AtSpace.space2, 0, mini ? AtSpace.space1 : AtSpace.space2, AtSpace.space2),
      child: mini ? Center(child: button) : button,
    );
  }

  Widget _rows(bool mini, Map<String, WorkspaceModel> models) {
    final workspaces = widget.state.workspaces;
    if (workspaces.isEmpty) {
      // Before the first fleet, none is not yet a fact.
      if (!widget.state.fleetKnown || mini) return const SizedBox.shrink();
      return Align(
        alignment: Alignment.topLeft,
        child: Padding(
          padding: const EdgeInsets.all(AtSpace.space4),
          child: Lbl('// no workspaces on [ ${widget.state.session} ]', maxLines: null),
        ),
      );
    }
    return RawScrollbar(
      controller: _scroll,
      thumbColor: AtColors.line,
      thickness: 6,
      child: ScrollConfiguration(
        behavior: ScrollConfiguration.of(context).copyWith(scrollbars: false),
        child: ListView.builder(
          controller: _scroll,
          padding: EdgeInsets.symmetric(horizontal: mini ? 2 : AtSpace.space2, vertical: AtSpace.space1),
          itemCount: workspaces.length,
          itemBuilder: (context, index) {
            final workspace = workspaces[index];
            return _workspace(workspace, models[workspace.id]!, mini);
          },
        ),
      ),
    );
  }

  Widget _marked(String key, Widget child) {
    if (widget.focusedItemKey != key) return child;
    return DecoratedBox(
      key: _focused,
      position: DecorationPosition.foreground,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(AtGlassRadii.control),
        border: Border.all(color: AtColors.ink, width: 2),
      ),
      child: child,
    );
  }

  Widget _workspace(Workspace workspace, WorkspaceModel model, bool mini) {
    final asks = <_Ask>[
      for (final goal in model.needsYou)
        for (final question in goal.questions) (goal: goal, question: question),
    ];
    final oldest = asks.fold<_Ask?>(null, (best, ask) {
      if (best == null) return ask;
      final at = ask.question.at;
      final bestAt = best.question.at;
      return at != null && (bestAt == null || at < bestAt) ? ask : best;
    });
    final working = model.working.where((goal) => goal.row.state == GoalRowState.working).length;
    final shells = model.shells == 0 ? '' : ' · ${model.shells} ${model.shells == 1 ? 'shell' : 'shells'}';
    final words = oldest == null ? null : titleAndDetail(channelText(widget.state, oldest.question.text)).$1;
    final line = oldest == null
        ? '${working == 0 ? 'resting' : '$working ${working == 1 ? 'goal' : 'goals'} working'}$shells'
        : '#${oldest.goal.id} · $words';
    final said = oldest != null
        ? 'needs you: goal ${oldest.goal.id}'
        : (working == 0 ? 'resting' : '$working ${working == 1 ? 'goal' : 'goals'} working');
    final selected = workspace.id == widget.selectedWorkspaceId;
    final quiet = oldest == null && working == 0;
    final agents = model.agents.length;
    final name = Text(
      workspace.label,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: AtText.ui.copyWith(color: quiet ? AtColors.mu : AtColors.ink),
    );

    void menu(Offset at, {required bool fromKeyboard}) =>
        widget.onWorkspaceContextMenu(workspace, at, fromKeyboard: fromKeyboard);

    final go = _marked(
      DeskRail.workspaceKey(workspace.id),
      Builder(
        builder: (context) => _Act(
          key: Key('desk-ws-${workspace.id}'),
          label: '${workspace.label}, $said',
          selected: selected,
          onTap: () => widget.onSelectWorkspace(workspace.id),
          onSecondary: (at) => menu(at, fromKeyboard: false),
          onMenuKey: () => menu(_centreOf(context), fromKeyboard: true),
          builder: (hovered) => mini
              ? Container(
                  width: 40,
                  height: 40,
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    color: selected ? AtGlassTokens.glassFill(strong: true) : AtGlassTokens.tonalWell(),
                    borderRadius: BorderRadius.circular(AtGlassRadii.control),
                    border: Border.all(
                      color: selected ? AtColors.accText : (hovered ? AtColors.mu : AtGlassTokens.border()),
                    ),
                  ),
                  child: Text(
                    deskMark2(workspace.label).toLowerCase(),
                    maxLines: 1,
                    softWrap: false,
                    style: AtText.mono.copyWith(color: quiet ? AtColors.mu : AtColors.ink),
                  ),
                )
              : Container(
                  decoration: BoxDecoration(
                    color: hovered && !selected ? AtGlassTokens.tonalWell() : _none,
                    borderRadius: BorderRadius.circular(AtGlassRadii.control),
                  ),
                  constraints: const BoxConstraints(minHeight: 52),
                  padding: const EdgeInsets.fromLTRB(AtSpace.space3, AtSpace.space2, 0, AtSpace.space2),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    mainAxisAlignment: MainAxisAlignment.center,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      name,
                      const SizedBox(height: AtSpace.space1),
                      Row(
                        children: [
                          if (oldest != null) ...[
                            const StatusDot(blocked: true),
                            const SizedBox(width: AtSpace.space2),
                          ],
                          Expanded(child: Lbl(line, color: oldest == null ? AtColors.mu : AtColors.ink)),
                        ],
                      ),
                    ],
                  ),
                ),
        ),
      ),
    );

    final need = _NeedSlot(
      key: ValueKey('need-${workspace.id}'),
      count: asks.length,
      badge: (count, {required live}) {
        void open({required bool pointer}) {
          if (oldest == null) return;
          widget.onOpenOldestAsk(workspace.id, oldest.goal.id, oldest.question.task, pointer: pointer);
        }

        final badge = _marked(
          DeskRail.askKey(workspace.id),
          _Act(
            key: Key('desk-need-${workspace.id}'),
            label: '$count ${count == 1 ? 'question waits' : 'questions wait'} in ${workspace.label}. Answer the oldest',
            onTap: live ? () => open(pointer: true) : null,
            onKeyboard: () => open(pointer: false),
            builder: (hovered) => mini
                // A 32px hit area round the 18px corner badge.
                ? SizedBox(
                    width: 32,
                    height: 32,
                    child: Align(
                      alignment: Alignment.topRight,
                      child: _NeedBadge(text: deskCapCount(count, 9), side: 18, hovered: hovered),
                    ),
                  )
                : _NeedBadge(text: deskCapCount(count, 99), side: 32, hovered: hovered),
          ),
        );
        return _tip(badge, tip: '$count waiting · answer the oldest', side: true);
      },
      rest: mini ? const SizedBox.shrink() : Lbl('$agents ${agents == 1 ? 'agent' : 'agents'}'),
    );

    final row = mini
        ? Stack(
            children: [
              Padding(
                padding: const EdgeInsets.symmetric(vertical: AtSpace.space1),
                child: Center(
                  child: _tip(go, tip: workspace.label, tip2: oldest == null ? said : line, side: true),
                ),
              ),
              Positioned(top: 0, right: AtSpace.space1, child: need),
            ],
          )
        : Padding(
            padding: const EdgeInsets.only(right: AtSpace.space2),
            child: Row(
              children: [
                Expanded(child: go),
                const SizedBox(width: AtSpace.space2),
                need,
              ],
            ),
          );

    final goals = model.goals.toList(growable: false);
    final open = widget.openPane;
    final openGoal = open is DeskGoalPane && open.workspaceId == workspace.id ? open.goalId : null;
    return Container(
      key: ValueKey(workspace.id),
      margin: mini ? null : const EdgeInsets.only(bottom: AtSpace.space1),
      decoration: mini
          ? null
          : BoxDecoration(
              color: selected ? AtGlassTokens.glassFill(strong: true) : _none,
              borderRadius: BorderRadius.circular(AtGlassRadii.control),
              border: Border.all(color: selected ? AtColors.accText.withValues(alpha: 0.45) : _none),
            ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          row,
          if (!mini && selected && goals.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(bottom: AtSpace.space2),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (final goal in deskShownGoals(goals, openGoalId: openGoal))
                    _goal(workspace, goal, current: goal.id == openGoal),
                  if (goals.length > 12) _more(workspace, goals.length - 12),
                ],
              ),
            ),
        ],
      ),
    );
  }

  Widget _goal(Workspace workspace, WorkspaceGoal goal, {required bool current}) {
    final title = goal.row.title;
    void menu(Offset at, {required bool fromKeyboard}) =>
        widget.onGoalContextMenu(workspace, goal, at, fromKeyboard: fromKeyboard);
    return _marked(
      DeskRail.goalKey(workspace.id, goal.id),
      Builder(
        builder: (context) => _Act(
          key: Key('desk-goal-${workspace.id}-${goal.id}'),
          label: 'Goal ${goal.id}, $title, ${goal.row.state.word}',
          selected: current,
          onTap: () => widget.onOpenGoal(workspace.id, goal.id, pointer: true),
          onKeyboard: () => widget.onOpenGoal(workspace.id, goal.id, pointer: false),
          onSecondary: (at) => menu(at, fromKeyboard: false),
          onMenuKey: () => menu(_centreOf(context), fromKeyboard: true),
          builder: (hovered) => Container(
            margin: const EdgeInsets.symmetric(horizontal: AtSpace.space1, vertical: 1),
            decoration: BoxDecoration(
              color: current || hovered ? AtGlassTokens.tonalWell() : _none,
              borderRadius: BorderRadius.circular(AtGlassRadii.control),
              border: current ? Border.all(color: AtColors.accText.withValues(alpha: 0.55)) : null,
            ),
            constraints: const BoxConstraints(minHeight: 36),
            padding: const EdgeInsets.fromLTRB(AtSpace.space4, AtSpace.space1, AtSpace.space2, AtSpace.space1),
            child: Row(
              children: [
                _dot(goal.row.state),
                const SizedBox(width: AtSpace.space2),
                Expanded(
                  child: Text(
                    title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: AtText.small.copyWith(color: current ? AtColors.ink : AtColors.inkSoft),
                  ),
                ),
                const SizedBox(width: AtSpace.space2),
                Lbl('#${goal.id}'),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _more(Workspace workspace, int count) => _marked(
        DeskRail.moreKey(workspace.id),
        _Act(
          key: Key('desk-more-${workspace.id}'),
          label: '$count more · search',
          onTap: () => widget.onSearch(initialQuery: workspace.label),
          builder: (hovered) => Container(
            margin: const EdgeInsets.symmetric(horizontal: AtSpace.space1, vertical: 1),
            decoration: BoxDecoration(
              color: hovered ? AtGlassTokens.tonalWell() : _none,
              borderRadius: BorderRadius.circular(AtGlassRadii.control),
            ),
            constraints: const BoxConstraints(minHeight: 36),
            alignment: Alignment.centerLeft,
            padding: const EdgeInsets.only(left: AtSpace.space4 + AtSizes.dot + AtSpace.space2),
            child: Text('$count more · search', style: AtText.small.copyWith(color: AtColors.mu)),
          ),
        ),
      );

  Widget _dot(GoalRowState state) => switch (state) {
        GoalRowState.needsYou => const StatusDot(blocked: true),
        GoalRowState.working => StatusDot(color: AtColors.stWorking),
        GoalRowState.finished => StatusDot(color: AtColors.stDone),
        GoalRowState.failed => StatusDot(color: AtColors.stFailed),
        GoalRowState.canceled => StatusDot(color: AtColors.stIdle),
      };

  Widget _foot(bool mini, int waiting) {
    final said = waiting == 0
        ? 'Nothing needs you'
        : '$waiting ${waiting == 1 ? 'question needs' : 'questions need'} you. Open the next';
    final next = _Act(
      key: const Key('desk-next'),
      label: said,
      onTap: waiting == 0 ? null : () => widget.onNextNeed(pointer: true),
      onKeyboard: () => widget.onNextNeed(pointer: false),
      builder: (hovered) {
        final dot = waiting == 0 ? StatusDot(color: AtColors.stIdle) : const StatusDot(blocked: true);
        return Container(
          width: mini ? 36 : null,
          height: 36,
          decoration: BoxDecoration(
            color: hovered && waiting > 0 ? AtGlassTokens.tonalWell() : _none,
            borderRadius: BorderRadius.circular(AtGlassRadii.pill),
          ),
          padding: mini ? null : const EdgeInsets.symmetric(horizontal: AtSpace.space2),
          child: mini
              ? Center(child: dot)
              : Row(
                  children: [
                    dot,
                    const SizedBox(width: AtSpace.space2),
                    Expanded(
                      child: Lbl(
                        waiting == 0 ? '// nothing needs you' : '$waiting ${waiting == 1 ? 'needs' : 'need'} you · next',
                        color: waiting == 0 ? AtColors.mu : AtColors.ink,
                      ),
                    ),
                  ],
                ),
        );
      },
    );
    final nextTipped = waiting == 0 ? next : _tip(next, tip: 'Next that needs you', keys: 'N', side: mini);
    final keys = _tip(
      DeskIconButton(
        key: const Key('desk-keys'),
        label: 'Keyboard shortcuts',
        shape: DeskShape.keyboard,
        onPressed: ({required pointer}) => widget.onOpenKeys(),
      ),
      tip: 'Keyboard',
      keys: '?',
      side: mini,
    );
    final settings = _tip(
      DeskIconButton(
        key: const Key('desk-settings'),
        label: 'Settings',
        shape: DeskShape.settings,
        onPressed: ({required pointer}) => widget.onOpenSettings(pointer: pointer),
      ),
      tip: 'Settings',
      side: mini,
    );
    return Container(
      padding: const EdgeInsets.all(AtSpace.space2),
      decoration: BoxDecoration(border: Border(top: BorderSide(color: AtGlassTokens.border()))),
      child: mini
          ? Column(children: [nextTipped, const SizedBox(height: AtSpace.space1), keys, const SizedBox(height: AtSpace.space1), settings])
          : Row(
              children: [
                Expanded(child: nextTipped),
                const SizedBox(width: AtSpace.space1),
                keys,
                const SizedBox(width: AtSpace.space1),
                settings,
              ],
            ),
    );
  }
}

Offset _centreOf(BuildContext context) {
  final box = context.findRenderObject()! as RenderBox;
  return box.localToGlobal(box.size.center(Offset.zero));
}

class _Hover extends StatefulWidget {
  const _Hover({required this.builder, this.cursor = SystemMouseCursors.click});

  final Widget Function(bool hovered) builder;
  final MouseCursor cursor;

  @override
  State<_Hover> createState() => _HoverState();
}

class _HoverState extends State<_Hover> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) => MouseRegion(
        cursor: widget.cursor,
        onEnter: (_) => setState(() => _hovered = true),
        onExit: (_) => setState(() => _hovered = false),
        child: widget.builder(_hovered),
      );
}

/// A control for a pointer and a keyboard, told apart: nothing opened from the
/// keyboard animates.
class _Act extends StatelessWidget {
  const _Act({
    required this.label,
    required this.builder,
    required this.onTap,
    this.onKeyboard,
    this.onSecondary,
    this.onMenuKey,
    this.selected,
    super.key,
  });

  final String label;
  final Widget Function(bool hovered) builder;

  /// Null while the control is off.
  final VoidCallback? onTap;

  /// Null where the keyboard does what the pointer does.
  final VoidCallback? onKeyboard;
  final ValueChanged<Offset>? onSecondary;
  final VoidCallback? onMenuKey;
  final bool? selected;

  @override
  Widget build(BuildContext context) {
    final enabled = onTap != null;
    final secondary = onSecondary;
    final menu = onMenuKey;
    return Semantics(
      container: true,
      button: true,
      enabled: enabled,
      selected: selected,
      label: label,
      onTap: onTap,
      excludeSemantics: true,
      child: FocusRing(
        inside: true,
        onActivate: enabled ? (onKeyboard ?? onTap) : null,
        onKey: menu == null ? null : {LogicalKeyboardKey.contextMenu: menu},
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onSecondaryTapUp: secondary == null ? null : (details) => secondary(details.globalPosition),
          child: _Hover(
            cursor: enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
            builder: (hovered) => Pressable(onTap: onTap, child: builder(hovered && enabled)),
          ),
        ),
      ),
    );
  }
}

/// The yellow square, and its one fade when the last question is answered
/// (decision CM). A count that only goes down changes at once.
class _NeedSlot extends StatefulWidget {
  const _NeedSlot({required this.count, required this.badge, required this.rest, super.key});

  final int count;
  final Widget Function(int count, {required bool live}) badge;

  /// What stands there while nothing waits.
  final Widget rest;

  @override
  State<_NeedSlot> createState() => _NeedSlotState();
}

class _NeedSlotState extends State<_NeedSlot> with SingleTickerProviderStateMixin {
  late final AnimationController _drain = AnimationController(
    vsync: this,
    duration: AtMotion.tStateOut,
    animationBehavior: AnimationBehavior.preserve,
  )..addStatusListener((status) {
      if (status == AnimationStatus.completed) setState(() => _was = 0);
    });
  late final Animation<double> _opacity =
      Tween<double>(begin: 1, end: 0).chain(CurveTween(curve: AtMotion.easeOut)).animate(_drain);
  int _was = 0;

  @override
  void didUpdateWidget(_NeedSlot old) {
    super.didUpdateWidget(old);
    if (widget.count > 0) {
      _was = 0;
      _drain.stop();
    } else if (old.count > 0) {
      _was = old.count;
      _drain.forward(from: 0);
    }
  }

  @override
  void dispose() {
    _drain.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (widget.count > 0) return widget.badge(widget.count, live: true);
    if (_was > 0) return FadeTransition(opacity: _opacity, child: widget.badge(_was, live: false));
    return widget.rest;
  }
}

class _NeedBadge extends StatelessWidget {
  const _NeedBadge({required this.text, required this.side, required this.hovered});

  final String text;
  final double side;
  final bool hovered;

  @override
  Widget build(BuildContext context) => Container(
        constraints: BoxConstraints(minWidth: side, minHeight: side, maxHeight: side),
        padding: EdgeInsets.symmetric(horizontal: side < 32 ? 4 : AtSpace.space2),
        decoration: BoxDecoration(
          color: AtColors.need,
          borderRadius: BorderRadius.circular(AtGlassRadii.pill),
          border: Border.all(color: AtColors.needInk, width: hovered ? 2 : 1),
        ),
        child: Center(
          widthFactor: 1,
          child: Text(
            text,
            maxLines: 1,
            softWrap: false,
            style: AtText.mono.copyWith(
              color: AtColors.needInk,
              fontSize: side < 32 ? AtType.textMicro : AtType.textMono,
              height: 1,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
        ),
      );
}

/// A 36px icon button of the rail and the pane's head.
class DeskIconButton extends StatelessWidget {
  const DeskIconButton({required this.label, required this.shape, required this.onPressed, this.pressed, super.key});

  final String label;
  final DeskShape shape;
  final void Function({required bool pointer}) onPressed;

  /// Non-null for a button that stays down.
  final bool? pressed;

  @override
  Widget build(BuildContext context) => _Act(
        label: label,
        selected: pressed,
        onTap: () => onPressed(pointer: true),
        onKeyboard: () => onPressed(pointer: false),
        builder: (hovered) => Container(
          width: 36,
          height: 36,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: hovered ? AtGlassTokens.tonalWell() : _none,
            borderRadius: BorderRadius.circular(AtGlassRadii.pill),
            border: Border.all(color: (pressed ?? false) ? AtColors.ink : AtGlassTokens.border()),
          ),
          child: DeskGlyph(shape),
        ),
      );
}

enum DeskShape { search, rail, keyboard, settings, full, close }

/// The design's 24-unit line icons the desk adds.
class DeskGlyph extends StatelessWidget {
  const DeskGlyph(this.shape, {this.size = 20, this.color, super.key});

  final DeskShape shape;
  final double size;
  final Color? color;

  @override
  Widget build(BuildContext context) => switch (shape) {
        DeskShape.settings => Glyph(GlyphShape.settings, size: size, color: color),
        DeskShape.close => Glyph(GlyphShape.close, size: size, color: color),
        _ => SizedBox(
            width: size,
            height: size,
            child: CustomPaint(painter: _DeskPainter(shape, color ?? AtColors.ink)),
          ),
      };
}

class _DeskPainter extends CustomPainter {
  _DeskPainter(this.shape, this.color);

  final DeskShape shape;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final u = size.width / 24;
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.3 * size.width / 20
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;
    final path = Path();
    void line(List<(double, double)> points) {
      path.moveTo(points.first.$1 * u, points.first.$2 * u);
      for (final (x, y) in points.skip(1)) {
        path.lineTo(x * u, y * u);
      }
    }

    switch (shape) {
      case DeskShape.search:
        path.addOval(Rect.fromCircle(center: Offset(11 * u, 11 * u), radius: 6 * u));
        line([(20, 20), (15.5, 15.5)]);
      case DeskShape.rail:
        path.addRect(Rect.fromLTWH(3.5 * u, 5 * u, 17 * u, 14 * u));
        line([(9, 5), (9, 19)]);
      case DeskShape.keyboard:
        path.addRect(Rect.fromLTWH(3 * u, 6.5 * u, 18 * u, 11 * u));
        for (final (x, y, w) in const [(6.5, 10.0, 1.0), (10.0, 10.0, 1.0), (13.5, 10.0, 1.0), (17.0, 10.0, 0.5), (8.0, 14.0, 8.0)]) {
          line([(x, y), (x + w, y)]);
        }
      case DeskShape.full:
        line([(4, 9), (4, 4), (9, 4)]);
        line([(20, 9), (20, 4), (15, 4)]);
        line([(4, 15), (4, 20), (9, 20)]);
        line([(20, 15), (20, 20), (15, 20)]);
      case DeskShape.settings || DeskShape.close:
        break;
    }
    canvas.drawPath(path, paint);
  }

  @override
  bool shouldRepaint(_DeskPainter old) => old.shape != shape || old.color != color;
}
