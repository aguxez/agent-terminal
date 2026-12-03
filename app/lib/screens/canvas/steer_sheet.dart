/// A task you can steer, opened from the canvas: the task, and a correction
/// that goes into its goal, where the goal's lead reads it.
library;

import 'package:material_ui/material_ui.dart';

import '../../design/pane.dart';
import '../../design/style.dart';
import '../../design/tokens.dart';
import '../../state/canvas_model.dart';
import '../composer.dart';
import '../conversation.dart' show unsentNote;
import '../receiver_line.dart';

/// The message a correction for [task] is posted as, into goal [goal]: it
/// names the task, since the goal's lead reads it with every other one.
String correctionText(String goal, String task, String typed) => task == goal ? typed : '#$task: $typed';

/// Opens the sheet; [onSend] posts the message into the goal, false keeps the
/// draft.
Future<void> showSteerSheet({
  required BuildContext context,
  required CanvasGoal goal,
  required CanvasTask task,
  required bool Function(String text) onSend,
}) =>
    atSheet<void>(
      context: context,
      backgroundColor: const Color(0x00000000),
      barrierColor: AtColors.scrim,
      isScrollControlled: true,
      sheetAnimationStyle: sheetMotion(context),
      builder: (_) => SteerSheet(goal: goal, task: task, onSend: onSend),
    );

class SteerSheet extends StatefulWidget {
  const SteerSheet({required this.goal, required this.task, required this.onSend, super.key});

  final CanvasGoal goal;
  final CanvasTask task;
  final bool Function(String text) onSend;

  @override
  State<SteerSheet> createState() => _SteerSheetState();
}

class _SteerSheetState extends State<SteerSheet> {
  final _controller = TextEditingController();
  final _focus = FocusNode();
  bool _unsent = false;

  @override
  void initState() {
    super.initState();
    _controller.addListener(() => setState(() {}));
  }

  @override
  void dispose() {
    _controller.dispose();
    _focus.dispose();
    super.dispose();
  }

  void _send() {
    final typed = _controller.text.trim();
    if (typed.isEmpty) return;
    if (widget.onSend(correctionText(widget.goal.id, widget.task.id, typed))) {
      Navigator.of(context).maybePop();
    } else {
      setState(() => _unsent = true);
    }
  }

  @override
  Widget build(BuildContext context) {
    final goal = widget.goal;
    final task = widget.task;
    return Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
      child: SheetSurface(
        child: ConstrainedBox(
          constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * 0.6),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const SizedBox(height: AtSpace.space3),
                HeadCut(
                  head: task.label,
                  tail: TextSpan(text: ' · in #${goal.id}'),
                  style: AtText.label.copyWith(color: AtColors.mu),
                ),
                const SizedBox(height: AtSpace.space1),
                Text(task.title, style: AtText.question),
                const SizedBox(height: AtSpace.space4),
                ReceiverLine(CorrectionReceiver(task: task.id, goal: goal.id, lead: goal.leadName)),
                const SizedBox(height: AtSpace.space2),
                if (_unsent) const Padding(padding: EdgeInsets.only(bottom: AtSpace.space2), child: unsentNote),
                ComposerRow(
                  controller: _controller,
                  focus: _focus,
                  attach: false,
                  enter: EnterSlot(
                    onSend: _controller.text.trim().isEmpty ? null : _send,
                    sendName: 'Send the correction',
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
