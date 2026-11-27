/// What Home's voice band holds (decisions AS, AU): the state word and the
/// level as ink bars. The band's own reveal and the glyph live in
/// `voice_glyph.dart`.
library;

import 'dart:math' as math;
import 'dart:ui' show ImageFilter;

import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart' show Ticker;
import 'package:flutter/widgets.dart';

import '../design/style.dart';
import '../design/tokens.dart';

double _ms(Duration d) => d.inMicroseconds / 1000;

/// The word arrives out of this much blur, which bridges two words that only
/// share a cell (DESIGN.md §7, "state changes in place").
const _blurPx = 2.0;

/// What the band says (decision AU). [off] is voice going off: the word
/// leaves and every bar lies down (decision AV).
enum VoiceBandState { listening, working, speaking, off }

/// The band's word and meter for [state]. Changing [state] hands the word and
/// the bars over to the new one (decision AU).
///
/// The bars hand over one by one, [AtMotion.tVoiceStep] apart, each from the
/// height it showed at the change to the new state's live height: into the
/// glyph from the left to `working` or `listening` ([AtMotion.tVoiceFall] on
/// [AtMotion.easeIn]), out of it from the right to `speaking`
/// ([AtMotion.tFade] on [AtMotion.easeOut]), and all at once down to the floor
/// for `off` ([AtMotion.tClose] on [AtMotion.easeInOut]). While working, a
/// crest leaves the glyph to the left again and again. The word leaves in
/// [AtMotion.tPress] ([AtMotion.easeIn]) and the next comes in after it out of
/// blur ([AtMotion.tFade], [AtMotion.easeOut]), in one cell as wide as
/// `listening…` so the bars never shift.
class VoiceBandContent extends StatefulWidget {
  const VoiceBandContent({required this.state, required this.level, super.key});

  final VoiceBandState state;

  /// The mic, or the playback while speaking. Only the bars listen to it; the
  /// word follows [state] alone.
  final ValueListenable<double> level;

  @override
  State<VoiceBandContent> createState() => _VoiceBandContentState();
}

class _VoiceBandContentState extends State<VoiceBandContent> with SingleTickerProviderStateMixin {
  static const _listeningWord = 'listening…';
  static const _workingWord = 'working…';
  static const _speakingWord = 'speaking…';

  /// The crest's falloff half-width in px, and how far its centre runs out past
  /// the meter's left end, so the crest has died out by the time it stops.
  static const _crestReach = 60.0;

  /// How far the crest stands above the floor.
  static const _crestHeight = 0.55;

  /// The crest leaves the glyph, whose left edge sits one edge inset past the
  /// meter's right end.
  static const _crestStart = AtSpace.edgeHome;

  /// A bar follows the level over this, the design's per-bar
  /// `transition: transform 90ms linear`.
  static const _follow = 90.0;

  /// The height a bar never goes below, and the height it rests at.
  static const _floor = 0.1;

  static TextStyle get _wordStyle => AtText.monoSmall.copyWith(color: AtColors.ink);

  /// When the hand-over to [state] has finished, every bar having arrived.
  static double _handoverEnd(VoiceBandState state) => switch (state) {
        VoiceBandState.off => _ms(AtMotion.tClose),
        VoiceBandState.speaking =>
          (VoiceMeter.bars - 1) * _ms(AtMotion.tVoiceStep) + _ms(AtMotion.tFade),
        VoiceBandState.listening || VoiceBandState.working =>
          (VoiceMeter.bars - 1) * _ms(AtMotion.tVoiceStep) + _ms(AtMotion.tVoiceFall),
      };

  static bool _listens(VoiceBandState state) =>
      state == VoiceBandState.listening || state == VoiceBandState.speaking;

  static String _wordFor(VoiceBandState state) => switch (state) {
        VoiceBandState.listening => _listeningWord,
        VoiceBandState.working => _workingWord,
        VoiceBandState.speaking => _speakingWord,
        VoiceBandState.off => '',
      };

  late final Ticker _ticker = createTicker(_tick);
  final _bars = ValueNotifier<List<double>>(List<double>.filled(VoiceMeter.bars, _floor));
  final _words = ValueNotifier<_Words>(_Words.settled(''));

  late VoiceBandState _state = widget.state;
  late _Swap _swap;
  late List<double> _followed = List<double>.of(_levelHeights());

  /// Animation time in ms, counted only while the ticker runs, so a change can
  /// start from what is on screen however often the ticker stops and starts.
  double _clock = 0;

  /// [_clock] at the last change of state.
  double _changedAt = 0;

  /// The ticker's elapsed time at the last frame, for this frame's delta. A
  /// restarted ticker counts from zero, so the frame after a stop moves nothing.
  Duration _ticked = Duration.zero;

  /// The heights a hand-over started from; null once it has arrived.
  List<double>? _from;

  /// The meter's width: the crest is measured in px from its own ends.
  double _meterWidth = 0;

  bool _reduce = false;
  bool _knowReduce = false;

  /// Whether the level was still moving on the last frame.
  bool _steering = false;

  @override
  void initState() {
    super.initState();
    widget.level.addListener(_levelChanged);
    _swap = _Swap.settled(_wordFor(_state));
    _bars.value = _heights(0);
    _words.value = _swap.at(_clock);
    if (_state == VoiceBandState.working) _startTicking();
  }

  @override
  void didUpdateWidget(VoiceBandContent old) {
    super.didUpdateWidget(old);
    if (old.level != widget.level) {
      old.level.removeListener(_levelChanged);
      widget.level.addListener(_levelChanged);
      if (_listens(_state)) {
        _followed = List<double>.of(_levelHeights());
        _startTicking();
      }
    }
    _change(widget.state);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final reduce = MediaQuery.disableAnimationsOf(context);
    if (_knowReduce && reduce == _reduce) return;
    _knowReduce = true;
    _reduce = reduce;
    _snap();
  }

  @override
  void dispose() {
    widget.level.removeListener(_levelChanged);
    _ticker.stop();
    _ticker.dispose();
    _bars.dispose();
    _words.dispose();
    super.dispose();
  }

  List<double> _levelHeights() =>
      _reduce ? VoiceMeter.stillHeights : VoiceMeter.heights(widget.level.value);

  double get _barStep =>
      _meterWidth <= 0 ? 0 : (_meterWidth - VoiceMeter.bar) / (VoiceMeter.bars - 1);

  /// The height bar [k] holds [t] ms after the change of state.
  double _liveHeight(int k, double t) {
    switch (_state) {
      case VoiceBandState.listening:
      case VoiceBandState.speaking:
        return _reduce ? VoiceMeter.stillHeights[k] : _followed[k];
      case VoiceBandState.off:
        return _floor;
      case VoiceBandState.working:
        final settle = _handoverEnd(VoiceBandState.working);
        if (_reduce || t <= settle) return _floor;
        final loop = _ms(AtMotion.tVoiceCrest);
        final u = AtMotion.easeInOut.transform(((t - settle) % loop) / loop);
        final centre = (_meterWidth + _crestStart) * (1 - u) - _crestReach * u;
        final fall = (k * _barStep - centre) / _crestReach;
        return _floor + _crestHeight * math.max(0, 1 - fall * fall);
    }
  }

  /// How far bar [k] has come over to [_state], [t] ms after the change.
  double _handover(int k, double t) {
    final step = _ms(AtMotion.tVoiceStep);
    final last = VoiceMeter.bars - 1;
    switch (_state) {
      case VoiceBandState.off:
        return AtMotion.easeInOut.transform((t / _ms(AtMotion.tClose)).clamp(0.0, 1.0));
      case VoiceBandState.speaking:
        return AtMotion.easeOut
            .transform(((t - step * (last - k)) / _ms(AtMotion.tFade)).clamp(0.0, 1.0));
      case VoiceBandState.listening:
      case VoiceBandState.working:
        return AtMotion.easeIn
            .transform(((t - step * k) / _ms(AtMotion.tVoiceFall)).clamp(0.0, 1.0));
    }
  }

  List<double> _heights(double t) {
    final from = _from;
    return List<double>.generate(
      VoiceMeter.bars,
      (k) {
        final to = _liveHeight(k, t);
        if (from == null) return to;
        return from[k] + (to - from[k]) * _handover(k, t);
      },
      growable: false,
    );
  }

  void _startTicking() {
    if (_ticker.isActive) return;
    _ticked = Duration.zero;
    _ticker.start();
  }

  void _tick(Duration elapsed) {
    final dt = (elapsed - _ticked).inMicroseconds / 1000;
    _ticked = elapsed;
    _advance(dt);
  }

  void _advance(double dt) {
    _clock += dt;
    final t = _clock - _changedAt;
    if (_listens(_state)) _steer(dt);
    if (_from != null && t >= _handoverEnd(_state)) _from = null;
    _bars.value = _heights(t);
    _words.value = _swap.at(_clock);
    if (_still()) _ticker.stop();
  }

  /// The ticker runs only while something moves: the crest while working, and
  /// the level while it still has somewhere to go.
  bool _still() =>
      _from == null &&
      _swap.done(_clock) &&
      !(_state == VoiceBandState.working && !_reduce) &&
      (!_listens(_state) || _reduce || !_steering);

  void _steer(double dt) {
    if (_reduce) return;
    final target = VoiceMeter.heights(widget.level.value);
    final k = (dt / _follow).clamp(0.0, 1.0);
    var moving = false;
    for (var i = 0; i < target.length; i++) {
      final next = _followed[i] + (target[i] - _followed[i]) * k;
      _followed[i] = next;
      if ((target[i] - next).abs() > 0.005) moving = true;
    }
    _steering = moving;
  }

  void _levelChanged() {
    if (_reduce || !_listens(_state)) return;
    _startTicking();
  }

  void _change(VoiceBandState next) {
    if (next == _state) return;
    final now = _clock;
    final drawn = _bars.value;
    final word = _wordFor(next);
    final shown = _words.value;
    final leaving = shown.leaving.opacity >= shown.current.opacity ? shown.leaving : shown.current;
    _state = next;
    _changedAt = now;
    if (_listens(next)) {
      _followed = List<double>.of(_levelHeights());
      _steering = false;
    }
    // The word asked for is already the one on screen (a turn that ends as soon
    // as it started): there is nothing to swap, so it stays, once.
    _swap = _reduce || (word.isNotEmpty && word == leaving.text)
        ? _Swap.settled(word)
        : _Swap(
            leaving: leaving.text,
            leavingFrom: leaving.opacity,
            leavingAt: now,
            current: word,
            currentAt: now,
          );
    _from = _reduce ? null : List<double>.of(drawn);
    _bars.value = _heights(0);
    _words.value = _swap.at(now);
    if (!_reduce) _startTicking();
  }

  /// Everything where the state says it belongs, at once: the phone asks motion
  /// to stop, or this is the first frame.
  void _snap() {
    _ticker.stop();
    _ticked = Duration.zero;
    _from = null;
    _steering = false;
    _swap = _Swap.settled(_wordFor(_state));
    _followed = List<double>.of(_levelHeights());
    _bars.value = _heights(_clock - _changedAt);
    _words.value = _swap.at(_clock);
    if (!_reduce && _state == VoiceBandState.working) _startTicking();
  }

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        _wordCell(context),
        const SizedBox(width: 14),
        Expanded(
          child: LayoutBuilder(
            builder: (context, constraints) {
              _meterWidth = constraints.maxWidth.isFinite ? constraints.maxWidth : 0;
              return VoiceMeter(levels: _bars);
            },
          ),
        ),
      ],
    );
  }

  Widget _wordCell(BuildContext context) {
    final style = DefaultTextStyle.of(context).style.merge(_wordStyle);
    return Stack(
      alignment: Alignment.centerLeft,
      children: [
        // One cell as wide as the widest word, so the meter never shifts; it is
        // bare text, not a word, so it paints and says nothing.
        ExcludeSemantics(
          child: Opacity(
            opacity: 0,
            child: RichText(
              text: TextSpan(text: _listeningWord, style: style),
              textDirection: TextDirection.ltr,
              textScaler: MediaQuery.textScalerOf(context),
            ),
          ),
        ),
        ValueListenableBuilder<_Words>(
          valueListenable: _words,
          builder: (context, words, _) => Stack(
            alignment: Alignment.centerLeft,
            children: [
              ExcludeSemantics(child: _layer(words.leaving)),
              Semantics(
                liveRegion: words.current.text.isNotEmpty,
                child: _layer(words.current, spoken: true),
              ),
            ],
          ),
        ),
      ],
    );
  }

  /// [spoken] keeps the word in the semantics tree while it is still invisible,
  /// so a change is read out when it happens, not 200ms later.
  Widget _layer(_Layer layer, {bool spoken = false}) {
    final text = Text(layer.text, style: _wordStyle);
    return Opacity(
      opacity: layer.opacity.clamp(0.0, 1.0),
      alwaysIncludeSemantics: spoken,
      child: layer.blur > 0
          ? ImageFiltered(
              imageFilter: ImageFilter.blur(sigmaX: layer.blur, sigmaY: layer.blur),
              child: text,
            )
          : text,
    );
  }
}

/// One word in the cell: its text, how visible it is and how far out of focus.
@immutable
final class _Layer {
  const _Layer(this.text, this.opacity, this.blur);

  final String text;
  final double opacity;
  final double blur;

  @override
  bool operator ==(Object other) =>
      other is _Layer && other.text == text && other.opacity == opacity && other.blur == blur;

  @override
  int get hashCode => Object.hash(text, opacity, blur);
}

/// The two words the cell draws: the one leaving and the one arriving.
@immutable
final class _Words {
  const _Words(this.leaving, this.current);

  /// Nothing in flight: [word] is simply there.
  factory _Words.settled(String word) =>
      _Words(const _Layer('', 0, 0), _Layer(word, word.isEmpty ? 0 : 1, 0));

  final _Layer leaving;
  final _Layer current;

  // Equal words do not notify, so the word cell rebuilds only while a word is
  // on its way, not on every frame of the crest.
  @override
  bool operator ==(Object other) => other is _Words && other.leaving == leaving && other.current == current;

  @override
  int get hashCode => Object.hash(leaving, current);
}

/// One change of word: the old leaves in [AtMotion.tPress], the new comes in
/// after it, so the two are never both on their way at once.
@immutable
final class _Swap {
  const _Swap({
    required this.leaving,
    required this.leavingFrom,
    required this.leavingAt,
    required this.current,
    required this.currentAt,
  });

  /// A word that is simply there, never having been swapped in.
  factory _Swap.settled(String word) => _Swap(
        leaving: '',
        leavingFrom: 0,
        leavingAt: 0,
        current: word,
        currentAt: double.negativeInfinity,
      );

  final String leaving;
  final double leavingFrom;
  final double leavingAt;
  final String current;
  final double currentAt;

  _Words at(double now) {
    final press = _ms(AtMotion.tPress);
    final arrived = current.isEmpty
        ? 0.0
        : AtMotion.easeOut.transform(((now - currentAt - press) / _ms(AtMotion.tFade)).clamp(0.0, 1.0));
    final left = 1 - AtMotion.easeIn.transform(((now - leavingAt) / press).clamp(0.0, 1.0));
    return _Words(
      _Layer(leaving, leaving.isEmpty ? 0 : leavingFrom * left, 0),
      _Layer(current, arrived, current.isEmpty ? 0 : _blurPx * (1 - arrived)),
    );
  }

  bool done(double now) {
    final press = _ms(AtMotion.tPress);
    return (leaving.isEmpty || now - leavingAt >= press) &&
        (current.isEmpty || now - currentAt >= press + _ms(AtMotion.tFade));
  }
}

/// The level as 28 ink bars, 2px wide and 16px tall, laid out edge to edge and
/// standing on the band's bottom.
///
/// It only paints: [VoiceBandContent] owns the motion, so a hand-over starts
/// from the heights drawn at the change rather than from the level alone. The
/// session hands over one level, not one per bar, so a fixed silhouette carries
/// it: the same sine shape as the dictation wave (decision AF), scaled by how
/// loud it is.
class VoiceMeter extends StatelessWidget {
  const VoiceMeter({required this.levels, super.key});

  /// The 28 heights, 0.1 to 1; the meter repaints from it on every frame a
  /// level or a hand-over moves.
  final ValueListenable<List<double>> levels;

  static const bars = 28;
  static const bar = 2.0;
  static const height = 16.0;

  /// The silhouette a level scales: the dictation wave's own sine (decision AF),
  /// at the spread the drawn band uses (0.14 to 0.94 of the bar's height).
  static final List<double> _profile = List<double>.generate(
    bars,
    (k) {
      final s = k * 0.11 + 2;
      final syllable = math.sin(s * 7.3 + math.sin(s * 1.9) * 2).abs();
      return 0.14 + syllable * 0.8;
    },
    growable: false,
  );

  /// The 28 heights for [level], bottom-up, never below the 0.1 the design keeps.
  static List<double> heights(double level) {
    final loud = level.clamp(0.0, 1.0);
    return List<double>.generate(
      bars,
      (k) => math.max(0.1, loud * _profile[k]),
      growable: false,
    );
  }

  /// The silhouette while the phone asks motion to stop: a shape that reads as
  /// speech without moving.
  static final List<double> stillHeights = List<double>.generate(
    bars,
    (k) => math.max(0.1, _profile[k] * 0.85),
    growable: false,
  );

  @override
  Widget build(BuildContext context) => ExcludeSemantics(
        child: RepaintBoundary(
          child: CustomPaint(
            painter: VoiceMeterPainter(levels: levels),
            size: const Size(double.infinity, height),
          ),
        ),
      );
}

/// Paints [levels] as the meter's bars.
class VoiceMeterPainter extends CustomPainter {
  VoiceMeterPainter({required this.levels}) : super(repaint: levels);

  final ValueListenable<List<double>> levels;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()..color = AtColors.ink;
    final shown = levels.value;
    final step = (size.width - VoiceMeter.bar) / (VoiceMeter.bars - 1);
    for (var i = 0; i < VoiceMeter.bars; i++) {
      final h = size.height * shown[i].clamp(0.1, 1.0);
      canvas.drawRect(
        Rect.fromLTWH(i * step, size.height - h, VoiceMeter.bar, h),
        paint,
      );
    }
  }

  @override
  bool shouldRepaint(VoiceMeterPainter old) => old.levels != levels;
}
