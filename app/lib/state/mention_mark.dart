/// How a goal hands a held agent's `@name` to the text parser: `@[<pane id>|<name>]`.
library;

/// The mark for the member [name] on [pane].
String mentionMark(String pane, String name) => '@[$pane|$name]';

/// A mark: group 1 is the pane id, group 2 the name.
final mentionMarkPattern = RegExp(r'@\[([^\]|]+)\|([^\]]+)\]');
