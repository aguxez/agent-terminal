/// The + in the message box (Open Design decision AY): a short sheet with no
/// title and two rows, Media and Files. Media opens the photos-and-videos
/// sheet; Files hands over to Android's own document picker, which we never
/// draw. Scrim, drag down, Back or Esc close it with nothing picked.
library;

import 'package:file_selector/file_selector.dart';
import 'package:material_ui/material_ui.dart';

import '../design/style.dart';
import '../design/tokens.dart';
import '../state/attach_files.dart';

/// What the attach menu hands back: which row was tapped.
enum AttachChoice { media, files }

/// Opens the attach menu; null when it was closed without a choice.
Future<AttachChoice?> showAttachMenu(BuildContext context) => showModalBottomSheet<AttachChoice>(
      context: context,
      backgroundColor: const Color(0x00000000),
      barrierColor: AtColors.scrim,
      isScrollControlled: true,
      sheetAnimationStyle: sheetMotion(context),
      builder: (_) => const AttachMenu(),
    );

class AttachMenu extends StatelessWidget {
  const AttachMenu({super.key});

  @override
  Widget build(BuildContext context) => SheetSurface(
        padding: const EdgeInsets.only(bottom: AtSpace.space4),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            _AttachRow(
              shape: GlyphShape.media,
              name: 'Media',
              detail: 'photos and videos · camera',
              onTap: () => Navigator.of(context).pop(AttachChoice.media),
            ),
            _AttachRow(
              shape: GlyphShape.file,
              name: 'Files',
              detail: 'documents, logs, any file',
              onTap: () => Navigator.of(context).pop(AttachChoice.files),
              divided: true,
            ),
          ],
        ),
      );
}

/// One 64px row: glyph, name and a mono detail. A hairline sits above the
/// second row only.
class _AttachRow extends StatelessWidget {
  const _AttachRow({
    required this.shape,
    required this.name,
    required this.detail,
    required this.onTap,
    this.divided = false,
  });

  final GlyphShape shape;
  final String name;
  final String detail;
  final VoidCallback onTap;
  final bool divided;

  @override
  Widget build(BuildContext context) => Semantics(
        button: true,
        label: '$name, $detail',
        excludeSemantics: true,
        child: Pressable(
          onTap: onTap,
          child: Container(
            constraints: const BoxConstraints(minHeight: 64),
            padding: const EdgeInsets.symmetric(horizontal: AtSpace.edgeSheet, vertical: AtSpace.space2),
            decoration: divided ? const BoxDecoration(border: Border(top: BorderSide(color: AtColors.line))) : null,
            child: Row(
              children: [
                SizedBox(width: 24, child: Center(child: Glyph(shape, size: 22))),
                const SizedBox(width: 14),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Text(name, style: AtText.ui),
                      const SizedBox(height: 2),
                      Lbl(detail),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      );
}

/// Android's own document picker, multi-select (`file_selector` opens
/// ACTION_OPEN_DOCUMENT with EXTRA_ALLOW_MULTIPLE). Null when it was cancelled.
Future<List<PickedFile>?> pickPhoneFiles() async {
  final picked = await openFiles();
  if (picked.isEmpty) return null;
  final files = <PickedFile>[];
  for (final file in picked) {
    files.add(PickedFile(name: file.name, size: await file.length(), read: file.readAsBytes));
  }
  return files;
}
