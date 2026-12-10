/// Keyboard shortcut caps, the desk's `.d-kbd` (decision CQ).
library;

import 'package:flutter/foundation.dart' show TargetPlatform, defaultTargetPlatform;
import 'package:flutter/widgets.dart';

import '../../design/style.dart';
import '../../design/tokens.dart';

/// The caps of a space separated shortcut, with `mod` named for the platform.
List<String> deskKeyLabels(String keys, {TargetPlatform? platform}) {
  final target = platform ?? defaultTargetPlatform;
  final mod = target == TargetPlatform.macOS || target == TargetPlatform.iOS ? '⌘' : 'Ctrl';
  return [
    for (final key in keys.split(' '))
      if (key.isNotEmpty) key == 'mod' ? mod : key,
  ];
}

class DeskKbd extends StatelessWidget {
  const DeskKbd(this.keys, {this.inverted = false, super.key});

  /// Space separated, one cap each: `mod K`, `Esc`, `↑ ↓`.
  final String keys;

  /// On an ink ground, as in a tooltip.
  final bool inverted;

  @override
  Widget build(BuildContext context) {
    final color = inverted ? AtColors.muInv : AtColors.mu;
    return Row(
      mainAxisSize: MainAxisSize.min,
      spacing: AtSpace.space1,
      children: [
        for (final label in deskKeyLabels(keys))
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
            color: inverted ? null : AtColors.paper,
            // Drawn over the padding, as the design's inset shadow takes no room.
            foregroundDecoration: BoxDecoration(border: Border.all(color: inverted ? AtColors.muInv : AtColors.line)),
            child: Text(label, maxLines: 1, style: AtText.label.copyWith(color: color, decoration: TextDecoration.none)),
          ),
      ],
    );
  }
}
