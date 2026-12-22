/// A goal on the canvas: one element that moves whole. Its head (state, title,
/// what is new), its lead with one line, and its tasks with whoever holds them;
/// a question sits on the task it is about. Zoomed out, the head grows to stay
/// readable and the inside fades, read straight off the pinch.
library;

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

import '../../design/focus_ring.dart';
import '../../design/glass.dart';
import '../../design/motion.dart';
import '../../design/style.dart';
import '../../design/tokens.dart';
import '../../proto/messages.dart';
import '../../state/canvas_camera.dart';
import '../../state/canvas_layout.dart';
import '../../state/canvas_model.dart';
import '../menu_parts.dart';
import '../send_options.dart' show SendActions;
import '../strip_tile.dart';

/// The head's width steps by this much as it grows, so a pinch wraps its title
/// a few times and not on every frame.
const _wrapStep = 8.0;

/// What a lens that is on leaves of what it does not look for.
const lensDim = 0.2;

bool lensShows(CanvasLens lens, CanvasGoalState state) => switch (lens) {
      CanvasLens.all => true,
      CanvasLens.needsYou => state != CanvasGoalState.working,
      CanvasLens.active => state != CanvasGoalState.stalled,
      CanvasLens.loose => false,
    };

/// Where a goal's agents stand inside its region: its lead, then whoever
/// holds each task row shown.
List<({Pane pane, Rect rect})> regionTiles(CanvasGoal goal, CanvasMetrics metrics) {
  final displayed = canvasRegionRows(goal.tasks);
  final isFold = [for (final item in displayed) item is CanvasFoldRow];
  Rect at(double top) => Rect.fromLTWH(metrics.tileX, top, AtSizes.hit, AtSizes.hit);
  return [
    if (goal.lead case final lead?) (pane: lead, rect: at(metrics.headHeight)),
    for (final (i, item) in displayed.indexed)
      if (item case CanvasTaskRow(:final task))
        if (task.agent case final agent?) (pane: agent, rect: at(metrics.rowAt(isFold, i).center.dy - AtSizes.hit / 2)),
  ];
}

/// Dims [child] while the lens is on and not looking for it.
class LensDim extends StatelessWidget {
  const LensDim({required this.handover, required this.lens, required this.shows, required this.child, super.key});

  final ValueListenable<Handover> handover;
  final ValueListenable<CanvasLens> lens;
  final bool Function(CanvasLens) shows;
  final Widget child;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: Listenable.merge([handover, lens]),
        builder: (context, child) =>
            Opacity(opacity: handover.value.isFar && !shows(lens.value) ? lensDim : 1, child: child),
        child: child,
      );
}

class GoalRegion extends StatelessWidget {
  const GoalRegion({
    required this.goal,
    required this.metrics,
    required this.handover,
    required this.tile,
    required this.unread,
    required this.lit,
    required this.onHead,
    required this.onTask,
    required this.onAgent,
    required this.end,
    this.onFold,
    super.key,
  });

  final CanvasGoal goal;
  final CanvasMetrics metrics;
  final ValueListenable<Handover> handover;

  /// What an agent's tile draws; [leads] is set on the lead's.
  final TileAgent Function(Pane pane, {String? leads}) tile;

  /// Replies not opened yet (decision BK).
  final int unread;

  /// A goal just sent from here lights once (decision AE).
  final bool lit;
  final VoidCallback onHead;
  final ValueChanged<CanvasTask> onTask;
  final ValueChanged<Pane> onAgent;

  /// What a tile shows of its terminate, and how it is asked for.
  final ({TileEnd end, VoidCallback? terminate}) Function(Pane pane) end;

  /// Opens the sheet for a folded `done` or `waiting` group.
  final ValueChanged<CanvasFoldRow>? onFold;

  @override
  Widget build(BuildContext context) {
    final displayed = canvasRegionRows(goal.tasks);
    final counts = canvasRegionCounts(displayed);
    final height = metrics.regionHeight(counts.rows, folds: counts.folds);
    final radius = BorderRadius.circular(AtGlassRadii.region);
    final (outlineColor, outlineWidth) = switch (goal.state) {
      CanvasGoalState.needsYou => (AtColors.need, 1.5),
      CanvasGoalState.working => (AtColors.acc.withValues(alpha: 0.55), 1.5),
      CanvasGoalState.stalled => (AtGlassTokens.border(), 1.0),
    };
    return DecoratedBox(
      decoration: BoxDecoration(
        borderRadius: radius,
        boxShadow: AtGlassTokens.ambientShadow(elevated: false),
      ),
      child: ClipRRect(
        borderRadius: radius,
        child: Stack(
          fit: StackFit.expand,
          children: [
            // Translucent warm surface, deepening as the inside fades out.
            ValueListenableBuilder<Handover>(
              valueListenable: handover,
              builder: (_, now, _) => ColoredBox(
                color: Color.lerp(AtGlassTokens.glassFill(), AtGlassTokens.glassFill(strong: true), now.far)!,
              ),
            ),
            // Specular rim along the top edge.
            IgnorePointer(
              child: DecoratedBox(
                decoration: BoxDecoration(
                  borderRadius: radius,
                  border: Border(top: BorderSide(color: AtGlassTokens.specularRim())),
                ),
              ),
            ),
            ValueListenableBuilder<Handover>(
              valueListenable: handover,
              builder: (_, now, inside) => IgnorePointer(
                ignoring: now.isFar,
                child: Opacity(opacity: now.inside, child: inside),
              ),
              child: _inside(displayed),
            ),
            _GrownHead(
              handover: handover,
              metrics: metrics,
              height: height,
              child: _Head(goal: goal, unread: unread, lit: lit, onTap: onHead),
            ),
            IgnorePointer(
              child: DecoratedBox(
                decoration: BoxDecoration(
                  borderRadius: radius,
                  border: Border.all(color: outlineColor, width: outlineWidth),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _tileOf(Pane pane, {String? leads}) {
    final ending = end(pane);
    return StripTile(
      agent: tile(pane, leads: leads),
      onTap: () => onAgent(pane),
      end: ending.end,
      onTerminate: ending.terminate,
    );
  }

  Widget _inside(List<CanvasRegionRow> displayed) {
    final isFold = [for (final item in displayed) item is CanvasFoldRow];

    return Stack(
      children: [
        if (goal.lead case final lead?)
          Positioned(
            left: metrics.tileX,
            top: metrics.headHeight,
            child: _tileOf(lead, leads: goal.id),
          ),
        Positioned(
          left: metrics.inset,
          top: metrics.headHeight + 4,
          width: metrics.regionWidth - metrics.inset - 12,
          child: Text(
            goal.line,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: AtText.small.copyWith(color: AtColors.mu, height: AtType.leadingUi),
          ),
        ),
        for (final (i, item) in displayed.indexed) ...switch (item) {
          CanvasTaskRow(:final task) => [
              Positioned.fromRect(
                key: ValueKey('task ${task.id}'),
                rect: metrics.rowAt(isFold, i),
                child: _TaskRow(task: task, onTap: () => onTask(task)),
              ),
              if (task.agent case final agent?)
                Positioned(
                  key: ValueKey('holder ${agent.id}'),
                  left: metrics.tileX,
                  top: metrics.rowAt(isFold, i).center.dy - AtSizes.hit / 2,
                  child: _tileOf(agent),
                ),
            ],
          final CanvasFoldRow fold => [
              Positioned.fromRect(
                key: ValueKey('fold ${fold.kind.name}'),
                rect: metrics.rowAt(isFold, i),
                child: _FoldRow(
                  fold: fold,
                  onTap: () => onFold?.call(fold),
                ),
              ),
            ],
        },
      ],
    );
  }
}

/// A region's head, grown to stay readable as the canvas is pinched away.
class _GrownHead extends StatelessWidget {
  const _GrownHead({required this.handover, required this.metrics, required this.height, required this.child});

  final ValueListenable<Handover> handover;
  final CanvasMetrics metrics;

  /// The region's.
  final double height;
  final Widget child;

  @override
  Widget build(BuildContext context) => Positioned(
        left: 0,
        top: 0,
        child: ValueListenableBuilder<Handover>(
          valueListenable: handover,
          builder: (_, now, head) {
            final scale = now.headScaleIn(height, metrics.headWords);
            final width =
                scale == 1 ? metrics.regionWidth : (metrics.regionWidth / scale / _wrapStep).floor() * _wrapStep;
            return Transform.scale(
              scale: scale,
              alignment: Alignment.topLeft,
              child: SizedBox(width: width, height: metrics.headHeight, child: head),
            );
          },
          child: child,
        ),
      );
}

/// A goal on its way from this phone: where its region will be, with its title
/// and the quiet word for how it goes. One that did not go offers another try
/// and its removal.
class StartingRegion extends StatelessWidget {
  const StartingRegion({
    required this.goal,
    required this.metrics,
    required this.handover,
    required this.onRetry,
    required this.onDelete,
    super.key,
  });

  final StartingGoal goal;
  final CanvasMetrics metrics;
  final ValueListenable<Handover> handover;
  final VoidCallback onRetry;
  final VoidCallback onDelete;

  @override
  Widget build(BuildContext context) {
    final radius = BorderRadius.circular(AtGlassRadii.region);
    return DecoratedBox(
      decoration: BoxDecoration(
        color: AtGlassTokens.glassFill(),
        borderRadius: radius,
        border: Border.all(color: AtGlassTokens.border()),
        boxShadow: AtGlassTokens.ambientShadow(elevated: false),
      ),
      child: ClipRRect(
        borderRadius: radius,
        child: Stack(
          fit: StackFit.expand,
          children: [
            _GrownHead(
              handover: handover,
              metrics: metrics,
              height: metrics.regionHeight(0),
              child: Semantics(
                container: true,
                liveRegion: goal.unsent,
                label: 'new goal, ${goal.title}, ${goal.line.replaceFirst('// ', '')}',
                excludeSemantics: true,
                child: Padding(
                  padding: const EdgeInsets.all(AtSpace.space3),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Lbl(goal.line, color: goal.unsent ? AtColors.ink : null),
                      const SizedBox(height: AtSpace.space1),
                      Text(goal.title, maxLines: 2, overflow: TextOverflow.ellipsis, style: AtText.ui),
                    ],
                  ),
                ),
              ),
            ),
            if (goal.unsent)
              Positioned(
                left: AtSpace.space3,
                right: AtSpace.space3,
                bottom: AtSpace.space3,
                child: ValueListenableBuilder<Handover>(
                  valueListenable: handover,
                  builder: (_, now, acts) => ExcludeFocus(excluding: now.isFar, child: IgnorePointer(
                    ignoring: now.isFar,
                    child: ExcludeSemantics(excluding: now.isFar, child: Opacity(opacity: now.inside, child: acts)),
                  )),
                  child: Row(
                    children: [
                      AtButton(label: 'Try again', onPressed: onRetry, look: ButtonLook.ghost, small: true, expand: false),
                      const SizedBox(width: AtSpace.space2),
                      AtButton(label: SendActions.deleteLabel, onPressed: onDelete, look: ButtonLook.ghost, small: true, expand: false),
                    ],
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

/// The state's own mark: yellow only while a question waits, the ink dash for
/// a goal that went quiet.
class _GoalMark extends StatelessWidget {
  const _GoalMark(this.state);

  final CanvasGoalState state;

  @override
  Widget build(BuildContext context) => switch (state) {
        CanvasGoalState.needsYou => const StatusDot(blocked: true),
        CanvasGoalState.working => StatusDot(color: AtColors.stWorking),
        CanvasGoalState.stalled => const QuietMark(),
      };
}

/// Stalled is not working: a flat ink dash.
class QuietMark extends StatelessWidget {
  const QuietMark({super.key});

  @override
  Widget build(BuildContext context) => SizedBox(
        width: AtSizes.dot,
        height: AtSizes.dot,
        child: Center(child: Container(width: AtSizes.dot, height: 2, color: AtColors.ink)),
      );
}

class _Head extends StatelessWidget {
  const _Head({required this.goal, required this.unread, required this.lit, required this.onTap});

  final CanvasGoal goal;
  final int unread;
  final bool lit;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final state = '#${goal.id} · ${goal.word}';
    final news = unread > 0 ? '$unread new' : null;
    Widget head(double light) => Container(
          color: AtColors.line.withValues(alpha: light),
          padding: const EdgeInsets.all(AtSpace.space3),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  _GoalMark(goal.state),
                  const SizedBox(width: AtSpace.space2),
                  Expanded(child: Lbl(state)),
                  if (news != null)
                    Container(
                      decoration: BoxDecoration(
                        color: AtColors.ink,
                        borderRadius: BorderRadius.circular(AtGlassRadii.pill),
                      ),
                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                      child: Lbl(news, color: AtColors.bg),
                    ),
                ],
              ),
              const SizedBox(height: AtSpace.space1),
              Text(
                goal.title,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: AtText.ui.copyWith(color: goal.state == CanvasGoalState.stalled ? AtColors.mu : AtColors.ink),
              ),
            ],
          ),
        );
    return Semantics(
      container: true,
      button: true,
      label: ['goal ${goal.id}', goal.title, goal.word, ?news].join(', '),
      onTap: onTap,
      excludeSemantics: true,
      child: FocusRing(
        onActivate: onTap,
        child: Pressable(onTap: onTap, child: lit ? LightOnce(builder: head) : head(0)),
      ),
    );
  }
}

/// One mono line over its words. A tap steers it, or answers what it asks.
class _TaskRow extends StatelessWidget {
  const _TaskRow({required this.task, required this.onTap});

  final CanvasTask task;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final asks = task.question != null;
    final over = !asks && (task.state == CanvasTaskState.done || task.state == CanvasTaskState.cut);
    final label = task.label;
    final said = task.said;
    return Semantics(
      container: true,
      button: true,
      label: asks
          ? '${task.question!.by} asks about task ${task.id}: ${task.words}. Open the question.'
          : 'task ${[task.id, task.title, task.state.word, ?said].join(', ')}. Steer it.',
      onTap: onTap,
      excludeSemantics: true,
      child: FocusRing(
        onActivate: onTap,
        child: Pressable(
          onTap: onTap,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: AtSpace.space3, vertical: 6),
            decoration: BoxDecoration(
              color: asks ? AtColors.paper : (task.state == CanvasTaskState.done ? null : AtGlassTokens.tonalWell()),
              borderRadius: BorderRadius.circular(AtGlassRadii.control),
              border: task.state == CanvasTaskState.done && !asks
                  ? null
                  : Border.all(color: asks ? AtColors.need : AtGlassTokens.border()),
            ),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                BlurSwap(
                  child: Column(
                    key: ValueKey(label),
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Row(
                        children: [
                          _TaskMark(task),
                          const SizedBox(width: AtSpace.space2),
                          Expanded(child: Lbl(said == null ? label : task.stamp)),
                        ],
                      ),
                      // What you said takes its own line, shrunk by large text
                      // rather than cut: the row's height is fixed.
                      if (said != null)
                        FittedBox(fit: BoxFit.scaleDown, alignment: Alignment.centerLeft, child: Lbl(said)),
                    ],
                  ),
                ),
                const SizedBox(height: AtSpace.space1),
                Text(
                  task.words,
                  maxLines: said == null ? 2 : 1,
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

class _TaskMark extends StatelessWidget {
  const _TaskMark(this.task);

  final CanvasTask task;

  @override
  Widget build(BuildContext context) {
    if (task.question != null) return const StatusDot(blocked: true);
    return switch (task.state) {
      CanvasTaskState.working => StatusDot(color: AtColors.stWorking),
      CanvasTaskState.done => StatusDot(color: AtColors.stDone),
      CanvasTaskState.failed => StatusDot(color: AtColors.stFailed),
      CanvasTaskState.waiting || CanvasTaskState.cut => StatusDot(hollow: true, hollowColor: AtColors.mu, ringWidth: 1),
    };
  }
}

/// One-line summary row for folded `done` or `waiting` tasks inside a large
/// goal region. Tapping opens the list in a sheet.
class _FoldRow extends StatelessWidget {
  const _FoldRow({required this.fold, required this.onTap});

  final CanvasFoldRow fold;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final count = fold.tasks.length;
    final words = '$count ${fold.kind.word}';
    final isDone = fold.kind == CanvasTaskFoldKind.done;
    return Semantics(
      container: true,
      button: true,
      label: '$words tasks. Open list.',
      onTap: onTap,
      excludeSemantics: true,
      child: FocusRing(
        onActivate: onTap,
        child: Pressable(
          onTap: onTap,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: AtSpace.space3),
            decoration: BoxDecoration(
              color: isDone ? null : AtGlassTokens.tonalWell(),
              borderRadius: BorderRadius.circular(AtGlassRadii.control),
              border: Border.all(color: AtGlassTokens.border()),
            ),
            child: Row(
              children: [
                isDone
                    ? StatusDot(color: AtColors.stDone)
                    : StatusDot(hollow: true, hollowColor: AtColors.mu, ringWidth: 1),
                const SizedBox(width: AtSpace.space2),
                Expanded(
                  child: BlurSwap(
                    child: Lbl(words, key: ValueKey(words)),
                  ),
                ),
                const SizedBox(width: AtSpace.space2),
                RotatedBox(
                  quarterTurns: 3,
                  child: Glyph(GlyphShape.chevronDown, size: 14, color: AtColors.mu),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
