/// Whether the phone's own settings let this app notify (decision AL).
/// Settings draws from this shape alone, so backing it with the OS changes
/// nothing there.
library;

import 'package:flutter/foundation.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';

enum NotificationPermissionStatus {
  /// The OS lets Redil notify.
  allowed,

  /// The phone's own settings block it: `// notifications` is one row.
  blocked,

  /// Never asked (Android 13 asks after pairing), so it reads as allowed.
  unknown,
}

/// The OS's answer about this app's notifications, and the two things that can
/// change it: the permission prompt, and the OS's own page for this app.
abstract interface class NotificationPermission {
  /// The last answer known, without asking the OS again.
  NotificationPermissionStatus get status;

  /// Shows the OS's prompt and keeps its answer.
  Future<NotificationPermissionStatus> request();

  /// Opens the OS's notification page for this app.
  Future<void> openSettings();
}

/// Reads and asks through the notification plugin, and says so when the answer
/// changes, so Settings can rebuild on it.
final class AppNotifications extends ChangeNotifier implements NotificationPermission {
  AppNotifications({FlutterLocalNotificationsPlugin? plugin})
      : _plugin = plugin ?? FlutterLocalNotificationsPlugin();

  final FlutterLocalNotificationsPlugin _plugin;
  NotificationPermissionStatus _status = NotificationPermissionStatus.unknown;

  @override
  NotificationPermissionStatus get status => _status;

  AndroidFlutterLocalNotificationsPlugin? get _android =>
      _plugin.resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>();

  MacOSFlutterLocalNotificationsPlugin? get _mac =>
      _plugin.resolvePlatformSpecificImplementation<MacOSFlutterLocalNotificationsPlugin>();

  /// Reads the OS's answer again, e.g. on resume, after a trip to its page.
  Future<NotificationPermissionStatus> refresh() async {
    final enabled = await _android?.areNotificationsEnabled() ?? (await _mac?.checkPermissions())?.isEnabled;
    // A platform without the question leaves the answer as it was.
    return enabled == null ? _status : _keep(enabled ? NotificationPermissionStatus.allowed : NotificationPermissionStatus.blocked);
  }

  @override
  Future<NotificationPermissionStatus> request() async {
    final granted = await _android?.requestNotificationsPermission() ??
        await _mac?.requestPermissions(alert: true, badge: true, sound: true);
    if (granted == null) return refresh();
    return _keep(granted ? NotificationPermissionStatus.allowed : NotificationPermissionStatus.blocked);
  }

  @override
  Future<void> openSettings() async {
    await _android?.openAppNotificationSettings();
    // A Mac that was never asked reads as blocked and has no page for the app
    // yet, so ask first; the page is only for an answer already given.
    if (_mac case final mac?) {
      if (await request() != NotificationPermissionStatus.allowed) await mac.openAppNotificationSettings();
    }
    await refresh();
  }

  NotificationPermissionStatus _keep(NotificationPermissionStatus next) {
    if (_status != next) {
      _status = next;
      notifyListeners();
    }
    return _status;
  }
}

/// Allows everything and opens nothing: what a desk build and the tests get.
final class AllowedNotifications implements NotificationPermission {
  const AllowedNotifications();

  @override
  NotificationPermissionStatus get status => NotificationPermissionStatus.allowed;

  @override
  Future<NotificationPermissionStatus> request() async => status;

  @override
  Future<void> openSettings() async {}
}
