/// Floating Zen chat status Accessory pill and origin-aware popover /
/// Material 3 Expressive segmented menu.
library;

import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' show ImageFilter;

import 'package:flutter/widgets.dart';

import '../design/native_overlay.dart';
import '../design/style.dart';
import '../design/tokens.dart';
import '../proto/messages.dart';
import 'zen_status_model.dart';

/// Floating status Accessory layered over the bottom of the Zen conversation.
class ZenStatusAccessory extends StatefulWidget {
  const ZenStatusAccessory({
    required this.data,
    required this.onAnswer,
    this.styleOverride,
    super.key,
  });

  /// Bottom inset of the floating status pill inside its overlay stack.
  static const double bottomInset = 8.0;

  /// Rendered height of the floating pill on iOS/macOS (Liquid Glass).
  static const double iosPillHeight = 44.0;

  /// Rendered height of the floating pill on Android (M3 Expressive).
  static const double androidPillHeight = 46.0;

  /// Maximum pill height across supported overlay styles.
  static const double maxPillHeight = androidPillHeight;

  /// Breathing room between the bottom of the last log row and the pill's top.
  static const double clearanceGap = 20.0;

  /// Bottom padding for the Zen log when the status pill is visible.
  static const double logBottomClearance =
      bottomInset + maxPillHeight + clearanceGap;

  /// Breathing room between the pill's top and the `new below ↓` chip.
  static const double newBelowGap = 16.0;

  /// Bottom offset for `new below ↓` when the status pill is visible.
  static const double newBelowBottomOffset =
      bottomInset + maxPillHeight + newBelowGap;

  final ZenStatusData data;
  final ValueChanged<Answer> onAnswer;
  final PlatformOverlayStyle? styleOverride;

  @override
  State<ZenStatusAccessory> createState() => _ZenStatusAccessoryState();
}

class _ZenStatusAccessoryState extends State<ZenStatusAccessory>
    with TickerProviderStateMixin {
  static const _enterDuration = Duration(milliseconds: 220);
  static const _exitDuration = Duration(milliseconds: 160);
  static const _popoverOpenDuration = Duration(milliseconds: 200);
  static const _popoverCloseDuration = Duration(milliseconds: 150);
  static const _doneBeatDuration = Duration(milliseconds: 1400);
  static const _verbSwapDuration = Duration(milliseconds: 180);

  late final AnimationController _pillAnim = AnimationController(
    vsync: this,
    duration: _enterDuration,
    reverseDuration: _exitDuration,
  );
  late final AnimationController _popoverAnim = AnimationController(
    vsync: this,
    duration: _popoverOpenDuration,
    reverseDuration: _popoverCloseDuration,
  );

  Timer? _tickTimer;
  Timer? _doneTimer;
  bool _popoverOpen = false;
  bool _ctxOpen = false;
  bool _inDoneBeat = false;
  int? _doneSeconds;

  @override
  void initState() {
    super.initState();
    _syncClockTimer();
    if (widget.data.visible) {
      _pillAnim.value = 1.0;
      if (widget.data.phase == ZenStatusPhase.needsYou) {
        _setPopoverOpen(true, immediate: true);
      }
    }
  }

  @override
  void didUpdateWidget(ZenStatusAccessory oldWidget) {
    super.didUpdateWidget(oldWidget);
    final oldData = oldWidget.data;
    final newData = widget.data;

    final wasWorking = oldData.phase == ZenStatusPhase.working;
    final nowIdle = !newData.visible;

    if (wasWorking && nowIdle && !_inDoneBeat) {
      _startDoneBeat(oldData.working?.elapsedAt(DateTime.now()));
    } else if (newData.visible) {
      _cancelDoneBeat();
      _animatePillIn();
      if (newData.phase == ZenStatusPhase.needsYou &&
          oldData.phase != ZenStatusPhase.needsYou) {
        _setPopoverOpen(true);
      } else if (oldData.phase == ZenStatusPhase.needsYou &&
          newData.phase != ZenStatusPhase.needsYou) {
        _setPopoverOpen(false);
      }
    } else if (!_inDoneBeat) {
      _setPopoverOpen(false);
      _animatePillOut();
    }

    _syncClockTimer();
  }

  void _startDoneBeat(int? elapsed) {
    _doneTimer?.cancel();
    setState(() {
      _inDoneBeat = true;
      _doneSeconds = elapsed;
    });
    _setPopoverOpen(false);
    _animatePillIn();
    _doneTimer = Timer(_doneBeatDuration, () {
      if (!mounted) return;
      setState(() => _inDoneBeat = false);
      _animatePillOut();
    });
  }

  void _cancelDoneBeat() {
    _doneTimer?.cancel();
    _doneTimer = null;
    if (_inDoneBeat) {
      _inDoneBeat = false;
      _doneSeconds = null;
    }
  }

  void _animatePillIn() {
    final reduced = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    if (reduced) {
      _pillAnim.value = 1.0;
    } else {
      _pillAnim.forward();
    }
  }

  void _animatePillOut() {
    final reduced = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    if (reduced) {
      _pillAnim.value = 0.0;
    } else {
      _pillAnim.reverse();
    }
  }

  void _setPopoverOpen(bool open, {bool immediate = false}) {
    if (_popoverOpen == open && !immediate) return;
    _popoverOpen = open;
    if (immediate) {
      _popoverAnim.value = open ? 1.0 : 0.0;
      return;
    }
    final reduced = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    if (reduced) {
      _popoverAnim.value = open ? 1.0 : 0.0;
    } else if (open) {
      _popoverAnim.forward();
    } else {
      _popoverAnim.reverse();
    }
  }

  void _togglePopover() {
    setState(() => _setPopoverOpen(!_popoverOpen));
  }

  void _syncClockTimer() {
    final hasLiveClock =
        !_inDoneBeat &&
        widget.data.visible &&
        widget.data.working?.busy.elapsed != null;
    if (hasLiveClock && _tickTimer == null) {
      _tickTimer = Timer.periodic(const Duration(seconds: 1), (_) {
        if (mounted) setState(() {});
      });
    } else if (!hasLiveClock && _tickTimer != null) {
      _tickTimer?.cancel();
      _tickTimer = null;
    }
  }

  @override
  void dispose() {
    _tickTimer?.cancel();
    _doneTimer?.cancel();
    _pillAnim.dispose();
    _popoverAnim.dispose();
    super.dispose();
  }

  String _pillSemanticsLabel() {
    if (_inDoneBeat) return '${widget.data.agentName} is done';
    final bg = widget.data.backgroundSemanticsLabel;
    if (bg != null) return bg;
    return switch (widget.data.phase) {
      ZenStatusPhase.working => '${widget.data.agentName} is working',
      ZenStatusPhase.needsYou => '${widget.data.agentName} needs you',
      ZenStatusPhase.reconnecting => 'Reconnecting',
      ZenStatusPhase.idle => '',
    };
  }

  @override
  Widget build(BuildContext context) {
    final reduced = MediaQuery.disableAnimationsOf(context);
    final style = widget.styleOverride ?? platformOverlayStyleOf(context);
    final data = widget.data;
    final showPill = data.visible || _inDoneBeat;
    final isIos = style == PlatformOverlayStyle.ios;

    return AnimatedBuilder(
      animation: Listenable.merge([_pillAnim, _popoverAnim]),
      builder: (context, _) {
        final pillT = _pillAnim.value;
        final popT = _popoverAnim.value;
        if (!showPill && pillT == 0.0 && popT == 0.0) {
          return const SizedBox.shrink();
        }

        final scrimColor = isIos
            ? LiquidGlassTokens.ofCurrent().scrim
            : M3ExpressiveTokens.ofCurrent().scrim;

        return Stack(
          clipBehavior: Clip.none,
          alignment: Alignment.bottomCenter,
          children: [
            if (isIos && (showPill || pillT > 0.0))
              Positioned(
                left: 0,
                right: 0,
                bottom: 0,
                child: Opacity(
                  opacity: pillT,
                  child: const NativeScrollEdge(),
                ),
              ),
            if (popT > 0.0)
              Positioned.fill(
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () => setState(() => _setPopoverOpen(false)),
                  child: ColoredBox(
                    color: scrimColor.withValues(
                      alpha: scrimColor.a * popT,
                    ),
                  ),
                ),
              ),
            Positioned(
              left: 14,
              right: 14,
              top: 8,
              bottom: ZenStatusAccessory.bottomInset,
              child: Align(
                alignment: Alignment.bottomCenter,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: [
                    if (popT > 0.0)
                      Flexible(
                        child: Padding(
                          padding: const EdgeInsets.only(bottom: 10),
                          child: _PopoverMotion(
                            progress: popT,
                            isClosing:
                                _popoverAnim.status == AnimationStatus.reverse,
                            reduced: reduced,
                            child: ConstrainedBox(
                              constraints: const BoxConstraints(maxWidth: 352),
                              child: _AccessoryPopover(
                                data: data,
                                style: style,
                                ctxOpen: _ctxOpen,
                                onToggleCtx: () =>
                                    setState(() => _ctxOpen = !_ctxOpen),
                                onAnswer: widget.onAnswer,
                              ),
                            ),
                          ),
                        ),
                      ),
                    IgnorePointer(
                      ignoring: !showPill,
                      child: _PillMotion(
                        progress: pillT,
                        isClosing: _pillAnim.status == AnimationStatus.reverse,
                        reduced: reduced,
                        child: _AccessoryPill(
                          data: data,
                          inDoneBeat: _inDoneBeat,
                          doneSeconds: _doneSeconds,
                          popoverOpen: _popoverOpen,
                          semanticsLabel: _pillSemanticsLabel(),
                          style: style,
                          reduced: reduced,
                          verbSwapDuration: _verbSwapDuration,
                          onTap: _togglePopover,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
        );
      },
    );
  }
}

class _PillMotion extends StatelessWidget {
  const _PillMotion({
    required this.progress,
    required this.isClosing,
    required this.reduced,
    required this.child,
  });

  final double progress;
  final bool isClosing;
  final bool reduced;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    if (reduced) {
      return Opacity(opacity: progress, child: child);
    }
    final curved = (isClosing ? Curves.easeOut : AtMotion.easeOut).transform(
      progress,
    );
    final startScale = isClosing ? 0.96 : 0.95;
    final startDy = isClosing ? 6.0 : 8.0;
    final scale = startScale + (1.0 - startScale) * curved;
    final dy = startDy * (1.0 - curved);
    return Opacity(
      opacity: curved.clamp(0.0, 1.0),
      child: Transform.translate(
        offset: Offset(0, dy),
        child: Transform.scale(
          scale: scale,
          alignment: Alignment.bottomCenter,
          child: child,
        ),
      ),
    );
  }
}

class _PopoverMotion extends StatelessWidget {
  const _PopoverMotion({
    required this.progress,
    required this.isClosing,
    required this.reduced,
    required this.child,
  });

  final double progress;
  final bool isClosing;
  final bool reduced;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    if (reduced) {
      return Opacity(opacity: progress, child: child);
    }
    final curved = (isClosing ? Curves.easeOut : AtMotion.easeOut).transform(
      progress,
    );
    final scale = 0.96 + 0.04 * curved;
    final dy = 6.0 * (1.0 - curved);
    return Opacity(
      opacity: curved.clamp(0.0, 1.0),
      child: Transform.translate(
        offset: Offset(0, dy),
        child: Transform.scale(
          scale: scale,
          alignment: Alignment.bottomCenter,
          child: child,
        ),
      ),
    );
  }
}

class _AccessoryPill extends StatelessWidget {
  const _AccessoryPill({
    required this.data,
    required this.inDoneBeat,
    required this.doneSeconds,
    required this.popoverOpen,
    required this.semanticsLabel,
    required this.style,
    required this.reduced,
    required this.verbSwapDuration,
    required this.onTap,
  });

  final ZenStatusData data;
  final bool inDoneBeat;
  final int? doneSeconds;
  final bool popoverOpen;
  final String semanticsLabel;
  final PlatformOverlayStyle style;
  final bool reduced;
  final Duration verbSwapDuration;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final isIos = style == PlatformOverlayStyle.ios;
    final elapsed = inDoneBeat
        ? doneSeconds
        : data.working?.elapsedAt(DateTime.now());
    final clock = elapsed == null ? null : workingClock(elapsed);
    final verb = inDoneBeat ? 'Done' : data.verb;

    final Widget dot;
    if (inDoneBeat) {
      dot = StatusDot(color: AtColors.stDone);
    } else {
      dot = switch (data.phase) {
        ZenStatusPhase.needsYou => const StatusDot(blocked: true),
        ZenStatusPhase.reconnecting => const StatusDot(hollow: true),
        ZenStatusPhase.working ||
        ZenStatusPhase.idle => StatusDot(color: AtColors.stWorking),
      };
    }

    final badgeCount = inDoneBeat ? 0 : data.backgroundCount;
    final showChevron =
        !inDoneBeat && data.phase != ZenStatusPhase.reconnecting;

    final pill = NativeOverlaySurface(
      styleOverride: style,
      borderRadius: const BorderRadius.all(
        Radius.circular(M3ExpressiveTokens.cornerFull),
      ),
      height: isIos
          ? ZenStatusAccessory.iosPillHeight
          : ZenStatusAccessory.androidPillHeight,
      padding: EdgeInsets.fromLTRB(isIos ? 14 : 16, 0, isIos ? 10 : 12, 0),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          dot,
          const SizedBox(width: 9),
          Flexible(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 210),
              child: _VerbText(
                verb: verb,
                reduced: reduced,
                duration: verbSwapDuration,
              ),
            ),
          ),
          if (clock != null) ...[
            const SizedBox(width: 8),
            _TabularClock(clock),
          ],
          if (badgeCount > 0) ...[
            const SizedBox(width: 8),
            Container(
              constraints: const BoxConstraints(minWidth: 22),
              height: 22,
              padding: const EdgeInsets.symmetric(horizontal: 7),
              decoration: BoxDecoration(
                color: AtColors.acc,
                borderRadius: BorderRadius.circular(999),
              ),
              alignment: Alignment.center,
              child: Text(
                '$badgeCount',
                style: AtText.monoSmall.copyWith(
                  fontSize: 11,
                  fontWeight: FontWeight.w600,
                  color: AtColors.accInk,
                  height: 1,
                ),
              ),
            ),
          ],
          if (showChevron) ...[
            const SizedBox(width: 6),
            AnimatedRotation(
              turns: popoverOpen ? 0.5 : 0.0,
              duration: reduced ? Duration.zero : AtMotion.tFade,
              curve: AtMotion.easeOut,
              child: Glyph(GlyphShape.chevronDown, size: 14, color: AtColors.mu),
            ),
          ],
        ],
      ),
    );

    return Semantics(
      button: true,
      expanded: popoverOpen,
      label: semanticsLabel,
      excludeSemantics: true,
      child: Pressable(onTap: onTap, ring: false, child: pill),
    );
  }
}

class _VerbText extends StatelessWidget {
  const _VerbText({
    required this.verb,
    required this.reduced,
    required this.duration,
  });

  final String verb;
  final bool reduced;
  final Duration duration;

  @override
  Widget build(BuildContext context) {
    final text = Text(
      verb,
      key: ValueKey(verb),
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: AtText.ui.copyWith(
        fontSize: 13.5,
        fontWeight: FontWeight.w500,
        letterSpacing: -0.01 * 13.5,
        color: AtColors.ink,
      ),
    );
    if (reduced) return text;
    return AnimatedSwitcher(
      duration: duration,
      switchInCurve: AtMotion.easeOut,
      switchOutCurve: Curves.easeOut,
      layoutBuilder: (currentChild, previousChildren) => Stack(
        alignment: Alignment.centerLeft,
        children: [...previousChildren, ?currentChild],
      ),
      transitionBuilder: (child, animation) => FadeTransition(
        opacity: animation,
        child: AnimatedBuilder(
          key: ValueKey(child.key),
          animation: animation,
          builder: (context, child) {
            final sigma = (1.0 - animation.value) * 2.0;
            return ImageFiltered(
              enabled: sigma > 0.01 && animation.value > 0.0,
              imageFilter: ImageFilter.blur(sigmaX: sigma, sigmaY: sigma),
              child: child,
            );
          },
          child: child,
        ),
      ),
      child: text,
    );
  }
}

class _TabularClock extends StatelessWidget {
  const _TabularClock(this.text);

  final String text;

  @override
  Widget build(BuildContext context) => Text(
    text,
    style: AtText.monoSmall.copyWith(
      fontSize: 11.5,
      color: AtColors.mu,
      fontFeatures: const [FontFeature.tabularFigures()],
    ),
  );
}

class _AccessoryPopover extends StatelessWidget {
  const _AccessoryPopover({
    required this.data,
    required this.style,
    required this.ctxOpen,
    required this.onToggleCtx,
    required this.onAnswer,
  });

  final ZenStatusData data;
  final PlatformOverlayStyle style;
  final bool ctxOpen;
  final VoidCallback onToggleCtx;
  final ValueChanged<Answer> onAnswer;

  @override
  Widget build(BuildContext context) {
    final isIos = style == PlatformOverlayStyle.ios;
    final needs = data.needsApproval;

    if (needs != null) {
      final elapsed = data.working?.elapsedAt(DateTime.now());
      final clock = elapsed == null ? null : workingClock(elapsed);
      final body = _NeedsYouCard(
        needs: needs,
        clock: clock,
        backgroundLabel: data.backgroundSemanticsLabel,
        isIos: isIos,
        onAnswer: onAnswer,
      );
      return NativeOverlaySurface(
        styleOverride: style,
        strong: true,
        borderRadius: BorderRadius.circular(
          isIos ? 26 : M3ExpressiveTokens.cornerLargeIncreased,
        ),
        m3Shadows: M3ExpressiveTokens.ofCurrent().menuShadows,
        child: body,
      );
    }

    final agentsSection = _SubagentsSection(
      subagents: data.subagents,
      processes: data.processes,
    );
    final ctxSection = _ModelContextSection(
      data: data,
      open: ctxOpen,
      isIos: isIos,
      onToggle: onToggleCtx,
    );

    if (isIos) {
      return NativeOverlaySurface(
        styleOverride: style,
        strong: true,
        borderRadius: BorderRadius.circular(26),
        padding: const EdgeInsets.symmetric(vertical: 6),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            agentsSection,
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 4),
              child: Container(
                height: 1,
                color: LiquidGlassTokens.ofCurrent().highlight,
              ),
            ),
            ctxSection,
          ],
        ),
      );
    }

    // Android 16 Material 3 Expressive Segmented Menu: two crisp tonal cards
    // separated by a 2px gap (16px outer / 8px inner corners, zero blur).
    final menuShadows = M3ExpressiveTokens.ofCurrent().menuShadows;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        M3ExpressiveSurface(
          borderRadius: const BorderRadius.vertical(
            top: Radius.circular(M3ExpressiveTokens.cornerLarge),
            bottom: Radius.circular(M3ExpressiveTokens.cornerSmall),
          ),
          shadows: menuShadows,
          padding: const EdgeInsets.all(4),
          child: agentsSection,
        ),
        const SizedBox(height: 2),
        M3ExpressiveSurface(
          borderRadius: const BorderRadius.vertical(
            top: Radius.circular(M3ExpressiveTokens.cornerSmall),
            bottom: Radius.circular(M3ExpressiveTokens.cornerLarge),
          ),
          shadows: menuShadows,
          padding: const EdgeInsets.all(4),
          child: ctxSection,
        ),
      ],
    );
  }
}

class _SubagentsSection extends StatelessWidget {
  const _SubagentsSection({required this.subagents, required this.processes});

  final Subagents? subagents;
  final Processes? processes;

  @override
  Widget build(BuildContext context) {
    final activeCount = (subagents?.live ?? 0) + (processes?.live ?? 0);
    final rows = <Widget>[
      ...?subagents?.shown.map((s) => _SubagentRow(s, key: ValueKey('subagent ${s.goal}'))),
      ...?processes?.shown.map((p) => _ProcessRow(p, key: ValueKey('process ${p.command}'))),
    ];

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(14, 8, 14, 4),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text(
                'SUBAGENTS & PROCESSES',
                style: AtText.label.copyWith(fontSize: 10, color: AtColors.mu),
              ),
              Text(
                activeCount > 0 ? '$activeCount active' : 'none',
                style: AtText.label.copyWith(fontSize: 10, color: AtColors.mu),
              ),
            ],
          ),
        ),
        if (rows.isEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 8, 14, 10),
            child: Text(
              'No background subagents or processes.',
              style: AtText.small.copyWith(fontSize: 13, color: AtColors.mu),
            ),
          )
        else
          ConstrainedBox(
            constraints: BoxConstraints(
              maxHeight: math.max(
                0,
                (MediaQuery.sizeOf(context).height -
                        MediaQuery.viewInsetsOf(context).bottom) *
                    0.34,
              ),
            ),
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: rows,
              ),
            ),
          ),
      ],
    );
  }
}

class _SubagentRow extends StatelessWidget {
  const _SubagentRow(this.subagent, {super.key});

  final Subagent subagent;

  @override
  Widget build(BuildContext context) => _PopoverRow(
    title: Text(
      subagent.goal,
      maxLines: 2,
      overflow: TextOverflow.ellipsis,
      style: AtText.body.copyWith(
        fontSize: 13,
        fontWeight: FontWeight.w500,
        height: 1.3,
      ),
    ),
    elapsed: subagent.elapsed,
    activity: subagent.activity,
  );
}

class _ProcessRow extends StatelessWidget {
  const _ProcessRow(this.process, {super.key});

  final BackgroundProcess process;

  @override
  Widget build(BuildContext context) => _PopoverRow(
    title: Text(
      process.command,
      maxLines: 2,
      overflow: TextOverflow.ellipsis,
      style: AtText.monoSmall.copyWith(
        fontSize: 11.5,
        color: AtColors.ink,
        height: 1.3,
      ),
    ),
    elapsed: process.elapsed,
    activity: process.activity,
  );
}

class _PopoverRow extends StatelessWidget {
  const _PopoverRow({
    required this.title,
    required this.elapsed,
    required this.activity,
  });

  final Widget title;
  final int? elapsed;
  final String? activity;

  @override
  Widget build(BuildContext context) {
    final elapsedVal = elapsed;
    final activityVal = activity;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 5),
            child: StatusDot(color: AtColors.stWorking),
          ),
          const SizedBox(width: 9),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                title,
                if (activityVal != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: Lbl('↳ $activityVal'),
                  ),
              ],
            ),
          ),
          if (elapsedVal != null) ...[
            const SizedBox(width: 10),
            Padding(
              padding: const EdgeInsets.only(top: 2),
              child: _RowClock(workingClock(elapsedVal)),
            ),
          ],
        ],
      ),
    );
  }
}

class _RowClock extends StatefulWidget {
  const _RowClock(this.words);

  final String words;

  @override
  State<_RowClock> createState() => _RowClockState();
}

class _RowClockState extends State<_RowClock> {
  var _widest = 0.0;

  @override
  Widget build(BuildContext context) {
    final style = AtText.monoSmall.copyWith(
      fontSize: 11.5,
      color: AtColors.mu,
      fontFeatures: const [FontFeature.tabularFigures()],
    );
    _widest = math.max(
      _widest,
      lineWidth(context, widget.words, style).ceilToDouble(),
    );
    return ConstrainedBox(
      constraints: BoxConstraints(minWidth: _widest),
      child: Text(widget.words, textAlign: TextAlign.right, style: style),
    );
  }
}

class _ModelContextSection extends StatelessWidget {
  const _ModelContextSection({
    required this.data,
    required this.open,
    required this.isIos,
    required this.onToggle,
  });

  final ZenStatusData data;
  final bool open;
  final bool isIos;
  final VoidCallback onToggle;

  @override
  Widget build(BuildContext context) {
    final reduced = MediaQuery.disableAnimationsOf(context);
    final pct = data.contextPct;
    final trackColor = isIos
        ? LiquidGlassTokens.ofCurrent().highlight
        : AtColors.tile;

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Semantics(
          button: true,
          expanded: open,
          child: Pressable(
            ring: false,
            onTap: onToggle,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
              child: Row(
                children: [
                  Expanded(
                    child: Row(
                      children: [
                        Text(
                          'Model & context',
                          style: AtText.small.copyWith(
                            fontSize: 13,
                            fontWeight: FontWeight.w500,
                            color: AtColors.ink,
                          ),
                        ),
                        if (pct != null) ...[
                          const SizedBox(width: 6),
                          Text(
                            '· $pct%',
                            style: AtText.monoSmall.copyWith(
                              fontSize: 11.5,
                              color: AtColors.mu,
                              fontFeatures: const [FontFeature.tabularFigures()],
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                  AnimatedRotation(
                    turns: open ? 0.5 : 0.0,
                    duration: reduced ? Duration.zero : AtMotion.tFade,
                    curve: AtMotion.easeOut,
                    child: Glyph(
                      GlyphShape.chevronDown,
                      size: 14,
                      color: AtColors.mu,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
        AnimatedSize(
          duration: reduced ? Duration.zero : const Duration(milliseconds: 180),
          curve: Curves.easeOut,
          alignment: Alignment.topCenter,
          child: open
              ? Padding(
                  padding: const EdgeInsets.fromLTRB(14, 2, 14, 12),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      if (data.model != null || pct != null)
                        Row(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            Flexible(
                              child: Text(
                                data.model ?? 'Active model',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: AtText.small.copyWith(
                                  fontSize: 12.5,
                                  fontWeight: FontWeight.w500,
                                  color: AtColors.ink,
                                ),
                              ),
                            ),
                            if (pct != null)
                              Text(
                                '$pct% context',
                                style: AtText.monoSmall.copyWith(
                                  fontSize: 11.5,
                                  color: AtColors.mu,
                                  fontFeatures: const [
                                    FontFeature.tabularFigures(),
                                  ],
                                ),
                              ),
                          ],
                        ),
                      if (pct != null) ...[
                        const SizedBox(height: 8),
                        ClipRRect(
                          borderRadius: BorderRadius.circular(999),
                          child: Container(
                            height: 5,
                            color: trackColor,
                            alignment: Alignment.centerLeft,
                            child: FractionallySizedBox(
                              widthFactor: (pct / 100).clamp(0.0, 1.0),
                              child: Container(
                                decoration: BoxDecoration(
                                  color: AtColors.acc,
                                  borderRadius: BorderRadius.circular(999),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ],
                      if (data.remainingExtras.isNotEmpty) ...[
                        const SizedBox(height: 8),
                        Wrap(
                          spacing: 6,
                          runSpacing: 6,
                          children: [
                            for (final extra in data.remainingExtras)
                              Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 8,
                                  vertical: 4,
                                ),
                                decoration: BoxDecoration(
                                  color: trackColor,
                                  borderRadius: BorderRadius.circular(8),
                                ),
                                child: Text(
                                  extra,
                                  style: AtText.monoSmall.copyWith(
                                    fontSize: 11,
                                    color: AtColors.ink2,
                                  ),
                                ),
                              ),
                          ],
                        ),
                      ],
                      if (!data.hasContextInfo)
                        Text(
                          'No model or context details reported yet.',
                          style: AtText.small.copyWith(
                            fontSize: 12,
                            color: AtColors.mu,
                          ),
                        ),
                    ],
                  ),
                )
              : const SizedBox.shrink(),
        ),
      ],
    );
  }
}

class _NeedsYouCard extends StatelessWidget {
  const _NeedsYouCard({
    required this.needs,
    required this.clock,
    required this.backgroundLabel,
    required this.isIos,
    required this.onAnswer,
  });

  final ZenNeedsApproval needs;
  final String? clock;
  final String? backgroundLabel;
  final bool isIos;
  final ValueChanged<Answer> onAnswer;

  @override
  Widget build(BuildContext context) {
    final recessedBg = isIos
        ? LiquidGlassTokens.ofCurrent().highlight
        : AtColors.tile;

    return Padding(
      padding: EdgeInsets.all(isIos ? 16 : 14),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const StatusDot(blocked: true),
                  const SizedBox(width: 7),
                  Text(
                    'NEEDS YOU',
                    style: AtText.label.copyWith(
                      fontWeight: FontWeight.w500,
                      letterSpacing: 0.05 * AtType.textLabel,
                      color: AtColors.inkSoft,
                    ),
                  ),
                ],
              ),
              if (clock != null) _TabularClock(clock!),
            ],
          ),
          const SizedBox(height: 12),
          Flexible(
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    needs.text,
                    style: AtText.ui.copyWith(
                      fontSize: 16.5,
                      fontWeight: FontWeight.w500,
                      height: 1.3,
                      letterSpacing: -0.02 * 16.5,
                      color: AtColors.ink,
                    ),
                  ),
                  if (needs.command case final cmd?) ...[
                    const SizedBox(height: 12),
                    Container(
                      constraints: const BoxConstraints(maxHeight: 160),
                      padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 9),
                      decoration: BoxDecoration(
                        color: recessedBg,
                        borderRadius: BorderRadius.circular(10),
                      ),
                      child: SingleChildScrollView(
                        child: SingleChildScrollView(
                          scrollDirection: Axis.horizontal,
                          child: Text(
                            cmd,
                            style: AtText.monoSmall.copyWith(
                              fontSize: 12,
                              color: AtColors.ink2,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
          const SizedBox(height: 14),
          Row(
            children: [
              Expanded(
                child: _OverlayPillButton(
                  label: 'Deny',
                  background: recessedBg,
                  foreground: AtColors.ink,
                  onPressed: needs.live
                      ? () => onAnswer(const DenyAnswer())
                      : null,
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: _OverlayPillButton(
                  label: 'Allow',
                  background: AtColors.acc,
                  foreground: AtColors.accInk,
                  onPressed: needs.live
                      ? () => onAnswer(const AllowAnswer())
                      : null,
                ),
              ),
            ],
          ),
          if (backgroundLabel case final bg?) ...[
            const SizedBox(height: 10),
            Text(
              bg,
              style: AtText.monoSmall.copyWith(
                fontSize: 11,
                color: AtColors.mu,
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _OverlayPillButton extends StatelessWidget {
  const _OverlayPillButton({
    required this.label,
    required this.background,
    required this.foreground,
    required this.onPressed,
  });

  final String label;
  final Color background;
  final Color foreground;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) {
    final enabled = onPressed != null;
    return Semantics(
      container: true,
      button: true,
      enabled: enabled,
      child: Pressable(
        ring: false,
        onTap: onPressed,
        child: Container(
          height: 44,
          decoration: BoxDecoration(
            color: enabled ? background : AtColors.line,
            borderRadius: BorderRadius.circular(999),
          ),
          alignment: Alignment.center,
          child: Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: AtText.small.copyWith(
              fontSize: 14,
              fontWeight: FontWeight.w600,
              letterSpacing: -0.01 * 14,
              color: enabled ? foreground : AtColors.mu,
            ),
          ),
        ),
      ),
    );
  }
}
