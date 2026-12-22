/// The New goal sheet: the gathered notes' words, what they carry, the terms
/// the goal goes with and the send (decision CL; Open Design
/// `specs/canvas-handoff.md`, "Notes are the only way in").
library;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../design/glass.dart';
import '../../design/pane.dart';
import '../../design/style.dart';
import '../../design/tokens.dart';
import '../../state/goal_terms.dart';
import '../composer.dart' show KeyboardFocusGuard;
import '../conversation.dart' show unsentNote;
import '../receiver_line.dart';
import '../term_dials.dart';

/// What the open sheet reads of its workspace. [carried] names the photos and
/// files of the gathered notes, empty when they have none.
typedef NewGoalFacts = ({String workspace, bool hasLead, bool canStart, TermsChoice remembered, String carried});

/// Opens the sheet on [text]. [picked] is the dials as last turned, null for
/// the remembered ones. [onStart] sends the goal; false keeps the sheet open.
Future<void> showNewGoalSheet({
  required BuildContext context,
  required ValueListenable<NewGoalFacts> facts,
  required String text,
  required TermsChoice? picked,
  required ValueChanged<TermsChoice> onPicked,
  required bool Function(String text) onStart,
}) =>
    atSheet<void>(
      context: context,
      backgroundColor: const Color(0x00000000),
      barrierColor: AtColors.scrim,
      isScrollControlled: true,
      sheetAnimationStyle: sheetMotion(context),
      builder: (_) => _NewGoalSheet(facts: facts, text: text, picked: picked, onPicked: onPicked, onStart: onStart),
    );

class _NewGoalSheet extends StatefulWidget {
  const _NewGoalSheet({
    required this.facts,
    required this.text,
    required this.picked,
    required this.onPicked,
    required this.onStart,
  });

  final ValueListenable<NewGoalFacts> facts;
  final String text;
  final TermsChoice? picked;
  final ValueChanged<TermsChoice> onPicked;
  final bool Function(String text) onStart;

  @override
  State<_NewGoalSheet> createState() => _NewGoalSheetState();
}

class _NewGoalSheetState extends State<_NewGoalSheet> {
  late final _text = TextEditingController(text: widget.text);
  final _focus = FocusNode(debugLabel: 'new goal');
  late TermsChoice? _picked = widget.picked;

  /// The goal never left the phone.
  bool _unsent = false;

  @override
  void dispose() {
    _text.dispose();
    _focus.dispose();
    super.dispose();
  }

  bool get _canStart => widget.facts.value.canStart && _text.text.trim().isNotEmpty;

  void _start() {
    // A sheet on its way out takes no second send.
    if (!_canStart || !(ModalRoute.of(context)?.isCurrent ?? true)) return;
    if (widget.onStart(_text.text.trim())) {
      Navigator.of(context).pop();
    } else {
      setState(() => _unsent = true);
    }
  }

  void _pick(TermsChoice choice) {
    setState(() => _picked = choice);
    widget.onPicked(choice);
  }

  @override
  Widget build(BuildContext context) {
    final keyboard = MediaQuery.viewInsetsOf(context).bottom;
    return Padding(
      padding: EdgeInsets.only(bottom: keyboard),
      child: SheetSurface(
        child: ConstrainedBox(
          // The room over the keyboard, less the sheet's own grab and edges.
          constraints: BoxConstraints(maxHeight: (MediaQuery.sizeOf(context).height - keyboard) * 0.8),
          child: SingleChildScrollView(
            child: ListenableBuilder(listenable: Listenable.merge([widget.facts, _text]), builder: _body),
          ),
        ),
      ),
    );
  }

  Widget _body(BuildContext context, Widget? _) {
    final facts = widget.facts.value;
    final receiver = NewGoalReceiver(facts.workspace, hasLead: facts.hasLead);
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SizedBox(height: AtSpace.space3),
        ExcludeSemantics(child: ReceiverLine(receiver)),
        TermDials(
          choice: _picked ?? facts.remembered,
          remembered: facts.remembered,
          onChanged: _pick,
          gap: AtSpace.space4,
          box: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Semantics(label: receiver.words, textField: true, child: _field()),
              if (facts.carried.isNotEmpty) ...[
                const SizedBox(height: AtSpace.space2),
                Lbl('// goes with it · ${facts.carried}', maxLines: 12),
              ],
            ],
          ),
        ),
        const SizedBox(height: AtSpace.space4),
        if (_unsent) const Padding(padding: EdgeInsets.only(bottom: AtSpace.space2), child: unsentNote),
        AtButton(label: 'Start the goal', onPressed: _canStart ? _start : null),
      ],
    );
  }

  /// The box's own Enter adds a line; with Ctrl or ⌘ it starts the goal.
  Widget _field() => CallbackShortcuts(
        bindings: {
          const SingleActivator(LogicalKeyboardKey.enter, control: true): _start,
          const SingleActivator(LogicalKeyboardKey.enter, meta: true): _start,
        },
        child: KeyboardFocusGuard(
          focus: _focus,
          child: ListenableBuilder(
            listenable: _focus,
            builder: (context, field) => Container(
              decoration: BoxDecoration(
                color: AtGlassTokens.tonalWell(),
                borderRadius: BorderRadius.circular(AtGlassRadii.card),
                border: Border.all(
                  color: _focus.hasFocus ? AtColors.ink : AtGlassTokens.border(),
                  width: _focus.hasFocus ? 1.5 : 1,
                ),
              ),
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
              child: field,
            ),
            child: TextField(
              controller: _text,
              focusNode: _focus,
              minLines: 3,
              maxLines: 8,
              keyboardType: TextInputType.multiline,
              textInputAction: TextInputAction.newline,
              textCapitalization: TextCapitalization.sentences,
              style: AtText.body,
              cursorColor: AtColors.ink,
              cursorWidth: 1.5,
              cursorRadius: Radius.zero,
              decoration: const InputDecoration.collapsed(hintText: ''),
            ),
          ),
        ),
      );
}
