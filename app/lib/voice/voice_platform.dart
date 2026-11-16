/// The Android side of voice mode, behind one interface so the engine can be
/// tested without a phone: the foreground service that keeps the process and
/// the mic alive with the screen off, and the speaker the conductor's voice
/// plays through.
///
/// Native contract (implemented in `MainActivity.kt` / `VoiceService.kt`):
/// - MethodChannel `redil/voice`:
///   - `start`: starts the foreground service (types microphone and
///     mediaPlayback) with the ongoing notification `Redil · Voice on` and a
///     Stop action. Throws a PlatformException when Android refuses it.
///   - `stop`: stops playback and the service. Idempotent.
///   - `play` (Uint8List): queues 24 kHz mono PCM16 little-endian samples on
///     a streaming AudioTrack with voice-communication usage, so the phone's
///     echo canceller hears what is playing.
///   - `flush`: drops everything queued, at once (barge-in).
///   - `pending` → int: milliseconds queued but not played yet.
/// - EventChannel `redil/voice/events`: emits the string `stop` when the
///   notification's Stop is tapped.
library;

import 'dart:typed_data';

abstract interface class VoicePlatform {
  Future<void> start();
  Future<void> stop();
  Future<void> play(Uint8List pcm);
  Future<void> flush();
  Future<int> pending();

  /// One event per tap on the notification's Stop.
  Stream<void> get stopTaps;
}
