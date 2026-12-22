/// The sheet that lists the desk's shortcuts (decision CQ).
library;

import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../design/glass.dart';
import '../../design/style.dart';
import '../../design/tokens.dart';
import 'desk_kbd.dart';

/// `KEYS` of the design's `desktop.js`.
const deskShortcuts = <({String label, String keys})>[
  (label: 'Search', keys: 'mod K'),
  (label: 'Next that needs you', keys: 'N'),
  (label: 'Move in the rail', keys: 'J K'),
  (label: 'Open what is selected', keys: '↵'),
  (label: 'Open terminal', keys: 'T'),
  (label: 'Pane full width', keys: 'F'),
  (label: 'Close the pane', keys: 'Esc'),
  (label: 'Collapse the rail', keys: '['),
  (label: 'This list', keys: '?'),
];

Future<void> showDeskKeys(BuildContext context) => showGeneralDialog<void>(
      context: context,
      barrierDismissible: true,
      barrierLabel: 'Close keyboard shortcuts',
      barrierColor: AtColors.scrim,
      transitionDuration: Duration.zero,
      pageBuilder: (context, _, _) => const DeskKeysDialog(),
    );

class DeskKeysDialog extends StatelessWidget {
  const DeskKeysDialog({super.key});

  @override
  Widget build(BuildContext context) {
    final screen = MediaQuery.sizeOf(context);
    return Center(
      child: CallbackShortcuts(
        bindings: {const SingleActivator(LogicalKeyboardKey.escape): () => Navigator.of(context).pop()},
        child: Semantics(
          scopesRoute: true,
          namesRoute: true,
          explicitChildNodes: true,
          label: 'Keyboard',
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxWidth: math.max(0, math.min(480, screen.width - 48)),
              maxHeight: math.max(0, screen.height - 48),
            ),
            child: AtM3eSurface(
              borderRadius: AtGlassRadii.chrome,
              child: DefaultTextStyle(
                style: AtText.small.copyWith(decoration: TextDecoration.none),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Padding(
                      padding: const EdgeInsets.fromLTRB(AtSpace.space5, AtSpace.space3, AtSpace.space2, AtSpace.space3),
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          Text('Keyboard', style: AtText.title),
                          const _Close(),
                        ],
                      ),
                    ),
                    Rule(color: AtGlassTokens.border()),
                    Flexible(
                      child: SingleChildScrollView(
                        padding: const EdgeInsets.fromLTRB(AtSpace.space5, AtSpace.space2, AtSpace.space5, AtSpace.space4),
                        child: Column(
                          spacing: AtSpace.space2,
                          children: [
                            for (final shortcut in deskShortcuts)
                              Row(
                                spacing: AtSpace.space4,
                                children: [
                                  Expanded(child: Text(shortcut.label)),
                                  DeskKbd(shortcut.keys),
                                ],
                              ),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _Close extends StatelessWidget {
  const _Close();

  @override
  Widget build(BuildContext context) => Semantics(
        button: true,
        label: 'Close',
        // Focused, so that Escape reaches the sheet.
        child: Focus(
          autofocus: true,
          child: Pressable(
            onTap: () => Navigator.of(context).pop(),
            child: const SizedBox.square(dimension: AtSizes.hit, child: Center(child: Glyph(GlyphShape.close))),
          ),
        ),
      );
}
