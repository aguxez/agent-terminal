import 'dart:async';

import 'package:agent_terminal/notify/actions.dart';
import 'package:agent_terminal/notify/post.dart';

/// What the app asked the shade to do, as a list: the plugin itself is not
/// reachable from a test, so the seam is [NotificationPoster].
final class FakePoster implements NotificationPoster {
  final plans = <NotificationPlan>[];
  final replaced = <({int id, String channelId, String title, String body, String? payload, String? groupKey, bool sent})>[];
  final cancelled = <int>[];
  int cancelAlls = 0;
  int inits = 0;

  final _taps = StreamController<NotifyPayload>.broadcast();

  /// A tap on a posted note, as the shade would report it.
  void tap(NotifyPayload note) => _taps.add(note);

  @override
  Stream<NotifyPayload> get taps => _taps.stream;

  @override
  Future<void> init() async => inits++;

  @override
  Future<void> ensureChannels() async {}

  @override
  Future<void> show(NotificationPlan plan) async => plans.add(plan);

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
  }) async =>
      replaced.add((id: id, channelId: channelId, title: title, body: body, payload: payload, groupKey: groupKey, sent: sent));

  @override
  Future<void> cancel(int id) async => cancelled.add(id);

  /// The episode a note on the shade is about, as a note posted before this
  /// process started would be.
  final shown = <int, int>{};

  @override
  Future<int?> shownEpisode(int id) async =>
      shown[id] ??
      plans.where((plan) => plan.id == id).map((plan) => NotifyPayload.tryDecode(plan.payload)?.episode).lastOrNull;

  @override
  Future<void> cancelAll() async {
    cancelAlls++;
    plans.clear();
  }
}
