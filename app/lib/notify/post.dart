/// Posting the needs-you notifications: one Android channel per kind, one
/// notification per pane, a group once two agents wait.
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_local_notifications/flutter_local_notifications.dart';

import '../design/tokens.dart';
import '../proto/messages.dart';
import 'actions.dart';
import 'tile.dart';

/// What the app needs from the shade, independent of the plugin underneath.
abstract interface class NotificationPoster {
  /// Wires the plugin's callbacks; safe to call on every launch.
  Future<void> init();

  /// Creates the four kind channels; safe to call on every launch.
  Future<void> ensureChannels();

  /// Posts one note, replacing whatever that pane had.
  Future<void> show(NotificationPlan plan);

  /// Replaces a posted note's text in place (an answer, a failure), keeping
  /// what a tap on it needs to open or answer it. [sent] greys the tile: the
  /// agent no longer waits (AL frame 2).
  Future<void> replace({
    required int id,
    required String channelId,
    required String title,
    required String body,
    String? payload,
    String? groupKey,
    String? groupName,
    bool sent = false,
  });

  Future<void> cancel(int id);

  /// The episode the shade's note [id] is about, or null when it shows none:
  /// what a resolution needs to know in a process that posted nothing itself.
  Future<int?> shownEpisode(int id);

  /// Drops every note, and the summary over them.
  Future<void> cancelAll();

  /// The notes the user opened from the shade, for Home to push that agent on
  /// its host and session.
  Stream<NotifyPayload> get taps;
}

/// How much of a note the lock screen may show: a password or a code never,
/// an approval's command only once unlocked, and the rest as posted.
NotificationVisibility visibilityFor(NotifyKind kind) => switch (kind) {
      NotifyKind.secrets => NotificationVisibility.secret,
      NotifyKind.approvals => NotificationVisibility.private,
      NotifyKind.questions || NotifyKind.failed || NotifyKind.holds || NotifyKind.done => NotificationVisibility.public,
    };

/// The Android small icon shipped as `res/drawable/ic_notify.xml`.
const smallIcon = 'ic_notify';

final class PluginPoster implements NotificationPoster {
  PluginPoster({FlutterLocalNotificationsPlugin? plugin, this.answerHandler})
      : _plugin = plugin ?? FlutterLocalNotificationsPlugin();

  final FlutterLocalNotificationsPlugin _plugin;

  /// The isolate-side handler for answer buttons (see `background.dart`).
  final DidReceiveBackgroundNotificationResponseCallback? answerHandler;

  final _taps = StreamController<NotifyPayload>.broadcast();

  /// What is posted, oldest first: a re-post moves its note to the end.
  final Map<int, NotificationPlan> _active = {};
  int? _summaryId;
  bool _ready = false;

  @override
  Stream<NotifyPayload> get taps => _taps.stream;

  AndroidFlutterLocalNotificationsPlugin? get _android =>
      _plugin.resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>();

  static const _darwinInit = DarwinInitializationSettings(
    requestAlertPermission: false,
    requestBadgePermission: false,
    requestSoundPermission: false,
  );

  static const _darwinDetails = DarwinNotificationDetails();

  /// A note that replaces one already posted updates it without alerting, as
  /// `onlyAlertOnce` does on Android.
  static const _darwinQuiet = DarwinNotificationDetails(presentSound: false, interruptionLevel: InterruptionLevel.passive);

  @override
  Future<void> init() async {
    if (_ready) return;
    await _plugin.initialize(
      settings: const InitializationSettings(
        android: AndroidInitializationSettings(smallIcon),
        iOS: _darwinInit,
        macOS: _darwinInit,
      ),
      onDidReceiveNotificationResponse: _onForegroundResponse,
      onDidReceiveBackgroundNotificationResponse: answerHandler,
    );
    _ready = true;
    final launch = await _plugin.getNotificationAppLaunchDetails();
    final response = launch?.notificationResponse;
    if (launch?.didNotificationLaunchApp == true && response != null) {
      final tapped = NotifyPayload.tryDecode(response.payload);
      if (tapped != null) _taps.add(tapped);
    }
  }

  void _onForegroundResponse(NotificationResponse response) {
    final tapped = NotifyPayload.tryDecode(response.payload);
    if (tapped != null) _taps.add(tapped);
  }

  @override
  Future<void> ensureChannels() async {
    final android = _android;
    if (android == null) return;
    for (final channel in notifyChannels.values) {
      await android.createNotificationChannel(
        AndroidNotificationChannel(
          channel.id,
          channel.name,
          description: channel.description,
          importance: Importance.high,
          showBadge: true,
        ),
      );
    }
  }

  @override
  Future<void> show(NotificationPlan plan) async {
    await init();
    // Re-posting an agent's note moves it to the end: the summary speaks for
    // the newest child, so the order has to be posting order.
    final replaces = _active.remove(plan.id) != null;
    _active[plan.id] = plan;
    final tag = _tagOf(plan.payload);
    final older = [for (final note in await _shown(plan.id)) if (note.tag != tag) note];
    await _plugin.show(
      id: plan.id,
      title: plan.title,
      body: plan.body,
      // A new episode is a new (tag, id) pair, so the one it replaces goes
      // quietly instead of buzzing again.
      notificationDetails: _details(plan, await _tile(plan.tile), tag: tag, silent: older.isNotEmpty, replaces: replaces),
      payload: plan.payload,
    );
    for (final note in older) {
      await _plugin.cancel(id: plan.id, tag: note.tag);
    }
    await _refreshSummary();
  }

  @override
  Future<void> replace({
    required int id,
    required String channelId,
    required String title,
    required String body,
    String? payload,
    String? groupKey,
    String? groupName,
    bool sent = false,
  }) async {
    await init();
    final plan = _active[id];
    final harness = plan?.tile ?? NotifyPayload.tryDecode(payload)?.harness;
    final channel = _channelOf(channelId);
    await _plugin.show(
      id: id,
      title: title,
      body: body,
      notificationDetails: NotificationDetails(
        android: AndroidNotificationDetails(
          channel.value.id,
          channel.value.name,
          channelDescription: channel.value.description,
          importance: Importance.high,
          priority: Priority.high,
          icon: smallIcon,
          largeIcon: _bitmap(await _tile(harness, sent: sent)),
          styleInformation: BigTextStyleInformation(body, contentTitle: title),
          subText: groupName ?? plan?.groupName,
          onlyAlertOnce: true,
          autoCancel: true,
          visibility: visibilityFor(channel.key),
          groupKey: groupKey ?? plan?.groupKey,
          actions: const [],
          tag: _tagOf(payload ?? plan?.payload),
        ),
        iOS: _darwinDetails,
        macOS: _darwinDetails,
      ),
      payload: payload ?? plan?.payload,
    );
    await _refreshSummary();
  }

  @override
  Future<void> cancel(int id) async {
    _active.remove(id);
    if (_android == null) {
      // The id is all a Darwin note has, and it may be from an earlier run.
      await init();
      await _plugin.cancel(id: id);
      return;
    }
    for (final note in await _shown(id)) {
      await _plugin.cancel(id: id, tag: note.tag);
    }
    await _refreshSummary();
  }

  @override
  Future<int?> shownEpisode(int id) async {
    if (_android == null) return NotifyPayload.tryDecode(await _darwinPayload(id))?.episode;
    for (final note in await _shown(id)) {
      final tag = note.tag;
      if (tag != null && tag.startsWith(_episodeTag)) return int.tryParse(tag.substring(_episodeTag.length));
    }
    return null;
  }

  /// What this process posted under [id], else what the Mac still shows.
  Future<String?> _darwinPayload(int id) async {
    final posted = _active[id]?.payload;
    if (posted != null) return posted;
    await init();
    final shown = await _plugin.resolvePlatformSpecificImplementation<MacOSFlutterLocalNotificationsPlugin>()?.getActiveNotifications();
    return shown?.where((note) => note.id == id).firstOrNull?.payload;
  }

  /// The shade's notes with this id. Android hands back no payload for a
  /// posted note, so a note's episode rides in its tag.
  Future<List<ActiveNotification>> _shown(int id) async {
    await init();
    final shown = await _android?.getActiveNotifications() ?? const <ActiveNotification>[];
    return [for (final note in shown) if (note.id == id) note];
  }

  @override
  Future<void> cancelAll() async {
    _active.clear();
    _summaryId = null;
    await _plugin.cancelAll();
  }

  Future<void> _refreshSummary() async {
    if (_android == null) return;
    final summary = summaryFor(_active.values.toList(growable: false));
    if (summary == null) {
      final previous = _summaryId;
      _summaryId = null;
      if (previous != null) await _plugin.cancel(id: previous);
      return;
    }
    _summaryId = groupSummaryId;
    final channel = summary.channel;
    await _plugin.show(
      id: groupSummaryId,
      title: summary.title,
      body: summary.subtitle,
      notificationDetails: NotificationDetails(
        android: AndroidNotificationDetails(
          channel.id,
          channel.name,
          channelDescription: channel.description,
          importance: Importance.high,
          priority: Priority.high,
          icon: smallIcon,
          groupKey: summary.groupKey,
          setAsGroupSummary: true,
          groupAlertBehavior: GroupAlertBehavior.children,
          onlyAlertOnce: true,
          visibility: visibilityFor(_channelOf(channel.id).key),
          styleInformation: InboxStyleInformation(const [], contentTitle: summary.title),
          subText: summary.groupName,
        ),
      ),
    );
  }

  /// Each harness's tile, and its greyed twin, drawn once per process from its SVG.
  final Map<String, Future<Uint8List>> _tiles = {};

  Future<Uint8List?> _tile(String? harness, {bool sent = false}) async {
    if (harness == null) return null;
    final key = '${harness.toLowerCase()}${sent ? ':sent' : ''}';
    try {
      return await _tiles.putIfAbsent(key, () => needsYouTile(harness, sent: sent));
    } on Object {
      // a notification without its tile still says who needs you
      _tiles.remove(key);
      return null;
    }
  }

  static AndroidBitmap<Object>? _bitmap(Uint8List? png) => png == null ? null : ByteArrayAndroidBitmap(png);

  NotificationDetails _details(NotificationPlan plan, Uint8List? tile, {String? tag, bool silent = false, bool replaces = false}) {
    final actions = <AndroidNotificationAction>[
      for (final action in plan.actions)
        AndroidNotificationAction(
          action.id,
          action.label,
          showsUserInterface: action.opensApp,
          cancelNotification: false,
          inputs: action.collectText
              ? const [AndroidNotificationActionInput(label: 'Your reply')]
              : const [],
          semanticAction: switch (action.verb) {
            NotifyVerb.allow || NotifyVerb.deny || NotifyVerb.reply || NotifyVerb.resume => SemanticAction.reply,
            _ => SemanticAction.none,
          },
        ),
    ];
    return NotificationDetails(
      android: AndroidNotificationDetails(
        plan.channel.id,
        plan.channel.name,
        channelDescription: plan.channel.description,
        importance: Importance.high,
        priority: Priority.high,
        icon: smallIcon,
        largeIcon: _bitmap(tile),
        styleInformation: BigTextStyleInformation(plan.bigText, contentTitle: plan.title),
        // The header names the host and session (`devbox [ pi ]`); the
        // agent and place lead the message (goal #1488's redraw).
        subText: plan.groupName,
        category: AndroidNotificationCategory.message,
        visibility: visibilityFor(plan.kind),
        groupKey: plan.groupKey,
        groupAlertBehavior: GroupAlertBehavior.children,
        setAsGroupSummary: false,
        onlyAlertOnce: true,
        autoCancel: true,
        color: AtColors.needInk,
        actions: actions,
        tag: tag,
        silent: silent,
      ),
      iOS: _darwinDetails,
      macOS: replaces ? _darwinQuiet : _darwinDetails,
    );
  }
}

const _episodeTag = 'episode:';

/// The tag a question's note carries: its episode, so any process can read
/// which question the shade shows.
String? _tagOf(String? payload) {
  final episode = NotifyPayload.tryDecode(payload)?.episode;
  return episode == null ? null : '$_episodeTag$episode';
}

/// The kind and name a channel id stands for; an id this build no longer has
/// falls back to questions, so a note can still be replaced in place.
({NotifyKind key, NotifyChannel value}) _channelOf(String id) {
  for (final MapEntry(:key, :value) in notifyChannels.entries) {
    if (value.id == id) return (key: key, value: value);
  }
  return (key: NotifyKind.questions, value: notifyChannels[NotifyKind.questions]!);
}
