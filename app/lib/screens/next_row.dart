/// The next row (decisions AG, AI): the agent waiting for you after this
/// one, heading the foot of every conversation, zen's and a channel's.
library;

import 'dart:ui' as ui;

import 'package:material_ui/material_ui.dart';

import '../design/style.dart';
import '../design/tokens.dart';
import '../proto/messages.dart';
import '../state/app_state.dart';
import '../state/derive.dart';
import 'home.dart' show AgentTile;

/// The head of the queue without [exclude], as the row that heads the foot;
/// null when nobody else waits or there is nowhere to go.
Widget? nextRowFor(
  AppState state, {
  String? exclude,
  Map<String, int> skipped = const {},
  Set<String> priority = const {},
  void Function(Pane)? onNext,
}) {
  if (onNext == null) return null;
  final queue = readyQueue(state, exclude: exclude, skipped: skipped, priority: priority);
  if (queue.isEmpty) return null;
  final next = queue.first;
  final workspace = state.workspaceOf(next.id);
  return NextRow(
    pane: next,
    name: agentName(state, next),
    folder: workspace?.label ?? '',
    priority: isPriority(priority, workspace),
    more: queue.length - 1,
    onTap: () => onNext(next),
  );
}

/// The agent waiting after this one, heading the foot (decision AG): `next`,
/// its tile, `codex 01`, `devices · finished`, `+N`, `›`.
class NextRow extends StatelessWidget {
  const NextRow({
    super.key,
    required this.pane,
    required this.name,
    required this.folder,
    required this.more,
    required this.onTap,
    this.priority = false,
  });

  final Pane pane;
  final String name;
  final String folder;

  /// [folder] is marked priority: its mark follows the name.
  final bool priority;

  /// How many agents wait behind this one.
  final int more;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final word = pane.shown?.word ?? '';
    return Pressable(
      onTap: onTap,
      child: Semantics(
        button: true,
        label: 'Next: $name, $folder${priority ? ', priority' : ''}, $word${more > 0 ? ', then $more more' : ''}',
        excludeSemantics: true,
        child: Container(
          constraints: const BoxConstraints(minHeight: 52),
          padding: const EdgeInsets.symmetric(horizontal: 14),
          decoration: const BoxDecoration(
            color: AtColors.paper,
            border: Border(bottom: BorderSide(color: AtColors.line)),
          ),
          child: Row(
            children: [
              const SizedBox(width: 38, child: Lbl('next')),
              AgentTile(pane: pane, size: 30, glyph: 16, corner: 7),
              const SizedBox(width: 10),
              Expanded(
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.baseline,
                  textBaseline: TextBaseline.alphabetic,
                  children: [
                    Text(name, maxLines: 1, softWrap: false, style: AtText.ui),
                    const SizedBox(width: 8),
                    Expanded(
                      child: priority
                          ? Text.rich(
                              TextSpan(children: [TextSpan(text: folder), priorityMarkSpan, TextSpan(text: ' · $word')]),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: AtText.label.copyWith(color: AtColors.mu),
                            )
                          : Lbl('$folder · $word'),
                    ),
                  ],
                ),
              ),
              if (more > 0) ...[const SizedBox(width: 10), Lbl('+$more')],
              const SizedBox(width: 10),
              Text('›', style: AtText.mono.copyWith(fontSize: 16, color: AtColors.ink)),
            ],
          ),
        ),
      ),
    );
  }
}

/// The next row's place in the foot (decision AI): simply there when the
/// terminal opens; when an agent turns ready while you watch it grows in with
/// its words 60 ms behind, and when the queue empties the words go at once and
/// the space closes on the ease-in-out. A row naming another agent just changes.
class NextSlot extends StatefulWidget {
  const NextSlot({required this.row, super.key});

  /// Null closes the slot.
  final Widget? row;

  @override
  State<NextSlot> createState() => _NextSlotState();
}

class _NextSlotState extends State<NextSlot> with SingleTickerProviderStateMixin {
  late final _open = AnimationController(
    vsync: this,
    duration: AtMotion.tEnter,
    reverseDuration: AtMotion.tClose,
  )..addStatusListener((status) {
      if (status.isDismissed && mounted) setState(() {});
    });
  late final _size = CurvedAnimation(
    parent: _open,
    curve: AtMotion.easeOut,
    reverseCurve: const FlippedCurve(AtMotion.easeInOut),
  );

  /// 60 ms into the 260 coming in; gone in the first 120 of the 220 going out.
  late final _words = CurvedAnimation(
    parent: _open,
    curve: const Interval(0.23, 1, curve: AtMotion.easeOut),
    reverseCurve: const Interval(0.45, 1),
  );

  /// The row the slot keeps drawing while it closes.
  Widget? _last;

  @override
  void initState() {
    super.initState();
    if (widget.row != null) _open.value = 1;
  }

  @override
  void didUpdateWidget(NextSlot oldWidget) {
    super.didUpdateWidget(oldWidget);
    if ((widget.row == null) == (oldWidget.row == null)) return;
    if (MediaQuery.disableAnimationsOf(context)) {
      _open.value = widget.row == null ? 0 : 1;
    } else if (widget.row == null) {
      _open.reverse();
    } else {
      _open.forward();
    }
  }

  @override
  void dispose() {
    _words.dispose();
    _size.dispose();
    _open.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final row = _last = widget.row ?? _last;
    if (row == null || widget.row == null && _open.isDismissed) return const SizedBox.shrink();
    return SizeTransition(
      sizeFactor: _size,
      alignment: Alignment.topCenter,
      child: AnimatedBuilder(
        animation: _words,
        builder: (context, child) {
          final t = _words.value;
          final blur = _open.status == AnimationStatus.forward ? 2 * (1 - t) : 0.0;
          return Opacity(
            opacity: t,
            child: Transform.translate(
              offset: Offset(0, blur * 2),
              child: blur > 0.05
                  ? ImageFiltered(imageFilter: ui.ImageFilter.blur(sigmaX: blur, sigmaY: blur), child: child)
                  : child,
            ),
          );
        },
        child: row,
      ),
    );
  }
}

