/// The design system as Flutter widgets: surfaces, type, buttons, agent
/// tiles, status marks and the sheet chrome. Values come from `tokens.dart`,
/// which is generated from the Open Design project's tokens.css.
library;

import 'dart:math' as math;

import 'package:flutter/widgets.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:material_ui/material_ui.dart' show SelectionArea;

import 'focus_ring.dart';
import 'glass.dart';
import 'pane.dart';
import 'tokens.dart';

TextStyle _style({
  required double size,
  required double weight,
  required double height,
  required double trackingEm,
  required Color color,
  String? family,
}) =>
    TextStyle(
      fontFamily: family ?? AtFonts.sans,
      fontSize: size,
      fontWeight: FontWeight.values[(weight ~/ 100) - 1],
      height: height,
      letterSpacing: trackingEm * size,
      color: color,
    );

/// The type scale, in the app's terms rather than the CSS tokens' numbers.
/// Each style carries the palette in force (decision BZ), built once per
/// palette rather than on every read.
abstract final class AtText {
  static AtPalette? _for;
  static _Scale _scale = _Scale();

  static _Scale get _now {
    final palette = AtColors.current;
    if (!identical(palette, _for)) {
      _for = palette;
      _scale = _Scale();
    }
    return _scale;
  }

  static TextStyle get display => _now.display;
  static TextStyle get title => _now.title;
  static TextStyle get question => _now.question;
  static TextStyle get body => _now.body;
  static TextStyle get bodySoft => _now.bodySoft;
  static TextStyle get ui => _now.ui;
  static TextStyle get small => _now.small;
  static TextStyle get mono => _now.mono;
  static TextStyle get monoSmall => _now.monoSmall;
  static TextStyle get label => _now.label;
  static TextStyle get micro => _now.micro;
}

final class _Scale {
  final display = _style(
    size: AtType.text2xl, weight: 300, height: AtType.leadingTight,
    trackingEm: AtType.trackingDisplay, color: AtColors.ink,
  );
  final title = _style(
    size: AtType.textXl, weight: 300, height: 1.2,
    trackingEm: AtType.trackingTitle, color: AtColors.ink,
  );
  final question = _style(
    size: AtType.textLg, weight: 400, height: 1.4,
    trackingEm: AtType.trackingUi, color: AtColors.ink,
  );
  final body = _style(
    size: AtType.textBody, weight: 400, height: AtType.leadingBody,
    trackingEm: 0, color: AtColors.ink,
  );
  final bodySoft = _style(
    size: AtType.textBody, weight: 400, height: 1.5, trackingEm: 0, color: AtColors.ink2,
  );
  final ui = _style(
    size: AtType.textUi, weight: 400, height: AtType.leadingUi,
    trackingEm: AtType.trackingUi, color: AtColors.ink,
  );
  final small = _style(
    size: AtType.textSm, weight: 400, height: 1.5, trackingEm: 0, color: AtColors.ink,
  );
  final mono = _style(
    size: AtType.textMono, weight: 400, height: AtType.leadingMono,
    trackingEm: 0, color: AtColors.ink2, family: AtFonts.mono,
  );
  final monoSmall = _style(
    size: AtType.textMonoSm, weight: 400, height: AtType.leadingMono,
    trackingEm: 0, color: AtColors.ink2, family: AtFonts.mono,
  );
  final label = _style(
    size: AtType.textLabel, weight: 400, height: 1.5,
    trackingEm: AtType.trackingLabel, color: AtColors.mu, family: AtFonts.mono,
  );
  final micro = _style(
    size: AtType.textMicro, weight: 400, height: 1.4,
    trackingEm: 0, color: AtColors.mu, family: AtFonts.mono,
  );
}

/// A mono label: `// devbox`, `[ pi ]`, `needs you`.
class Lbl extends StatelessWidget {
  const Lbl(
    this.text, {
    this.color,
    this.size,
    this.letterSpacing,
    this.maxLines = 1,
    this.align,
    super.key,
  });

  final String text;
  final Color? color;
  final double? size;
  final double? letterSpacing;
  /// Null draws the whole of it, wrapped.
  final int? maxLines;
  final TextAlign? align;

  @override
  Widget build(BuildContext context) {
    final base = size == null ? AtText.label : AtText.label.copyWith(fontSize: size);
    return Text(
      text,
      maxLines: maxLines,
      overflow: maxLines == null ? null : TextOverflow.ellipsis,
      textAlign: align,
      style: base.copyWith(
        color: color ?? AtColors.mu,
        letterSpacing: letterSpacing ?? base.letterSpacing,
      ),
    );
  }
}

/// How wide [text] draws on one line, at the phone's text size.
double lineWidth(BuildContext context, String text, TextStyle style) {
  final painter = TextPainter(
    text: TextSpan(text: text, style: DefaultTextStyle.of(context).style.merge(style)),
    textDirection: TextDirection.ltr,
    textScaler: MediaQuery.textScalerOf(context),
    maxLines: 1,
  )..layout();
  final width = painter.width;
  painter.dispose();
  return width;
}

/// Words whose end tells two apart or says what state they are in (`› #23`,
/// `› tab 2 › claude 01`, `stalled · quiet 2 h`): when they are too long for
/// [maxLines], [head] is cut and [tail] stays whole.
class HeadCut extends StatelessWidget {
  const HeadCut({required this.head, required this.tail, required this.style, this.maxLines = 1, super.key});

  final String head;
  final TextSpan tail;
  final TextStyle style;
  final int maxLines;

  @override
  Widget build(BuildContext context) => LayoutBuilder(builder: (context, box) {
        final drawn = DefaultTextStyle.of(context).style.merge(style);
        final scaler = MediaQuery.textScalerOf(context);
        bool fits(String start) {
          final painter = TextPainter(
            text: TextSpan(style: drawn, children: [TextSpan(text: start), tail]),
            textDirection: TextDirection.ltr,
            textScaler: scaler,
            maxLines: maxLines,
          )..layout(maxWidth: box.maxWidth);
          final held = !painter.didExceedMaxLines;
          painter.dispose();
          return held;
        }

        var start = head;
        // A tail with no room of its own is cut with the rest.
        if (!fits(start) && fits('…')) {
          final letters = head.characters;
          var low = 0, high = letters.length - 1;
          while (low < high) {
            final middle = (low + high + 1) ~/ 2;
            fits('${letters.take(middle)}…') ? low = middle : high = middle - 1;
          }
          start = '${letters.take(low)}…';
        }
        return Text.rich(
          TextSpan(children: [TextSpan(text: start), tail]),
          maxLines: maxLines,
          overflow: TextOverflow.ellipsis,
          semanticsLabel: start == head ? null : '$head${tail.toPlainText()}',
          style: style,
        );
      });
}

/// The design's `.acts`: two buttons side by side, each half the width, and one
/// under the other when a label would be cut in its half.
class ButtonPair extends StatelessWidget {
  const ButtonPair({required this.first, required this.second, super.key});

  final AtButton first;
  final AtButton second;

  @override
  Widget build(BuildContext context) => LayoutBuilder(builder: (context, box) {
        final half = (box.maxWidth - AtSpace.space2) / 2;
        final fits = [first, second]
            .every((button) => lineWidth(context, button.label, button.labelStyle) <= half - button.padding * 2);
        return fits
            ? Row(children: [Expanded(child: first), const SizedBox(width: AtSpace.space2), Expanded(child: second)])
            : Column(mainAxisSize: MainAxisSize.min, children: [first, const SizedBox(height: AtSpace.space2), second]);
      });
}

/// A 1px hairline; the design has no shadows, only these.
class Rule extends StatelessWidget {
  const Rule({this.color, super.key});

  final Color? color;

  @override
  Widget build(BuildContext context) => Container(height: 1, color: color ?? AtColors.line);
}

/// Press feedback: 0.97 over 120ms, the design's only motion on a control. A
/// keyboard stop with the design's ring, unless a [FocusRing] over it is one.
class Pressable extends StatefulWidget {
  const Pressable({required this.child, this.onTap, this.onLongPress, this.onTapDown, this.ring = true, super.key});

  final Widget child;
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;
  final VoidCallback? onTapDown;

  /// False where the keyboard reaches the control another way.
  final bool ring;

  @override
  State<Pressable> createState() => _PressableState();
}

class _PressableState extends State<Pressable> with PressDip<Pressable> {
  @override
  void didUpdateWidget(Pressable old) {
    super.didUpdateWidget(old);
    if (widget.onTap == null) pressDrop();
  }

  @override
  Widget build(BuildContext context) {
    final enabled = widget.onTap != null;
    final target = GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTapDown: enabled
          ? (_) {
              pressDown();
              widget.onTapDown?.call();
            }
          : null,
      onTapCancel: enabled ? pressCancel : null,
      onTapUp: enabled ? (_) => pressUp() : null,
      onTap: widget.onTap,
      onLongPress: widget.onLongPress,
      child: dipped(widget.child),
    );
    if (!widget.ring || FocusRing.covering(context)) return target;
    final tap = widget.onTap;
    return FocusRing(
      covers: false,
      onActivate: tap == null
          ? null
          : () {
              widget.onTapDown?.call();
              tap();
            },
      child: target,
    );
  }
}

/// [Pressable]'s press, for a control that has to read its own gestures.
mixin PressDip<T extends StatefulWidget> on State<T> {
  bool _down = false;

  /// Whether the last build drew the control going or gone down.
  bool _drawnDown = false;
  bool _sinking = false;
  bool _lifted = false;

  void pressDown() => setState(() {
        _sinking = _sinking || !_drawnDown;
        _lifted = false;
        _down = true;
      });

  /// A tap shorter than the press is still seen going all the way down: in a
  /// list, or beside another gesture, the finger's landing is only reported as
  /// it leaves.
  void pressUp() {
    if (_sinking && !MediaQuery.disableAnimationsOf(context)) {
      _lifted = true;
    } else {
      pressCancel();
    }
  }

  void pressCancel() {
    if (_down) setState(_rise);
  }

  /// For a control that goes dead while it is being built: a finger still on
  /// it is let go here, because the cancel that follows comes mid-build, too
  /// late to ask for another. A tap already made is still seen going down.
  void pressDrop() {
    if (!_lifted) _rise();
  }

  void _rise() {
    _sinking = false;
    _down = false;
  }

  void _arrived() {
    _sinking = false;
    if (!_lifted) return;
    _lifted = false;
    setState(() => _down = false);
  }

  Widget dipped(Widget child) {
    _drawnDown = _down;
    return AnimatedScale(
      scale: _down ? 0.97 : 1,
      duration: MediaQuery.disableAnimationsOf(context) ? Duration.zero : AtMotion.tPress,
      curve: AtMotion.easeOut,
      onEnd: _arrived,
      child: child,
    );
  }
}

enum ButtonLook { primary, ghost, ink, disabled }

class AtButton extends StatelessWidget {
  const AtButton({
    required this.label,
    this.onPressed,
    this.look = ButtonLook.primary,
    this.small = false,
    this.expand = true,
    super.key,
  });

  final String label;
  final VoidCallback? onPressed;
  final ButtonLook look;
  final bool small;
  final bool expand;

  /// The room the button keeps either side of its label.
  double get padding => small ? 16 : 18;

  TextStyle get labelStyle => (small ? AtText.small : AtText.ui).copyWith(fontWeight: FontWeight.w400);

  @override
  Widget build(BuildContext context) {
    final look = onPressed == null ? ButtonLook.disabled : this.look;
    final (background, foreground, ring) = switch (look) {
      ButtonLook.primary => (AtColors.acc, AtColors.accInk, null),
      ButtonLook.ghost => (AtGlassTokens.tonalWell(), AtColors.ink, AtGlassTokens.border()),
      ButtonLook.ink => (AtColors.ink, AtColors.paper, null),
      ButtonLook.disabled => (AtColors.line.withValues(alpha: 0.65), AtColors.mu, null),
    };
    final button = Container(
      height: small ? 44 : AtSizes.btnH,
      padding: EdgeInsets.symmetric(horizontal: padding),
      decoration: BoxDecoration(
        color: background,
        borderRadius: BorderRadius.circular(AtGlassRadii.pill),
        border: ring == null ? null : Border.all(color: ring),
      ),
      // A button that does not expand takes its label's width wherever it stands.
      child: Center(
        widthFactor: expand ? null : 1,
        // A button in a log is held to press, never to select its name.
        child: SelectionContainer.disabled(
          child: Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: labelStyle.copyWith(color: foreground),
          ),
        ),
      ),
    );
    // Its own node, enabled or not: a disabled button must not melt into its neighbours' label.
    return Semantics(
      container: true,
      button: true,
      enabled: onPressed != null,
      child: Pressable(
        onTap: onPressed,
        child: expand ? SizedBox(width: double.infinity, child: button) : button,
      ),
    );
  }
}

/// A status dot: the only round thing in the app. Blocked is a yellow square
/// with an ink outline; connection trouble is a hollow ink ring.
class StatusDot extends StatelessWidget {
  const StatusDot({
    this.color,
    this.blocked = false,
    this.hollow = false,
    this.hollowColor,
    this.ringWidth = 1.5,
    super.key,
  });

  static const size = AtSizes.dot;

  final Color? color;
  final bool blocked;
  final bool hollow;
  final Color? hollowColor;

  /// The design's ring is not one width: a connection line's `.sdot.reconn` is
  /// 1.5, a sheet's and pairing's `.ring` 2, a canvas row's `.sdot.shell` 1.
  final double ringWidth;

  @override
  Widget build(BuildContext context) {
    if (hollow) {
      return Container(
        width: size,
        height: size,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          border: Border.all(color: hollowColor ?? AtColors.ink, width: ringWidth),
        ),
      );
    }
    if (blocked) {
      return Container(
        width: size,
        height: size,
        decoration: BoxDecoration(
          color: AtColors.need,
          border: Border.all(color: AtColors.needInk),
        ),
      );
    }
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(color: color ?? AtColors.stIdle, shape: BoxShape.circle),
    );
  }
}

/// The agent's real logo, drawn in one ink colour.
class AgentLogo extends StatelessWidget {
  const AgentLogo(this.harness, {this.size = 24, this.color, super.key});

  static const _assets = {
    'hermes': 'assets/logos/hermes.svg',
    'claude': 'assets/logos/claude.svg',
    'codex': 'assets/logos/codex.svg',
    'agy': 'assets/logos/antigravity.svg',
    'opencode': 'assets/logos/opencode.svg',
    'pi': 'assets/logos/pi.svg',
  };

  /// Agent names as herdr reports them; anything else gets the generic mark.
  final String harness;
  final double size;
  final Color? color;

  /// The SVG that draws [harness]; anything without its own gets the generic mark.
  static String assetFor(String harness) => _assets[harness.toLowerCase()] ?? 'assets/logos/generic.svg';

  @override
  Widget build(BuildContext context) {
    return SvgPicture.asset(
      assetFor(harness),
      width: size,
      height: size,
      colorFilter: ColorFilter.mode(color ?? AtColors.ink, BlendMode.srcIn),
    );
  }
}

/// The app mark, the fold: ink posts and rail, the one orange dot. The posts
/// are `currentColor` in the asset, so they take the ink of the theme in force.
class AppMark extends StatelessWidget {
  const AppMark({super.key});

  @override
  Widget build(BuildContext context) => SvgPicture.asset(
        'assets/logos/redil.svg',
        width: 24,
        height: 24,
        theme: SvgTheme(currentColor: AtColors.ink),
      );
}

/// A line glyph, drawn rather than taken from an icon font, so the app ships
/// only Geist and its marks.
class Glyph extends StatelessWidget {
  const Glyph(this.shape, {this.size = 20, this.color, this.strokeWidth = 1.3, super.key});

  final GlyphShape shape;
  final double size;
  final Color? color;
  final double strokeWidth;

  @override
  Widget build(BuildContext context) => SizedBox(
        width: size,
        height: size,
        child: CustomPaint(
          painter: _GlyphPainter(shape, color ?? AtColors.ink, strokeWidth * size / 20),
        ),
      );
}

enum GlyphShape { back, chevronDown, settings, shell, check, camera, mic, close, plus, play, media, file, pane }

class _GlyphPainter extends CustomPainter {
  _GlyphPainter(this.shape, this.color, this.stroke);

  final GlyphShape shape;
  final Color color;
  final double stroke;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = stroke
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;
    final w = size.width;
    final h = size.height;
    switch (shape) {
      case GlyphShape.back:
        canvas.drawPath(
          Path()
            ..moveTo(w * 0.62, h * 0.2)
            ..lineTo(w * 0.33, h * 0.5)
            ..lineTo(w * 0.62, h * 0.8),
          paint,
        );
      case GlyphShape.chevronDown:
        canvas.drawPath(
          Path()
            ..moveTo(w * 0.3, h * 0.42)
            ..lineTo(w * 0.5, h * 0.62)
            ..lineTo(w * 0.7, h * 0.42),
          paint,
        );
      case GlyphShape.settings:
        canvas.drawPath(
          Path()
            ..moveTo(w * 0.17, h * 0.29)
            ..lineTo(w * 0.66, h * 0.29)
            ..moveTo(w * 0.83, h * 0.29)
            ..lineTo(w * 0.92, h * 0.29)
            ..moveTo(w * 0.17, h * 0.71)
            ..lineTo(w * 0.38, h * 0.71)
            ..moveTo(w * 0.5, h * 0.71)
            ..lineTo(w * 0.92, h * 0.71)
            ..moveTo(w * 0.58, h * 0.21)
            ..lineTo(w * 0.58, h * 0.37)
            ..moveTo(w * 0.79, h * 0.21)
            ..lineTo(w * 0.79, h * 0.37)
            ..moveTo(w * 0.29, h * 0.63)
            ..lineTo(w * 0.29, h * 0.79)
            ..moveTo(w * 0.5, h * 0.63)
            ..lineTo(w * 0.5, h * 0.79),
          paint,
        );
      case GlyphShape.shell:
        canvas.drawRect(
          Rect.fromLTWH(w * 0.15, h * 0.21, w * 0.7, h * 0.58),
          paint,
        );
        canvas.drawPath(
          Path()
            ..moveTo(w * 0.29, h * 0.42)
            ..lineTo(w * 0.42, h * 0.5)
            ..lineTo(w * 0.29, h * 0.58)
            ..moveTo(w * 0.5, h * 0.61)
            ..lineTo(w * 0.71, h * 0.61),
          paint,
        );
      case GlyphShape.check:
        canvas.drawPath(
          Path()
            ..moveTo(w * 0.22, h * 0.52)
            ..lineTo(w * 0.43, h * 0.72)
            ..lineTo(w * 0.8, h * 0.3),
          paint,
        );
      // The design's 24-unit camera: body with the bump, then the lens.
      case GlyphShape.camera:
        final u = w / 24;
        canvas.drawPath(
          Path()
            ..moveTo(3.5 * u, 8 * u)
            ..lineTo(7 * u, 8 * u)
            ..lineTo(8.5 * u, 5.5 * u)
            ..lineTo(15.5 * u, 5.5 * u)
            ..lineTo(17 * u, 8 * u)
            ..lineTo(20.5 * u, 8 * u)
            ..lineTo(20.5 * u, 19 * u)
            ..lineTo(3.5 * u, 19 * u)
            ..close(),
          paint,
        );
        canvas.drawCircle(Offset(12 * u, 13.2 * u), 3.6 * u, paint);
      // The design's 24-unit mic: the capsule, the cradle under it, the stand.
      case GlyphShape.mic:
        final u = w / 24;
        canvas.drawRRect(
          RRect.fromLTRBR(9 * u, 3.5 * u, 15 * u, 14.5 * u, Radius.circular(3 * u)),
          paint,
        );
        canvas.drawPath(
          Path()
            ..addArc(Rect.fromCircle(center: Offset(12 * u, 11.5 * u), radius: 6.5 * u), 0, math.pi)
            ..moveTo(12 * u, 18 * u)
            ..lineTo(12 * u, 21 * u),
          paint,
        );
      case GlyphShape.close:
        canvas.drawPath(
          Path()
            ..moveTo(w * 0.25, h * 0.25)
            ..lineTo(w * 0.75, h * 0.75)
            ..moveTo(w * 0.75, h * 0.25)
            ..lineTo(w * 0.25, h * 0.75),
          paint,
        );
      case GlyphShape.plus:
        canvas.drawPath(
          Path()
            ..moveTo(w * 0.5, h * 0.21)
            ..lineTo(w * 0.5, h * 0.79)
            ..moveTo(w * 0.21, h * 0.5)
            ..lineTo(w * 0.79, h * 0.5),
          paint,
        );
      case GlyphShape.play:
        canvas.drawPath(
          Path()
            ..moveTo(w * 0.29, h * 0.19)
            ..lineTo(w * 0.29, h * 0.81)
            ..lineTo(w * 0.81, h * 0.5)
            ..close(),
          paint..style = PaintingStyle.fill,
        );
      // The design's 24-unit media frame: a frame, a hill line, a sun.
      case GlyphShape.media:
        final u = w / 24;
        canvas.drawRect(Rect.fromLTWH(3.5 * u, 5.5 * u, 17 * u, 13 * u), paint);
        canvas.drawPath(
          Path()
            ..moveTo(3.5 * u, 16 * u)
            ..lineTo(8.5 * u, 11 * u)
            ..lineTo(12.5 * u, 15 * u)
            ..lineTo(15 * u, 12.5 * u)
            ..lineTo(20.5 * u, 18 * u),
          paint,
        );
        canvas.drawCircle(Offset(15.5 * u, 9.5 * u), 1.5 * u, paint);
      // The design's 24-unit document: a folded corner and two lines of text.
      case GlyphShape.file:
        final u = w / 24;
        canvas.drawPath(
          Path()
            ..moveTo(6 * u, 3.5 * u)
            ..lineTo(14 * u, 3.5 * u)
            ..lineTo(18.5 * u, 8 * u)
            ..lineTo(18.5 * u, 20.5 * u)
            ..lineTo(6 * u, 20.5 * u)
            ..close(),
          paint,
        );
        canvas.drawPath(
          Path()
            ..moveTo(14 * u, 3.5 * u)
            ..lineTo(14 * u, 8 * u)
            ..lineTo(18.5 * u, 8 * u)
            ..moveTo(9 * u, 12.5 * u)
            ..lineTo(15 * u, 12.5 * u)
            ..moveTo(9 * u, 16 * u)
            ..lineTo(15 * u, 16 * u),
          paint,
        );
      // The design's 24-unit window with its right column: the pane switcher.
      case GlyphShape.pane:
        final u = w / 24;
        canvas.drawPath(
          Path()
            ..moveTo(3.5 * u, 5 * u)
            ..lineTo(20.5 * u, 5 * u)
            ..lineTo(20.5 * u, 19 * u)
            ..lineTo(3.5 * u, 19 * u)
            ..close()
            ..moveTo(15 * u, 5 * u)
            ..lineTo(15 * u, 19 * u),
          paint,
        );
    }
  }

  @override
  bool shouldRepaint(_GlyphPainter old) =>
      old.shape != shape || old.color != color || old.stroke != stroke;
}

/// A mono block on `--tile` with a hairline: code, a pane tail, a command.
/// Holding its text selects it, to be copied.
class CodeTile extends StatelessWidget {
  const CodeTile(
    this.text, {
    this.label,
    this.maxHeight,
    this.textStyle,
    this.padding = const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
    this.selectable = true,
    super.key,
  });

  final bool selectable;
  final String text;
  final String? label;
  final double? maxHeight;
  final TextStyle? textStyle;
  final EdgeInsets padding;

  @override
  Widget build(BuildContext context) {
    final words = Text(text, style: textStyle ?? AtText.mono);
    final body = selectable ? SelectionArea(child: words) : words;
    final radius = BorderRadius.circular(16);
    return Container(
      width: double.infinity,
      constraints: maxHeight == null ? null : BoxConstraints(maxHeight: maxHeight!),
      decoration: BoxDecoration(
        color: AtColors.tile,
        borderRadius: radius,
        border: Border.all(color: AtGlassTokens.border()),
      ),
      child: ClipRRect(
        borderRadius: radius,
        child: SingleChildScrollView(
          child: Padding(
            padding: padding,
            child: label == null
                ? body
                : Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [Lbl(label!), const SizedBox(height: AtSpace.space1), body],
                  ),
          ),
        ),
      ),
    );
  }
}

/// A sheet surface on `--paper`, above a light scrim, with no shadow.
/// How a sheet comes and goes: in on the design's enter, out on the drawer
/// curve; nothing moves when the system asks for less motion.
AnimationStyle sheetMotion(BuildContext context) => MediaQuery.disableAnimationsOf(context)
    ? AnimationStyle.noAnimation
    : const AnimationStyle(
        duration: AtMotion.tEnter,
        reverseDuration: AtMotion.tExit,
        curve: AtMotion.easeOut,
        reverseCurve: AtMotion.reverseDrawer,
      );

/// A route's fade, fast at the start both ways.
class RouteFade extends StatefulWidget {
  const RouteFade({required this.animation, required this.child, super.key});

  final Animation<double> animation;
  final Widget child;

  @override
  State<RouteFade> createState() => _RouteFadeState();
}

class _RouteFadeState extends State<RouteFade> {
  late final _opacity = CurvedAnimation(
    parent: widget.animation,
    curve: AtMotion.easeOut,
    reverseCurve: AtMotion.reverseEaseOut,
  );

  @override
  void dispose() {
    _opacity.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => FadeTransition(opacity: _opacity, child: widget.child);
}

class SheetSurface extends StatelessWidget {
  const SheetSurface({required this.child, this.padding, super.key});

  final Widget child;
  final EdgeInsets? padding;

  @override
  Widget build(BuildContext context) {
    final body = Padding(
      padding: padding ?? const EdgeInsets.fromLTRB(
        AtSpace.edgeSheet, 6, AtSpace.edgeSheet, AtSpace.space5,
      ),
      child: child,
    );
    // In a docked pane the glass frame and margin are the pane's, and the grab
    // bar goes: this surface is not a sheet you pull (decision BD).
    if (AtPaneScope.of(context)) {
      return Column(mainAxisSize: MainAxisSize.max, children: [body]);
    }
    return Padding(
      padding: EdgeInsets.fromLTRB(
        12,
        0,
        12,
        12 + MediaQuery.paddingOf(context).bottom,
      ),
      child: AtM3eSurface(
        borderRadius: AtGlassRadii.sheet,
        grabHandle: true,
        child: body,
      ),
    );
  }
}

/// Settings' switch: orange with an ink knob when on, a tile with a grey knob
/// when off. Also the workspace menu's Priority (decision AP).
class AtSwitch extends StatelessWidget {
  const AtSwitch({required this.label, required this.value, required this.onChanged, super.key});

  final String label;
  final bool value;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    final still = MediaQuery.disableAnimationsOf(context);
    return Semantics(
      toggled: value,
      label: label,
      onTap: () => onChanged(!value),
      excludeSemantics: true,
      child: SizedBox(
        width: 52,
        height: 44,
        child: Pressable(
          onTap: () => onChanged(!value),
          child: Center(
            child: AnimatedContainer(
              duration: still ? Duration.zero : AtMotion.tFade,
              curve: Curves.ease,
              width: 48,
              height: 28,
              decoration: BoxDecoration(
                color: value ? AtColors.acc : AtColors.tile,
                borderRadius: BorderRadius.circular(AtGlassRadii.pill),
                border: value ? null : Border.all(color: AtGlassTokens.border()),
              ),
              alignment: Alignment.centerLeft,
              padding: const EdgeInsets.only(left: 5),
              child: AnimatedSlide(
                duration: still ? Duration.zero : AtMotion.tFade,
                curve: AtMotion.easeOut,
                // 19px of travel on a 20px knob.
                offset: Offset(value ? 0.95 : 0, 0),
                child: SizedBox(
                  width: 20,
                  height: 20,
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: value ? AtColors.accInk : AtColors.mu,
                      borderRadius: BorderRadius.circular(AtGlassRadii.pill),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// One side of [AtSegmented]: what it reads, its accessible name, whether it can be picked.
typedef SegOption<T> = ({T value, String text, String label, bool enabled});

/// Settings' two-way choice: a hairline box whose chosen side is an ink block,
/// like a latched key. Also the pane switcher's filter (decision AZ).
class AtSegmented<T> extends StatelessWidget {
  const AtSegmented({required this.options, required this.value, required this.onChanged, super.key});

  final List<SegOption<T>> options;
  final T value;
  final ValueChanged<T> onChanged;

  @override
  Widget build(BuildContext context) => Container(
        padding: const EdgeInsets.all(2),
        decoration: BoxDecoration(
          color: AtGlassTokens.tonalWell(),
          borderRadius: BorderRadius.circular(AtGlassRadii.pill),
          border: Border.all(color: AtGlassTokens.border()),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final o in options)
              Semantics(
                container: true,
                button: true,
                inMutuallyExclusiveGroup: true,
                checked: o.value == value,
                enabled: o.enabled,
                label: o.label,
                onTap: o.enabled ? () => onChanged(o.value) : null,
                excludeSemantics: true,
                child: Pressable(
                  onTap: o.enabled ? () => onChanged(o.value) : null,
                  child: Container(
                    constraints: const BoxConstraints(minWidth: 56, minHeight: 40),
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      color: o.value == value ? AtColors.ink : const Color(0x00000000),
                      borderRadius: BorderRadius.circular(AtGlassRadii.pill),
                    ),
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    child: DefaultTextStyle(
                      style: AtText.mono.copyWith(
                        color: o.value == value
                            ? AtColors.paper
                            : o.enabled
                                ? AtColors.ink
                                : AtColors.mu,
                      ),
                      child: Text(o.text, maxLines: 1, softWrap: false),
                    ),
                  ),
                ),
              ),
          ],
        ),
      );
}
