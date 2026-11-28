/// What a message that will not finish sending offers (decision CF): the same
/// two rows in zen and in a channel, from a tap once it reads `still sending`
/// and from holding a failed or unconfirmed one.
library;

import 'package:material_ui/material_ui.dart';

import '../design/pane.dart';
import '../design/style.dart';
import '../design/tokens.dart';
import 'menu_parts.dart';

/// Send it again, or take it off this phone.
class SendActions {
  const SendActions({required this.again, required this.delete});

  static const againLabel = 'Send again';
  static const deleteLabel = 'Delete';

  final VoidCallback again;
  final VoidCallback delete;
}

/// Opens the two-row sheet; a row closes it, then does its action.
Future<void> openSendOptions(BuildContext context, SendActions actions) => atSheet<void>(
      context: context,
      backgroundColor: const Color(0x00000000),
      barrierColor: AtColors.scrim,
      isScrollControlled: true,
      sheetAnimationStyle: sheetMotion(context),
      builder: (sheet) => SendOptions(
        onAgain: () {
          Navigator.of(sheet).pop();
          actions.again();
        },
        onDelete: () {
          Navigator.of(sheet).pop();
          actions.delete();
        },
      ),
    );

class SendOptions extends StatelessWidget {
  const SendOptions({required this.onAgain, required this.onDelete, super.key});

  final VoidCallback onAgain;
  final VoidCallback onDelete;

  @override
  Widget build(BuildContext context) => SheetSurface(
        padding: const EdgeInsets.fromLTRB(AtSpace.edgeSheet, 6, AtSpace.edgeSheet, AtSpace.space5),
        child: MenuRows(
          children: [
            MenuRow(
              name: SendActions.againLabel,
              action: '',
              semanticsLabel: SendActions.againLabel,
              onTap: onAgain,
            ),
            MenuRow(
              name: SendActions.deleteLabel,
              action: '',
              semanticsLabel: SendActions.deleteLabel,
              onTap: onDelete,
            ),
          ],
        ),
      );
}
