/// Decision AN's line above the box: the working line's place, holding a word
/// and the way back. Zen draws the connection's state there; a workspace and a goal
/// draw their board's (decision BH).
library;

import 'package:material_ui/material_ui.dart';

import '../design/style.dart';
import '../design/tokens.dart';
import '../state/app_state.dart';

/// Decision AN: the working line's place while devbox is away. Retry now
/// keeps its place while an attempt runs, so nothing jumps.
class ConnectionLine extends StatelessWidget {
  const ConnectionLine({required this.connection, required this.nextTry, required this.onRetry, super.key});

  /// How long `connected` stays once devbox answers again.
  static const backFor = Duration(milliseconds: 1600);

  final Connection connection;
  final Duration? nextTry;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    final waiting = connection == Connection.offline;
    final word = switch (connection) {
      Connection.live => 'connected',
      Connection.connecting => 'connecting …',
      Connection.reconnecting => 'reconnecting …',
      Connection.offline => 'offline',
    };
    final next = nextTry;
    return ConstrainedBox(
      constraints: const BoxConstraints(minHeight: AtSizes.hit),
      child: Row(
        children: [
          // The working line's own 2px inset, so both lines start on one edge.
          Expanded(
            child: Padding(
              padding: const EdgeInsets.only(left: 2),
              child: Semantics(
                liveRegion: true,
                label: waiting && next != null ? 'Offline. Next try in ${next.inSeconds} seconds' : word,
                excludeSemantics: true,
                // At large text the countdown takes a second line, so Retry keeps its place.
                child: Wrap(
                  spacing: 8,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        connection == Connection.live
                            ? StatusDot(color: AtColors.stDone)
                            : const StatusDot(hollow: true),
                        const SizedBox(width: 8),
                        Flexible(child: Lbl(word, color: AtColors.ink)),
                      ],
                    ),
                    if (waiting && next != null) ...[
                      const Lbl('·'),
                      Lbl('next try ${next.inSeconds}s'),
                    ],
                  ],
                ),
              ),
            ),
          ),
          Visibility(
            visible: waiting,
            maintainSize: true,
            maintainAnimation: true,
            maintainState: true,
            child: AtButton(
              label: 'Retry',
              small: true,
              expand: false,
              look: ButtonLook.ghost,
              onPressed: waiting ? onRetry : null,
            ),
          ),
        ],
      ),
    );
  }
}

/// Decision BH: a workspace whose board did not answer. The same place and type
/// as [ConnectionLine], holding the host's reason as given and a ghost
/// **Retry now** that asks the host to watch it again.
class BoardLine extends StatelessWidget {
  const BoardLine({required this.reason, required this.onRetry, super.key});

  final String reason;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) => SizedBox(
        height: AtSizes.hit,
        child: Row(
          children: [
            const Padding(
              padding: EdgeInsets.only(left: 2),
              child: StatusDot(hollow: true),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Semantics(
                liveRegion: true,
                label: 'Board unavailable. $reason',
                excludeSemantics: true,
                child: Lbl('board unavailable · $reason', color: AtColors.ink),
              ),
            ),
            const SizedBox(width: 8),
            AtButton(
              label: 'Retry',
              small: true,
              expand: false,
              look: ButtonLook.ghost,
              onPressed: onRetry,
            ),
          ],
        ),
      );
}
