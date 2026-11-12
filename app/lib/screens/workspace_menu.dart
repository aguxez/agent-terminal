/// The workspace menu: the folder, and the agents the host can start in it.
/// Opened by holding a workspace name on Home.
library;

import 'dart:ui' show ImageFilter;

import 'package:flutter/widgets.dart';

import '../design/style.dart';
import '../design/tokens.dart';
import '../proto/messages.dart';
import '../state/app_state.dart';
import '../state/derive.dart';

class WorkspaceMenu extends StatefulWidget {
  const WorkspaceMenu({
    required this.state,
    required this.workspace,
    required this.onStart,
    this.startedPane,
    super.key,
  });

  final AppState state;
  final Workspace workspace;

  /// Asks the host to start one of its launchers; does nothing when it cannot.
  final void Function(Launcher) onStart;

  /// The pane the host answered with; the menu closes on it so the app can
  /// open that terminal.
  final String? startedPane;

  @override
  State<WorkspaceMenu> createState() => _WorkspaceMenuState();
}

class _WorkspaceMenuState extends State<WorkspaceMenu> {
  int _level = 1;

  @override
  void didUpdateWidget(WorkspaceMenu old) {
    super.didUpdateWidget(old);
    final pane = widget.startedPane;
    if (pane == null || pane == old.startedPane || !mounted) return;
    // Pop after this build: the sheet arrives with the answer, not during it.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) Navigator.of(context).pop(pane);
    });
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      // Back on the Agents list returns to the menu; on the menu it closes.
      canPop: _level == 1,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && _level == 2) setState(() => _level = 1);
      },
      child: SheetSurface(
        padding: const EdgeInsets.fromLTRB(AtSpace.edgeSheet, 6, AtSpace.edgeSheet, AtSpace.space5),
        child: ConstrainedBox(
          constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * 0.6),
          child: SingleChildScrollView(
            child: _FadeIn(key: ValueKey(_level), child: _level == 1 ? _menu() : _agents()),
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
        _Rows(
          children: [
            _MenuRow(
              name: 'Agents',
              detail: '$count registered',
              action: '›',
              semanticsLabel: 'Agents, $count registered',
              onTap: () => setState(() => _level = 2),
            ),
          ],
        ),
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
        Text('Agents', style: AtText.display),
        const SizedBox(height: 18),
        if (state.launchers.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 12),
            child: Lbl('// ${state.host} offers no agents'),
          )
        else
          _Rows(
            children: [
              for (final launcher in state.launchers)
                _MenuRow(
                  leading: AgentLogo(
                    launcher.kind,
                    size: 22,
                    color: canStart ? AtColors.ink : AtColors.mu,
                  ),
                  name: launcher.kind,
                  detail: launcher.command,
                  action: starting?.kind == launcher.kind ? 'starting …' : 'start',
                  semanticsLabel: 'Start ${launcher.kind} in ${widget.workspace.label}',
                  onTap: canStart ? () => widget.onStart(launcher) : null,
                ),
            ],
          ),
        if (state.connection == Connection.offline)
          _Note('// ${state.host} is offline, so nothing can start'),
        if (state.connection == Connection.reconnecting || state.connection == Connection.connecting)
          _Note('// reconnecting to ${state.host}', ring: true),
        if (failure != null) ...[
          _Note("// ${failure.kind} didn't start", alert: true),
          const SizedBox(height: AtSpace.space2),
          CodeTile(failure.reason),
        ],
      ],
    );
  }
}

/// The list: a hairline over the first row, under each of them.
class _Rows extends StatelessWidget {
  const _Rows({required this.children});

  final List<Widget> children;

  @override
  Widget build(BuildContext context) => Container(
        margin: const EdgeInsets.only(top: 12),
        decoration: const BoxDecoration(
          border: Border(top: BorderSide(color: AtColors.line)),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: children,
        ),
      );
}

class _MenuRow extends StatelessWidget {
  const _MenuRow({
    required this.name,
    required this.detail,
    required this.action,
    required this.semanticsLabel,
    this.leading,
    this.onTap,
  });

  final String name;
  final String detail;

  /// `›` to go deeper, `start` to do it; `starting …` while the host works.
  final String action;
  final String semanticsLabel;
  final Widget? leading;

  /// Null disables the row: name, mark and action all mute to `--mu`.
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final enabled = onTap != null;
    final ink = enabled ? AtColors.ink : AtColors.mu;
    final leading = this.leading;
    return Semantics(
      button: true,
      label: semanticsLabel,
      onTap: onTap,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: Container(
          constraints: const BoxConstraints(minHeight: 60),
          padding: const EdgeInsets.symmetric(vertical: 8),
          decoration: const BoxDecoration(
            border: Border(bottom: BorderSide(color: AtColors.line)),
          ),
          child: Row(
            children: [
              if (leading != null) ...[
                SizedBox(width: 24, child: Center(child: leading)),
                const SizedBox(width: AtSpace.space3),
              ],
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Text(
                      name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: AtText.ui.copyWith(fontSize: 17, color: ink),
                    ),
                    const SizedBox(height: 2),
                    Lbl(detail),
                  ],
                ),
              ),
              const SizedBox(width: AtSpace.space3),
              ExcludeSemantics(child: Lbl(action, color: ink)),
            ],
          ),
        ),
      ),
    );
  }
}

/// A note under the list: ink mono, never orange or yellow.
class _Note extends StatelessWidget {
  const _Note(this.text, {this.alert = false, this.ring = false});

  final String text;

  /// The failure note is the one a screen reader should announce.
  final bool alert;
  final bool ring;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(top: 14),
        child: Row(
          children: [
            if (ring) ...[
              const StatusDot(hollow: true),
              const SizedBox(width: 6),
            ],
            Flexible(
              child: Semantics(
                liveRegion: alert,
                child: Text(text, style: AtText.label.copyWith(color: AtColors.ink)),
              ),
            ),
          ],
        ),
      );
}

/// A state change in place: the other level arrives out of a 2px blur.
class _FadeIn extends StatelessWidget {
  const _FadeIn({required this.child, super.key});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    if (MediaQuery.disableAnimationsOf(context)) return child;
    return TweenAnimationBuilder<double>(
      tween: Tween(begin: 0, end: 1),
      duration: const Duration(milliseconds: 200),
      curve: AtMotion.easeOut,
      builder: (context, t, child) {
        final content = t >= 1
            ? child!
            : ImageFiltered(
                imageFilter: ImageFilter.blur(sigmaX: 2 * (1 - t), sigmaY: 2 * (1 - t)),
                child: child,
              );
        return Opacity(opacity: t, child: content);
      },
      child: child,
    );
  }
}
