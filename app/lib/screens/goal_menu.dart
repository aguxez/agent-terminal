/// A goal's menu (decision BP): opened by holding its line in the channel.
/// The goal at its top and one row, Close goal, which confirms the way Close
/// workspace does.
library;

import 'package:material_ui/material_ui.dart';

import '../design/style.dart';
import '../design/tokens.dart';
import '../proto/messages.dart';
import '../state/app_state.dart';
import '../state/derive.dart';
import 'menu_parts.dart';
import 'slide_to_confirm.dart';

/// Whether a goal is over: the host closes none of these, so its menu's
/// Close goal is disabled.
bool goalFinished(ChannelGoal goal) =>
    goal.state == TaskState.done || goal.state == TaskState.canceled || goal.state == TaskState.failed;

class GoalMenu extends StatefulWidget {
  const GoalMenu({
    required this.state,
    required this.goal,
    required this.onClose,
    this.onTerminal,
    this.startAt = 1,
    super.key,
  });

  final AppState state;
  final ChannelGoal goal;

  /// Asks the host to close the goal.
  final VoidCallback onClose;

  /// Opens the lead's terminal (decision BY); null while it has none.
  final VoidCallback? onTerminal;

  /// 2 opens straight on the confirm level (tests).
  final int startAt;

  @override
  State<GoalMenu> createState() => _GoalMenuState();
}

class _GoalMenuState extends State<GoalMenu> {
  late bool _confirm = widget.startAt == 2;
  bool _leaving = false;

  GoalClose? get _close => widget.state.closes[widget.goal.id];

  bool get _busy => _close != null && _close?.failure == null;

  @override
  void didUpdateWidget(GoalMenu old) {
    super.didUpdateWidget(old);
    final before = old.state.closes[widget.goal.id];
    final sent = before != null && before.failure == null;
    // The host said closed, or the feed ended the goal under the menu: the
    // log's line says the rest, so the sheet goes. A goal that was over when
    // the menu opened keeps it, with its row disabled. This phone's own close
    // draws the goal canceled at once, so while it is in flight the sheet
    // waits for the host's answer (and its refusal).
    if ((sent && _close == null) || (!_busy && !goalFinished(old.goal) && goalFinished(widget.goal))) _leave();
  }

  void _leave() {
    if (_leaving) return;
    _leaving = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) Navigator.of(context).maybePop();
    });
  }

  String get _head => '#${widget.goal.id} · ${goalHead(widget.state, widget.goal).title}';

  @override
  Widget build(BuildContext context) {
    final busy = _busy;
    return PopScope(
      // Back on the confirm returns to the menu; on the menu it closes.
      canPop: _leaving || (!busy && !_confirm),
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && _confirm && !busy) setState(() => _confirm = false);
      },
      child: SheetSurface(
        padding: const EdgeInsets.fromLTRB(AtSpace.edgeSheet, 6, AtSpace.edgeSheet, AtSpace.space5),
        child: ConstrainedBox(
          constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * 0.6),
          child: SingleChildScrollView(
            child: BlurIn(key: ValueKey(_confirm), child: _confirm ? _confirmClose(busy) : _menu()),
          ),
        ),
      ),
    );
  }

  Widget _menu() {
    final over = goalFinished(widget.goal);
    return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Lbl(_head, maxLines: 1),
          MenuRows(
            children: [
              if (widget.onTerminal case final open?)
                MenuRow(
                  name: 'Open the terminal',
                  detail: '${goalHolder(widget.state, widget.goal)}, the lead',
                  action: '›',
                  semanticsLabel: "Open the terminal of #${widget.goal.id}'s lead",
                  onTap: open,
                ),
              MenuRow(
                name: 'Close goal',
                detail: over ? '#${widget.goal.id} is already ${taskWord(widget.goal.state)}' : 'its lead stops; the goal reads canceled',
                action: '›',
                semanticsLabel: 'Close goal #${widget.goal.id}',
                onTap: over ? null : () => setState(() => _confirm = true),
              ),
            ],
          ),
        ],
      );
  }

  Widget _confirmClose(bool busy) {
    final id = widget.goal.id;
    final live = widget.state.connection == Connection.live;
    final failure = _close?.failure;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        MenuBack(
          label: 'Back to #$id',
          onTap: busy ? null : () => setState(() => _confirm = false),
          muted: busy,
          title: _head,
        ),
        const SizedBox(height: 16),
        Text('Close #$id?', style: AtText.display),
        const SizedBox(height: 6),
        Text("// its lead stops and the goal reads canceled. this can't be undone.", style: AtText.label),
        const SizedBox(height: AtSpace.space5),
        SlideToConfirm(
          label: 'slide to close',
          busyLabel: 'closing …',
          semanticsLabel: 'Close #$id',
          committed: busy,
          enabled: live,
          onCommit: widget.onClose,
        ),
        if (failure != null) ...[
          MenuNote("// #$id wasn't closed", alert: true),
          const SizedBox(height: AtSpace.space2),
          CodeTile(failure),
        ] else if (!live && !busy)
          MenuNote('// reconnecting to ${widget.state.host}', ring: true),
      ],
    );
  }
}
