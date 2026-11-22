/// The `@` list: the channel's members over the box, in the slash list's look
/// (decisions V, BG). It follows typing, so it appears and goes without
/// animation.
library;

import 'package:material_ui/material_ui.dart';

import '../design/style.dart';
import '../design/tokens.dart';
import '../proto/messages.dart';
import '../state/app_state.dart';
import '../state/derive.dart';
import 'home.dart' show AgentTile;
import 'slash_list.dart';

/// At most this many rows; the list scrolls inside itself.
const mentionRowsMax = 30;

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
        label: 'Members',
        maxHeight: 280,
        children: [
          const SuggestionGroup('members'),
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
      semanticsLabel: '$name, ${_stateWord(pane.shown ?? AgentStatus.idle)}',
      onTap: onTap,
      child: Row(
        children: [
          AgentTile(pane: pane, size: 24, glyph: 14, corner: 6, stale: stale),
          const SizedBox(width: AtSpace.space3),
          Flexible(
            child: Text.rich(
              TextSpan(style: base, children: [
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
              ]),
              maxLines: 1,
              softWrap: false,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          const SizedBox(width: AtSpace.space3),
          Text(
            _stateWord(pane.shown ?? AgentStatus.idle),
            style: AtText.label.copyWith(color: AtColors.mu),
          ),
        ],
      ),
    );
  }

  static String _stateWord(AgentStatus status) => switch (status) {
        AgentStatus.blocked => 'needs you',
        AgentStatus.working => 'working',
        AgentStatus.done => 'finished',
        AgentStatus.idle => 'resting',
      };
}
