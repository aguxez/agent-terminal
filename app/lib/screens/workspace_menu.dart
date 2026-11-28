/// The workspace menu: the folder, the agents the host can start in it, a new
/// worktree of a main checkout, the Priority switch and closing it. Opened by
/// holding a workspace name on Home or in the pane switcher. Opened on
/// [WorkspaceMenu.startAt] 5 it is the channel's settings sheet instead, which
/// the channel's head opens (decision BU).
library;

import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../design/style.dart';
import '../design/tokens.dart';
import '../proto/messages.dart';
import '../state/app_state.dart';
import '../state/derive.dart';
import 'menu_parts.dart';
import 'slide_to_confirm.dart';

class WorkspaceMenu extends StatefulWidget {
  const WorkspaceMenu({
    required this.state,
    required this.workspace,
    required this.onStart,
    this.startedPane,
    required this.onClose,
    this.onChannel,
    this.onReadSettings,
    this.onReadModels,
    this.onSetRole,
    this.onCreateWorktree,
    this.worktreeStart = '',
    this.onWorktreeStart,
    this.startAt = 1,
    super.key,
  });

  final AppState state;
  final VoidCallback onClose;
  final Workspace workspace;

  /// Opens the workspace's channel; nothing when the host runs no board there.
  final VoidCallback? onChannel;

  /// Asks the host what the channel's roles start on (decision BO), as the
  /// settings level opens.
  final VoidCallback? onReadSettings;

  /// Asks the host for the models a harness offers.
  final ValueChanged<String>? onReadModels;

  /// Sets what a role of the channel starts on from its next goal; a choice
  /// with no model is the harness's own default.
  final void Function(AgentRole role, RoleChoice choice)? onSetRole;

  /// Asks the host to start one of its launchers; does nothing when it cannot.
  final void Function(Launcher) onStart;

  /// The pane the host answered with; the menu closes on it so the app can
  /// open that terminal.
  final String? startedPane;

  /// Asks the host for a worktree of this workspace on a branch, from a base
  /// when given, starting a launcher's kind in it when given. Null: no New
  /// worktree row.
  final void Function(String branch, String? base, String? start)? onCreateWorktree;

  /// What the New worktree form opens on: a launcher's kind, or '' for a shell.
  final String worktreeStart;

  /// The form's pick changed; the app remembers it for next time.
  final ValueChanged<String>? onWorktreeStart;

  /// 4 opens straight on the New worktree form, 5 on Channel settings, whose
  /// back leaves the sheet. 6 is a role's model list, 7 its harness list and
  /// 8 its effort list.
  final int startAt;

  @override
  State<WorkspaceMenu> createState() => _WorkspaceMenuState();
}

/// The call the New worktree form makes, as typed; shown under the fields.
String worktreeCommand(Workspace workspace, String branch, String base) {
  String quote(String v) =>
      RegExp(r'^[\w./~@%+=:,-]+$').hasMatch(v) ? v : "'${v.replaceAll("'", r"'\''")}'";
  final cwd = workspace.path == null ? '' : ' --cwd ${quote(shortFolder(workspace.path!))}';
  final b = branch.trim().isEmpty ? '<branch>' : quote(branch.trim());
  final from = base.trim().isEmpty ? '' : ' --base ${quote(base.trim())}';
  return 'herdr worktree create$cwd --branch $b$from --no-focus';
}

/// Only a project's main checkout is branched: a linked worktree or a folder
/// outside git has nothing to branch from.
bool canBranch(Workspace workspace) => workspace.repo != null && !workspace.linkedWorktree;

class _WorkspaceMenuState extends State<WorkspaceMenu> {
  late int _level = widget.startAt;
  Timer? _closing;
  final _branch = TextEditingController();
  final _base = TextEditingController();
  final _branchFocus = FocusNode();
  final _baseFocus = FocusNode();
  late String _start = _offered(widget.worktreeStart);

  /// The role whose harness (7), model (6) or effort (8) list is open, and
  /// the harness whose models level 6 lists.
  AgentRole _role = AgentRole.lead;
  String _listHarness = '';
  final Set<String> _askedModels = {};

  /// The remembered pick, while the host still offers it; else a shell.
  String _offered(String kind) =>
      widget.state.launchers.any((l) => l.kind == kind) ? kind : '';

  @override
  void initState() {
    super.initState();
    _branch.addListener(_changed);
    _base.addListener(_changed);
    if (_level == 4) _focusBranch();
    if (_level == 5) widget.onReadSettings?.call();
    if (_level == 5 || _level == 8) _readMissingModels();
  }

  /// Reads models (and with them, efforts) for each role's harness once when
  /// Channel settings opens, if the app does not hold them yet (decision CE).
  void _readMissingModels() {
    final roles = _roles;
    if (roles == null || widget.state.connection != Connection.live) return;
    for (final role in AgentRole.values) {
      final harness = roles.of(role).choice.harness;
      if (!widget.state.harnessModels.containsKey(harness) && _askedModels.add(harness)) {
        widget.onReadModels?.call(harness);
      }
    }
  }

  void _changed() => setState(() {});

  void _focusBranch() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _branchFocus.requestFocus();
    });
  }

  WorkspaceClosure? get _closure {
    final closure = widget.state.workspaceClosure;
    return closure?.workspace == widget.workspace.id ? closure : null;
  }

  @override
  void dispose() {
    _closing?.cancel();
    _branch.dispose();
    _base.dispose();
    _branchFocus.dispose();
    _baseFocus.dispose();
    super.dispose();
  }

  WorktreeCreation? get _worktree {
    final made = widget.state.worktree;
    return made?.workspace == widget.workspace.id ? made : null;
  }

  @override
  void didUpdateWidget(WorkspaceMenu old) {
    super.didUpdateWidget(old);
    if (widget.state.connection != Connection.live) _askedModels.clear();
    if (_level == 5 || _level == 8) _readMissingModels();
    if (_closure is CloseWorkspaceDone && _closing == null) {
      _closing = Timer(const Duration(milliseconds: 900), () {
        if (mounted) Navigator.of(context).maybePop();
      });
    }
    final made = _worktree;
    final before = old.state.worktree;
    if (made is WorktreeDone && before is! WorktreeDone && made.startFailed == null && mounted) {
      // An agent opens in its terminal; a shell-only worktree closes onto Home, which lights its row.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) Navigator.of(context).pop(made.pane);
      });
      return;
    }
    final pane = widget.startedPane;
    if (pane == null || pane == old.startedPane || !mounted) return;
    // Pop after this build: the sheet arrives with the answer, not during it.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) Navigator.of(context).pop(pane);
    });
  }

  @override
  Widget build(BuildContext context) {
    final busy = _closure is CloseWorkspaceSent || _worktree is WorktreeSent;
    final keyboard = MediaQuery.viewInsetsOf(context).bottom;
    final height = MediaQuery.sizeOf(context).height;
    return PopScope(
      // Back on a list or form returns to the level above; on the menu it closes.
      canPop: !busy && (_level == 1 || _level == 5 || _closure is CloseWorkspaceDone),
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && _level != 1 && !busy) setState(() => _level = _level >= 6 ? 5 : 1);
      },
      child: Padding(
        padding: EdgeInsets.only(bottom: keyboard),
        child: SheetSurface(
          padding: const EdgeInsets.fromLTRB(AtSpace.edgeSheet, 6, AtSpace.edgeSheet, AtSpace.space5),
          child: ConstrainedBox(
            constraints: BoxConstraints(maxHeight: _level == 4 ? height - keyboard - 80 : height * 0.6),
            child: _level == 4
                ? BlurIn(key: const ValueKey(4), child: _worktreeForm())
                : SingleChildScrollView(
                    child: BlurIn(
                      key: ValueKey(_level),
                      child: switch (_level) {
                        1 => _menu(),
                        2 => _agents(),
                        5 => _settings(),
                        6 => _models(),
                        7 => _harnesses(),
                        8 => _efforts(),
                        _ => _confirmClose(),
                      },
                    ),
                  ),
          ),
        ),
      ),
    );
  }

  Widget _menu() {
    final count = widget.state.launchers.length;
    final path = widget.workspace.path;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (path != null) Lbl(shortFolder(path)),
        MenuRows(
          children: [
            if (widget.workspace.channel case final channel? when widget.onChannel != null)
              MenuRow(
                name: 'Channel',
                detail: 'its agents coordinate here',
                action: '',
                trailing: ChannelStatus(onHold: channel.onHold, inPlay: channel.inPlay),
                semanticsLabel: 'Channel, ${ChannelStatus.word(channel.onHold, channel.inPlay)}',
                onTap: widget.onChannel,
              ),
            MenuRow(
              name: 'New agent',
              detail: '$count registered',
              action: '›',
              semanticsLabel: 'New agent, $count registered',
              onTap: () => setState(() => _level = 2),
            ),
            if (widget.onCreateWorktree != null && canBranch(widget.workspace))
              MenuRow(
                name: 'New worktree',
                detail: 'a branch of ${widget.workspace.label}, a shell in it',
                action: '›',
                semanticsLabel: 'New worktree of ${widget.workspace.label}',
                onTap: () {
                  setState(() => _level = 4);
                  _focusBranch();
                },
              ),
            MenuRow(
              name: 'Close workspace',
              detail: 'stops every agent and shell in it',
              action: '›',
              semanticsLabel: 'Close ${widget.workspace.label}',
              onTap: widget.state.connection == Connection.live ? () => setState(() => _level = 3) : null,
            ),
          ],
        ),
        if (widget.state.connection == Connection.offline)
          MenuNote('// ${widget.state.host} is offline, so nothing can be closed'),
        if (widget.state.connection == Connection.reconnecting || widget.state.connection == Connection.connecting)
          MenuNote('// reconnecting to ${widget.state.host}', ring: true),
      ],
    );
  }

  Widget _confirmClose() {
    final closure = _closure;
    final busy = closure is CloseWorkspaceSent;
    final done = closure is CloseWorkspaceDone;
    final live = widget.state.connection == Connection.live;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        MenuBack(
          label: 'Back to options',
          onTap: busy || done ? null : () => setState(() => _level = 1),
          muted: busy,
          title: widget.workspace.path == null ? null : shortFolder(widget.workspace.path!),
        ),
        const SizedBox(height: 16),
        Text('Close ${widget.workspace.label}?', style: AtText.display),
        const SizedBox(height: 6),
        Text("// every agent and shell in this workspace stops on ${widget.state.host}. this can't be undone.", style: AtText.label),
        const SizedBox(height: AtSpace.space5),
        if (done)
          SizedBox(height: 56, child: Semantics(liveRegion: true, child: Row(children: [
            Text('✓', style: AtText.mono),
            const SizedBox(width: 8),
            Expanded(child: Text('${widget.workspace.label} closed', style: AtText.ui)),
          ])))
        else
          SlideToConfirm(label: 'slide to close', busyLabel: 'closing …',
            semanticsLabel: 'Close ${widget.workspace.label}', committed: busy, enabled: live,
            onCommit: widget.onClose),
        if (closure is CloseWorkspaceRefused) ...[
          MenuNote("// ${closure.name} wasn't closed", alert: true),
          const SizedBox(height: AtSpace.space2),
          CodeTile(closure.reason),
        ] else if (!live && !busy)
          MenuNote('// reconnecting to ${widget.state.host}', ring: true),
      ],
    );
  }

  /// The back chevron over a level, with the folder beside it. Level 0 is
  /// the sheet's own end: Channel settings goes back to the channel.
  Widget _backRow(int to, {bool enabled = true}) {
    final path = widget.workspace.path;
    final settings = _level >= 5 && _level <= 8;
    return Row(
      children: [
        Semantics(
          button: true,
          label: switch (_level) {
            5 => 'Back to the channel',
            6 || 7 || 8 => 'Back to Channel settings',
            _ => 'Back to ${widget.workspace.label}',
          },
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: !enabled
                ? null
                : to == 0
                ? () => unawaited(Navigator.of(context).maybePop())
                : () => setState(() => _level = to),
            child: SizedBox(
              width: AtSizes.hit,
              height: AtSizes.hit,
              child: Center(child: Glyph(GlyphShape.back, size: 18, color: enabled ? AtColors.ink : AtColors.mu)),
            ),
          ),
        ),
        if (settings)
          Expanded(child: Lbl('${widget.workspace.label} › channel', maxLines: 1))
        else if (path != null)
          Expanded(child: Lbl(shortFolder(path), maxLines: 1)),
      ],
    );
  }

  String? get _channelId => widget.workspace.channel?.id;

  ChannelRoles? get _roles {
    final id = _channelId;
    return id == null ? null : widget.state.channelRoles[id];
  }

  /// The launcher of [kind] as New agent lists it, when the host offers it.
  Launcher? _launcherOf(String kind) {
    for (final l in widget.state.launchers) {
      if (l.kind == kind) return l;
    }
    return null;
  }

  static String _harnessName(String kind) => kind == 'agy' ? 'antigravity' : kind;

  /// Decision BP: a role with no model of its own runs its harness's default, named.
  static String _modelName(HarnessModel? model) => switch (model) {
        null => 'harness default',
        HarnessModel(:final provider?, :final id) => '$provider · $id',
        HarnessModel(:final id) => id,
      };

  static String _effortName(String? effort) => effort ?? 'harness default';

  /// Keeps the role's effort when [harness]'s [model] takes it; drops it when
  /// the new model's levels leave it out or the harness takes none (decision CE).
  String? _keptEffort(String harness, HarnessModel? model) {
    final effort = _roles?.of(_role).choice.effort;
    final efforts = widget.state.harnessModels[harness]?.efforts;
    if (effort == null || efforts == null || !efforts.allows(model, effort)) return null;
    return effort;
  }

  /// Channel settings (decisions BO, CE): each role a harness row, its model
  /// row, and its effort row when the harness takes one.
  Widget _settings() {
    final roles = _roles;
    final read = widget.state.settingsRead;
    final unread = read != null && read.channel == _channelId ? read.failure : null;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        _backRow(0),
        const SizedBox(height: 8),
        Text('Channel settings', style: AtText.display),
        if (unread != null) ...[
          const MenuNote("// the settings didn't load", alert: true),
          const SizedBox(height: AtSpace.space2),
          CodeTile(unread),
        ] else if (roles != null) ...[
          for (final role in AgentRole.values) ..._roleRows(role, roles.of(role)),
          const SizedBox(height: 14),
          const Lbl('// a change applies from the next goal; a lead already running keeps its harness and model'),
        ],
      ],
    );
  }

  List<Widget> _roleRows(AgentRole role, RoleSetting setting) {
    final choice = setting.choice;
    final launcher = _launcherOf(choice.harness);
    final name = launcher?.name ?? _harnessName(choice.harness);
    final model = _modelName(choice.model);
    final efforts = widget.state.harnessModels[choice.harness]?.efforts;
    final effort = _effortName(choice.effort);
    return [
      const SizedBox(height: 18),
      Lbl('// ${role.json}'),
      MenuRows(
        children: [
          MenuRow(
            leading: AgentLogo(choice.harness, size: 22, color: AtColors.ink),
            name: name,
            detail: launcher?.command ?? choice.harness,
            action: '›',
            semanticsLabel: '${role.json} harness, $name',
            onTap: widget.onSetRole == null ? null : () => setState(() {
              _role = role;
              _level = 7;
            }),
          ),
          MenuRow(
            name: model,
            detail: setting.own ? 'set for this channel' : 'host default',
            action: '›',
            semanticsLabel: '${role.json} model, $model',
            onTap: widget.onReadModels == null ? null : () => _openModels(role, choice.harness),
          ),
          if (efforts != null)
            MenuRow(
              name: effort,
              detail: 'effort',
              action: '›',
              semanticsLabel: '${role.json} effort, $effort',
              onTap: widget.onSetRole == null ? null : () => setState(() {
                _role = role;
                _level = 8;
              }),
            ),
        ],
      ),
    ];
  }

  void _openModels(AgentRole role, String harness) {
    _askedModels.add(harness);
    setState(() {
      _role = role;
      _listHarness = harness;
      _level = 6;
    });
    widget.onReadModels?.call(harness);
  }

  /// Choose a model: `harness default` first (decision BP), then what the host
  /// read, the one in force marked `current`; a failed read says so and shows
  /// the host file's list.
  Widget _models() {
    final harness = _listHarness;
    final name = _launcherOf(harness)?.name ?? _harnessName(harness);
    final read = widget.state.harnessModels[harness];
    final setting = _roles?.of(_role);
    final inForce = setting != null && setting.choice.harness == harness;
    bool current(HarnessModel? model) => inForce && setting.choice.model == model;
    final live = widget.state.connection == Connection.live;
    final failed = read?.failed;
    Widget row(HarnessModel? model) {
      final shown = _modelName(model);
      final now = current(model);
      return MenuRow(
        name: shown,
        action: now ? 'current' : '›',
        semanticsLabel: now ? '$shown, current' : shown,
        onTap: !live || widget.onSetRole == null
            ? null
            : () => widget.onSetRole?.call(
                  _role,
                  RoleChoice(harness: harness, model: model, effort: _keptEffort(harness, model)),
                ),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        _backRow(5),
        const SizedBox(height: 8),
        Text('Choose a model', style: AtText.display),
        const SizedBox(height: 14),
        Lbl('// ${_role.json} · $name'),
        if (failed != null) ...[
          MenuNote("// $name's models couldn't be read, so these come from the host file", alert: true),
          const SizedBox(height: AtSpace.space2),
          CodeTile(failed),
        ],
        if (read != null) ...[
          MenuRows(children: [row(null), for (final model in read.models) row(model)]),
          if (failed == null) ...[
            const SizedBox(height: 14),
            Lbl('// read from $name'),
          ],
        ],
        ..._refused(),
      ],
    );
  }

  /// Choose an effort (decision CE): `harness default` first, then the levels
  /// the harness takes for this role's model, the one in force marked
  /// `current`. A pick sets it and returns to Channel settings.
  Widget _efforts() {
    final choice = _roles?.of(_role).choice;
    final harness = choice?.harness ?? '';
    final name = _launcherOf(harness)?.name ?? _harnessName(harness);
    final model = _modelName(choice?.model);
    final efforts = widget.state.harnessModels[harness]?.efforts;
    final live = widget.state.connection == Connection.live;
    Widget row(String? effort) {
      final shown = _effortName(effort);
      final now = choice != null && choice.effort == effort;
      return MenuRow(
        name: shown,
        action: now ? 'current' : '›',
        semanticsLabel: now ? '$shown, current' : shown,
        onTap: !live || choice == null || widget.onSetRole == null
            ? null
            : () {
                widget.onSetRole?.call(
                  _role,
                  RoleChoice(harness: choice.harness, model: choice.model, effort: effort),
                );
                setState(() => _level = 5);
              },
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        _backRow(5),
        const SizedBox(height: 8),
        Text('Choose an effort', style: AtText.display),
        const SizedBox(height: 14),
        Lbl('// ${_role.json} · $name · $model'),
        if (choice != null && efforts != null)
          MenuRows(children: [row(null), for (final level in efforts.levelsFor(choice.model)) row(level)]),
      ],
    );
  }

  /// A setting of this role the host refused, under the list it was picked
  /// from; `current` stays where it was. A placeholder until Open Design
  /// draws it (decision 65).
  List<Widget> _refused() {
    final set = widget.state.roleSet;
    final failure = set?.failure;
    if (set == null || failure == null || set.channel != _channelId || set.role != _role) return const [];
    return [
      const MenuNote("// the setting wasn't saved", alert: true),
      const SizedBox(height: AtSpace.space2),
      CodeTile(failure),
    ];
  }

  /// Choose a harness: New agent's rows, the one in force marked `current`. A
  /// pick sets the role on that harness's own default and opens its model
  /// list at once (decision BP); backing out of it leaves `harness default`.
  /// A placeholder until Open Design draws it (decision 65).
  Widget _harnesses() {
    final setting = _roles?.of(_role);
    final live = widget.state.connection == Connection.live;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        _backRow(5),
        const SizedBox(height: 8),
        Text('Choose a harness', style: AtText.display),
        const SizedBox(height: 14),
        Lbl('// ${_role.json}'),
        MenuRows(
          children: [
            for (final launcher in widget.state.launchers)
              Builder(builder: (context) {
                final now = setting?.choice.harness == launcher.kind;
                return MenuRow(
                  leading: AgentLogo(launcher.kind, size: 22, color: live ? AtColors.ink : AtColors.mu),
                  name: launcher.name,
                  detail: launcher.command,
                  action: now ? 'current' : '›',
                  semanticsLabel: now ? '${launcher.name}, ${launcher.command}, current' : '${launcher.name}, ${launcher.command}',
                  onTap: !live ? null : () => _pickHarness(launcher.kind, now),
                );
              }),
          ],
        ),
        ..._refused(),
      ],
    );
  }

  void _pickHarness(String kind, bool current) {
    if (!current) widget.onSetRole?.call(_role, RoleChoice(harness: kind, effort: _keptEffort(kind, null)));
    _openModels(_role, kind);
  }

  Widget _agents() {
    final state = widget.state;
    final starting = state.starting;
    final canStart = state.connection == Connection.live && starting == null;
    final path = widget.workspace.path;
    final failure = state.startFailure;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Row(
          children: [
            Semantics(
              button: true,
              label: 'Back to ${widget.workspace.label}',
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: starting == null ? () => setState(() => _level = 1) : null,
                child: SizedBox(
                  width: AtSizes.hit,
                  height: AtSizes.hit,
                  child: Center(
                    child: Glyph(
                      GlyphShape.back,
                      size: 18,
                      color: starting == null ? AtColors.ink : AtColors.mu,
                    ),
                  ),
                ),
              ),
            ),
            if (path != null)
              Expanded(
                child: Lbl(shortFolder(path), color: starting == null ? null : AtColors.mu),
              ),
          ],
        ),
        const SizedBox(height: 8),
        Text('New agent', style: AtText.display),
        const SizedBox(height: 18),
        if (state.launchers.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 12),
            child: Lbl('// ${state.host} offers no agents'),
          )
        else
          MenuRows(
            children: [
              for (final launcher in state.launchers)
                MenuRow(
                  leading: AgentLogo(
                    launcher.kind,
                    size: 22,
                    color: canStart ? AtColors.ink : AtColors.mu,
                  ),
                  name: launcher.name,
                  detail: launcher.command,
                  action: starting?.kind == launcher.kind ? 'starting …' : 'start',
                  semanticsLabel: 'Start ${launcher.name} in ${widget.workspace.label}',
                  onTap: canStart ? () => widget.onStart(launcher) : null,
                ),
            ],
          ),
        if (state.connection == Connection.offline)
          MenuNote('// ${state.host} is offline, so nothing can start'),
        if (state.connection == Connection.reconnecting || state.connection == Connection.connecting)
          MenuNote('// reconnecting to ${state.host}', ring: true),
        if (failure != null) ...[
          MenuNote("// ${failure.kind} didn't start", alert: true),
          const SizedBox(height: AtSpace.space2),
          CodeTile(failure.reason),
        ],
      ],
    );
  }

  bool get _sending => _worktree is WorktreeSent;
  bool get _live => widget.state.connection == Connection.live;
  bool get _made => _worktree is WorktreeDone;
  bool get _canCreate => _live && !_sending && !_made && _branch.text.trim().isNotEmpty;

  Launcher? get _launcher {
    for (final l in widget.state.launchers) {
      if (l.kind == _start) return l;
    }
    return null;
  }

  void _create() {
    final create = widget.onCreateWorktree;
    if (create == null || !_canCreate) return;
    final base = _base.text.trim();
    create(_branch.text.trim(), base.isEmpty ? null : base, _start.isEmpty ? null : _start);
  }

  void _pick(String kind) {
    setState(() => _start = kind);
    widget.onWorktreeStart?.call(kind);
  }

  Widget _worktreeForm() {
    final state = widget.state;
    final workspace = widget.workspace;
    final made = _worktree;
    final off = !_live || _sending || _made;
    final launcher = _launcher;
    final path = workspace.path;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Flexible(
          child: SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Semantics(
                      button: true,
                      label: 'Back to ${workspace.label}',
                      child: GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTap: _sending ? null : () => setState(() => _level = 1),
                        child: SizedBox(
                          width: AtSizes.hit,
                          height: AtSizes.hit,
                          child: Center(
                            child: Glyph(GlyphShape.back, size: 18, color: _sending ? AtColors.mu : AtColors.ink),
                          ),
                        ),
                      ),
                    ),
                    if (path != null) Expanded(child: Lbl(shortFolder(path), maxLines: 1)),
                  ],
                ),
                const SizedBox(height: 8),
                Text('New worktree', style: AtText.display),
                const SizedBox(height: 14),
                const Lbl('branch'),
                const SizedBox(height: 6),
                MenuField(
                  controller: _branch,
                  focus: _branchFocus,
                  label: 'Branch',
                  mono: true,
                  enabled: !off,
                  invalid: made is WorktreeRefused,
                  action: TextInputAction.next,
                  onSubmitted: () => _baseFocus.requestFocus(),
                ),
                const SizedBox(height: 18),
                const Lbl('base · optional'),
                const SizedBox(height: 6),
                MenuField(
                  controller: _base,
                  focus: _baseFocus,
                  label: 'Base, optional',
                  hint: 'HEAD',
                  mono: true,
                  enabled: !off,
                  action: TextInputAction.go,
                  onSubmitted: _create,
                ),
                const SizedBox(height: 18),
                const Lbl('start in it'),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    _StartPick(
                      semanticsLabel: 'Only a shell',
                      selected: _start.isEmpty,
                      onTap: off ? null : () => _pick(''),
                      child: Glyph(GlyphShape.shell, size: 22, color: off ? AtColors.mu : AtColors.ink),
                    ),
                    for (final l in state.launchers)
                      _StartPick(
                        semanticsLabel: 'Start ${l.name} in it, ${l.command}',
                        selected: _start == l.kind,
                        onTap: off ? null : () => _pick(l.kind),
                        child: AgentLogo(l.kind, size: 22, color: off ? AtColors.mu : AtColors.ink),
                      ),
                  ],
                ),
                const SizedBox(height: 18),
                ExcludeSemantics(child: Lbl('// ${worktreeCommand(workspace, _branch.text, _base.text)}', maxLines: 4)),
                if (launcher != null) ...[
                  const SizedBox(height: 6),
                  ExcludeSemantics(
                    child: Lbl(
                      '// then herdr agent start ${launcher.kind} --kind ${launcher.kind} --pane <its first pane> -- ${launcher.args.join(' ')}',
                      maxLines: 3,
                    ),
                  ),
                ],
                if (state.connection == Connection.offline)
                  MenuNote('// ${state.host} is offline, so nothing can be created'),
                if (state.connection == Connection.reconnecting || state.connection == Connection.connecting)
                  MenuNote('// reconnecting to ${state.host}', ring: true),
                if (made is WorktreeRefused) ...[
                  const MenuNote("// the worktree wasn't created", alert: true),
                  const SizedBox(height: AtSpace.space2),
                  CodeTile(made.reason),
                ],
                if (made is WorktreeDone && made.startFailed != null) ...[
                  MenuNote("// ${made.start ?? 'the agent'} didn't start", alert: true),
                  const SizedBox(height: AtSpace.space2),
                  CodeTile(made.startFailed!),
                ],
              ],
            ),
          ),
        ),
        const SizedBox(height: AtSpace.space4),
        AtButton(
          label: _sending
              ? 'Creating …'
              : launcher == null
                  ? 'Create worktree'
                  : 'Create worktree, start ${launcher.name}',
          onPressed: _canCreate ? _create : null,
        ),
      ],
    );
  }
}

/// One choice of what starts in a new worktree: the app's own icon for it in a
/// square, outlined in ink when picked. The name is for screen readers.
class _StartPick extends StatelessWidget {
  const _StartPick({
    required this.semanticsLabel,
    required this.selected,
    required this.onTap,
    required this.child,
  });

  final String semanticsLabel;
  final bool selected;
  final VoidCallback? onTap;
  final Widget child;

  @override
  Widget build(BuildContext context) => Semantics(
        button: true,
        selected: selected,
        label: semanticsLabel,
        excludeSemantics: true,
        child: Pressable(
          onTap: onTap,
          child: Container(
            width: AtSizes.tileSize,
            height: AtSizes.tileSize,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              border: Border.all(color: selected ? AtColors.ink : AtColors.line, width: selected ? 1.5 : 1),
            ),
            child: child,
          ),
        ),
      );
}
