/// The Android side of voice mode, over the channels `voice_platform.dart`
/// documents: `redil/voice` starts and stops the foreground service and feeds
/// the speaker, `redil/voice/events` says when the notification's Stop was
/// tapped. The native side is `VoiceService.kt`.
library;

import 'package:flutter/services.dart';

import 'voice_platform.dart';

final class AndroidVoicePlatform implements VoicePlatform {
  static const _methods = MethodChannel('redil/voice');
  static const _events = EventChannel('redil/voice/events');
  static const _stop = 'stop';

  /// Kept so the phone is listened to once, whatever subscribes here: the
  /// EventChannel's own stream is the only subscriber the service can reach.
  Stream<void>? _stopTaps;

  @override
  Stream<void> get stopTaps => _stopTaps ??= _events
      .receiveBroadcastStream()
      .cast<String>()
      .where((event) => event == _stop)
      .map<void>((_) {});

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
