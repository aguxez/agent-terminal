/// The Android side of voice mode, behind one interface so the engine can be
/// tested without a phone: the foreground service that keeps the process and
/// the mic alive with the screen off, and the speaker the conductor's voice
/// plays through.
///
/// Native contract (implemented in `MainActivity.kt` / `VoiceService.kt`):
/// - MethodChannel `redil/voice`:
///   - `start`: starts the foreground service (types microphone and
///     mediaPlayback) with the ongoing notification `Redil · Voice on`, a Stop
///     action and a delete intent that stops voice when the notification is
///     swiped away. Returns at once; what the service makes of the request
///     arrives as a [VoiceStarted] or a [VoiceRefused] on [events]. Throws a
///     PlatformException when Android refuses the start itself.
///   - `stop`: stops playback and the service. Idempotent.
///   - `play` (Uint8List): queues 24 kHz mono PCM16 little-endian samples on
///     a streaming AudioTrack. It plays as call audio, so the phone's echo
///     canceller hears it, through a headset when one is in and the
///     loudspeaker otherwise; on headphones that only play (Bluetooth A2DP)
///     it plays as media. The service owns the call device: the mic must not
///     manage Bluetooth itself.
///   - `flush`: drops everything queued, at once (barge-in).
///   - `pending` → int: milliseconds queued but not played yet, 0 with no
///     track.
///   - `probeStart` (String path) / `probeStop` / `probeInfo` → String: a
///     recorded session's diagnostics (`voice_capture.dart`'s `AudioProbe`),
///     each answering a JSON object as text. Never called in a session that
///     was not armed for recording.
/// - EventChannel `redil/voice/events`: `{kind: started}`, `{kind: refused,
///   reason}`, `{kind: noSpeaker}`, `{kind: playback}`, `{kind: stop}`. The
///   last one is a tap on Stop, a swipe on the notification, or Android
///   removing the task.
library;

import 'dart:typed_data';

/// What the service reports on its own: everything Android decides outside a
/// call's return value.
sealed class VoicePlatformEvent {
  const VoicePlatformEvent();
}

/// The service is in the foreground and its speaker is open.
final class VoiceStarted extends VoicePlatformEvent {
  const VoiceStarted();
}

/// The service would not start. [reason] is `call` when another app holds the
/// audio in call mode and `foreground` when Android refused the foreground
/// service itself.
final class VoiceRefused extends VoicePlatformEvent {
  const VoiceRefused(this.reason);
  final String reason;
}

/// No audio output could be opened: the answer would be silent.
final class VoiceNoSpeaker extends VoicePlatformEvent {
  const VoiceNoSpeaker();
}

/// The speaker died while voice was on (its track stopped taking audio).
final class VoicePlaybackLost extends VoicePlatformEvent {
  const VoicePlaybackLost();
}

/// Voice was ended from outside the app.
final class VoiceStopped extends VoicePlatformEvent {
  const VoiceStopped();
}

abstract interface class VoicePlatform {
  /// Asks for the foreground service; [events] says whether it runs.
  Future<void> start();

  Future<void> stop();

  Future<void> play(Uint8List pcm);

  Future<void> flush();

  Future<int> pending();

  /// One broadcast stream per process event, in the order the phone sent them.
  Stream<VoicePlatformEvent> get events;
}
