/// Voice mode as Home sees it (decision AS): on or off, who is speaking, how
/// loud, and which agent the conductor is talking about. The engine behind it
/// (mic, VAD, the audio stream, playback, the foreground service) implements
/// this; Home only reads it and calls [turnOn]/[turnOff] from the glyph.
library;

import 'package:flutter/foundation.dart';

enum VoicePhase {
  /// Voice is off: the glyph is outline ink.
  off,

  /// The glyph was tapped: the service, the mic and the host are coming up.
  starting,

  /// Voice is on and nobody speaks: only the filled glyph.
  on,

  /// Miguel is speaking: the band reads `listening…`.
  listening,

  /// The host said a turn started (`thinking`) and no answer is playing yet:
  /// the band reads `working…` (Open Design decision AU).
  working,

  /// The conductor is speaking: the band reads `speaking…`.
  speaking,
}

/// Why voice went off without the glyph being tapped.
enum VoiceStop {
  /// The mic permission was refused.
  micBlocked,

  /// The audio stream could not open or broke and could not reopen.
  unreachable,

  /// The host refused the session (its `error` frame), or Android refused the
  /// foreground service.
  refused,

  /// Another app is in a call and holds the phone's audio: voice cannot take
  /// it without stealing the call's route.
  call,

  /// The phone had no speaker to play the answer through.
  noSpeaker,

  /// Stop in the ongoing notification, a swipe on it, or Android removing the
  /// app's task.
  notification,
}

abstract interface class VoiceSession implements Listenable {
  /// Notifies on every change except [level].
  VoicePhase get phase;

  /// 0 (quiet) to 1: the playback while [VoicePhase.speaking], the mic while
  /// [VoicePhase.on] or [VoicePhase.listening], 0 otherwise. Ticks at the audio rate, so it is its
  /// own listenable: only the band's level meter listens to it.
  ValueListenable<double> get level;

  /// The pane id (`w1:p2`) the conductor is talking about now, or null. Set by
  /// the host's `about` frame, cleared when that run of speech ends.
  String? get about;

  /// Why the last session ended on its own; null after a tap on the glyph.
  VoiceStop? get stopped;

  /// From the glyph while voice is off. Does nothing unless [phase] is off.
  Future<void> turnOn();

  /// From the glyph while voice is on, or when the link is lost. Ends the
  /// foreground service and says `bye`.
  Future<void> turnOff();
}
