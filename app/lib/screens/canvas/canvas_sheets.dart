/// The canvas's sheets about notes and finished goals: the shelf, the list a
/// gathered group is added to by name, and the pile an agent sorted (Open
/// Design `explorations/beyond-chat/canvas.html`).
library;

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';

import '../../design/focus_ring.dart';
import '../../design/glass.dart';
import '../../design/pane.dart';
import '../../design/style.dart';
import '../../design/tokens.dart';
import '../../proto/messages.dart';
import '../../state/canvas_aside.dart';
import '../../state/canvas_model.dart';
import '../menu_parts.dart';

Future<T?> _sheet<T>(BuildContext context, WidgetBuilder builder) => atSheet<T>(
      context: context,
      backgroundColor: const Color(0x00000000),
      barrierColor: AtColors.scrim,
      isScrollControlled: true,
      sheetAnimationStyle: sheetMotion(context),
      builder: builder,
    );

/// A head, then rows that scroll, then what stays under them.
class _CanvasSheet extends StatelessWidget {
  const _CanvasSheet({required this.head, required this.rows, this.under});

  final String head;
  final List<Widget> rows;
  final Widget? under;

  @override
  Widget build(BuildContext context) => SheetSurface(
        child: ConstrainedBox(
          constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * 0.7),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const SizedBox(height: AtSpace.space3),
              Semantics(liveRegion: true, child: Lbl(head, maxLines: 2)),
              const SizedBox(height: AtSpace.space2),
              Flexible(child: ListView(shrinkWrap: true, padding: EdgeInsets.zero, children: rows)),
              if (under case final under?) ...[const SizedBox(height: AtSpace.space3), under],
            ],
          ),
        ),
      );
}

/// One row under a hairline: a name over its mono line, and a word at the end.
class _Row extends StatelessWidget {
  const _Row({required this.title, required this.line, this.end, this.onTap, this.rule = true});

  final String title;
  final String line;
  final Widget? end;
  final VoidCallback? onTap;

  /// The hairline over it.
  final bool rule;

  @override
  Widget build(BuildContext context) {
    final row = Container(
      constraints: const BoxConstraints(minHeight: 60),
      padding: const EdgeInsets.symmetric(vertical: AtSpace.space2),
      decoration: rule ? BoxDecoration(border: Border(top: BorderSide(color: AtColors.line))) : null,
      child: Row(
        children: [
          Expanded(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title, maxLines: 2, overflow: TextOverflow.ellipsis, style: AtText.ui.copyWith(fontSize: 17)),
                const SizedBox(height: AtSpace.spaceHalf),
                // Beside a button a parked line takes a third, never cut.
                Lbl(line, maxLines: 3),
              ],
            ),
          ),
          if (end case final end?) ...[const SizedBox(width: AtSpace.space3), end],
        ],
      ),
    );
    final tap = onTap;
    if (tap == null) return MergeSemantics(child: row);
    return MergeSemantics(
      child: Semantics(
        button: true,
        onTap: tap,
        child: FocusRing(onActivate: tap, child: Pressable(onTap: tap, child: row)),
      ),
    );
  }
}

/// The ink block that marks news.
class NewBlock extends StatelessWidget {
  const NewBlock(this.word, {super.key});

  final String word;

  @override
  Widget build(BuildContext context) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
        decoration: BoxDecoration(
          color: AtColors.ink,
          borderRadius: BorderRadius.circular(AtGlassRadii.pill),
        ),
        child: Text(word, maxLines: 1, style: AtText.mono.copyWith(color: AtColors.bg)),
      );
}

/// The way to the finished goals, over the canvas's corner.
class ShelfButton extends StatelessWidget {
  const ShelfButton({required this.shelf, required this.onTap, super.key});

  final Shelf shelf;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    if (shelf.isEmpty) return const SizedBox.shrink();
    final news = shelf.news.length;
    final said = 'finished · ${shelf.count}';
    return Semantics(
      container: true,
      button: true,
      label: news == 0 ? said : '$said, $news new',
      excludeSemantics: true,
      onTap: onTap,
      child: FocusRing(
        onActivate: onTap,
        child: Pressable(
          onTap: onTap,
          child: AtGlass(
            borderRadius: AtGlassRadii.pill,
            strong: true,
            padding: const EdgeInsets.symmetric(horizontal: AtSpace.space3),
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: AtSizes.hit),
              child: Wrap(
                runAlignment: WrapAlignment.center,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Text(said, style: AtText.mono.copyWith(color: AtColors.ink)),
                  BlurSwap(
                    child: news == 0
                        ? const SizedBox.shrink()
                        : Padding(
                            key: ValueKey(news),
                            padding: const EdgeInsets.only(left: AtSpace.space2),
                            child: NewBlock('$news new'),
                          ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// A parked goal: its row opens it, and `Bring back` stands beside the row,
/// not inside it, so each is its own touch and its own words.
class _ParkedRow extends StatelessWidget {
  const _ParkedRow({required this.goal, required this.onOpen, required this.onBringBack, super.key});

  final ShelfGoal goal;
  final VoidCallback onOpen;
  final VoidCallback onBringBack;

  @override
  Widget build(BuildContext context) => DecoratedBox(
        decoration: BoxDecoration(border: Border(top: BorderSide(color: AtColors.line))),
        child: Row(
          children: [
            Expanded(child: _Row(title: '#${goal.id} ${goal.title}', line: goal.line, rule: false, onTap: onOpen)),
            const SizedBox(width: AtSpace.space3),
            Semantics(
              container: true,
              button: true,
              enabled: !goal.going,
              label: 'Bring back #${goal.id} ${goal.title}',
              excludeSemantics: true,
              onTap: goal.going ? null : onBringBack,
              child: AtButton(
                label: 'Bring back',
                look: ButtonLook.ghost,
                small: true,
                expand: false,
                onPressed: goal.going ? null : onBringBack,
              ),
            ),
          ],
        ),
      );
}

/// The shelf: what waits on your review first, which putting away never
/// touches; then what you parked; then what is finished, the unseen first.
Future<void> showShelfSheet({
  required BuildContext context,
  required ValueListenable<CanvasAside> aside,
  required ValueChanged<ShelfGoal> onOpen,
  required ValueChanged<ShelfGoal> onReview,
  required ValueChanged<ShelfGoal> onBringBack,
  required ValueChanged<List<ShelfGoal>> onPutAway,
}) =>
    _sheet<void>(context, (sheet) {
      void leave(VoidCallback then) {
        Navigator.of(sheet).pop();
        then();
      }

      return ValueListenableBuilder(
        valueListenable: aside,
        builder: (context, now, _) {
          final shelf = now.shelf;
          final news = shelf.news;
          final finished = '// finished${news.isEmpty ? '' : ' · ${news.length} new'}';
          final sections = <(String, List<Widget>)>[
            if (shelf.waiting.isNotEmpty)
              (
                '// waiting on you · ${shelf.waiting.length}',
                [
                  for (final goal in shelf.waiting)
                    _Row(
                      title: '#${goal.id} ${goal.title}',
                      line: goal.line,
                      end: Lbl(goal.waits == Waits.read ? 'to read ›' : 'to review ›'),
                      onTap: () => leave(() => onReview(goal)),
                    ),
                ],
              ),
            if (shelf.parked.isNotEmpty)
              (
                '// parked',
                [
                  for (final goal in shelf.parked)
                    _ParkedRow(
                      key: ValueKey(goal.id),
                      goal: goal,
                      onOpen: () => leave(() => onOpen(goal)),
                      onBringBack: () => leave(() => onBringBack(goal)),
                    ),
                ],
              ),
            if (shelf.done.isNotEmpty)
              (
                finished,
                [
                  for (final goal in shelf.done)
                    _Row(
                      title: '#${goal.id} ${goal.title}',
                      line: goal.line,
                      end: goal.fresh ? const NewBlock('new') : const Lbl('›'),
                      onTap: () => leave(() => onOpen(goal)),
                    ),
                ],
              ),
          ];
          return _CanvasSheet(
            // The first section's label is the sheet's head.
            head: sections.firstOrNull?.$1 ?? finished,
            rows: [
              for (final (i, (label, rows)) in sections.indexed) ...[
                if (i > 0)
                  Padding(
                    padding: const EdgeInsets.only(top: AtSpace.space4, bottom: AtSpace.space2),
                    child: Lbl(label),
                  ),
                ...rows,
              ],
            ],
            under: news.isEmpty
                ? null
                : AtButton(
                    label: 'Put away the ${news.length} shipped',
                    look: ButtonLook.ghost,
                    onPressed: () => leave(() => onPutAway(news)),
                  ),
          );
        },
      );
    });

/// The goals a gathered group of [count] can go to, by name.
Future<HomeGoal?> showPickSheet({
  required BuildContext context,
  required List<HomeGoal> homes,
  required int count,
}) =>
    _sheet<HomeGoal>(
      context,
      (sheet) => _CanvasSheet(
        head: '// add $count ${count == 1 ? 'note' : 'notes'} to',
        rows: [
          for (final home in homes)
            _Row(
              title: home.name,
              line: '#${home.id} ${home.title}',
              end: Lbl(home.word),
              onTap: () => Navigator.of(sheet).pop(home),
            ),
        ],
      ),
    );

/// What a bundle's one action does.
sealed class SortChoice {
  const SortChoice(this.notes);

  final List<String> notes;
}

final class GatherBundle extends SortChoice {
  const GatherBundle(super.notes);
}

final class AddBundle extends SortChoice {
  const AddBundle(super.notes, this.goal);

  final String goal;
}

final class GoalFromBundle extends SortChoice {
  const GoalFromBundle(super.notes, this.title);

  final String title;
}

/// The sort asked for as [asked], read until a bundle's action is taken.
/// [find] is the thought the canvas holds for it now.
Future<SortChoice?> showSortSheet({
  required BuildContext context,
  required ValueListenable<CanvasAside> aside,
  required Thought? Function(CanvasAside aside) find,
  required String Function(Author by) name,
  required int notes,
  required ValueChanged<Thought> onRetry,
}) =>
    _sheet<SortChoice>(context, (sheet) {
      void take(SortChoice choice) => Navigator.of(sheet).pop(choice);
      return ValueListenableBuilder(
        valueListenable: aside,
        builder: (context, now, _) {
          final thought = find(now);
          final by = thought?.by;
          final who = by == null ? null : name(by);
          final loose = {for (final card in now.loose) card.id: card};
          final count = thought?.notes.length ?? notes;
          final reading = who == null ? '// reading $count notes…' : '// $who is reading $count notes…';
          switch (thought?.state) {
            case null || ThoughtThinking():
              return _CanvasSheet(head: reading, rows: const []);
            case ThoughtFailed(:final reason):
              return _CanvasSheet(
                head: thoughtFailedWord(ThinkKind.sort),
                rows: [
                  CodeTile(reason),
                ],
                under: AtButton(label: 'Try again', look: ButtonLook.ghost, onPressed: () => onRetry(thought!)),
              );
            case ThoughtAnswered():
              final still = thought!.notes.where(loose.containsKey).length;
              return _CanvasSheet(
                head: still == 0
                    ? '// no loose notes left'
                    : '// ${who ?? 'it'} sorted $still notes · nothing moves until you tap',
                rows: [
                  for (final bundle in thought.bundles)
                    if ([for (final id in bundle.notes) ?loose[id]] case final cards when cards.isNotEmpty)
                      _BundleRow(bundle: bundle, cards: cards, aside: now, onTake: take),
                ],
              );
          }
        },
      );
    });

class _BundleRow extends StatelessWidget {
  const _BundleRow({required this.bundle, required this.cards, required this.aside, required this.onTake});

  final Bundle bundle;
  final List<NoteCard> cards;
  final CanvasAside aside;
  final ValueChanged<SortChoice> onTake;

  @override
  Widget build(BuildContext context) {
    final ids = [for (final card in cards) card.id];
    final (head, word, choice) = switch (bundle.into) {
      IntoGoal(:final goal) => switch (aside.home(goal)) {
          final home? => (
              'belongs to #${home.id} ${home.name}${home.stalled ? ' · stalled' : ''}',
              'Add ${ids.length} to ${home.name}',
              AddBundle(ids, home.id) as SortChoice?,
            ),
          null => ('ideas to keep as notes', null, null),
        },
      IntoNewGoal(:final title) => ('could be one goal · $title', 'Make a goal', GoalFromBundle(ids, title)),
      IntoKeep() => ('ideas to keep as notes', null, null),
    };
    return Container(
      padding: const EdgeInsets.symmetric(vertical: AtSpace.space3),
      decoration: BoxDecoration(border: Border(top: BorderSide(color: AtColors.line))),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Lbl('$head · ${ids.length}', maxLines: 2),
          const SizedBox(height: AtSpace.space2),
          Text(
            cards.map((card) => card.summary).join(' · '),
            maxLines: 3,
            overflow: TextOverflow.ellipsis,
            style: AtText.small.copyWith(color: AtColors.inkSoft),
          ),
          const SizedBox(height: AtSpace.space2),
          switch ((
            AtButton(label: 'Gather', look: ButtonLook.ghost, small: true, onPressed: () => onTake(GatherBundle(ids))),
            choice,
          )) {
            (final gather, null) => gather,
            (final gather, final choice?) => ButtonPair(
                first: gather,
                second: AtButton(label: word!, small: true, onPressed: () => onTake(choice)),
              ),
          },
        ],
      ),
    );
  }
}

/// The tasks folded behind a one-line summary row on a large goal region.
/// Tapping any task closes the sheet and steers or answers it.
Future<void> showGoalTasksSheet(
  BuildContext context, {
  required CanvasGoal goal,
  required CanvasFoldRow fold,
  required ValueChanged<CanvasTask> onTask,
}) =>
    _sheet(
      context,
      (context) => SheetSurface(
        child: ConstrainedBox(
          constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * 0.7),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const SizedBox(height: AtSpace.space3),
              Semantics(
                liveRegion: true,
                child: Lbl('// #${goal.id} · ${fold.tasks.length} ${fold.kind.word}', maxLines: 2),
              ),
              const SizedBox(height: AtSpace.space2),
              Flexible(
                child: ListView.builder(
                  shrinkWrap: true,
                  padding: EdgeInsets.zero,
                  itemCount: fold.tasks.length,
                  itemBuilder: (context, index) {
                    final task = fold.tasks[index];
                    return _FoldTaskSheetRow(
                      task: task,
                      onTap: () {
                        Navigator.of(context).pop();
                        onTask(task);
                      },
                    );
                  },
                ),
              ),
            ],
          ),
        ),
      ),
    );

class _FoldTaskSheetRow extends StatelessWidget {
  const _FoldTaskSheetRow({required this.task, required this.onTap});

  final CanvasTask task;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final over = task.state == CanvasTaskState.done || task.state == CanvasTaskState.cut;
    final dot = switch (task.state) {
      CanvasTaskState.done => StatusDot(color: AtColors.stDone),
      CanvasTaskState.working => StatusDot(color: AtColors.stWorking),
      CanvasTaskState.failed => StatusDot(color: AtColors.stFailed),
      CanvasTaskState.waiting || CanvasTaskState.cut => StatusDot(hollow: true, hollowColor: AtColors.mu, ringWidth: 1),
    };
    return Semantics(
      container: true,
      button: true,
      label: 'task ${task.id}, ${task.title}, ${task.state.word}. Steer it.',
      onTap: onTap,
      excludeSemantics: true,
      child: FocusRing(
        onActivate: onTap,
        child: Pressable(
          onTap: onTap,
          child: Container(
            constraints: const BoxConstraints(minHeight: 54),
            padding: const EdgeInsets.symmetric(vertical: AtSpace.space2),
            decoration: BoxDecoration(border: Border(top: BorderSide(color: AtColors.line))),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    dot,
                    const SizedBox(width: AtSpace.space2),
                    Expanded(child: Lbl(task.label)),
                  ],
                ),
                const SizedBox(height: AtSpace.space1),
                Text(
                  task.title,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: AtText.small.copyWith(
                    height: AtType.leadingUi,
                    color: over ? AtColors.mu : AtColors.ink,
                    decoration: task.state == CanvasTaskState.cut ? TextDecoration.lineThrough : null,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
