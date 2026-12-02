/// The `@` list: the workspace's agents over the box, in the slash list's look
/// (decisions V, BG). It follows typing: it rises 4px as it opens ([RiseIn],
/// decision BS) and goes at once.
library;

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../design/style.dart';
import '../design/tokens.dart';
import '../proto/messages.dart';
import '../state/app_state.dart';
import '../state/derive.dart';
import 'home.dart' show AgentTile;
import 'slash_list.dart';

/// Decision BS: the list opens 4px up out of nothing in `--t-fade`. Rebuilds
/// while typing keep it; reduced motion shows it at once.
class RiseIn extends StatelessWidget {
  const RiseIn({required this.child, super.key});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    if (MediaQuery.disableAnimationsOf(context)) return child;
    return TweenAnimationBuilder<double>(
      tween: Tween(begin: 0, end: 1),
      duration: AtMotion.tFade,
      curve: AtMotion.easeOut,
      builder: (context, t, child) => Opacity(
        opacity: t,
        child: Transform.translate(offset: Offset(0, 4 * (1 - t)), child: child),
      ),
      child: child,
    );
  }
}

/// At most this many rows; the list scrolls inside itself.
const mentionRowsMax = 30;

/// What a box offers for the `@` it ends in: the agents that match, and what
/// follows the `@`.
typedef MentionMatches = ({List<Pane> rows, String query});

/// The `@` list's state in one box (decision BI): its mark, the text Escape
/// closed it at, and its keys.
class MentionBox {
  MentionBox({required this.controller, required this.focus, required this.changed});

  final TextEditingController controller;
  final FocusNode focus;

  /// The list needs drawing again.
  final VoidCallback changed;

  int _mark = 0;
  String _text = '';
  String? _dismissed;

  /// The box's text moved: the mark goes back to the top.
  void typed() {
    final text = controller.text;
    if (text == _text) return;
    _text = text;
    _mark = 0;
    if (text != _dismissed) _dismissed = null;
  }

  /// Null while the list is closed.
  MentionMatches? matches(AppState state, Workspace? workspace) {
    if (workspace == null) return null;
    final text = controller.text;
    final query = mentionQuery(text);
    if (query == null || text == _dismissed) return null;
    final rows = mentionRows(state, channelMentionRows(workspace), query).take(mentionRowsMax).toList();
    return rows.isEmpty ? null : (rows: rows, query: query);
  }

  int selected(MentionMatches list) => _mark.clamp(0, list.rows.length - 1);

  /// Picking an agent leaves `@<name> ` where the partial was, and the list goes.
  void pick(AppState state, Pane pane) {
    final text = controller.text;
    final start = mentionStart(text);
    if (start < 0) return;
    final next = '${text.substring(0, start)}@${agentName(state, pane)} ';
    controller.value = TextEditingValue(text: next, selection: TextSelection.collapsed(offset: next.length));
    _dismissed = null;
    _text = next;
    _mark = 0;
    changed();
    focus.requestFocus();
  }

  /// ↑ ↓ walk the list, Enter and Tab take the marked agent, Escape closes it.
  /// The box's own Enter only adds a line, so the list takes the key first.
  KeyEventResult onKey(AppState state, MentionMatches? list, KeyEvent event) {
    if (list == null || event is KeyUpEvent) return KeyEventResult.ignored;
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.arrowDown || key == LogicalKeyboardKey.arrowUp) {
      final step = key == LogicalKeyboardKey.arrowDown ? 1 : -1;
      _mark = (_mark + step) % list.rows.length;
      changed();
      return KeyEventResult.handled;
    }
    if (event is KeyRepeatEvent) return KeyEventResult.ignored;
    if (key == LogicalKeyboardKey.tab || key == LogicalKeyboardKey.enter || key == LogicalKeyboardKey.numpadEnter) {
      pick(state, list.rows[selected(list)]);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.escape) {
      _dismissed = controller.text;
      changed();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }
}

class MentionList extends StatelessWidget {
  const MentionList({
    required this.state,
    required this.rows,
    required this.query,
    required this.selected,
    required this.onPick,
    this.stale = false,
    super.key,
  });

  final AppState state;
  final List<Pane> rows;

  /// What follows the `@`, for the mark inside each name; empty lists them all.
  final String query;
  final int selected;
  final void Function(Pane) onPick;

  /// Without a live connection no tile may claim to be working.
  final bool stale;

  @override
  Widget build(BuildContext context) => SuggestionPanel(
    label: 'Agents',
    maxHeight: 280,
    children: [
      const SuggestionGroup('agents'),
      for (final (i, pane) in rows.indexed)
        _MentionRow(
          state: state,
          pane: pane,
          query: query,
          selected: i == selected,
          stale: stale,
          onTap: () => onPick(pane),
        ),
    ],
  );
}

class _MentionRow extends StatelessWidget {
  const _MentionRow({
    required this.state,
    required this.pane,
    required this.query,
    required this.selected,
    required this.stale,
    required this.onTap,
  });

  final AppState state;
  final Pane pane;
  final String query;
  final bool selected;
  final bool stale;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final name = agentName(state, pane);
    final at = query.isEmpty ? -1 : name.toLowerCase().indexOf(query);
    final base = AtText.ui.copyWith(color: AtColors.ink);
    return SuggestionRow(
      selected: selected,
      semanticsLabel: '$name, ${(pane.shown ?? AgentStatus.idle).word}',
      onTap: onTap,
      child: Row(
        children: [
          AgentTile(pane: pane, size: 24, glyph: 14, corner: 6, stale: stale),
          const SizedBox(width: AtSpace.space3),
          Flexible(
            child: Text.rich(
              TextSpan(
                style: base,
                children: [
                  if (at < 0)
                    TextSpan(text: name)
                  else ...[
                    TextSpan(text: name.substring(0, at)),
                    TextSpan(
                      text: name.substring(at, at + query.length),
                      style: base.copyWith(fontWeight: FontWeight.w500),
                    ),
                    TextSpan(text: name.substring(at + query.length)),
                  ],
                ],
              ),
              maxLines: 1,
              softWrap: false,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          const SizedBox(width: AtSpace.space3),
          Text((pane.shown ?? AgentStatus.idle).word, style: AtText.label.copyWith(color: AtColors.mu)),
        ],
      ),
    );
  }
}
