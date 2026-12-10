import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';

/// Whether a frame is being built, laid out or painted now.
bool get midFrame => switch (SchedulerBinding.instance.schedulerPhase) {
      SchedulerPhase.persistentCallbacks || SchedulerPhase.midFrameMicrotasks => true,
      SchedulerPhase.idle || SchedulerPhase.transientCallbacks || SchedulerPhase.postFrameCallbacks => false,
    };

/// Runs [then] once the frame under way is drawn, and asks for another.
void afterThisFrame(VoidCallback then) => SchedulerBinding.instance
  ..addPostFrameCallback((_) => then())
  ..scheduleFrame();

mixin FrameSafeState<T extends StatefulWidget> on State<T> {
  bool _owed = false;

  /// setState for a listener, which may be told of a change mid-frame. There
  /// markNeedsBuild leaves the element dirty with no frame asked for, and every
  /// later setState is dropped until something else draws.
  void redraw() {
    if (!midFrame) return _redrawNow();
    if (_owed) return;
    _owed = true;
    afterThisFrame(() {
      _owed = false;
      _redrawNow();
    });
  }

  void _redrawNow() {
    if (!mounted) return;
    setState(() {});
    // An element dirtied mid-frame elsewhere stops setState asking for one.
    SchedulerBinding.instance.scheduleFrame();
  }
}
