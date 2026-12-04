/// A workspace's row on Home (decisions CH, CI): its name, one line in the
/// goal's words, and its agents as a count. One that needs you carries a
/// yellow square with how many questions wait, the row's only other tap.
/// Holding the row opens the workspace menu. Home stays still: nothing here
/// moves when a state changes.
library;

import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../design/style.dart';
import '../design/tokens.dart';
import '../design/focus_ring.dart';
import 'hold.dart';

final class HomeRowData {
  const HomeRowData({
    required this.name,
    required this.agents,
    this.working = 0,
    this.questions = 0,
    this.oldest,
    this.silent = false,
    this.busy = false,
    this.stale = false,
  });

  final String name;
  final int agents;

  /// Goals working, none of which waits on you.
  final int working;

  /// Questions waiting in all its goals.
  final int questions;

  /// The oldest goal question among them: its goal's number, without `#`, and
  /// its first words. Null when they all sit on an agent's own screen.
  final ({String goal, String words})? oldest;

  /// Another row speaks for the goals this one shares with it, so this one
  /// has no line of its own while nothing waits here.
  final bool silent;

  /// One of its agents works; only a [silent] row, which counts no goals,
  /// stays lit for it.
  final bool busy;

  /// As last seen, while devbox is away: nothing claims to wait or work.
  final bool stale;

  bool get needsYou => !stale && questions > 0;

  bool get quiet => stale || !needsYou && (silent ? !busy : working == 0);
}

String _count(int n, String one) => '$n $one${n == 1 ? '' : 's'}';

/// `#23 · Can I apply the pending migrations on staging?`, `needs you` for a
/// question no goal asks, `2 goals working`, `resting`; null for no line.
String? homeRowLine(HomeRowData row) {
  if (row.stale) return null;
  if (row.needsYou) {
    return switch (row.oldest) {
      final oldest? => '#${oldest.goal} · ${oldest.words}',
      null => 'needs you',
    };
  }
  if (row.silent) return null;
  return row.working > 0 ? '${_count(row.working, 'goal')} working' : 'resting';
}

class HomeRow extends StatelessWidget {
  const HomeRow({
    required this.row,
    required this.onOpen,
    required this.onHold,
    required this.onAnswerOldest,
    this.indent = false,
    this.light = 0,
    super.key,
  });

  final HomeRowData row;
  final VoidCallback onOpen;

  /// The workspace menu.
  final VoidCallback onHold;
  final VoidCallback onAnswerOldest;

  /// A worktree's row, under its project.
  final bool indent;

  /// 0 → 1 → 0 while the row lights up (decision AE); its name goes to ink.
  final double light;

  @override
  Widget build(BuildContext context) {
    final oldest = row.oldest;
    final line = homeRowLine(row);
    final said = row.needsYou ? (oldest == null ? 'needs you' : 'needs you: goal ${oldest.goal}') : line;
    // The name and its line, kept when there is no line to say (decision E:
    // rows never change height). At the drawn text size the hit height holds it.
    final scaler = MediaQuery.textScalerOf(context);
    double tall(TextStyle style) => scaler.scale(style.fontSize ?? AtType.textBody) * (style.height ?? 1);
    final held = math.max(AtSizes.hit, (tall(AtText.ui) + AtSpace.space1 + tall(AtText.label)).ceilToDouble());
    final name = FocusRing(
      onActivate: onOpen,
      onKey: {LogicalKeyboardKey.contextMenu: onHold},
      child: HoldName(
        label: '${[row.name, ?said].join(', ')}. Open workspace',
        onTap: onOpen,
        onOpen: onHold,
        pressWithRow: true,
        child: ConstrainedBox(
          constraints: BoxConstraints(minHeight: held),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                row.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: AtText.ui.copyWith(color: Color.lerp(row.quiet ? AtColors.mu : AtColors.ink, AtColors.ink, light)),
              ),
              if (line != null) ...[
                const SizedBox(height: AtSpace.space1),
                Row(
                  children: [
                    if (row.needsYou) ...[const StatusDot(blocked: true), const SizedBox(width: AtSpace.space2)],
                    Flexible(child: Lbl(line, color: row.needsYou ? AtColors.ink : AtColors.mu)),
                    if (row.needsYou && row.questions > 1) ...[
                      const SizedBox(width: AtSpace.space2),
                      Lbl('+${row.questions - 1}'),
                    ],
                  ],
                ),
              ],
            ],
          ),
        ),
      ),
    );
    return HoldRow(
      onOpen: onHold,
      onTap: onOpen,
      child: Container(
        constraints: BoxConstraints(minHeight: indent ? 56 : AtSizes.rowMin),
        padding: indent
            ? const EdgeInsets.fromLTRB(12, AtSpace.space2, AtSpace.edgeHome, AtSpace.space2)
            : const EdgeInsets.symmetric(horizontal: AtSpace.edgeHome, vertical: AtSpace.space2),
        child: Row(
          children: [
            Expanded(child: name),
            const SizedBox(width: AtSpace.space3),
            if (row.needsYou)
              HoldClaim(child: _Waiting(count: row.questions, onTap: onAnswerOldest))
            else
              Lbl(_count(row.agents, 'agent')),
          ],
        ),
      ),
    );
  }
}

class _Waiting extends StatelessWidget {
  const _Waiting({required this.count, required this.onTap});

  final int count;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Semantics(
        container: true,
        button: true,
        label: '${_count(count, 'question')} ${count == 1 ? 'waits' : 'wait'} for you. Answer the oldest',
        onTap: onTap,
        excludeSemantics: true,
        child: FocusRing(
          onActivate: onTap,
          child: Pressable(
            onTap: onTap,
            child: SizedBox.square(
              key: const ValueKey('waiting'),
              dimension: AtSizes.hit,
              child: DecoratedBox(
                decoration: BoxDecoration(color: AtColors.need, border: Border.all(color: AtColors.needInk)),
                child: Stack(
                  children: [
                    Positioned(
                      top: 0,
                      right: 0,
                      child: CustomPaint(size: const Size.square(10), painter: _Corner(AtColors.needInk)),
                    ),
                    Center(
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 4),
                        // A count past the square's room shrinks; its digits
                        // never break onto a second line.
                        child: FittedBox(
                          fit: BoxFit.scaleDown,
                          child: Text(
                            '$count',
                            style: AtText.mono.copyWith(
                              fontSize: AtType.textUi,
                              fontWeight: FontWeight.w500,
                              color: AtColors.needInk,
                            ),
                          ),
                        ),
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

class _Corner extends CustomPainter {
  _Corner(this.color);

  final Color color;

  @override
  void paint(Canvas canvas, Size size) => canvas.drawPath(
        Path()
          ..moveTo(0, 0)
          ..lineTo(size.width, 0)
          ..lineTo(size.width, size.height)
          ..close(),
        Paint()..color = color,
      );

  @override
  bool shouldRepaint(_Corner old) => old.color != color;
}
