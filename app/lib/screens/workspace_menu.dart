/// The workspace menu: the folder, the agents the host can start in it, a new
/// worktree of a main checkout, the Priority switch, and closing it. Opened by holding a workspace
/// name on Home or in the pane switcher.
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
    this.onCreateWorktree,
    this.worktreeStart = '',
    this.onWorktreeStart,
    this.priority = false,
    this.onPriority,
    this.startAt = 1,
    super.key,
  });

  final AppState state;
  final VoidCallback onClose;
  final Workspace workspace;

  /// Opens the workspace's channel; nothing when the host runs no board there.
  final VoidCallback? onChannel;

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

  /// Marked priority: its agents go first in Next (decision AP).
  final bool priority;

  /// Flips [priority]; null (or no folder to mark) leaves the row out.
  final VoidCallback? onPriority;

  /// 4 opens straight on the New worktree form (tests).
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

  /// The remembered pick, while the host still offers it; else a shell.
  String _offered(String kind) =>
      widget.state.launchers.any((l) => l.kind == kind) ? kind : '';

  @override
  void initState() {
    super.initState();
    _branch.addListener(_changed);
    _base.addListener(_changed);
    if (_level == 4) _focusBranch();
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
      // Back on a list or form returns to the menu; on the menu it closes.
      canPop: !busy && (_level == 1 || _closure is CloseWorkspaceDone),
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && _level != 1 && !busy) setState(() => _level = 1);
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
                    child: BlurIn(key: ValueKey(_level), child: _level == 1 ? _menu() : _level == 2 ? _agents() : _confirmClose()),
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
            if (widget.onPriority case final onPriority? when path != null)
              MenuRow(
                name: 'Priority',
                detail: 'its agents go first in Next',
                action: '',
                toggled: widget.priority,
                semanticsLabel: 'Priority for ${widget.workspace.label}, its agents go first in Next',
                onTap: onPriority,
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
        Row(children: [
          Semantics(button: true, label: 'Back to options', child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: busy || done ? null : () => setState(() => _level = 1),
            child: SizedBox(width: AtSizes.hit, height: AtSizes.hit,
              child: Center(child: Glyph(GlyphShape.back, size: 18, color: busy ? AtColors.mu : AtColors.ink))),
          )),
          if (widget.workspace.path != null) Expanded(child: Lbl(shortFolder(widget.workspace.path!), maxLines: 1)),
        ]),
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
