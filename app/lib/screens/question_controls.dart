/// The question kinds, drawn once inside the question block. Each answer sends
/// on tap where the design says so.
library;

import 'package:material_ui/material_ui.dart';

import '../design/glass.dart';
import '../design/style.dart';
import '../design/tokens.dart';
import '../proto/messages.dart';

class QuestionControls extends StatefulWidget {
  const QuestionControls({
    required this.question,
    required this.agent,
    required this.onAnswer,
    this.padding = const EdgeInsets.only(top: AtSpace.space5),
    this.typeSecret = true,
    this.live = true,
    this.framed = true,
    super.key,
  });

  final Question question;

  /// The harness's name, for the title of a secret: `hermes needs …`.
  final String agent;
  final ValueChanged<Answer> onAnswer;
  final EdgeInsets padding;

  /// Decision Y: a secret is typed in the terminal, in whichever view is
  /// open. The peek shows the prompt and sends you there instead.
  final bool typeSecret;

  /// Decision AN: false while devbox is away. The question stays readable and
  /// a reply can still be typed; nothing can be answered until it is back.
  final bool live;

  /// False inside the question block (decision CK), which draws its own edge:
  /// no rule above the question, and the answers sit closer under it.
  final bool framed;

  @override
  State<QuestionControls> createState() => _QuestionControlsState();
}

class _QuestionControlsState extends State<QuestionControls> {
  final _reply = TextEditingController();
  final _focus = FocusNode();
  bool _canSend = false;

  /// Decision AM: the approval's other ways to allow, unfolded.
  bool _moreOpen = false;

  bool get _secret => widget.question.kind is SecretQuestion;

  @override
  void initState() {
    super.initState();
    _reply.addListener(() {
      // a secret is sent as typed: spaces may be part of it
      final can = _secret ? _reply.text.isNotEmpty : _reply.text.trim().isNotEmpty;
      if (can != _canSend) setState(() => _canSend = can);
    });
  }

  @override
  void didUpdateWidget(QuestionControls old) {
    super.didUpdateWidget(old);
    final was = old.question;
    final now = widget.question;
    if (was.pane != now.pane || was.episode != now.episode) _moreOpen = false;
  }

  @override
  void dispose() {
    _reply.dispose();
    _focus.dispose();
    super.dispose();
  }

  void _sendReply() {
    if (!widget.live) return;
    final text = _secret ? _reply.text : _reply.text.trim();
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
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (kind is UnreadableQuestion)
            Flexible(
              child: SingleChildScrollView(primary: false, child: _Unreadable(tail: kind.tail, framed: widget.framed)),
            )
          else
            Flexible(
              child: Container(
                padding: EdgeInsets.only(top: widget.framed ? 16 : 0),
                decoration: widget.framed ? _rule() : null,
                child: _asked(kind),
              ),
            ),
        ],
      ),
    );
  }

  Widget _asked(QuestionKind kind) {
    final body = _QuestionBody(
      children: [
        Text(
          kind is SecretQuestion ? '${widget.agent} needs ${kind.need}.' : widget.question.text,
          style: AtText.question,
        ),
        if (kind is SecretQuestion) ...[
          const SizedBox(height: 12),
          CodeTile(kind.lines.join('\n'), textStyle: AtText.monoSmall),
        ],
        if (kind is ApproveQuestion && kind.command != null) ...[
          const SizedBox(height: 12),
          CodeTile(kind.command!),
        ],
      ],
    );
    final gap = SizedBox(height: widget.framed ? AtSpace.space4 : AtSpace.space3);
    // A list of answers has no limit: past the room, it scrolls under its question.
    if (kind is ChooseQuestion || (kind is ApproveQuestion && _moreOpen)) {
      return SingleChildScrollView(
        primary: false,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [body, gap, _answers(kind)],
        ),
      );
    }
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      // Only the question gives way when space runs short (the keyboard is
      // up): the field and Send stay whole.
      children: [Flexible(child: body), gap, _answers(kind)],
    );
  }

  Widget _answers(QuestionKind kind) {
    return switch (kind) {
      ApproveQuestion(:final more) => Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(
                  child: AtButton(
                    label: 'Deny',
                    look: ButtonLook.ghost,
                    onPressed: widget.live ? () => widget.onAnswer(const DenyAnswer()) : null,
                  ),
                ),
                const SizedBox(width: AtSpace.space2),
                Expanded(
                  child: AtButton(
                    label: 'Allow',
                    onPressed: widget.live ? () => widget.onAnswer(const AllowAnswer()) : null,
                  ),
                ),
              ],
            ),
            if (more.isNotEmpty && !_moreOpen) ...[
              const SizedBox(height: AtSpace.space2),
              AtButton(
                label: 'More ways to allow',
                look: ButtonLook.ghost,
                onPressed: widget.live ? () => setState(() => _moreOpen = true) : null,
              ),
            ],
            if (_moreOpen) _revealedMore(more),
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
                  onTap: widget.live ? () => widget.onAnswer(PickAnswer(i)) : null,
                ),
              ),
          ],
        ),
      TextQuestion() => ReplyField(
          controller: _reply,
          focus: _focus,
          live: widget.live,
          onSend: (_) => _sendReply(),
        ),
      SecretQuestion(:final need) => widget.typeSecret
          ? _secretField(need)
          : const Lbl('// type it in the terminal'),
      UnreadableQuestion() => const SizedBox.shrink(),
    };
  }

  Widget _revealedMore(List<String> more) {
    final list = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (var i = 0; i < more.length; i++)
          Padding(
            padding: const EdgeInsets.only(top: AtSpace.space2),
            child: _OptionRow(
              text: more[i],
              onTap: widget.live ? () => widget.onAnswer(PickAnswer(i)) : null,
            ),
          ),
      ],
    );
    if (MediaQuery.disableAnimationsOf(context)) return list;
    return TweenAnimationBuilder<double>(
      tween: Tween(begin: 0, end: 1),
      duration: AtMotion.tFade,
      curve: AtMotion.easeOut,
      builder: (context, t, child) => Opacity(
        opacity: t,
        child: Transform.translate(
          offset: Offset(0, 6 * (1 - t)),
          child: Transform.scale(
            scale: 0.97 + 0.03 * t,
            alignment: Alignment.topCenter,
            child: child,
          ),
        ),
      ),
      child: list,
    );
  }

  /// Hidden as typed; the value goes to the host once and nowhere else.
  Widget _secretField(String need) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Semantics(
            label: '$need, hidden',
            textField: true,
            child: Container(
              decoration: BoxDecoration(
                color: AtGlassTokens.tonalWell(),
                borderRadius: BorderRadius.circular(AtGlassRadii.control),
                border: Border.all(color: AtGlassTokens.border()),
              ),
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 13),
              child: TextField(
                controller: _reply,
                focusNode: _focus,
                obscureText: true,
                autocorrect: false,
                enableSuggestions: false,
                enableIMEPersonalizedLearning: false,
                textInputAction: TextInputAction.send,
                onSubmitted: (_) => _sendReply(),
                style: AtText.mono.copyWith(fontSize: 16, letterSpacing: 2.9),
                cursorColor: AtColors.ink,
                cursorWidth: 1.5,
                cursorRadius: Radius.zero,
                decoration: const InputDecoration.collapsed(hintText: null),
              ),
            ),
          ),
          const SizedBox(height: 6),
          const Lbl('// sent once, never stored', maxLines: 2),
          const SizedBox(height: AtSpace.space2),
          AtButton(label: 'Send', onPressed: _canSend && widget.live ? _sendReply : null),
        ],
      );
}

/// The words of a reply and Send. With no [controller] it holds its own and
/// hands [onSend] what was written, cleared.
class ReplyField extends StatefulWidget {
  const ReplyField({required this.live, required this.onSend, this.controller, this.focus, this.autofocus = false, super.key});

  final bool live;
  final ValueChanged<String> onSend;
  final TextEditingController? controller;
  final FocusNode? focus;
  final bool autofocus;

  @override
  State<ReplyField> createState() => _ReplyFieldState();
}

class _ReplyFieldState extends State<ReplyField> {
  late final _own = TextEditingController();
  TextEditingController get _text => widget.controller ?? _own;
  late bool _canSend = _text.text.trim().isNotEmpty;

  @override
  void initState() {
    super.initState();
    _text.addListener(_changed);
  }

  void _changed() {
    final can = _text.text.trim().isNotEmpty;
    if (can != _canSend) setState(() => _canSend = can);
  }

  @override
  void dispose() {
    _text.removeListener(_changed);
    if (widget.controller == null) _own.dispose();
    super.dispose();
  }

  void _send() {
    final words = _text.text.trim();
    if (!widget.live || words.isEmpty) return;
    if (widget.controller == null) _own.clear();
    widget.onSend(words);
  }

  @override
  Widget build(BuildContext context) {
    final field = Container(
      decoration: BoxDecoration(
        color: AtGlassTokens.tonalWell(),
        borderRadius: BorderRadius.circular(AtGlassRadii.control),
        border: Border.all(color: AtGlassTokens.border()),
      ),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      child: TextField(
        controller: _text,
        focusNode: widget.focus,
        autofocus: widget.autofocus,
        // Where the block sits in a scroll (the peek, a goal's dock), taking
        // the field brings Send up with it: measured from the caret, on the
        // first of its lines.
        scrollPadding: const EdgeInsets.fromLTRB(20, 20, 20, 3 * AtSizes.btnH),
        minLines: 2,
        maxLines: 4,
        textInputAction: TextInputAction.send,
        textCapitalization: TextCapitalization.sentences,
        onSubmitted: (_) => _send(),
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
            Expanded(child: AtButton(label: 'Send', onPressed: _canSend && widget.live ? _send : null)),
          ],
        ),
      ],
    );
  }
}

/// What the agent asks, at most [_share] of the space the keyboard leaves:
/// a longer ask (a whole script to approve) scrolls inside it, so the answers
/// below stay on screen.
class _QuestionBody extends StatefulWidget {
  const _QuestionBody({required this.children});

  final List<Widget> children;

  static const _share = 0.4;

  @override
  State<_QuestionBody> createState() => _QuestionBodyState();
}

class _QuestionBodyState extends State<_QuestionBody> {
  final _scroll = ScrollController();

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final room = MediaQuery.sizeOf(context).height - MediaQuery.viewInsetsOf(context).bottom;
    return ConstrainedBox(
      constraints: BoxConstraints(maxHeight: room * _QuestionBody._share),
      child: RawScrollbar(
        controller: _scroll,
        thumbVisibility: true,
        thumbColor: AtColors.mu,
        thickness: 2,
        child: SingleChildScrollView(
          controller: _scroll,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: widget.children,
          ),
        ),
      ),
    );
  }
}

BoxDecoration _rule() => BoxDecoration(border: Border(top: BorderSide(color: AtColors.line)));

class _Unreadable extends StatelessWidget {
  const _Unreadable({required this.tail, required this.framed});

  final List<String> tail;
  final bool framed;

  @override
  Widget build(BuildContext context) => Container(
        padding: EdgeInsets.only(top: framed ? 16 : 0),
        decoration: framed ? _rule() : null,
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
  const _OptionRow({required this.text, this.onTap, this.number});

  /// Null for a row with no number: an approval's other ways to allow.
  final int? number;
  final String text;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) => Pressable(
        onTap: onTap,
        child: Container(
          constraints: const BoxConstraints(minHeight: AtSizes.optH),
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
          decoration: BoxDecoration(
            color: AtGlassTokens.tonalWell(),
            borderRadius: BorderRadius.circular(AtGlassRadii.control),
            border: Border.all(color: AtGlassTokens.border()),
          ),
          child: Row(
            children: [
              if (number case final number?)
                SizedBox(
                  width: MediaQuery.textScalerOf(context).scale(AtType.textMono) / AtType.textMono * 28,
                  child: Text('$number', maxLines: 1, style: AtText.mono.copyWith(fontSize: 12, color: AtColors.mu)),
                ),
              Expanded(child: Text(text, style: onTap == null ? AtText.ui.copyWith(color: AtColors.mu) : AtText.ui)),
            ],
          ),
        ),
      );
}
