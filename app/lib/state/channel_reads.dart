/// Decision BK: `since you left`. When you last had a workspace or one of its
/// goals open, where its divider goes, and how many replies a goal
/// took since you last opened it.
library;


/// How many channels and goals the phone remembers; the oldest go first.
const channelReadsKept = 300;

/// A channel on one host's session. Taken when the channel opens, so a leave
/// is filed where it was read even if the session changed meanwhile.
typedef ChannelPlace = ({String host, String session, String channel});

/// The key a channel's (or, with [thread], one of its goals') last-open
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
