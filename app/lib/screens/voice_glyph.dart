/// Home's voice surface (decisions AS, AT, AV): a 48px mic that sits above the
/// foot, and the band beside it. One edge crosses Home and both read it: the ink
/// that fills the glyph and the band, which shows to the edge's right. Nothing of
/// the conversation is ever drawn: the band carries the state word and the level,
/// no words from you or the conductor.
library;

import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart' show ClipRectLayer, RenderProxyBox;
import 'package:flutter/widgets.dart';

import '../design/style.dart';
import '../design/tokens.dart';
import '../state/app_state.dart';
import '../voice/voice_session.dart';
import 'voice_meter.dart';

export 'voice_meter.dart';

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

/// Voice's whole surface on Home: the band across the width, the glyph on it,
/// and the one edge both read (decisions AT, AV).
///
/// The edge stands at x pixels from Home's left: 0 is voice fully on, the width
/// is fully off. It brings voice on in one leg and takes it off in AV's three,
/// always from where it stands, so a tap mid-way turns it round instead of
/// jumping. The band shows from x to the right and the glyph's ink from x to the
/// glyph's right side, both through paint-only clips: the glyph takes its tap in
/// every frame of the crossing.
class VoiceSurface extends StatefulWidget {
  const VoiceSurface({
    required this.phase,
    required this.level,
    required this.enabled,
    required this.onTap,
    super.key,
  });

  final VoicePhase phase;

  /// The mic, or the playback while speaking; only the meter listens to it.
  final ValueListenable<double> level;

  /// The link is live and herdr answered; offline leaves the glyph unpressable.
  final bool enabled;
  final VoidCallback onTap;

  @override
  State<VoiceSurface> createState() => _VoiceSurfaceState();
}

class _VoiceSurfaceState extends State<VoiceSurface> with SingleTickerProviderStateMixin {
  /// Linear 0 → 1 over the motion's own length; the motion shapes it.
  late final _clock = AnimationController(vsync: this)..addListener(_publish)..addStatusListener(_settle);

  /// How much of the band shows, from its left: the edge passed, so 1 is voice
  /// on and 0 is voice off. The band repaints on it; the tree is not rebuilt.
  final _band = ValueNotifier<double>(1);

  /// The same for the glyph's ink square.
  final _ink = ValueNotifier<double>(1);

  /// Where the edge stands while no motion runs, in Home's pixels.
  double? _edge;
  _EdgeMotion? _motion;

  /// The surface's width from the last layout, to turn a phase change into legs.
  double _width = 0;

  bool get _on => widget.phase != VoicePhase.off;

  @override
  void initState() {
    super.initState();
    // Mounted with voice off (Home coming back with the session over) the edge
    // stands at the right edge, settled: no sweep for what already happened.
    if (!_on) {
      _band.value = 0;
      _ink.value = 0;
    }
  }

  @override
  void didUpdateWidget(VoiceSurface old) {
    super.didUpdateWidget(old);
    if ((old.phase != VoicePhase.off) != _on) _travel(from: old.phase);
  }

  @override
  void dispose() {
    _clock.dispose();
    _band.dispose();
    _ink.dispose();
    super.dispose();
  }

  double _x() => _motion?.xAt(_clock.value) ?? _edge ?? (_on ? 0 : _width);

  void _publish() {
    final width = _width;
    if (width <= 0) return;
    final x = _x();
    final glyphRight = width - AtSpace.edgeHome;
    _band.value = (1 - x / width).clamp(0.0, 1.0);
    _ink.value = ((glyphRight - x) / VoiceGlyph.size).clamp(0.0, 1.0);
  }

  /// A phase change moves the edge to 0 (voice on, decision AT) or runs it out in
  /// AV's legs; reduced motion lands it at once.
  void _travel({required VoicePhase from}) {
    final width = _width;
    final stood = _motion?.xAt(_clock.value) ?? _edge ?? (from == VoicePhase.off ? width : 0.0);
    final motion = width > 0 && !MediaQuery.disableAnimationsOf(context)
        ? _EdgeMotion.between(on: _on, from: stood, width: width)
        : null;
    _clock.stop();
    _motion = null;
    if (motion == null || motion.duration == Duration.zero) {
      _edge = _on ? 0.0 : width;
    } else {
      _edge = stood;
      _motion = motion;
      _clock.duration = motion.duration;
      _clock.forward(from: 0);
    }
    _publish();
  }

  void _settle(AnimationStatus status) {
    final motion = _motion;
    if (status != AnimationStatus.completed || motion == null) return;
    setState(() {
      _edge = motion.end;
      _motion = null;
    });
  }

  /// The band says what the phase is, voice off included: the word leaving and
  /// the bars lying down are the band's first leg (decision AV).
  static VoiceBandState _bandState(VoicePhase phase) => switch (phase) {
        VoicePhase.off => VoiceBandState.off,
        VoicePhase.working => VoiceBandState.working,
        VoicePhase.speaking => VoiceBandState.speaking,
        VoicePhase.starting || VoicePhase.on || VoicePhase.listening => VoiceBandState.listening,
      };

  @override
  Widget build(BuildContext context) {
    return SizedBox.expand(
      child: LayoutBuilder(
        builder: (context, constraints) {
          _width = constraints.maxWidth;
          return Stack(
            children: [
              Positioned(
                left: 0,
                right: 0,
                bottom: 0,
                child: VoiceBand(state: _bandState(widget.phase), level: widget.level, part: _band),
              ),
              Positioned(
                right: AtSpace.edgeHome,
                bottom: 16,
                child: VoiceGlyph(
                  on: _on,
                  ink: _ink,
                  enabled: widget.enabled,
                  onTap: widget.onTap,
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}

/// The glyph: 48px, a hairline square with the mic while voice is off, the ink
/// square over it with the paper mic as voice's edge arrives. Tapping it is the
/// only control; the ongoing notification draws its own Stop (decision AL).
class VoiceGlyph extends StatelessWidget {
  const VoiceGlyph({
    required this.on,
    required this.ink,
    required this.enabled,
    required this.onTap,
    super.key,
  });

  /// Voice is on (semantics only: what is drawn is the edge's doing).
  final bool on;

  /// How much of the ink square shows, from its left: 1 is full ink.
  final ValueListenable<double> ink;

  /// The link is live and herdr answered; offline leaves it unpressable.
  final bool enabled;
  final VoidCallback onTap;

  static const size = 48.0;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      toggled: on,
      enabled: enabled,
      label: on ? 'Voice on. Tap to turn it off' : 'Voice off',
      child: Pressable(
        onTap: enabled ? onTap : null,
        child: SizedBox(
          width: size,
          height: size,
          child: Stack(
            fit: StackFit.expand,
            children: [
              Container(
                alignment: Alignment.center,
                decoration: BoxDecoration(color: AtColors.bg, border: Border.all(color: AtColors.line)),
                child: Glyph(
                  GlyphShape.mic,
                  size: 20,
                  strokeWidth: 1.4,
                  color: enabled ? AtColors.ink : AtColors.dim,
                ),
              ),
              ValueListenableBuilder<double>(
                valueListenable: ink,
                builder: (context, part, _) => EdgeRevealClip(
                  part: part,
                  child: const ColoredBox(
                    color: AtColors.ink,
                    child: Center(
                      child: Glyph(GlyphShape.mic, size: 20, strokeWidth: 1.4, color: AtColors.paper),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// The band: the state word and the level, revealed from voice's edge to the
/// right. It stays in the tree while the edge takes it away (decision AV), so the
/// word's last frame is drawn rather than cut.
class VoiceBand extends StatelessWidget {
  const VoiceBand({required this.state, required this.level, required this.part, super.key});

  final VoiceBandState state;

  /// The mic, or the playback while speaking; the meter is the
  /// only thing that listens to it, so Home rebuilds on the phase alone.
  final ValueListenable<double> level;

  /// How much of the band shows, from its left: 1 is all of it, 0 none.
  final ValueListenable<double> part;

  static const height = 80.0;

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<double>(
      valueListenable: part,
      child: IgnorePointer(
        child: Container(
          height: height,
          padding: const EdgeInsets.fromLTRB(AtSpace.edgeHome, 0, 84, 0),
          decoration: const BoxDecoration(
            color: AtColors.bg,
            border: Border(top: BorderSide(color: AtColors.line)),
          ),
          child: VoiceBandContent(state: state, level: level),
        ),
      ),
      builder: (context, part, child) => EdgeRevealClip(part: part, child: child!),
    );
  }
}

/// Voice's edge in flight: legs of travel, each over its own share of the time on
/// its own curve. AT's move on is one leg; AV's move off is the wait while the
/// word leaves, the line drawn into the glyph, then the ink taken to the screen's
/// edge. Every leg starts where the last ended, so a tap mid-way turns the edge
/// round from where it stands.
final class _EdgeMotion {
  const _EdgeMotion(this.legs);

  factory _EdgeMotion.between({required bool on, required double from, required double width}) {
    // The ink shows from the edge to the glyph's right side, so the ink's own
    // 48px square is where its legs meet (decision AT's fill fraction).
    final glyphLeft = math.max(1.0, width - AtSpace.edgeHome - VoiceGlyph.size);
    if (on) {
      return _EdgeMotion([
        _Leg(from, 0, _scaled(AtMotion.tVoiceOn, from / width), AtMotion.easeInOut),
      ]);
    }
    final legs = <_Leg>[];
    if (from <= 0) {
      // The band's own first leg (word leaves, bars lie down) before anything
      // moves; a tap that catches the edge mid-way has nothing to wait for.
      legs.add(_Leg(0, 0, AtMotion.tPress, AtMotion.easeIn));
    }
    if (from < glyphLeft) {
      legs.add(_Leg(
        from,
        glyphLeft,
        _scaled(AtMotion.tEnter, (glyphLeft - from) / glyphLeft),
        AtMotion.easeInOut,
      ));
    }
    final onward = math.max(from, glyphLeft);
    legs.add(_Leg(
      onward,
      width,
      _scaled(AtMotion.tExit, (width - onward) / (width - glyphLeft)),
      AtMotion.easeIn,
    ));
    return _EdgeMotion(legs);
  }

  final List<_Leg> legs;

  Duration get duration => Duration(
        microseconds: legs.fold(0, (sum, leg) => sum + leg.duration.inMicroseconds),
      );

  /// Where the edge comes to rest: the last leg's far end.
  double get end => legs.last.to;

  /// The edge's x at [progress] (0 → 1 of [duration]).
  double xAt(double progress) {
    var left = progress.clamp(0.0, 1.0) * duration.inMicroseconds;
    for (final leg in legs) {
      final span = leg.duration.inMicroseconds;
      if (span <= 0) continue;
      if (left <= span) return leg.at(left / span);
      left -= span;
    }
    return end;
  }
}

final class _Leg {
  const _Leg(this.from, this.to, this.duration, this.curve);

  final double from;
  final double to;
  final Duration duration;
  final Curve curve;

  double at(double p) => from + (to - from) * curve.transform(p.clamp(0.0, 1.0));
}

/// [whole] scaled to [fraction] of the way, so a leg the edge has already half
/// covered takes half the time.
Duration _scaled(Duration whole, double fraction) =>
    Duration(microseconds: (whole.inMicroseconds * fraction).round());

/// A paint-only wipe that reveals its child from [part] to its right edge, so the
/// band and the ink arrive with the edge without clipping the glyph's hit testing
/// (and without clipping the rows' taps underneath).
class EdgeRevealClip extends SingleChildRenderObjectWidget {
  const EdgeRevealClip({required this.part, required super.child, super.key});

  /// 0 hides it, 1 shows all of it; it shows from the left outwards.
  final double part;

  @override
  RenderEdgeReveal createRenderObject(BuildContext context) => RenderEdgeReveal(part);

  @override
  void updateRenderObject(BuildContext context, RenderEdgeReveal renderObject) =>
      renderObject.part = part;
}

class RenderEdgeReveal extends RenderProxyBox {
  RenderEdgeReveal(this._part);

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
