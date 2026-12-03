/// Decision 71 (Open Design `?state=quietresults`): what a finished goal or
/// task left is quiet in the goal's conversation, one muted line that unfolds on
/// a tap. It does not move: the log is not animated by it.
library;

import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../design/style.dart';
import '../design/tokens.dart';

/// The 16px chevron of the design: `M4 6l4 4 4-4`, turned over while open.
class _Chevron extends StatelessWidget {
  const _Chevron({required this.open, this.hidden = false});

  final bool open;
  final bool hidden;

  @override
  Widget build(BuildContext context) => SizedBox(
    width: 16,
    height: 16,
    child: hidden
        ? null
        : Transform.rotate(
            angle: open ? 3.141592653589793 : 0,
            child: CustomPaint(painter: _ChevronPainter()),
          ),
  );
}

class _ChevronPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final path = Path()
      ..moveTo(4, 6)
      ..lineTo(8, 10)
      ..lineTo(12, 6);
    canvas.drawPath(
      path,
      Paint()
        ..color = AtColors.mu
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.5
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round,
    );
  }

  @override
  bool shouldRepaint(_ChevronPainter old) => false;
}

/// What a finished goal or task left (`result`) or why it failed (`reason`):
/// one muted line ending in a chevron. A tap unfolds the text in place and
/// folds it again; a text that fits its line has nothing more to show, so it
/// has no chevron and no tap. [open] is where the fold was last left and
/// [onChanged] says it moved.
class QuietResult extends StatefulWidget {
  const QuietResult({
    required this.verb,
    required this.text,
    required this.open,
    required this.onChanged,
    super.key,
  });

  final String verb;
  final String text;
  final bool open;
  final ValueChanged<bool> onChanged;

  @override
  State<QuietResult> createState() => _QuietResultState();
}

class _QuietResultState extends State<QuietResult> {
  late bool _open = widget.open;

  static TextStyle get _verbStyle => AtText.mono.copyWith(fontSize: 12, color: AtColors.mu);

  @override
  Widget build(BuildContext context) {
    final textStyle = AtText.mono.copyWith(fontSize: 12, color: _open ? AtColors.inkSoft : AtColors.mu);
    return LayoutBuilder(
      builder: (context, box) {
        // Six mono columns at the size the phone draws them, so `result`
        // and `reason` never wrap.
        final scaler = MediaQuery.textScalerOf(context);
        final verbWidth = 6 * scaler.scale(AtType.textMono) * 0.6;
        final room = box.maxWidth - verbWidth - 8 - 8 - 16;
        final line = TextPainter(
          text: TextSpan(text: widget.text, style: textStyle),
          maxLines: 1,
          textDirection: TextDirection.ltr,
          textScaler: scaler,
        )..layout(maxWidth: math.max(0, room));
        final fits = !_open && !line.didExceedMaxLines;
        line.dispose();
        final body = Row(
          crossAxisAlignment: _open ? CrossAxisAlignment.start : CrossAxisAlignment.center,
          children: [
            SizedBox(width: verbWidth, child: Text(widget.verb, style: _verbStyle)),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                widget.text,
                maxLines: _open ? null : 1,
                overflow: _open ? TextOverflow.clip : TextOverflow.ellipsis,
                style: textStyle,
              ),
            ),
            const SizedBox(width: 8),
            _Chevron(open: _open, hidden: fits),
          ],
        );
        return Semantics(
          button: !fits,
          expanded: fits ? null : _open,
          label: '${widget.verb}: ${widget.text}',
          excludeSemantics: true,
          child: Transform.translate(
            offset: const Offset(0, -4),
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: fits
                  ? null
                  : () {
                      setState(() => _open = !_open);
                      widget.onChanged(_open);
                    },
              child: ConstrainedBox(
                constraints: const BoxConstraints(minHeight: AtSizes.hit),
                child: Padding(
                  padding: _open ? const EdgeInsets.only(top: 10, bottom: 12) : EdgeInsets.zero,
                  child: body,
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}
