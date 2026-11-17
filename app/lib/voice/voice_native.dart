/// The Android side of voice mode, over the channels `voice_platform.dart`
/// documents: `redil/voice` starts and stops the foreground service and feeds
/// the speaker, `redil/voice/events` carries what the service decides on its
/// own. The native side is `VoiceService.kt`.
library;

import 'package:flutter/services.dart';

import 'voice_capture.dart';
import 'voice_platform.dart';

final class AndroidVoicePlatform implements VoicePlatform {
  static const _methods = MethodChannel('redil/voice');
  static const _events = EventChannel('redil/voice/events');

  /// Kept so the phone is listened to once, whatever subscribes here: the
  /// EventChannel's own stream is the only subscriber the service can reach.
  Stream<VoicePlatformEvent>? _eventsStream;

  @override
  Stream<VoicePlatformEvent> get events => _eventsStream ??=
      _events.receiveBroadcastStream().map(_event).where((event) => event != null).cast<VoicePlatformEvent>();

  static VoicePlatformEvent? _event(Object? raw) {
    if (raw is! Map) return null;
    return switch (raw['kind']) {
      'started' => const VoiceStarted(),
      'refused' => VoiceRefused(raw['reason'] is String ? raw['reason'] as String : 'foreground'),
      'noSpeaker' => const VoiceNoSpeaker(),
      'playback' => const VoicePlaybackLost(),
      'stop' => const VoiceStopped(),
      _ => null,
    };
  }

  @override
  Future<void> start() => _methods.invokeMethod<void>('start');

  @override
  Future<void> stop() => _methods.invokeMethod<void>('stop');

  @override
  Future<void> play(Uint8List pcm) => _methods.invokeMethod<void>('play', pcm);

  @override
  Future<void> flush() => _methods.invokeMethod<void>('flush');

  @override
  Future<int> pending() async => await _methods.invokeMethod<int>('pending') ?? 0;
}

/// A recorded session's twin stream and route report, on the same channel
/// (`probeStart`, `probeStop`, `probeInfo` in `VoiceService.kt`; the native
/// side is `VoiceProbe.kt`).
final class AndroidAudioProbe implements AudioProbe {
  static const _methods = MethodChannel('redil/voice');

  @override
  Future<String> start(String rawPath) async => await _methods.invokeMethod<String>('probeStart', rawPath) ?? '{}';

  @override
  Future<String> stop() async => await _methods.invokeMethod<String>('probeStop') ?? '{}';

  @override
  Future<String> info() async => await _methods.invokeMethod<String>('probeInfo') ?? '{}';
}
