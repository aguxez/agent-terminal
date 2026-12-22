/// A note on the canvas: yours is an ink block, like your message; an agent's
/// and a brought-in thing sit on tile (Open Design
/// `explorations/beyond-chat/canvas.html`). Its height is measured from the
/// same styles it draws with, so the canvas can place it before building it.
library;

import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../design/focus_ring.dart';
import '../../design/glass.dart';
import '../../design/style.dart';
import '../../design/tokens.dart';
import '../../proto/messages.dart';
import '../../state/canvas_aside.dart';
import '../../state/media.dart';
import '../composer.dart' show KeyboardFocusGuard;
import '../media_tiles.dart';
import 'canvas_foot.dart' show TextKey;
import 'tap_away.dart';

const _padX = 12.0;
const _padY = 10.0;

/// Under `attach` and `draw`, whose own height is most of the room they need.
const _padUnderKey = 6.0;
const _gap = 4.0;
const _lines = 8;
const _codePadX = 12.0;
const _codePadY = 10.0;
const _wave = 16.0;
const _bars = 14;

TextStyle _label(NoteCard card) => AtText.label.copyWith(color: card.look == NoteLook.mine ? AtColors.muInv : AtColors.mu);

TextStyle get _failure => AtText.label.copyWith(color: AtColors.ink);

TextStyle _words(NoteCard card) =>
    AtText.small.copyWith(height: 1.4, color: card.look == NoteLook.mine ? AtColors.bg : AtColors.ink);

TextStyle _typing(NoteCard card) =>
    AtText.body.copyWith(height: 1.4, color: card.look == NoteLook.mine ? AtColors.bg : AtColors.ink);

double _textHeight(String text, TextStyle style, double width, TextScaler scaler, {int? lines}) {
  final painter = TextPainter(
    text: TextSpan(text: text, style: style),
    textDirection: TextDirection.ltr,
    textScaler: scaler,
    maxLines: lines,
    ellipsis: lines == null ? null : '…',
  )..layout(maxWidth: width);
  final height = painter.height;
  painter.dispose();
  return height;
}

/// The buttons and the field a thought's line carries.
int _controls(NoteCard card) {
  if (card.failure != null) return 1;
  final said = card.said;
  if (said != null && said.asking) return said.choices.length + 1;
  return card.action == null ? 0 : 1;
}

TextStyle _carries(NoteCard card) => AtText.mono.copyWith(color: card.look == NoteLook.mine ? AtColors.muInv : AtColors.mu);

/// Photos and videos are tiles; each file is a line under them.
List<Media> _files(List<Media> media) => [
      for (final item in media)
        if (item.kind == MediaKind.file) item,
    ];

String _lineUp(List<Media> media) => media.map(mediaLine).join('\n');

/// Only a note of yours takes a photo, a file or a drawing while it is typed.
bool _takes(NoteCard card) => card.look == NoteLook.mine;

const _attachWord = 'attach';
const _drawWord = 'draw';
const _removeWord = 'remove';

/// The keys stand side by side, or one under the other once large text leaves
/// no room for both.
double _keysHeight(double width, TextScaler scaler) {
  var needed = 0.0;
  for (final word in const [_attachWord, _drawWord]) {
    final painter = TextPainter(
      text: TextSpan(text: word, style: AtText.mono),
      textDirection: TextDirection.ltr,
      textScaler: scaler,
      maxLines: 1,
    )..layout();
    needed += math.max(AtSizes.hit, painter.width + 2 * AtSpace.space3);
    painter.dispose();
  }
  return needed <= width ? AtSizes.hit : 2 * AtSizes.hit;
}

/// A typed note's file lines, each tall enough to be picked by a finger.
double _fileRows(List<Media> files, TextStyle style, double width, TextScaler scaler) {
  var height = (files.length - 1) * _gap;
  for (final file in files) {
    height += math.max(AtSizes.hit, _textHeight(mediaLine(file), style, width, scaler));
  }
  return height;
}

/// The field for your own answer: a finger's height, more once large text needs it.
double _answerHeight(TextScaler scaler) =>
    math.max(AtSizes.hit, (_textHeight(' ', AtText.body, double.infinity, scaler) + _gap).ceilToDouble());

/// What [card] takes at [width]. [typing] is the words in its field while it
/// is edited, and [media] what it carries then; [listening] makes room for the
/// wave.
double noteHeight(
  NoteCard card,
  double width,
  TextScaler scaler, {
  String? typing,
  List<Media>? media,
  bool listening = false,
}) {
  final inside = width - 2 * _padX;
  var height = 2 * _padY + _textHeight(card.label, card.failure == null ? _label(card) : _failure, inside, scaler);
  if (typing != null) {
    height += _gap + math.max(AtSizes.hit, _textHeight(typing.isEmpty ? ' \n ' : typing, _typing(card), inside, scaler));
  } else if (card.text.isNotEmpty) {
    height += _gap + _textHeight(card.text, _words(card), inside, scaler, lines: _lines);
  }
  final carried = media ?? card.media;
  final tiles = NoteMedia.heightFor(carried, inside, typing: typing != null);
  if (tiles > 0) height += _gap + tiles;
  final files = _files(carried);
  if (files.isNotEmpty) {
    height += _gap +
        (typing != null && _takes(card)
            ? _fileRows(files, _carries(card), inside, scaler)
            : _textHeight(_lineUp(files), _carries(card), inside, scaler));
  }
  if (typing != null && _takes(card)) height += _gap + _keysHeight(width, scaler) + _padUnderKey - _padY;
  if (listening) height += _gap + _wave;
  if (card.failure case final reason?) {
    height += _gap + 2 + 2 * _codePadY + _textHeight(reason, AtText.mono, inside - 2 * _codePadX - 2, scaler);
  }
  final controls = _controls(card);
  if (controls > 0) height += _gap + controls * (AtSizes.hit + _gap);
  if (card.failure == null && (card.said?.asking ?? false)) height += _answerHeight(scaler) - AtSizes.hit;
  return height.ceilToDouble();
}

/// What a note being edited holds: its words, the [media] it carries now, the
/// one [marked] by a tap and the one [going] off it, and the keys that add
/// more or [remove] the marked one.
typedef NoteField = ({
  TextEditingController text,
  FocusNode focus,
  VoidCallback done,
  List<Media> media,
  Media? marked,
  Media? going,
  ValueChanged<Media> pick,
  FocusNode carriedFocus,
  VoidCallback remove,
  FocusNode removeFocus,
  VoidCallback attach,
  FocusNode attachFocus,
  VoidCallback draw,
  FocusNode drawFocus,
});

class NoteTile extends StatelessWidget {
  const NoteTile({
    required this.card,
    this.gathered = false,
    this.lifted = false,
    this.field,
    this.wave,
    this.onTap,
    this.onGather,
    this.onAction,
    this.onSay,
    this.onRetry,
    this.onAnswering,
    this.caught = _none,
    super.key,
  });

  final NoteCard card;
  final bool gathered;
  final bool lifted;
  final NoteField? field;

  /// How loud the mic has been, while this note is being said.
  final ValueListenable<List<double>>? wave;
  final VoidCallback? onTap;

  /// Space on a focused note, and a screen reader's long press.
  final VoidCallback? onGather;
  final VoidCallback? onAction;

  /// A choice taken or your own words, to a thought's question.
  final ValueChanged<String>? onSay;
  final VoidCallback? onRetry;

  /// The field under a thought's question took the keyboard, or let it go.
  final ValueChanged<bool>? onAnswering;

  /// Whether a touch was spent catching the canvas in motion.
  final bool Function(int pointer) caught;

  static bool _none(int pointer) => false;

  @override
  Widget build(BuildContext context) {
    final mine = card.look == NoteLook.mine;
    final field = this.field;
    final media = field?.media ?? card.media;
    final attach = field != null && _takes(card);
    final tiled = media.any((item) => item.kind != MediaKind.file);
    final files = _files(media);
    final tap = onTap;
    final pressed = field == null && (tap != null || onGather != null);
    // A note with nothing else to press on it reads as one.
    final alone = pressed && _controls(card) == 0;
    // Its photos stay buttons of their own, so then the words step out one by one.
    Widget worded(Widget words) => alone && tiled ? ExcludeSemantics(child: words) : words;
    final said = Padding(
      padding: const EdgeInsets.symmetric(horizontal: _padX),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (card.failure == null)
            worded(Text(card.label, style: _label(card)))
          else
            Semantics(liveRegion: true, child: Text(card.label, style: _failure)),
          if (field != null) ...[
            const SizedBox(height: _gap),
            ConstrainedBox(
              constraints: const BoxConstraints(minHeight: AtSizes.hit),
              child: _Field(field: field, style: _typing(card), caught: caught),
            ),
          ] else if (card.text.isNotEmpty) ...[
            const SizedBox(height: _gap),
            worded(Text(card.text, maxLines: _lines, overflow: TextOverflow.ellipsis, style: _words(card))),
          ],
          if (attach)
            // A keyboard on what the note carries has not left the note.
            Focus(
              focusNode: field.carriedFocus,
              canRequestFocus: false,
              skipTraversal: true,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (tiled) ...[
                    const SizedBox(height: _gap),
                    NoteMedia(
                      media: media,
                      typing: true,
                      picks: (marked: field.marked, going: field.going, pick: field.pick),
                    ),
                  ],
                  if (files.isNotEmpty) const SizedBox(height: _gap),
                  for (final (i, file) in files.indexed)
                    Padding(
                      key: ObjectKey(file),
                      padding: EdgeInsets.only(top: i == 0 ? 0 : _gap),
                      child: _FileLine(
                        file: file,
                        style: _carries(card),
                        marked: identical(field.marked, file),
                        going: identical(field.going, file),
                        onPick: () => field.pick(file),
                      ),
                    ),
                ],
              ),
            )
          else ...[
            if (tiled) ...[
              const SizedBox(height: _gap),
              NoteMedia(media: media, typing: field != null),
            ],
            if (files.isNotEmpty) ...[
              const SizedBox(height: _gap),
              worded(Text(_lineUp(files), style: _carries(card))),
            ],
          ],
          if (wave case final wave?) ...[
            const SizedBox(height: _gap),
            ExcludeSemantics(
              child: CustomPaint(
                size: const Size(double.infinity, _wave),
                painter: _Bars(wave, mine ? AtColors.bg : AtColors.ink),
              ),
            ),
          ],
          if (card.failure case final reason?) ...[
            const SizedBox(height: _gap),
            CodeTile(
              reason,
              selectable: false,
              padding: const EdgeInsets.symmetric(horizontal: _codePadX, vertical: _codePadY),
            ),
            const SizedBox(height: _gap * 2),
            _act('Try again', onRetry),
          ] else if (card.said case final said? when said.asking) ...[
            const SizedBox(height: _gap),
            for (final choice in said.choices) ...[
              const SizedBox(height: _gap),
              _act(choice, onSay == null ? null : () => onSay!(choice)),
            ],
            const SizedBox(height: _gap),
            _Answer(onSay: onSay, onAnswering: onAnswering, caught: caught),
          ] else if (card.action case final action?) ...[
            const SizedBox(height: _gap * 2),
            _act(action, onAction),
          ],
        ],
      ),
    );
    final body = Padding(
      padding: EdgeInsets.only(top: _padY, bottom: attach ? _padUnderKey : _padY),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          said,
          if (attach) ...[
            const SizedBox(height: _gap),
            Wrap(
              children: [
                if (field.marked case final marked?)
                  _key(_removeWord, 'Remove ${mediaName(marked)}', field.removeFocus, field.remove, AtColors.accText)
                else ...[
                  _key(_attachWord, 'Attach a photo or file', field.attachFocus, field.attach),
                  _key(_drawWord, 'Draw', field.drawFocus, field.draw),
                ],
              ],
            ),
          ],
        ],
      ),
    );
    final radius = BorderRadius.circular(AtGlassRadii.card);
    final box = DecoratedBox(
      decoration: BoxDecoration(
        color: mine ? AtColors.ink : AtGlassTokens.glassFill(strong: true),
        borderRadius: radius,
        border: field != null
            ? Border.all(color: AtColors.accText, width: 1.5)
            : mine
                ? null
                : Border.all(color: AtGlassTokens.border()),
        boxShadow: AtGlassTokens.ambientShadow(elevated: false),
      ),
      child: ClipRRect(
        borderRadius: radius,
        // The measured box holds; a stray pixel of text never paints an overflow.
        child: OverflowBox(alignment: Alignment.topCenter, minHeight: 0, maxHeight: double.infinity, child: body),
      ),
    );
    final marked = CustomPaint(foregroundPainter: gathered ? _Gathered(AtColors.accText) : null, child: box);
    final scaled = AnimatedScale(
      scale: lifted && !MediaQuery.disableAnimationsOf(context) ? 1.03 : 1,
      duration: AtMotion.tPress,
      curve: AtMotion.easeOut,
      child: marked,
    );
    if (!pressed) {
      // A tap on the edge of the note being typed is not a tap away from it.
      return Semantics(
        container: true,
        explicitChildNodes: true,
        child: field == null
            ? scaled
            : TextFieldTapRegion(child: Listener(behavior: HitTestBehavior.opaque, child: scaled)),
      );
    }
    final pressable = FocusRing(
      onActivate: tap,
      onKey: onGather == null ? null : {_gatherKey: onGather!},
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        excludeFromSemantics: true,
        onTap: tap,
        child: scaled,
      ),
    );
    // A drawing is known by its number once its preview is back from the disk.
    return ListenableBuilder(
      listenable: mediaPreviews.watching([for (final item in card.media) item.id]),
      child: pressable,
      builder: (context, child) => Semantics(
        container: true,
        explicitChildNodes: !alone || tiled,
        excludeSemantics: alone && !tiled,
        button: true,
        selected: gathered,
        label: alone ? _read(card) : null,
        onTap: tap,
        onLongPress: onGather,
        child: child,
      ),
    );
  }

  static const _gatherKey = LogicalKeyboardKey.keyG;

  /// `you · 22:26: New photos for the team page, with price-list.pdf`.
  static String _read(NoteCard card) {
    if (card.media.isEmpty) return '${card.label}: ${card.text}';
    final carried = 'with ${card.media.map(mediaName).join(', ')}';
    return '${card.label}: ${card.text.isEmpty ? carried : '${card.text}, $carried'}';
  }

  Widget _key(String word, String label, FocusNode focus, VoidCallback onTap, [Color? color]) => SizedBox(
        height: AtSizes.hit,
        child: TextKey(word, label: label, color: color ?? AtColors.muInv, focusNode: focus, onTap: onTap),
      );

  Widget _act(String label, VoidCallback? onPressed) =>
      AtButton(label: label, onPressed: onPressed, look: ButtonLook.ghost, small: true);
}

/// A file of the note being typed, which a tap picks.
class _FileLine extends StatelessWidget {
  const _FileLine({
    required this.file,
    required this.style,
    required this.marked,
    required this.going,
    required this.onPick,
  });

  final Media file;
  final TextStyle style;
  final bool marked;
  final bool going;
  final VoidCallback onPick;

  /// How far the picked line's ring stands out past its words.
  static const _out = 4.0;

  @override
  Widget build(BuildContext context) => PickToggle(
        label: mediaLine(file),
        selected: marked,
        going: going,
        onPick: onPick,
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: AtSizes.hit),
          child: Stack(
            clipBehavior: Clip.none,
            alignment: Alignment.centerLeft,
            children: [
              SizedBox(width: double.infinity, child: Text(mediaLine(file), style: style)),
              if (marked)
                Positioned(
                  left: -_out,
                  right: -_out,
                  top: 0,
                  bottom: 0,
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(AtGlassRadii.control),
                      border: Border.all(color: AtColors.accText, width: 2),
                    ),
                  ),
                ),
            ],
          ),
        ),
      );
}

/// The last of the mic's levels as bars standing on the line.
class _Bars extends CustomPainter {
  _Bars(this.levels, this.color) : super(repaint: levels);

  final ValueListenable<List<double>> levels;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final all = levels.value;
    final shown = all.sublist(math.max(0, all.length - _bars));
    final paint = Paint()..color = color;
    for (final (i, level) in shown.indexed) {
      final tall = size.height * level.clamp(0.15, 1.0);
      canvas.drawRect(Rect.fromLTWH(i * 5.0, size.height - tall, 2, tall), paint);
    }
  }

  @override
  bool shouldRepaint(_Bars old) => old.levels != levels || old.color != color;
}

class _Gathered extends CustomPainter {
  _Gathered(this.color);

  final Color color;

  @override
  void paint(Canvas canvas, Size size) => canvas.drawRRect(
        RRect.fromRectAndRadius((Offset.zero & size).inflate(3), const Radius.circular(AtGlassRadii.card + 3)),
        Paint()
          ..color = color
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2,
      );

  @override
  bool shouldRepaint(_Gathered old) => old.color != color;
}

class _Field extends StatefulWidget {
  const _Field({required this.field, required this.style, required this.caught});

  final NoteField field;
  final TextStyle style;
  final bool Function(int pointer) caught;

  @override
  State<_Field> createState() => _FieldState();
}

class _FieldState extends State<_Field> {
  late final _away = TapAway(onTap: () => widget.field.done(), caught: (pointer) => widget.caught(pointer));

  @override
  void dispose() {
    _away.dispose();
    super.dispose();
  }

  // No autofocus: the desk asks for the keyboard once, when the note opens.
  @override
  Widget build(BuildContext context) => KeyboardFocusGuard(
        focus: widget.field.focus,
        child: TextField(
          controller: widget.field.text,
          focusNode: widget.field.focus,
          style: widget.style,
          maxLines: null,
          minLines: 2,
          textInputAction: TextInputAction.done,
          textCapitalization: TextCapitalization.sentences,
          cursorColor: widget.style.color,
          decoration: const InputDecoration.collapsed(hintText: null),
          onSubmitted: (_) => widget.field.done(),
          onTapOutside: _away.down,
          onTapUpOutside: _away.up,
        ),
      );
}

/// `or say it your way`.
class _Answer extends StatefulWidget {
  const _Answer({required this.onSay, required this.onAnswering, required this.caught});

  final ValueChanged<String>? onSay;
  final ValueChanged<bool>? onAnswering;
  final bool Function(int pointer) caught;

  @override
  State<_Answer> createState() => _AnswerState();
}

class _AnswerState extends State<_Answer> {
  final _text = TextEditingController();
  final _focus = FocusNode();
  late final _away = TapAway(onTap: _focus.unfocus, caught: (pointer) => widget.caught(pointer));
  late final AppLifecycleListener _lifecycle;
  bool _answering = false;

  @override
  void initState() {
    super.initState();
    _focus.addListener(_focused);
    // Left focused, it would raise the keyboard again on the way back.
    _lifecycle = AppLifecycleListener(onHide: _focus.unfocus);
  }

  void _focused() {
    if (_answering != _focus.hasFocus) {
      _answering = _focus.hasFocus;
      widget.onAnswering?.call(_answering);
    }
    setState(() {});
  }

  @override
  void dispose() {
    if (_answering) {
      final tell = widget.onAnswering;
      WidgetsBinding.instance.addPostFrameCallback((_) => tell?.call(false));
    }
    _lifecycle.dispose();
    _away.dispose();
    _text.dispose();
    _focus.dispose();
    super.dispose();
  }

  void _send(String typed) {
    if (typed.trim().isEmpty) return;
    widget.onSay?.call(typed.trim());
    _text.clear();
  }

  @override
  Widget build(BuildContext context) => Container(
        height: _answerHeight(MediaQuery.textScalerOf(context)),
        alignment: Alignment.centerLeft,
        padding: const EdgeInsets.symmetric(horizontal: AtSpace.space3),
        decoration: BoxDecoration(
          color: AtColors.paper,
          borderRadius: BorderRadius.circular(AtGlassRadii.control),
          border: Border.all(color: _focus.hasFocus ? AtColors.ink : AtGlassTokens.border(), width: _focus.hasFocus ? 1.5 : 1),
        ),
        child: Semantics(
          label: 'Or say it your way',
          child: KeyboardFocusGuard(
            focus: _focus,
            child: TextField(
              controller: _text,
              focusNode: _focus,
              enabled: widget.onSay != null,
              style: AtText.body,
              cursorColor: AtColors.ink,
              textInputAction: TextInputAction.send,
              textCapitalization: TextCapitalization.sentences,
              decoration: InputDecoration.collapsed(
                hintText: 'or say it your way',
                hintStyle: AtText.small.copyWith(color: AtColors.mu),
              ),
              onSubmitted: _send,
              onTapOutside: _away.down,
              onTapUpOutside: _away.up,
            ),
          ),
        ),
      );
}

/// The loose notes as one block, from far away: how many.
class LoosePile extends StatelessWidget {
  const LoosePile({required this.count, required this.onTap, super.key});

  final int count;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final said = '$count ${count == 1 ? 'note' : 'notes'}';
    return Semantics(
      container: true,
      button: true,
      label: 'loose, $said. Go to them.',
      onTap: onTap,
      excludeSemantics: true,
      child: FocusRing(
        onActivate: onTap,
        child: Pressable(
          onTap: onTap,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: _padX, vertical: _padY),
            decoration: BoxDecoration(
              color: AtColors.ink,
              borderRadius: BorderRadius.circular(AtGlassRadii.card),
              boxShadow: AtGlassTokens.ambientShadow(elevated: false),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Lbl('// loose', color: AtColors.muInv),
                const SizedBox(height: _gap),
                Text(said, maxLines: 1, overflow: TextOverflow.ellipsis, style: AtText.ui.copyWith(color: AtColors.bg)),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
