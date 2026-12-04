/// The slash list: what a harness accepts after a `/`, shown above the input
/// while the input holds only `/` and a partial name (Open Design decision V).
library;

import 'package:material_ui/material_ui.dart';

import '../design/style.dart';
import '../design/tokens.dart';
import '../proto/messages.dart';

/// At most this many rows; the list scrolls inside itself.
const slashRowsMax = 30;

enum SlashGroup {
  recent('recent'),
  commands('commands'),
  skills('skills');

  const SlashGroup(this.label);

  final String label;
}

final class SlashRow {
  const SlashRow(this.command, this.group);

  final SlashCommand command;
  final SlashGroup group;
}

final _typed = RegExp(r'^/(\S*)$');

/// The partial name after the `/`, lower-cased, or null when [text] is not a
/// lone slash word (nothing typed, a space already, or not at the start).
String? slashQuery(String text) => _typed.firstMatch(text)?.group(1)?.toLowerCase();

/// The rows for [query]: with nothing typed, recent then commands then skills;
/// otherwise commands then skills, names starting with [query] before names containing it.
List<SlashRow> slashRows({
  required String query,
  required List<SlashCommand> commands,
  required List<String> recent,
}) {
  SlashGroup group(SlashCommand c) => c.kind == SlashKind.command ? SlashGroup.commands : SlashGroup.skills;
  if (query.isEmpty) {
    final byName = {for (final c in commands) c.name: c};
    final first = [for (final name in recent) ?byName[name]];
    final firstNames = {for (final c in first) c.name};
    return [
      for (final c in first) SlashRow(c, SlashGroup.recent),
      for (final c in commands)
        if (!firstNames.contains(c.name)) SlashRow(c, group(c)),
    ].take(slashRowsMax).toList(growable: false);
  }
  int rank(SlashCommand c) => c.name.startsWith(query) ? 0 : 1;
  final hits = [
    for (final (i, c) in commands.indexed)
      if (c.name.contains(query)) (i, c),
  ]..sort((a, b) {
      final byGroup = group(a.$2).index.compareTo(group(b.$2).index);
      if (byGroup != 0) return byGroup;
      final byRank = rank(a.$2).compareTo(rank(b.$2));
      return byRank != 0 ? byRank : a.$1.compareTo(b.$1);
    });
  return [for (final (_, c) in hits.take(slashRowsMax)) SlashRow(c, group(c))];
}

/// The panel a list sits in, above the box: paper, a hairline under it, and
/// rows that scroll inside themselves. The slash list and the `@`
/// list are this one panel, in the same look (decisions V, BG).
class SuggestionPanel extends StatelessWidget {
  const SuggestionPanel({
    required this.label,
    required this.children,
    this.ruleAbove = false,
    this.maxHeight = 248,
    super.key,
  });

  /// What a screen reader calls the list.
  final String label;

  /// A hairline above, when the list sits under the working line rather than the foot's own edge.
  final bool ruleAbove;
  final double maxHeight;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) => Container(
        constraints: BoxConstraints(maxHeight: maxHeight),
        decoration: BoxDecoration(
          color: AtColors.paper,
          border: Border(
            top: ruleAbove ? BorderSide(color: AtColors.line) : BorderSide.none,
            bottom: BorderSide(color: AtColors.line),
          ),
        ),
        child: Semantics(
          container: true,
          label: label,
          child: ListView(
            padding: const EdgeInsets.only(top: 2, bottom: 6),
            shrinkWrap: true,
            children: children,
          ),
        ),
      );
}

/// A group's heading inside [SuggestionPanel]: `// commands`.
class SuggestionGroup extends StatelessWidget {
  const SuggestionGroup(this.label, {super.key});

  final String label;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.fromLTRB(AtSpace.edgeSheet, 10, AtSpace.edgeSheet, 4),
        child: ExcludeSemantics(child: Lbl('// $label')),
      );
}

/// One row of [SuggestionPanel]. The marked row takes --tile and a 2px ink
/// edge, whose width it takes out of its padding so nothing shifts.
class SuggestionRow extends StatelessWidget {
  const SuggestionRow({
    required this.selected,
    required this.onTap,
    required this.child,
    this.semanticsLabel,
    super.key,
  });

  final bool selected;
  final VoidCallback onTap;
  final String? semanticsLabel;
  final Widget child;

  @override
  Widget build(BuildContext context) => Semantics(
        button: true,
        selected: selected,
        label: semanticsLabel,
        onTap: onTap,
        excludeSemantics: true,
        // The box keeps the keyboard and its arrows walk these rows.
        child: Pressable(
          ring: false,
          onTap: onTap,
          child: Container(
            constraints: const BoxConstraints(minHeight: AtSizes.hit),
            padding: EdgeInsets.fromLTRB(AtSpace.edgeSheet - (selected ? 2 : 0), 0, AtSpace.edgeSheet, 0),
            decoration: BoxDecoration(
              color: selected ? AtColors.tile : null,
              border: selected ? Border(left: BorderSide(color: AtColors.ink, width: 2)) : null,
            ),
            child: child,
          ),
        ),
      );
}

/// The list itself. It appears and goes without animation: it follows typing,
/// which happens far too often to wait for motion.
class SlashList extends StatefulWidget {
  const SlashList({
    required this.rows,
    required this.query,
    required this.selected,
    required this.onPick,
    this.ruleAbove = false,
    super.key,
  });

  /// A hairline above, when the list sits under the working line rather than the foot's own edge.
  final bool ruleAbove;
  final List<SlashRow> rows;
  final String query;
  final int selected;
  final void Function(SlashCommand) onPick;

  @override
  State<SlashList> createState() => _SlashListState();
}

class _SlashListState extends State<SlashList> {
  final _selectedKey = GlobalKey();

  @override
  void didUpdateWidget(SlashList old) {
    super.didUpdateWidget(old);
    if (old.selected == widget.selected) return;
    final policy = widget.selected > old.selected
        ? ScrollPositionAlignmentPolicy.keepVisibleAtEnd
        : ScrollPositionAlignmentPolicy.keepVisibleAtStart;
    // Arrow keys move the highlight; keep it in view, with no scroll animation.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final row = _selectedKey.currentContext;
      if (row != null && row.mounted) Scrollable.ensureVisible(row, alignmentPolicy: policy);
    });
  }

  @override
  Widget build(BuildContext context) {
    final children = <Widget>[];
    SlashGroup? group;
    for (final (i, row) in widget.rows.indexed) {
      if (row.group != group) {
        group = row.group;
        children.add(SuggestionGroup(row.group.label));
      }
      final selected = i == widget.selected;
      children.add(_SlashRowView(
        key: selected ? _selectedKey : null,
        command: row.command,
        query: widget.query,
        selected: selected,
        onTap: () => widget.onPick(row.command),
      ));
    }
    return SuggestionPanel(
      label: 'Commands and skills',
      ruleAbove: widget.ruleAbove,
      children: children,
    );
  }
}

class _SlashRowView extends StatelessWidget {
  const _SlashRowView({
    required this.command,
    required this.query,
    required this.selected,
    required this.onTap,
    super.key,
  });

  final SlashCommand command;
  final String query;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final name = command.name;
    final at = query.isEmpty ? -1 : name.indexOf(query);
    final base = AtText.mono.copyWith(fontSize: AtType.textSm, color: AtColors.inkSoft);
    final hit = base.copyWith(color: AtColors.ink, fontWeight: FontWeight.w500);
    return SuggestionRow(
      selected: selected,
      semanticsLabel: '/$name, ${command.description}',
      onTap: onTap,
      child: LayoutBuilder(
        builder: (context, box) => Row(
          children: [
            // A skill's name has no limit: it leaves its description a share.
            ConstrainedBox(
              constraints: BoxConstraints(maxWidth: box.maxWidth * 0.7),
              child: Text.rich(
                TextSpan(style: base, children: [
                  const TextSpan(text: '/'),
                  if (at < 0)
                    TextSpan(text: name)
                  else ...[
                    TextSpan(text: name.substring(0, at)),
                    TextSpan(text: query, style: hit),
                    TextSpan(text: name.substring(at + query.length)),
                  ],
                ]),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            const SizedBox(width: AtSpace.space3),
            Expanded(
              child: Text(
                command.description,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: AtText.small.copyWith(color: AtColors.mu),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
