/// Answering from the shade while the app is closed and the phone locked.
///
/// A notification action's PendingIntent starts a headless Flutter engine. This
/// isolate loads the saved pairing, opens osewa through the same FFI the app
/// uses, says Hello on the gateway and sends one `Answer`; then it rewrites the
/// notification (`Sent "Allow". claude is working again.`) and clears it about
/// two seconds later.
library;

import 'dart:async';

import 'package:at_native/at_native.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';

import '../pairing/pair_store.dart';
import '../pairing/saved_pairing.dart';
import '../proto/messages.dart';
import 'actions.dart';
import 'oneshot.dart';
import 'post.dart';

/// Seconds the answer may take before the notification says it did not arrive.
const answerPatience = hostPatience;

/// How long the "Sent …" text stays before the notification clears.
const sentLinger = Duration(seconds: 2);

/// The plugin's isolated entry point for an action that does not open the app.
@pragma('vm:entry-point')
void notifyActionMain(NotificationResponse response) {
  unawaited(answerFromNotification(response));
}

/// The whole background answer, split out so a test can pass a fake native
/// layer and a fake poster.
Future<AnswerDelivery?> answerFromNotification(
  NotificationResponse response, {
  AtNative? native,
  PairStore? store,
  NotificationPoster? poster,
}) async {
  final id = response.id;
  final target = NotifyPayload.tryDecode(response.payload);
  if (target == null) {
    debugPrint('notify: a tap with no note under it');
    return null;
  }
  final notified = poster ?? PluginPoster();
  // Every way out of this function leaves a line in the shade: a tap that
  // changes nothing reads as a broken button.
  final episode = target.episode;
  final answer = episode == null ? null : target.answerFor(response.actionId, response.input);
  final hold = target.holdActionFor(response.actionId, response.input);
  if (hold == null && (answer == null || episode == null)) {
    await _say(notified, id, target, 'That answer has to be typed in the app. Tap to open it.');
    return null;
  }

  final List<SavedPairing> hosts;
  try {
    hosts = await (store ?? SecurePairStore()).readHosts();
  } on Object catch (error) {
    debugPrint('notify: the pairing could not be read: $error');
    await _say(notified, id, target, "This phone's pairing could not be read. Open the app.");
    return null;
  }
  if (hosts.isEmpty) {
    await _say(notified, id, target, 'This phone is not paired any more. Open the app to pair.');
    return null;
  }
  // The note names its host: this phone may be paired with several, and
  // answering an episode on the wrong one would answer somebody else's pane.
  final pairing = hostOf(hosts, target.host);
  if (pairing == null) {
    await _say(
      notified,
      id,
      target,
      'That note is from ${target.host}, which this phone is not paired with any more. Open the app.',
    );
    return null;
  }

  final AtNative bridge;
  try {
    bridge = native ?? AtNative.load();
  } on Object catch (error) {
    debugPrint('notify: osewa did not load: $error');
    await _say(notified, id, target, "Couldn't reach ${pairing.host}. Tap to answer in the app.");
    return null;
  }

  final delivery = hold != null
      ? await sendHoldAction(pairing: pairing, session: target.session, action: hold, native: bridge)
      : await sendAnswer(
          pairing: pairing,
          session: target.session,
          pane: target.pane,
          episode: episode!,
          answer: answer!,
          native: bridge,
        );
  debugPrint('notify: answered ${target.pane}#${episode ?? '-'} in '
      '${delivery.total.inMilliseconds} ms (link ${delivery.link.inMilliseconds} ms, '
      'delivered ${delivery.delivered}, resolved ${delivery.resolved}, refused ${delivery.refused})');

  final agent = target.harness ?? 'the agent';
  if (delivery.refusedConnection case final reason?) {
    await _say(notified, id, target, '${pairing.host} would not take the answer: $reason');
  } else if (delivery.refused) {
    // The host turned it down: the agent stopped waiting before the tap.
    await _say(notified, id, target, '$agent is not waiting on this any more.');
    await scheduleClear(notified, id);
  } else if (delivery.refusedReason case final reason?) {
    await _say(notified, id, target, '${pairing.host} would not take the answer: $reason');
  } else if (delivery.delivered) {
    await _say(notified, id, target, 'Sent ${said(response.actionId, target.options)}. $agent is working again.', sent: true);
    await scheduleClear(notified, id);
  } else {
    await _say(notified, id, target, "Couldn't reach ${pairing.host}. Tap to answer in the app.");
  }
  return delivery;
}

/// Rewrites the note in place, keeping what a tap on it still needs and the
/// `<agent> · <place>` line over the new words (AL frame 2); [sent] greys the tile.
Future<void> _say(NotificationPoster poster, int? id, NotifyPayload target, String line, {bool sent = false}) async {
  if (id == null) return;
  final subtitle = target.subtitle;
  await poster.init();
  await poster.replace(
    id: id,
    channelId: target.notifyChannel.id,
    title: target.title,
    body: subtitle == null ? line : '$subtitle\n$line',
    payload: target.encode(),
    groupKey: target.groupKey,
    groupName: target.groupName,
    sent: sent,
  );
}

/// Clears the note once the answer's line has been read. Without an id (a tap
/// the plugin did not name) there is nothing to clear.
Future<void> scheduleClear(NotificationPoster poster, int? id, {Duration after = sentLinger}) async {
  if (id == null) return;
  await Future<void>.delayed(after);
  await poster.cancel(id);
}

/// `"Allow"`, `"main"` or `your reply`: what the notification says was sent.
String said(String? actionId, List<String> options) => switch (NotifyActionId.parse(actionId)) {
      NotifyActionId(verb: NotifyVerb.allow) => '"Allow"',
      NotifyActionId(verb: NotifyVerb.deny) => '"Deny"',
      NotifyActionId(verb: NotifyVerb.reply) => 'your reply',
      NotifyActionId(verb: NotifyVerb.resume) => '"Resume"',
      NotifyActionId(verb: NotifyVerb.pick, :final option) when option < options.length =>
        '"${options[option]}"',
      _ => 'your answer',
    };

/// What happened to one answer sent from the shade.
final class AnswerDelivery {
  const AnswerDelivery({
    required this.delivered,
    required this.resolved,
    this.refused = false,
    this.refusedConnection,
    this.refusedReason,
    required this.link,
    required this.total,
  });

  /// The host got the `Answer` line.
  final bool delivered;

  /// The host then said the episode was resolved inside the wait window.
  final bool resolved;

  /// The host read the line and turned it down (the question had moved on).
  final bool refused;

  /// The host refused the connection itself, in its own words: nothing about
  /// this answer was read.
  final String? refusedConnection;

  /// The host read a hold's Reply or Resume and the board turned it down, in
  /// the board's words.
  final String? refusedReason;
  final Duration link;
  final Duration total;
}

/// The paired host a note came from, by the name it carries; a note with no
/// host (one posted before notes named theirs) takes the first.
SavedPairing? hostOf(List<SavedPairing> hosts, String? name) {
  if (name == null) return hosts.firstOrNull;
  for (final host in hosts) {
    if (host.host == name) return host;
  }
  return null;
}

/// Opens osewa, says Hello for the note's session, sends `Answer`, and waits
/// for `Resolved` (or a short timeout) before closing everything.
///
/// Everything it touches is injectable only through [native] (the FFI seam);
/// the socket and the forward come from the pairing, as they do in the app.
Future<AnswerDelivery> sendAnswer({
  required SavedPairing pairing,
  String? session,
  required String pane,
  required int episode,
  required Answer answer,
  required AtNative native,
  Duration patience = answerPatience,
  Duration linkTimeout = linkPatience,
}) async {
  final clock = Stopwatch()..start();
  OneShot? talk;
  try {
    talk = await OneShot.open(
      pairing: pairing,
      native: native,
      session: session,
      patience: patience,
      linkTimeout: linkTimeout,
    );
    final linkTime = talk.linkTime;
    // The host greets first, so a refusal before the Welcome is about the
    // connection and nothing about this answer.
    final greeting = await talk.next();
    if (greeting is RefusedMsg) {
      debugPrint('notify: ${pairing.host} refused the connection: ${greeting.reason}');
      clock.stop();
      return AnswerDelivery(
        delivered: false,
        resolved: false,
        refusedConnection: greeting.reason,
        link: linkTime,
        total: clock.elapsed,
      );
    }

    talk.send(AnswerMsg(pane: pane, episode: episode, answer: answer));
    await talk.flush();

    var resolved = false;
    var refused = false;
    while (true) {
      final msg = await talk.next();
      if (msg == null) break;
      if (msg is ResolvedMsg && msg.pane == pane && msg.episode == episode) {
        resolved = true;
        break;
      }
      if (msg is RefusedMsg) {
        debugPrint('notify: host refused the answer: ${msg.reason}');
        refused = true;
        break;
      }
    }
    clock.stop();
    return AnswerDelivery(
      delivered: !refused,
      resolved: resolved,
      refused: refused,
      link: linkTime,
      total: clock.elapsed,
    );
  } on Object catch (error) {
    debugPrint('notify: answer did not reach the host: $error');
    clock.stop();
    return AnswerDelivery(
      delivered: false,
      resolved: false,
      link: clock.elapsed,
      total: clock.elapsed,
    );
  } finally {
    await talk?.close();
  }
}

/// Opens osewa, says Hello for the note's session, posts a hold's Reply to its
/// task's thread (lifting the hold) or Resumes it, and waits for the host to
/// say the board took it.
Future<AnswerDelivery> sendHoldAction({
  required SavedPairing pairing,
  String? session,
  required HoldAction action,
  required AtNative native,
  Duration patience = answerPatience,
  Duration linkTimeout = linkPatience,
}) async {
  const request = 1;
  final clock = Stopwatch()..start();
  OneShot? talk;
  try {
    talk = await OneShot.open(pairing: pairing, native: native, session: session, patience: patience, linkTimeout: linkTimeout);
    final linkTime = talk.linkTime;
    final greeting = await talk.next();
    if (greeting is RefusedMsg) {
      clock.stop();
      return AnswerDelivery(delivered: false, resolved: false, refusedConnection: greeting.reason, link: linkTime, total: clock.elapsed);
    }
    final reply = action.reply;
    talk.send(reply == null
        ? ResumeMsg(request: request, channel: action.channel, task: action.task)
        : PostMsg(request: request, channel: action.channel, text: reply, thread: action.task, resume: true));
    await talk.flush();
    String? refusedReason;
    var taken = false;
    while (true) {
      final msg = await talk.next();
      if (msg == null) break;
      switch (msg) {
        case PostedMsg(request: request) || ResumedMsg(request: request):
          taken = true;
        case PostFailedMsg(request: request, :final reason) || ResumeFailedMsg(request: request, :final reason):
          refusedReason = reason;
        default:
          continue;
      }
      break;
    }
    clock.stop();
    return AnswerDelivery(
      delivered: taken,
      resolved: taken,
      refusedReason: refusedReason,
      link: linkTime,
      total: clock.elapsed,
    );
  } on Object catch (error) {
    debugPrint("notify: a hold's answer did not reach the host: $error");
    clock.stop();
    return AnswerDelivery(delivered: false, resolved: false, link: clock.elapsed, total: clock.elapsed);
  } finally {
    await talk?.close();
  }
}
