/// Takes what other apps shared to a workspace's tray, and keeps each share
/// until the board has it, so none is lost to a dead link or a killed app.
library;

import 'dart:async';

import '../app_controller.dart';
import '../proto/messages.dart';
import '../state/attach_files.dart';
import '../state/canvas_acts.dart';
import 'share_in.dart';

typedef _Place = ({String host, String session});

/// A share asked of the board as the note [note].
typedef _Flight = ({SharedItem item, String note, _Place place});

/// The workspace a share goes to: the one whose channel was read last, else
/// the first with a channel.
Workspace? shareTarget(List<Workspace> workspaces, DateTime? Function(String channel) readAt) {
  Workspace? best;
  DateTime? at;
  for (final workspace in workspaces) {
    final channel = workspace.channel?.id;
    if (channel == null) continue;
    final read = readAt(channel);
    if (best == null || read != null && (at == null || read.isAfter(at))) {
      best = workspace;
      at = read;
    }
  }
  return best;
}

class ShareInbox {
  ShareInbox({required this.source, required this.controller, required this.onShown, required this.onSaid});

  final ShareSource source;
  final AppController controller;

  /// A new share is in [workspace]'s tray.
  final void Function(String workspace) onShown;

  /// A share, or part of one, that cannot be taken.
  final void Function(String line) onSaid;

  final _waiting = <SharedItem>[];
  final _flights = <_Flight>[];
  StreamSubscription<void>? _arrived;
  bool _working = false;
  bool _again = false;
  bool _closed = false;

  void start() {
    _arrived = source.arrived.listen((_) => unawaited(_take()));
    controller.addListener(_check);
    unawaited(_take());
  }

  void close() {
    _closed = true;
    controller.removeListener(_check);
    unawaited(_arrived?.cancel());
  }

  Future<void> _take() async {
    final held = await source.take();
    if (_closed) return;
    final known = {for (final item in _waiting) item.id, for (final flight in _flights) flight.item.id};
    _waiting.addAll(held.where((item) => !known.contains(item.id)));
    _check();
  }

  void _check() {
    if (_closed) return;
    if (_working) {
      _again = true;
      return;
    }
    unawaited(_work());
  }

  Future<void> _work() async {
    _working = true;
    do {
      _again = false;
      _settle();
      for (final item in [..._waiting]) {
        if (!await _deliver(item) || _closed) break;
      }
    } while (_again && !_closed);
    _working = false;
  }

  _Place get _place => (host: controller.state.host, session: controller.state.session);

  /// Drops the copies of what the board has, or what you put away.
  void _settle() {
    if (_flights.isEmpty) return;
    final state = controller.state;
    final pending = {for (final add in state.mutations.of<NoteAdd>()) add.localId};
    for (final flight in [..._flights]) {
      if (flight.place != _place) {
        // Its ask left with the connection: it is asked again.
        _flights.remove(flight);
        _waiting.add(flight.item);
      } else if (state.canvasNames.containsKey(flight.note) || !pending.contains(flight.note)) {
        _flights.remove(flight);
        unawaited(source.done(flight.item.id));
      }
    }
  }

  /// False when there is nowhere to take it yet.
  Future<bool> _deliver(SharedItem item) async {
    Workspace? target() {
      final state = controller.state;
      return shareTarget(
        state.workspaces,
        (channel) => controller.channelReadAt((host: state.host, session: state.session, channel: channel)),
      );
    }

    if (target() == null) return false;
    FilePick pick;
    var unread = item.unread > 0;
    try {
      pick = await sharedAttachments(item);
    } on Object {
      pick = const FilePick(attached: []);
      unread = true;
    }
    // The wait above may have changed which workspaces there are.
    final workspace = target();
    final channel = workspace?.channel?.id;
    if (_closed || workspace == null || channel == null) return false;
    final text = sharedText(item);
    String? note;
    if (text.isNotEmpty || pick.attached.isNotEmpty) {
      final place = _place;
      note = controller.addNote(channel, text, media: pick.attached, brought: sharedBrought(item));
      if (note == null) return false;
      _flights.add((item: item, note: note, place: place));
    }
    _waiting.remove(item);
    if (note == null) unawaited(source.done(item.id));
    if (item.fresh) onShown(workspace.id);
    if (pick.tooBig case final big?) {
      onSaid(tooBigNote(big));
    } else if (unread) {
      onSaid(unreadNote);
    }
    return true;
  }
}
