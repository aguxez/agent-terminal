/// Keep screen on (decision AQ): while the setting is on and a terminal is the
/// page in front, the phone doesn't dim or lock.
library;

import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

/// The name every terminal route carries, so [PageWatch] can tell it apart.
const terminalRoute = 'terminal';

/// Whether the phone should stay awake. Sheets over a terminal keep it awake;
/// a page over it (Settings, Connect) or Home lets it sleep.
bool keepAwake({required bool setting, required String? frontPage}) =>
    setting && frontPage == terminalRoute;

/// The name of the page in front. Popup routes (sheets, menus) are skipped:
/// they sit over a page without replacing it.
final class PageWatch extends NavigatorObserver {
  final _pages = <Route<Object?>>[];
  final front = ValueNotifier<String?>(null);

  void _changed() {
    final pages = _pages.whereType<PageRoute<Object?>>();
    front.value = pages.isEmpty ? null : pages.last.settings.name;
  }

  @override
  void didPush(Route<Object?> route, Route<Object?>? previousRoute) {
    _pages.add(route);
    _changed();
  }

  @override
  void didPop(Route<Object?> route, Route<Object?>? previousRoute) {
    _pages.remove(route);
    _changed();
  }

  @override
  void didRemove(Route<Object?> route, Route<Object?>? previousRoute) {
    _pages.remove(route);
    _changed();
  }

  @override
  void didReplace({Route<Object?>? newRoute, Route<Object?>? oldRoute}) {
    final at = oldRoute == null ? -1 : _pages.indexOf(oldRoute);
    if (newRoute != null && at >= 0) {
      _pages[at] = newRoute;
    } else if (newRoute != null) {
      _pages.add(newRoute);
    } else if (at >= 0) {
      _pages.removeAt(at);
    }
    _changed();
  }
}

/// The OS side: Android's FLAG_KEEP_SCREEN_ON, iOS's idle timer. Only applies
/// while the app is in front, so the background needs no handling.
abstract interface class ScreenLight {
  Future<void> keepOn({required bool on});
}

final class PlatformScreenLight implements ScreenLight {
  static const _channel = MethodChannel('redil/screen');

  @override
  Future<void> keepOn({required bool on}) async {
    try {
      await _channel.invokeMethod<void>('keepOn', on);
    } on Object {
      // A phone that can't keep the screen on just sleeps as usual.
    }
  }
}

/// Tells [light] only when the answer changes.
final class ScreenAwake {
  ScreenAwake(this.light);

  final ScreenLight light;
  bool _on = false;

  void update({required bool setting, required String? frontPage}) {
    final on = keepAwake(setting: setting, frontPage: frontPage);
    if (on == _on) return;
    _on = on;
    unawaited(light.keepOn(on: on));
  }
}
