/// The four question kinds, drawn once and used by both the agent sheet and
/// the terminal's footer. Each answer sends on tap where the design says so.
library;

import 'package:material_ui/material_ui.dart';

import '../design/style.dart';
import '../design/tokens.dart';
import '../proto/messages.dart';

class QuestionControls extends StatefulWidget {
  const QuestionControls({
    required this.question,
    required this.onAnswer,
    this.padding = const EdgeInsets.only(top: AtSpace.space5),
    super.key,
  });

  final Question question;
  final ValueChanged<Answer> onAnswer;
  final EdgeInsets padding;

  @override
  State<QuestionControls> createState() => _QuestionControlsState();
}

class _QuestionControlsState extends State<QuestionControls> {
  final _reply = TextEditingController();
  final _focus = FocusNode();
  bool _canSend = false;

  @override
  void initState() {
    super.initState();
    _reply.addListener(() {
      final can = _reply.text.trim().isNotEmpty;
      if (can != _canSend) setState(() => _canSend = can);
    });
  }

  @override
  void dispose() {
    _reply.dispose();
    _focus.dispose();
    super.dispose();
  }

  void _sendReply() {
    final text = _reply.text.trim();
    if (text.isEmpty) return;
    _reply.clear();
    widget.onAnswer(ReplyAnswer(text));
  }

  @override
  Widget build(BuildContext context) {
    final kind = widget.question.kind;
    return Padding(
      padding: widget.padding.copyWith(top: widget.padding.top),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (kind is UnreadableQuestion)
            _Unreadable(tail: kind.tail)
          else
            Container(
              padding: const EdgeInsets.only(top: 16),
              decoration: const BoxDecoration(
                border: Border(top: BorderSide(color: AtColors.line)),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(widget.question.text, style: AtText.question),
                  if (kind is ApproveQuestion && kind.command != null) ...[
                    const SizedBox(height: 12),
                    CodeTile(kind.command!),
                  ],
                  const SizedBox(height: 16),
                  switch (kind) {
                    ApproveQuestion() => Row(
                        children: [
                          Expanded(
                            child: AtButton(
                              label: 'Deny',
                              look: ButtonLook.ghost,
                              onPressed: () => widget.onAnswer(const DenyAnswer()),
                            ),
                          ),
                          const SizedBox(width: AtSpace.space2),
                          Expanded(
                            child: AtButton(
                              label: 'Allow',
                              onPressed: () => widget.onAnswer(const AllowAnswer()),
                            ),
                          ),
                        ],
                      ),
                    ChooseQuestion(:final options) => Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          for (var i = 0; i < options.length; i++)
                            Padding(
                              padding: EdgeInsets.only(top: i == 0 ? 0 : AtSpace.space2),
                              child: _OptionRow(
                                number: i + 1,
                                text: options[i],
                                onTap: () => widget.onAnswer(PickAnswer(i)),
                              ),
                            ),
                        ],
                      ),
                    TextQuestion() => _replyField(),
                    UnreadableQuestion() => const SizedBox.shrink(),
                  },
                ],
              ),
            ),
        ],
      ),
    );
  }

  Widget _replyField() {
    final field = Container(
      decoration: BoxDecoration(
        color: AtColors.tile,
        border: Border.all(color: AtColors.line),
      ),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      child: TextField(
        controller: _reply,
        focusNode: _focus,
        minLines: 2,
        maxLines: 4,
        textInputAction: TextInputAction.send,
        onSubmitted: (_) => _sendReply(),
        style: AtText.body,
        cursorColor: AtColors.ink,
        cursorWidth: 1.5,
        cursorRadius: Radius.zero,
        decoration: InputDecoration.collapsed(
          hintText: 'Your reply',
          hintStyle: AtText.body.copyWith(color: AtColors.mu),
        ),
      ),
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Semantics(label: 'Your reply', textField: true, child: field),
        const SizedBox(height: AtSpace.space2),
        Row(
          children: [
            Expanded(child: AtButton(label: 'Send', onPressed: _canSend ? _sendReply : null)),
          ],
        ),
      ],
    );
  }
}

class _Unreadable extends StatelessWidget {
  const _Unreadable({required this.tail});

  final List<String> tail;

  @override
  Widget build(BuildContext context) => Container(
        padding: const EdgeInsets.only(top: 16),
        decoration: const BoxDecoration(
          border: Border(top: BorderSide(color: AtColors.line)),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text("Its question couldn't be read.", style: AtText.question),
            const SizedBox(height: 10),
            CodeTile(
              tail.join('\n'),
              maxHeight: 180,
              textStyle: AtText.monoSmall,
            ),
          ],
        ),
      );
}

class _OptionRow extends StatelessWidget {
  const _OptionRow({required this.number, required this.text, required this.onTap});

  final int number;
  final String text;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Pressable(
        onTap: onTap,
        child: Container(
          constraints: const BoxConstraints(minHeight: AtSizes.optH),
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
          decoration: BoxDecoration(border: Border.all(color: AtColors.line)),
          child: Row(
            children: [
              SizedBox(
                width: 28,
                child: Text('$number', style: AtText.mono.copyWith(color: AtColors.mu)),
              ),
              Expanded(child: Text(text, style: AtText.ui)),
            ],
          ),
        ),
      );
}
