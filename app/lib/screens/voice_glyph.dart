/// Home's voice surface (decision AS): a 48px mic that sits above the foot, and
/// the band that grows out of it to the left only while someone speaks. Nothing
/// of the conversation is ever drawn: the band carries the state word and the
/// level, no words from you or the conductor.
library;

import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart' show ClipRectLayer, RenderProxyBox;
import 'package:flutter/widgets.dart';

import '../design/style.dart';
import '../design/tokens.dart';
import '../state/app_state.dart';
import '../voice/voice_session.dart';

/// The workspace whose row voice just named, lit once (decision AE's light).
/// [stamp] changes with every mention, so naming the same workspace twice
/// lights it twice.
final class VoiceLight {
  const VoiceLight({required this.workspace, required this.stamp});

  final String workspace;
  final int stamp;
}

/// The workspace that holds [pane] (`w1:p2` → `w1`); null when the fleet has no
/// such pane, so a stale `about` lights nothing.
VoiceLight? voiceLightOf(AppState state, String? pane, int stamp) {
  if (pane == null) return null;
  for (final workspace in state.workspaces) {
    for (final p in workspace.panes) {
      if (p.id == pane) return VoiceLight(workspace: workspace.id, stamp: stamp);
    }
  }
  return null;
}

/// The glyph: 48px, a hairline square with the mic while voice is off, filled
/// ink while it is on, the mic in `--dim` while the link is down. Tapping it is
/// the only control; the ongoing notification draws its own Stop (decision AL).
class VoiceGlyph extends StatelessWidget {
  const VoiceGlyph({
    required this.on,
    required this.enabled,
    required this.onTap,
    super.key,
  });

  /// Voice is on (including the moment the service comes up).
  final bool on;

  /// The link is live and herdr answered; offline leaves it unpressable.
  final bool enabled;
  final VoidCallback onTap;

  static const size = 48.0;

  @override
  Widget build(BuildContext context) {
    final reduce = MediaQuery.disableAnimationsOf(context);
    // Colour only: the fill sweeps nothing and moves nothing (DESIGN.md §7).
    return Semantics(
      button: true,
      toggled: on,
      enabled: enabled,
      label: on ? 'Voice on. Tap to turn it off' : 'Voice off',
      child: Pressable(
        onTap: enabled ? onTap : null,
        child: TweenAnimationBuilder<double>(
          tween: Tween<double>(begin: on ? 1 : 0, end: on ? 1 : 0),
          duration: reduce ? Duration.zero : AtMotion.tFade,
          curve: Curves.ease,
          builder: (context, t, _) => Container(
            width: size,
            height: size,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: Color.lerp(AtColors.bg, AtColors.ink, t),
              border: Border.all(color: Color.lerp(AtColors.line, AtColors.ink, t)!, width: 1),
            ),
            child: Glyph(
              GlyphShape.mic,
              size: 20,
              strokeWidth: 1.4,
              color: enabled ? Color.lerp(AtColors.ink, AtColors.paper, t) : AtColors.dim,
            ),
          ),
        ),
      ),
    );
  }
}

/// The band: `speaking…` while the conductor speaks, `listening…` the rest of
/// the time voice is on (the phone hears everything), and the level beside it. It grows out of the glyph to the left on
/// `--t-enter --ease-out` and draws back into it on `--t-exit --ease-in`, from
/// wherever it is when the other side takes over the speech.
class VoiceBand extends StatefulWidget {
  const VoiceBand({required this.phase, required this.level, super.key});

  final VoicePhase phase;

  /// The mic, or the playback while speaking; the meter is the
  /// only thing that listens to it, so Home rebuilds on the phase alone.
  final ValueListenable<double> level;

  static const height = 80.0;

  @override
  State<VoiceBand> createState() => _VoiceBandState();
}

class _VoiceBandState extends State<VoiceBand> with SingleTickerProviderStateMixin {
  late final _open = AnimationController(vsync: this, duration: AtMotion.tEnter);

  /// The word stays while the band draws back, so it never empties as it leaves.
  late VoicePhase _word;

  bool get _visible => _shows(widget.phase);

  static bool _shows(VoicePhase phase) =>
      phase == VoicePhase.on || phase == VoicePhase.listening || phase == VoicePhase.speaking;

  @override
  void initState() {
    super.initState();
    _word = _visible ? widget.phase : VoicePhase.listening;
    if (_visible) _open.value = 1;
  }

  @override
  void didUpdateWidget(VoiceBand old) {
    super.didUpdateWidget(old);
    if (_visible) _word = widget.phase;
    if (_visible != _shows(old.phase)) {
      _show(_visible);
    }
  }

  @override
  void dispose() {
    _open.dispose();
    super.dispose();
  }

  /// Both directions are played forward in time, so an interruption (the other
  /// side starting to speak, or the link dropping) picks the band up where it is
  /// instead of restarting it from hidden.
  void _show(bool visible) {
    if (MediaQuery.disableAnimationsOf(context)) {
      _open.value = visible ? 1 : 0;
      return;
    }
    _open.duration = visible ? AtMotion.tEnter : AtMotion.tExit;
    _open.animateTo(
      visible ? 1 : 0,
      curve: visible ? AtMotion.easeOut : AtMotion.easeIn,
    );
  }

  @override
  Widget build(BuildContext context) {
    final reduce = MediaQuery.disableAnimationsOf(context);
    return AnimatedBuilder(
      animation: _open,
      builder: (context, _) {
        final part = _open.value;
        return BandRevealClip(
          part: part,
          child: _visible || part > 0
              ? IgnorePointer(
                  child: Container(
                    height: VoiceBand.height,
                    padding: const EdgeInsets.fromLTRB(AtSpace.edgeHome, 0, 84, 0),
                    decoration: const BoxDecoration(
                      color: AtColors.bg,
                      border: Border(top: BorderSide(color: AtColors.line)),
                    ),
                    child: Row(
                      children: [
                        Semantics(
                          liveRegion: true,
                          child: Text(
                            _word == VoicePhase.speaking ? 'speaking…' : 'listening…',
                            style: AtText.monoSmall.copyWith(color: AtColors.ink),
                          ),
                        ),
                        const SizedBox(width: 14),
                        Expanded(child: VoiceMeter(level: widget.level, still: reduce)),
                      ],
                    ),
                  ),
                )
              : const SizedBox(height: VoiceBand.height),
        );
      },
    );
  }
}

/// The level as 28 ink bars, 2px wide and 16px tall, laid out edge to edge and
/// standing on the band's bottom.
///
/// Each bar eases toward its target over 90 ms (linear), the design's per-bar
/// `transition: transform 90ms linear`, so the audio rate reads as motion rather
/// than steps. The session hands over one level, not one per bar, so a fixed
/// silhouette carries it: the same sine shape as the dictation wave (decision
/// AF), scaled by how loud it is.
class VoiceMeter extends StatefulWidget {
  const VoiceMeter({required this.level, this.still = false, super.key});

  final ValueListenable<double> level;

  /// Reduced motion: a still silhouette, no following.
  final bool still;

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
  State<VoiceMeter> createState() => _VoiceMeterState();
}

class _VoiceMeterState extends State<VoiceMeter> with SingleTickerProviderStateMixin {
  late final _shown = ValueNotifier<List<double>>(
    widget.still ? VoiceMeter.stillHeights : VoiceMeter.heights(widget.level.value),
  );
  late final _ticker = createTicker(_onTick);
  Duration _last = Duration.zero;

  static const _follow = 90.0;

  @override
  void initState() {
    super.initState();
    if (!widget.still) widget.level.addListener(_wake);
  }

  @override
  void didUpdateWidget(VoiceMeter old) {
    super.didUpdateWidget(old);
    if (old.level != widget.level) {
      if (!old.still) old.level.removeListener(_wake);
      if (!widget.still) widget.level.addListener(_wake);
      _wake();
    }
    if (old.still != widget.still) {
      _ticker.stop();
      _shown.value = widget.still
          ? VoiceMeter.stillHeights
          : VoiceMeter.heights(widget.level.value);
    }
  }

  @override
  void dispose() {
    widget.level.removeListener(_wake);
    _ticker.dispose();
    _shown.dispose();
    super.dispose();
  }

  void _wake() {
    if (!_ticker.isActive) {
      _last = Duration.zero;
      _ticker.start();
    }
  }

  void _onTick(Duration elapsed) {
    final dt = (elapsed - _last).inMicroseconds / 1000;
    _last = elapsed;
    final k = (dt / _follow).clamp(0.0, 1.0);
    final target = VoiceMeter.heights(widget.level.value);
    final shown = _shown.value;
    var settled = true;
    final next = List<double>.generate(target.length, (i) {
      final from = shown[i];
      if ((target[i] - from).abs() > 0.005) settled = false;
      return from + (target[i] - from) * k;
    }, growable: false);
    _shown.value = next;
    if (settled) _ticker.stop();
  }

  @override
  Widget build(BuildContext context) => ExcludeSemantics(
        child: RepaintBoundary(
          child: CustomPaint(
            painter: _MeterPainter(levels: _shown, still: widget.still),
            size: const Size(double.infinity, VoiceMeter.height),
          ),
        ),
      );
}

class _MeterPainter extends CustomPainter {
  _MeterPainter({required this.levels, required this.still}) : super(repaint: levels);

  final ValueListenable<List<double>> levels;
  final bool still;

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
  bool shouldRepaint(_MeterPainter old) => old.levels != levels || old.still != still;
}

/// A paint-only wipe that reveals its child from the right edge, so the band
/// grows out of the glyph without clipping the rows' hit testing underneath
/// (the band ignores pointers anyway, but the rows must keep every tap).
class BandRevealClip extends SingleChildRenderObjectWidget {
  const BandRevealClip({required this.part, required super.child, super.key});

  /// 0 hides the band, 1 shows all of it; it shows from the glyph outwards.
  final double part;

  @override
  RenderBandReveal createRenderObject(BuildContext context) => RenderBandReveal(part);

  @override
  void updateRenderObject(BuildContext context, RenderBandReveal renderObject) =>
      renderObject.part = part;
}

class RenderBandReveal extends RenderProxyBox {
  RenderBandReveal(this._part);

  double _part;

  double get part => _part;

  set part(double value) {
    if (value == _part) return;
    _part = value;
    markNeedsPaint();
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    final shown = _part.clamp(0.0, 1.0);
    layer = context.pushClipRect(
      needsCompositing,
      offset,
      Rect.fromLTRB(size.width * (1 - shown), 0, size.width, size.height),
      super.paint,
      oldLayer: layer as ClipRectLayer?,
    );
  }
}
