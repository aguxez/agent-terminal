/// The one place a sealed note from the push service becomes a notification
/// (decision AL): the receiver hands this the ciphertext and nothing else, and
/// it posts, replaces or clears the shade's note for that pane.
library;

import 'package:flutter/foundation.dart';

import '../proto/json.dart';
import '../proto/messages.dart';
import 'actions.dart';
import 'key.dart';
import 'post.dart';
import 'seal.dart';

/// How old a sealed note may be when it arrives: a push service delivers within
/// seconds, so a note older than this is a replay of one that was captured.
const noteMaxAge = Duration(minutes: 10);

/// How far ahead of this phone's clock a note's seal may read: the two clocks
/// differ, but not by this much.
const noteMaxAhead = Duration(minutes: 2);

final class NotifyInbox {
  NotifyInbox({
    required this.keys,
    required this.poster,
    required this.answerWhileLocked,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  final NotificationKeyStore keys;
  final NotificationPoster poster;

  /// Whether the shade's buttons answer without unlocking, read at post time
  /// so the switch Settings flips is the one that re-posts.
  final bool Function() answerWhileLocked;

  final DateTime Function() _clock;

  /// The waiting note each pane last showed, by host, session and pane id.
  final Map<_Pane, AskedNote> _waiting = {};

  /// The holds on the shade, by host, session and `<channel>#<task>`: like a
  /// question, they are posted again when Answer while locked flips.
  final Map<_Pane, HeldNote> _held = {};

  /// The envelopes taken in the last [noteMaxAge], by nonce: a note handed over
  /// twice (a push service resends, a capture is replayed) posts once.
  final Map<String, DateTime> _seen = {};

  /// The waiting notes, oldest first: what a flip of Answer while locked re-posts.
  Iterable<AskedNote> get waiting => _waiting.values;

  /// One envelope from the push service; anything wrong with it stops here.
  Future<void> receive(String envelope) async {
    final PushNote note;
    final String nonce;
    try {
      nonce = PushEnvelope.fromJson(jsonObject(envelope)).nonce;
    } on FormatException catch (error) {
      debugPrint('notify: a note did not open: ${error.message}');
      return;
    }
    try {
      note = await openPushNote(envelope, await keys.read());
    } on NotificationKeyError catch (error) {
      debugPrint('notify: ${error.reason}');
      return;
    } on PushSealError catch (error) {
      debugPrint('notify: a note did not open: $error');
      return;
    }
    if (!_fresh(note, nonce)) return;
    await apply(note);
  }

  /// Whether a note that opened is news: sealed lately, and not seen already.
  bool _fresh(PushNote note, String nonce) {
    final now = _clock();
    _seen.removeWhere((_, at) => now.difference(at) > noteMaxAge);
    final sealed = DateTime.fromMillisecondsSinceEpoch(note.at * 1000);
    if (now.difference(sealed) > noteMaxAge || sealed.difference(now) > noteMaxAhead) {
      debugPrint('notify: a note sealed at ${sealed.toIso8601String()} is not fresh');
      return false;
    }
    if (_seen.containsKey(nonce)) {
      debugPrint('notify: a note arrived twice');
      return false;
    }
    _seen[nonce] = now;
    return true;
  }

  /// Posts, replaces or clears the note [note] describes.
  Future<void> apply(PushNote note) async {
    switch (note) {
      case AskedNote():
        _waiting[_Pane.of(note, note.question.pane)] = note;
        await _post(note);
      case FailedNote():
        _waiting.remove(_Pane.of(note, note.pane));
        await _post(note);
      case HeldNote():
        _held[_Pane.of(note, holdSubject(note.channel, note.task))] = note;
        await _post(note);
      case HoldLiftedNote():
        final subject = holdSubject(note.channel, note.task);
        _held.remove(_Pane.of(note, subject));
        await poster.cancel(notificationIdFor(subject, host: note.host, session: note.session));
      case GoalFailedNote() || GoalDoneNote():
        await _post(note);
      case ResolvedNote():
        final key = _Pane.of(note, note.pane);
        final id = notificationIdFor(note.pane, host: note.host, session: note.session);
        // What this process posted, or what the shade holds from one that
        // started later (a push that woke only a background isolate).
        final shown = _waiting[key]?.question.episode ?? await poster.shownEpisode(id);
        // Nothing posted for that pane, or a newer question is already on the
        // shade: either way the resolution is not about what the user sees.
        if (shown == null || shown > note.episode) return;
        _waiting.remove(key);
        await poster.cancel(id);
    }
  }

  /// Answer while locked changed: every waiting note is posted again, so its
  /// buttons are the ones the switch allows now.
  Future<void> answerWhileLockedChanged() async {
    for (final note in [..._waiting.values, ..._held.values]) {
      await _post(note);
    }
  }

  /// Every note is gone: the phone was paired anew.
  Future<void> forget() async {
    _waiting.clear();
    _held.clear();
    await poster.cancelAll();
  }

  /// The notes [host] posted are gone: this phone no longer pairs with it.
  Future<void> forgetHost(String host) async {
    final gone = [
      for (final MapEntry(:key, :value) in _waiting.entries)
        if (key.host == host) (key, value),
    ];
    for (final (key, note) in gone) {
      _waiting.remove(key);
      await poster.cancel(notificationIdFor(key.pane, host: key.host, session: key.session));
      debugPrint('notify: dropped a note from ${note.host}');
    }
    for (final key in [..._held.keys.where((key) => key.host == host)]) {
      _held.remove(key);
      await poster.cancel(notificationIdFor(key.pane, host: key.host, session: key.session));
    }
  }

  Future<void> _post(PushNote note) async {
    final plan = planFor(note, answerWhileLocked: answerWhileLocked());
    if (plan != null) await poster.show(plan);
  }
}

/// One pane as a phone paired with several hosts must name it.
final class _Pane {
  const _Pane(this.host, this.session, this.pane);

  factory _Pane.of(PushNote note, String pane) => _Pane(note.host, note.session, pane);

  final String host;
  final String session;
  final String pane;

  @override
  bool operator ==(Object other) =>
      other is _Pane && other.host == host && other.session == session && other.pane == pane;

  @override
  int get hashCode => Object.hash(host, session, pane);
}
