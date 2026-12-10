/// The desk's diagnostic log: which layer stalls when new content is held back
/// until the window is resized or a dialog opens (#16451). Temporary, until
/// the cause is known. docs/workloop/MACOS.md says where it is written.
library;

import 'dart:async';
import 'dart:io';
import 'dart:ui' show FramePhase, ViewFocusEvent;

import 'package:flutter/gestures.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import 'diag_file.dart';
import 'frame_watch.dart';

/// What the open terminal last built.
typedef TerminalDrawn = ({String pane, String view, int turns, int pending, String scroll});

class DeskDiag extends NavigatorObserver with WidgetsBindingObserver {
  DeskDiag(this.sink, {this.now = DateTime.now}) {
    note('opened on ${Platform.operatingSystem} ${Platform.operatingSystemVersion}, dart ${Platform.version}');
    WidgetsBinding.instance
      ..addObserver(this)
      ..addPersistentFrameCallback(_onFrame)
      ..addTimingsCallback(_onTimings);
    GestureBinding.instance.pointerRouter.addGlobalRoute(_onPointer);
    HardwareKeyboard.instance.addHandler(_onKey);
  }

  final DiagSink sink;
  final DateTime Function() now;

  final _watch = FrameWatch();
  final _causes = <String>[];
  Timer? _check;
  int _builds = 0;
  bool? _framesEnabled;
  bool _closed = false;

  /// The last thing that could have asked for a frame.
  String _trigger = 'none';

  /// What the open terminal shows, and what the state holds for its pane;
  /// asked only when a change stalls.
  TerminalDrawn Function()? terminal;
  ({int turns, int pending}) Function(String pane)? inState;

  void note(String line) {
    if (!_closed) sink.add('${now().toIso8601String()} $line');
  }

  /// Something changed the app's state while a frame was being drawn.
  void notifiedMidFrame(StackTrace stack) =>
      note('notified mid-frame: ${stack.toString().split('\n').take(14).join(' | ')}');

  /// The app built again, as it does for every change of its state.
  void appBuilt() => _builds++;

  /// Something to draw happened. Checked on a timer, which needs no frame.
  void changed(String what) {
    note(what);
    _noteFramesEnabled();
    if (!_watch.waiting) _builds = 0;
    _watch.changed(now());
    if (_causes.length < 12) _causes.add(what);
    _check ??= Timer(buildWithin, _judge);
  }

  void _judge() {
    _check = null;
    final verdict = _watch.check(now());
    if (verdict == null) {
      if (_watch.waiting) _check = Timer(rasterWithin - buildWithin, _judge);
      return;
    }
    if (verdict != Verdict.drawn) _stalled(verdict);
    _causes.clear();
    if (_watch.waiting) _check = Timer(buildWithin, _judge);
  }

  void _stalled(Verdict verdict) {
    final binding = WidgetsBinding.instance;
    final what = verdict == Verdict.noFrame ? 'no frame built' : 'built, not rasterized';
    note('STALL $what; pending: ${_causes.join(' | ')}; app builds=$_builds phase=${binding.schedulerPhase.name} '
        'scheduled=${binding.hasScheduledFrame} framesEnabled=${binding.framesEnabled} '
        'lifecycle=${binding.lifecycleState?.name} lastRaster=${_watch.lastRaster?.toIso8601String()}');
    final drawn = terminal?.call();
    if (drawn == null) return;
    final state = inState?.call(drawn.pane);
    note('STALL terminal pane=${drawn.pane} view=${drawn.view} drawn turns=${drawn.turns} pending=${drawn.pending} '
        'state turns=${state?.turns} pending=${state?.pending} scroll=${drawn.scroll}');
  }

  void _onFrame(Duration _) => _resumed(_watch.built(now()), 'built');

  void _onTimings(List<FrameTiming> timings) {
    for (final timing in timings) {
      final at = DateTime.fromMicrosecondsSinceEpoch(timing.timestampInMicroseconds(FramePhase.rasterFinishWallTime));
      _resumed(_watch.rastered(at), 'rasterized');
    }
  }

  void _resumed(Duration? stalled, String how) {
    if (stalled != null) note('frames $how again after ${stalled.inMilliseconds} ms; last trigger: $_trigger');
  }

  void _onPointer(PointerEvent event) => _trigger = 'pointer ${event.runtimeType}';

  bool _onKey(KeyEvent event) {
    _trigger = 'key';
    return false;
  }

  void _noteFramesEnabled() {
    final enabled = WidgetsBinding.instance.framesEnabled;
    if (enabled == _framesEnabled) return;
    _framesEnabled = enabled;
    note('framesEnabled=$enabled');
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    note('lifecycle ${state.name}');
    // The scheduler observes this too; read it once both have.
    scheduleMicrotask(_noteFramesEnabled);
  }

  @override
  void didChangeViewFocus(ViewFocusEvent event) => note('window ${event.state.name}');

  @override
  void didChangeMetrics() {
    _trigger = 'metrics change';
    final view = WidgetsBinding.instance.platformDispatcher.views.firstOrNull;
    if (view == null) return;
    note('window ${view.physicalSize.width.round()}x${view.physicalSize.height.round()} dpr=${view.devicePixelRatio}');
  }

  @override
  void didPush(Route<Object?> route, Route<Object?>? previousRoute) => note('opened ${route.runtimeType}');

  @override
  void didPop(Route<Object?> route, Route<Object?>? previousRoute) => note('closed ${route.runtimeType}');

  Future<void> close() {
    _closed = true;
    _check?.cancel();
    _check = null;
    WidgetsBinding.instance.removeObserver(this);
    GestureBinding.instance.pointerRouter.removeGlobalRoute(_onPointer);
    HardwareKeyboard.instance.removeHandler(_onKey);
    return sink.close();
  }
}
