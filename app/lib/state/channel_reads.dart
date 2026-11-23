/// Decision BK: `since you left` in a channel. When you last had a channel or
/// one of its threads open, where its divider goes, and how many replies a
/// task's thread took since you last opened it.
library;

import '../proto/messages.dart';
import 'app_state.dart';

/// How many channels and threads the phone remembers; the oldest go first.
const channelReadsKept = 300;

/// A channel on one host's session. Taken when the channel opens, so a leave
/// is filed where it was read even if the session changed meanwhile.
typedef ChannelPlace = ({String host, String session, String channel});

/// The key a channel's (or, with [thread], one of its threads') last-open
/// time is kept under. Keyed by the board's channel id, not the workspace id,
/// because herdr reuses workspace ids after a restart.
String channelReadKey(ChannelPlace place, {String? thread}) =>
    '${place.host}/${place.session}/${place.channel}${thread == null ? '' : '#$thread'}';

/// [reads] with [key] at [at] (Unix seconds), the oldest dropped past
/// [channelReadsKept].
Map<String, int> withChannelRead(Map<String, int> reads, String key, int at) {
  final next = {...reads, key: at};
  if (next.length <= channelReadsKept) return next;
  final oldest = next.entries.toList()..sort((a, b) => a.value.compareTo(b.value));
  for (final entry in oldest.take(next.length - channelReadsKept)) {
    next.remove(entry.key);
  }
  return next;
}

bool _yours(ChannelEntry entry) => entry is ChannelMessage && entry.by is YouAuthor;

/// Where the divider goes in [entries] (a log as it is drawn, oldest first):
/// before the first entry newer than [since] (Unix seconds) that you did not
/// post. In a channel's log only top-level entries count, since a thread's
/// replies are counted on its task line; null when nothing is new.
int? sinceIndex(List<ChannelEntry> entries, int since, {required bool thread}) {
  for (final (i, entry) in entries.indexed) {
    if (_yours(entry) || ChannelLog.logTime(entry) <= since) continue;
    if (!thread && entry is ChannelMessage && entry.thread != null) continue;
    return i;
  }
  return null;
}

/// The replies in [task]'s thread newer than [since] that you did not post.
int newReplies(List<ChannelEntry> entries, String task, int since) => entries
    .where((e) => e is ChannelMessage && e.thread == task && !_yours(e) && e.at > since)
    .length;
