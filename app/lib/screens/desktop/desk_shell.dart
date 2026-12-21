/// The desk (decision CQ): the rail, the selected workspace's canvas and the
/// pane of what you opened, with the pointer's menus and the keyboard's keys.
library;

import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../design/layout.dart';
import '../../design/pane.dart';
import '../../design/style.dart';
import '../../design/tokens.dart';
import '../../proto/messages.dart';
import '../../state/app_state.dart';
import '../../state/settings.dart';
import '../../state/workspace_goals.dart';
import '../frame_safe.dart';
import 'desk_keys.dart';
import 'desk_menu.dart';
import 'desk_model.dart';
import 'desk_palette.dart';
import 'desk_pane.dart';
import 'desk_physics.dart';
import 'desk_rail.dart';
import 'desk_tooltip.dart';

/// The widest the pane's seam goes, and the least the canvas keeps beside it.
const _paneWidest = 880.0;
const _canvasLeast = 420.0;

/// What the desk has open. The app keeps it, so a notification, a share or a
/// workspace's menu lands in a region rather than on a pushed screen.
class DeskController extends ChangeNotifier {
  String? _workspaceId;
  DeskPane? _pane;
  bool _byPointer = false;
  bool _focus = false;
  int _next = -1;

  /// Null until one is chosen: the shell then shows the one last chosen.
  String? get workspaceId => _workspaceId;
  DeskPane? get pane => _pane;

  /// Whether a pointer made the pane's last change; only then does it move.
  bool get byPointer => _byPointer;

  /// The pane has the canvas's room.
  bool get focus => _focus;

  void select(String workspaceId) {
    _workspaceId = workspaceId;
    _focus = false;
    notifyListeners();
  }

  /// Another host or session: nothing open belongs to it.
  void reset() {
    _workspaceId = null;
    _pane = null;
    _byPointer = false;
    _focus = false;
    _next = -1;
    notifyListeners();
  }

  /// A goal also selects its workspace, so the rail lists it.
  void open(DeskPane pane, {bool pointer = false}) {
    _byPointer = pointer;
    _pane = pane;
    if (pane case DeskGoalPane(:final workspaceId)) _workspaceId = workspaceId;
    notifyListeners();
  }

  void close({bool pointer = false}) {
    if (_pane == null) return;
    _byPointer = pointer;
    _pane = null;
    _focus = false;
    notifyListeners();
  }

  void toggleFocus() {
    if (_pane == null) return;
    _focus = !_focus;
    notifyListeners();
  }

  /// One step back: out of full width first, then out of the pane.
  void escape() => _focus ? toggleFocus() : close();

  /// The next question that waits, oldest first, round and round.
  void openNextAsk(AppState state, {bool pointer = false}) {
    final asks = deskAllAsks(state);
    if (asks.isEmpty) return;
    _next = (_next + 1) % asks.length;
    final ask = asks[_next];
    open(DeskGoalPane(workspaceId: ask.workspace.id, goalId: ask.goal.id, askedTask: ask.task), pointer: pointer);
  }
}

/// One keyboard stop of the rail, and what Enter does on it.
typedef _Item = ({String key, VoidCallback activate});

class DeskShell extends StatefulWidget {
  const DeskShell({
    required this.state,
    required this.controller,
    required this.railMode,
    required this.paneWidth,
    required this.lastWorkspaceId,
    required this.canvas,
    required this.pane,
    required this.onRailMode,
    required this.onPaneWidth,
    required this.onWorkspaceSelected,
    required this.onOpenTerminal,
    required this.onNewWorkspace,
    required this.onPairAgain,
    super.key,
  });

  final AppState state;
  final DeskController controller;
  final DeskRailMode railMode;

  /// The pane's remembered width; null is the default.
  final double? paneWidth;
  final String? lastWorkspaceId;

  /// The canvas of a workspace.
  final Widget Function(BuildContext context, String workspaceId) canvas;

  /// What the pane holds.
  final Widget Function(BuildContext context, DeskPane pane) pane;

  final ValueChanged<DeskRailMode> onRailMode;
  final ValueChanged<double?> onPaneWidth;
  final ValueChanged<String> onWorkspaceSelected;

  /// A terminal in the pane; the app marks the agent as seen on the way.
  final void Function(Pane pane, {required bool pointer}) onOpenTerminal;
  final VoidCallback onNewWorkspace;
  final VoidCallback onPairAgain;

  @override
  State<DeskShell> createState() => _DeskShellState();
}

class _DeskShellState extends State<DeskShell> with FrameSafeState<DeskShell> {
  final _scope = FocusScopeNode(debugLabel: 'desk');

  /// The rail's width under a drag, and the pane's under its seam.
  double? _railLive;
  double? _paneLive;
  String? _focused;

  DeskController get _desk => widget.controller;
  AppState get _state => widget.state;

  @override
  void initState() {
    super.initState();
    _desk.addListener(_onDesk);
  }

  @override
  void didUpdateWidget(DeskShell old) {
    super.didUpdateWidget(old);
    if (old.controller == widget.controller) return;
    old.controller.removeListener(_onDesk);
    widget.controller.addListener(_onDesk);
  }

  @override
  void dispose() {
    _desk.removeListener(_onDesk);
    _scope.dispose();
    super.dispose();
  }

  void _onDesk() => redraw();

  /// The selected workspace, or the last one, or the first.
  Workspace? get _workspace =>
      _state.workspaceById(_desk.workspaceId ?? '') ??
      _state.workspaceById(widget.lastWorkspaceId ?? '') ??
      _state.workspaces.firstOrNull;

  bool _collapsed(double windowWidth) => switch (widget.railMode) {
        DeskRailMode.auto => !atIsDesktopRoomy(windowWidth),
        DeskRailMode.open => false,
        DeskRailMode.min => true,
      };

  void _toggleRail() {
    setState(() => _railLive = null);
    widget.onRailMode(_collapsed(MediaQuery.sizeOf(context).width) ? DeskRailMode.open : DeskRailMode.min);
  }

  void _select(String workspaceId) {
    _desk.select(workspaceId);
    widget.onWorkspaceSelected(workspaceId);
  }

  void _openGoal(String workspaceId, String goalId, {required bool pointer, String? asked}) {
    _desk.open(DeskGoalPane(workspaceId: workspaceId, goalId: goalId, askedTask: asked), pointer: pointer);
    widget.onWorkspaceSelected(workspaceId);
  }

  /// A goal's own row closes the pane it opened.
  void _toggleGoal(String workspaceId, String goalId, {required bool pointer}) {
    final open = _desk.pane;
    if (open is DeskGoalPane && open.workspaceId == workspaceId && open.goalId == goalId) {
      _desk.close(pointer: pointer);
    } else {
      _openGoal(workspaceId, goalId, pointer: pointer);
    }
  }

  /// A terminal of the selected workspace, else the first there is.
  Pane? _terminalPane(Workspace? preferred) =>
      preferred?.panes.firstOrNull ?? _state.workspaces.expand((workspace) => workspace.panes).firstOrNull;

  void _openTerminal({Workspace? of, required bool pointer}) {
    final pane = _terminalPane(of ?? _workspace);
    if (pane != null) widget.onOpenTerminal(pane, pointer: pointer);
  }

  void _openPaneById(String paneId) {
    final pane = _state.paneById(paneId);
    if (pane != null) widget.onOpenTerminal(pane, pointer: false);
  }

  void _nextNeed({required bool pointer}) {
    _desk.openNextAsk(_state, pointer: pointer);
    if (_desk.pane case DeskGoalPane(:final workspaceId)) widget.onWorkspaceSelected(workspaceId);
  }

  void _openSettings({required bool pointer}) => _desk.open(const DeskSettingsPane(), pointer: pointer);

  Future<void> _search({String initialQuery = ''}) async {
    final action = await showDeskPalette(
      context,
      state: _state,
      railCollapsed: _collapsed(MediaQuery.sizeOf(context).width),
      askCount: deskAllAsks(_state).length,
      query: initialQuery,
    );
    if (action == null || !mounted) return;
    _run(action);
  }

  void _run(String action) {
    switch (action.split(':')) {
      case ['workspace', ...final id]:
        _select(id.join(':'));
      case ['goal', ...final ids] when ids.length > 1:
        // A pane id holds colons; a goal's number never does.
        _openGoal(ids.sublist(0, ids.length - 1).join(':'), ids.last, pointer: false);
      case ['terminal', ...final id] when id.isNotEmpty:
        _openPaneById(id.join(':'));
      case ['next']:
        _nextNeed(pointer: false);
      case ['terminal']:
        _openTerminal(pointer: false);
      case ['new-workspace']:
        widget.onNewWorkspace();
      case ['rail']:
        _toggleRail();
      case ['settings']:
        _openSettings(pointer: false);
      case ['keys']:
        unawaited(showDeskKeys(context));
    }
  }

  void _sessionMenu(Rect anchor, {required bool fromKeyboard}) => unawaited(showDeskMenu(
        context,
        position: anchor.bottomLeft + const Offset(0, AtSpace.space1),
        fromKeyboard: fromKeyboard,
        items: [
          DeskMenuHeader('// ${_state.host}'),
          DeskMenuAction('[ ${deskMidTruncate(_state.session, max: 28)} ]', note: 'current', disabled: true, onSelected: () {}),
          const DeskMenuSeparator(),
          DeskMenuAction('Pair again…', onSelected: widget.onPairAgain),
        ],
      ));

  void _workspaceMenu(Workspace workspace, Offset at, {required bool fromKeyboard}) {
    final oldest = deskAllAsks(_state).where((ask) => ask.workspace.channel?.id == workspace.channel?.id).firstOrNull;
    final path = workspace.path;
    unawaited(showDeskMenu(context, position: at, fromKeyboard: fromKeyboard, items: [
      DeskMenuHeader(workspace.label),
      DeskMenuAction('Open workspace', onSelected: () => _select(workspace.id)),
      if (oldest != null)
        DeskMenuAction(
          'Answer the oldest question',
          onSelected: () => _openGoal(workspace.id, oldest.goal.id, asked: oldest.task, pointer: true),
        ),
      if (workspace.panes.isNotEmpty)
        DeskMenuAction('Open terminal', onSelected: () => _openTerminal(of: workspace, pointer: true)),
      if (path != null) ...[
        const DeskMenuSeparator(),
        DeskMenuAction(
          'Copy path',
          note: deskMidTruncate(path, max: 28),
          onSelected: () => unawaited(Clipboard.setData(ClipboardData(text: path))),
        ),
      ],
    ]));
  }

  void _goalMenu(Workspace workspace, WorkspaceGoal goal, Offset at, {required bool fromKeyboard}) {
    final asked = ([...goal.questions]..sort((a, b) => (a.at ?? 1 << 62).compareTo(b.at ?? 1 << 62))).firstOrNull;
    unawaited(showDeskMenu(context, position: at, fromKeyboard: fromKeyboard, items: [
      DeskMenuHeader('#${goal.id} ${goal.row.title}'),
      DeskMenuAction('Open', onSelected: () => _openGoal(workspace.id, goal.id, pointer: true)),
      DeskMenuAction('Open full width', onSelected: () {
        _openGoal(workspace.id, goal.id, pointer: false);
        if (!_desk.focus) _desk.toggleFocus();
      }),
      if (asked != null)
        DeskMenuAction(
          'Answer the oldest question',
          onSelected: () => _openGoal(workspace.id, goal.id, asked: asked.task, pointer: true),
        ),
      const DeskMenuSeparator(),
      DeskMenuAction(
        'Copy goal number',
        note: '#${goal.id}',
        onSelected: () => unawaited(Clipboard.setData(ClipboardData(text: '#${goal.id}'))),
      ),
    ]));
  }

  /// The rail's stops in the order it draws them.
  List<_Item> _items(bool collapsed) {
    final selected = _workspace?.id;
    final items = <_Item>[];
    for (final workspace in _state.workspaces) {
      items.add((key: DeskRail.workspaceKey(workspace.id), activate: () => _select(workspace.id)));
      final model = workspaceModel(_state, workspace.id);
      if (model.needsYou.isNotEmpty) {
        items.add((
          key: DeskRail.askKey(workspace.id),
          activate: () {
            final ask = deskAllAsks(_state).where((ask) => ask.workspace.channel?.id == workspace.channel?.id).firstOrNull;
            if (ask != null) _openGoal(workspace.id, ask.goal.id, asked: ask.task, pointer: false);
          },
        ));
      }
      if (collapsed || workspace.id != selected) continue;
      final goals = model.goals.toList(growable: false);
      final open = _desk.pane;
      final openGoal = open is DeskGoalPane && open.workspaceId == workspace.id ? open.goalId : null;
      for (final goal in deskShownGoals(goals, openGoalId: openGoal)) {
        items.add((
          key: DeskRail.goalKey(workspace.id, goal.id),
          activate: () => _toggleGoal(workspace.id, goal.id, pointer: false),
        ));
      }
      if (goals.length > 12) {
        items.add((key: DeskRail.moreKey(workspace.id), activate: () => unawaited(_search(initialQuery: workspace.label))));
      }
    }
    return items;
  }

  void _step(int by) {
    final items = _items(_collapsed(MediaQuery.sizeOf(context).width));
    if (items.isEmpty) return;
    var index = items.indexWhere((item) => item.key == _focused);
    if (index < 0) {
      final selected = _workspace?.id;
      index = items.indexWhere((item) => selected != null && item.key == DeskRail.workspaceKey(selected));
    }
    // The keys now belong to the rail, not to what held the focus.
    _scope.requestScopeFocus();
    setState(() => _focused = items[(index + by).clamp(0, items.length - 1)].key);
  }

  bool get _typing {
    final context = FocusManager.instance.primaryFocus?.context;
    if (context == null) return false;
    return context.widget is EditableText || context.findAncestorWidgetOfExactType<EditableText>() != null;
  }

  KeyEventResult _key(FocusNode node, KeyEvent event) {
    if (event is KeyUpEvent || !(ModalRoute.of(context)?.isCurrent ?? true)) return KeyEventResult.ignored;
    final keyboard = HardwareKeyboard.instance;
    final mod = keyboard.isControlPressed || keyboard.isMetaPressed;
    final key = event.logicalKey;
    final first = event is KeyDownEvent;
    if (mod && !keyboard.isAltPressed && (key == LogicalKeyboardKey.keyK || key == LogicalKeyboardKey.keyB)) {
      if (!first) return KeyEventResult.handled;
      if (key == LogicalKeyboardKey.keyK) {
        unawaited(_search());
      } else {
        _toggleRail();
      }
      return KeyEventResult.handled;
    }
    if (mod || keyboard.isAltPressed || _typing) return KeyEventResult.ignored;
    if (key == LogicalKeyboardKey.escape) {
      if (_desk.pane == null) return KeyEventResult.ignored;
      if (first) _desk.escape();
      return KeyEventResult.handled;
    }
    // Arrows scroll what has the focus unless it is the rail's.
    final inRail = _focused != null && FocusManager.instance.primaryFocus == _scope;
    if (key == LogicalKeyboardKey.keyJ || (inRail && key == LogicalKeyboardKey.arrowDown)) {
      _step(1);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.keyK || (inRail && key == LogicalKeyboardKey.arrowUp)) {
      _step(-1);
      return KeyEventResult.handled;
    }
    if (!first) return KeyEventResult.ignored;
    if (inRail && (key == LogicalKeyboardKey.enter || key == LogicalKeyboardKey.numpadEnter)) {
      _items(_collapsed(MediaQuery.sizeOf(context).width)).where((item) => item.key == _focused).firstOrNull?.activate();
      return KeyEventResult.handled;
    }
    switch (event.character) {
      case 'n' || 'N':
        _nextNeed(pointer: false);
      case 't' || 'T':
        _openTerminal(pointer: false);
      case 'f' || 'F' when _desk.pane != null:
        _desk.toggleFocus();
      case '[':
        _toggleRail();
      case '?':
        unawaited(showDeskKeys(context));
      default:
        return KeyEventResult.ignored;
    }
    return KeyEventResult.handled;
  }

  Widget _tip(Widget child, {String? tip, String? tip2, String? keys, bool side = false}) =>
      DeskTooltip(message: tip ?? '', detail: tip2, keys: keys, side: side, child: child);

  (String, String) _crumb(DeskPane pane) => switch (pane) {
        DeskGoalPane(:final workspaceId, :final goalId) => (
            _state.workspaceById(workspaceId)?.label ?? 'closed workspace',
            '#$goalId ${workspaceModel(_state, workspaceId).goals.where((goal) => goal.id == goalId).firstOrNull?.row.title ?? ''}'
                .trim(),
          ),
        DeskTerminalPane() => (_state.host, 'terminal'),
        DeskSettingsPane() => (_state.host, 'settings'),
        DeskConnectPane() => (_state.host, 'pair'),
      };

  @override
  Widget build(BuildContext context) {
    final window = MediaQuery.of(context);
    final width = window.size.width;
    final workspace = _workspace;
    final open = _desk.pane;
    final focus = _desk.focus && open != null;

    final collapsed = _collapsed(width);
    final restRail = collapsed ? deskRailMin : deskRailMax;
    final rail = _railLive ?? restRail;
    final widest = math.max(deskPaneMin, math.min(_paneWidest, width - rail - _canvasLeast));
    final paneWidth =
        (_paneLive ?? widget.paneWidth ?? atDeskDefaultPaneWidth(width)).clamp(deskPaneMin, widest).toDouble();
    final canvasWidth = math.max(0.0, width - rail - (open != null && !focus ? paneWidth : 0));
    final offstageWidth = math.max(0.0, width - rail - paneWidth);

    final (prefix, rest) = open == null ? ('', '') : _crumb(open);
    final pane = DeskPaneContainer(
      open: open != null,
      byPointer: _desk.byPointer,
      width: focus ? width - rail : paneWidth,
      maxWidth: focus ? width - rail : widest,
      focus: focus,
      accentPrefix: prefix,
      rest: rest,
      onWidthChanged: (value) => setState(() => _paneLive = value),
      onWidthCommitted: (value) {
        setState(() => _paneLive = null);
        widget.onPaneWidth(value);
      },
      onResetWidth: () {
        setState(() => _paneLive = null);
        widget.onPaneWidth(null);
      },
      onToggleFocus: _desk.toggleFocus,
      onClose: ({required pointer}) => _desk.close(pointer: pointer),
      onClosed: _desk.close,
      wrapTip: _tip,
      child: open == null
          ? const SizedBox.shrink()
          : _Region(
              width: focus ? width - rail : paneWidth,
              child: widget.pane(context, open),
            ),
    );

    return AtDeskScope(
      child: PopScope(
      canPop: open == null,
      onPopInvokedWithResult: (popped, _) {
        if (!popped) _desk.close();
      },
      child: DeskTooltipGroup(
        child: FocusScope(
          node: _scope,
          autofocus: true,
          onKeyEvent: _key,
          // A click takes the keys off the rail.
          child: Listener(
            onPointerDown: (_) {
              if (_focused != null) setState(() => _focused = null);
            },
            child: ColoredBox(
            color: AtColors.bg,
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                DeskRail(
                  state: _state,
                  selectedWorkspaceId: workspace?.id,
                  openPane: open,
                  collapsed: collapsed,
                  width: restRail,
                  focusedItemKey: _focused,
                  onSelectWorkspace: _select,
                  onOpenGoal: _toggleGoal,
                  onOpenOldestAsk: (workspaceId, goalId, task, {required pointer}) =>
                      _openGoal(workspaceId, goalId, asked: task, pointer: pointer),
                  onSearch: ({initialQuery = ''}) => unawaited(_search(initialQuery: initialQuery)),
                  onToggleRail: _toggleRail,
                  onNextNeed: _nextNeed,
                  onOpenKeys: () => unawaited(showDeskKeys(context)),
                  onOpenSettings: _openSettings,
                  onSessionMenu: _sessionMenu,
                  onWorkspaceContextMenu: _workspaceMenu,
                  onGoalContextMenu: _goalMenu,
                  onDragRailStart: () => setState(() => _railLive = restRail),
                  onDragRailWidth: (value) => setState(() => _railLive = value),
                  onDragRailEnd: ({required collapsed}) {
                    setState(() => _railLive = null);
                    widget.onRailMode(collapsed ? DeskRailMode.min : DeskRailMode.open);
                  },
                  wrapTip: _tip,
                ),
                Flexible(
                  flex: focus ? 0 : 1,
                  fit: FlexFit.tight,
                  child: SizedBox(
                    width: focus ? 0 : null,
                    // Kept while the pane has its room, so its box and camera stay.
                    child: Offstage(
                      offstage: focus,
                      child: LayoutBuilder(
                        builder: (context, box) {
                          final room = focus ? offstageWidth : canvasWidth;
                          final laid = focus ? room : box.maxWidth;
                          return OverflowBox(
                            alignment: Alignment.topLeft,
                            minWidth: laid,
                            maxWidth: laid,
                            child: _Region(width: laid, child: _middle(context, workspace)),
                          );
                        },
                      ),
                    ),
                  ),
                ),
                if (focus) Expanded(child: pane) else pane,
              ],
            ),
            ),
          ),
        ),
      ),
      ),
    );
  }

  Widget _middle(BuildContext context, Workspace? workspace) {
    if (workspace != null) return KeyedSubtree(key: ValueKey(workspace.id), child: widget.canvas(context, workspace.id));
    // Before the first fleet, none is not yet a fact.
    if (!_state.fleetKnown) return const SizedBox.shrink();
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 360),
        child: Padding(
          padding: const EdgeInsets.all(AtSpace.space5),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            spacing: AtSpace.space2,
            children: [
              const Lbl('// nothing to show yet'),
              Text(
                'No workspace is open on this session. Start one in herdr on the host and it appears in the rail.',
                textAlign: TextAlign.center,
                style: AtText.small.copyWith(color: AtColors.mu),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// A screen run unchanged inside a region: it is told the region's width and
/// already stands in a column of its own.
class _Region extends StatelessWidget {
  const _Region({required this.width, required this.child});

  final double width;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final window = MediaQuery.of(context);
    return MediaQuery(
      data: window.copyWith(size: Size(width, window.size.height)),
      child: AtOwnColumn(own: true, child: child),
    );
  }
}
