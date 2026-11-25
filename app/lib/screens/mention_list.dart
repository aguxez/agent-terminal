/// The `@` list: the channel's members over the box, in the slash list's look
/// (decisions V, BG). It follows typing: it rises 4px as it opens ([RiseIn],
/// decision BS) and goes at once.
library;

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
