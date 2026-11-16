import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:agent_terminal/voice/voice_engine.dart';
import 'package:agent_terminal/voice/voice_frames.dart';
import 'package:agent_terminal/voice/voice_platform.dart';
import 'package:agent_terminal/voice/voice_session.dart';
import 'package:flutter_test/flutter_test.dart';

/// 16 kHz mono silence, [ms] long.
Uint8List _silence(int ms) => Uint8List(ms * 32);

/// 16 kHz mono PCM16 at the given peak, [ms] long.
Uint8List _speech(int ms, {double peak = 0.5}) {
  final count = ms * 16;
  final out = Uint8List(count * 2);
  final data = ByteData.sublistView(out);
  for (var i = 0; i < count; i++) {
    data.setInt16(i * 2, (math.sin(i * 0.4) * peak * 32767).round(), Endian.little);
  }
  return out;
}

Uint8List _host(int kind, List<int> payload) {
  final out = Uint8List(5 + payload.length)..[0] = kind;
  ByteData.sublistView(out).setUint32(1, payload.length);
  out.setRange(5, out.length, payload);
  return out;
}

Uint8List _readyFrame() => _host(0x81, const []);
Uint8List _thinking() => _host(0x82, const []);
Uint8List _refusedFrame() => _host(0x86, utf8.encode('{"reason":"busy"}'));
Uint8List _sayStart(int turn) => _host(0x83, utf8.encode('{"turn":$turn}'));
Uint8List _sayEnd(int turn) => _host(0x85, utf8.encode('{"turn":$turn}'));
Uint8List _about(String pane) => _host(0x87, utf8.encode('{"pane":"$pane"}'));
Uint8List _audio(Uint8List pcm) => _host(0x84, pcm);

/// Reads the phone's frames the way the host does.
final class PhoneReader {
  final _buffer = BytesBuilder(copy: false);
  Uint8List _pending = Uint8List(0);

  List<PhoneFrame> add(List<int> bytes) {
    _buffer.add(_pending);
    _buffer.add(bytes);
    var data = _buffer.takeBytes();
    final frames = <PhoneFrame>[];
    while (data.length >= 5) {
      final length = ByteData.sublistView(data).getUint32(1);
      if (data.length < 5 + length) break;
      frames.add(_decode(data[0], Uint8List.sublistView(data, 5, 5 + length)));
      data = Uint8List.sublistView(data, 5 + length);
    }
    _pending = Uint8List.fromList(data);
    return frames;
  }

  static PhoneFrame _decode(int kind, Uint8List payload) => switch (kind) {
        0x01 => PhoneHello(_field(payload, 'device')),
        0x02 => const SpeechStart(),
        0x03 => PhoneAudio(Uint8List.fromList(payload)),
        0x04 => const SpeechEnd(),
        0x05 => const BargeIn(),
        0x06 => const Bye(),
        _ => throw StateError('the phone sent 0x${kind.toRadixString(16)}'),
      };

  static String _field(Uint8List payload, String key) {
    final value = jsonDecode(utf8.decode(payload));
    if (value is! Map<String, Object?>) throw StateError('a control frame is not an object');
    final field = value[key];
    if (field is! String) throw StateError('`$key` is not a string');
    return field;
  }
}

/// The voice server, on a real loopback port: it answers hello (or refuses),
/// and drops a connection that says anything else first.
final class FakeHost {
  FakeHost._(this._server) {
    _server.listen(_accept, onError: (Object _) {});
  }

  static Future<FakeHost> start({bool ready = true, bool refuse = false}) async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final host = FakeHost._(server);
    if (refuse) host.answer = _refusedFrame();
    if (ready) host.answer = _readyFrame();
    return host;
  }

  final ServerSocket _server;
  List<int>? answer;
  final sockets = <Socket>[];
  final hellos = <String>[];
  final frames = <PhoneFrame>[];
  int accepted = 0;
  bool garbage = false;

  int get port => _server.port;

  void _accept(Socket socket) {
    accepted++;
    sockets.add(socket);
    final reader = PhoneReader();
    var heardHello = false;
    socket.listen(
      (bytes) {
        for (final frame in reader.add(bytes)) {
          if (frame is! PhoneHello) {
            if (!heardHello) {
              garbage = true;
              socket.destroy();
              return;
            }
            frames.add(frame);
            continue;
          }
          heardHello = true;
          hellos.add(frame.device);
          final answer = this.answer;
          if (answer != null) socket.add(answer);
        }
      },
      onError: (Object _) {},
      onDone: () {},
    );
  }

  void send(List<int> bytes) {
    for (final socket in sockets) {
      socket.add(bytes);
    }
  }

  Future<void> drop() async {
    for (final socket in List.of(sockets)) {
      socket.destroy();
    }
    sockets.clear();
  }

  Future<void> close() async {
    await drop();
    await _server.close();
  }
}

final class FakePlatform implements VoicePlatform {
  final calls = <String>[];
  final played = <Uint8List>[];
  final _stops = StreamController<void>.broadcast();
  int pendingMs = 0;
  bool failStart = false;

  @override
  Future<void> start() async {
    calls.add('start');
    if (failStart) throw const _Boom();
  }

  @override
  Future<void> stop() async {
    calls.add('stop');
    played.clear();
    pendingMs = 0;
  }

  @override
  Future<void> play(Uint8List pcm) async {
    calls.add('play');
    played.add(pcm);
    pendingMs += 20;
  }

  @override
  Future<void> flush() async {
    calls.add('flush');
    played.clear();
    pendingMs = 0;
  }

  @override
  Future<int> pending() async => pendingMs;

  @override
  Stream<void> get stopTaps => _stops.stream;

  void tapStop() => _stops.add(null);

  Future<void> dispose() => _stops.close();
}

final class _Boom implements Exception {
  const _Boom();
}

final class FakeMic implements VoiceMic {
  bool allowed = true;
  bool listening = false;
  Completer<void>? hold;
  void Function(Uint8List pcm)? _onChunk;

  @override
  Future<bool> hasPermission() async {
    final gate = hold;
    if (gate != null) await gate.future;
    return allowed;
  }

  @override
  Future<void> open(void Function(Uint8List pcm) onChunk) async {
    _onChunk = onChunk;
    listening = true;
  }

  @override
  Future<void> close() async {
    listening = false;
    _onChunk = null;
  }

  void feed(Uint8List pcm) {
    final onChunk = _onChunk;
    if (onChunk == null) throw StateError('the mic is closed');
    onChunk(pcm);
  }
}

/// Speech is loud, silence is quiet: enough to test the loop around a VAD.
final class LoudnessDetector implements SpeechDetector {
  LoudnessDetector({this.windowSize = 512});

  @override
  final int windowSize;

  bool _speech = false;

  @override
  bool get speech => _speech;

  @override
  void accept(Float32List samples) {
    var sum = 0.0;
    for (var i = 0; i < samples.length; i++) {
      sum += samples[i] * samples[i];
    }
    _speech = math.sqrt(sum / samples.length) > 0.1;
  }

  @override
  void reset() => _speech = false;

  @override
  void close() {}
}

VoiceEngine _engine(
  FakeHost host, {
  FakePlatform? platform,
  FakeMic? mic,
  SpeechDetector? detector,
  Duration readyTimeout = const Duration(seconds: 10),
  Duration linkBudget = const Duration(seconds: 30),
  List<Duration> retryDelays = const [Duration(milliseconds: 20)],
}) =>
    VoiceEngine(
      connect: () => Socket.connect(InternetAddress.loopbackIPv4, host.port),
      platform: platform ?? FakePlatform(),
      mic: mic ?? FakeMic(),
      detector: () async => detector ?? LoudnessDetector(),
      device: 'pixel-7',
      readyTimeout: readyTimeout,
      linkBudget: linkBudget,
      levelTick: const Duration(milliseconds: 10),
      retryDelays: retryDelays,
    );

Future<void> _until(bool Function() condition, {String? reason}) async {
  final deadline = DateTime.now().add(const Duration(seconds: 5));
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) fail('timed out${reason == null ? '' : ': $reason'}');
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

Future<void> _settle([Duration duration = const Duration(milliseconds: 100)]) =>
    Future<void>.delayed(duration);

void main() {
  test('a tap opens the service, says hello and waits for ready', () async {
    final host = await FakeHost.start();
    final platform = FakePlatform();
    final mic = FakeMic();
    final engine = _engine(host, platform: platform, mic: mic);

    await engine.turnOn();

    expect(engine.phase, VoicePhase.on);
    expect(platform.calls, ['start']);
    expect(host.hellos, ['pixel-7']);
    expect(host.garbage, isFalse, reason: 'hello goes first on the stream');
    expect(mic.listening, isTrue);
    expect(engine.stopped, isNull);

    engine.dispose();
    await platform.dispose();
    await host.close();
  });

  test('a mic permission that is refused never opens the link', () async {
    final host = await FakeHost.start();
    final platform = FakePlatform();
    final mic = FakeMic()..allowed = false;
    final engine = _engine(host, platform: platform, mic: mic);

    await engine.turnOn();

    expect(engine.phase, VoicePhase.off);
    expect(engine.stopped, VoiceStop.micBlocked);
    expect(host.accepted, 0);
    expect(platform.calls.where((call) => call == 'start'), isEmpty);
    expect(mic.listening, isFalse);

    engine.dispose();
    await platform.dispose();
    await host.close();
  });

  test('a host that refuses turns voice off as refused', () async {
    final host = await FakeHost.start(ready: false, refuse: true);
    final platform = FakePlatform();
    final engine = _engine(host, platform: platform);

    await engine.turnOn();

    expect(engine.phase, VoicePhase.off);
    expect(engine.stopped, VoiceStop.refused);
    expect(platform.calls, contains('stop'));

    engine.dispose();
    await platform.dispose();
    await host.close();
  });

  test('a host that never answers turns voice off as unreachable', () async {
    final host = await FakeHost.start(ready: false);
    final platform = FakePlatform();
    final engine = _engine(host, platform: platform, readyTimeout: const Duration(milliseconds: 150));

    await engine.turnOn();

    expect(engine.phase, VoicePhase.off);
    expect(engine.stopped, VoiceStop.unreachable);

    engine.dispose();
    await platform.dispose();
    await host.close();
  });

  test('speech goes out as 20 ms frames between start and end', () async {
    final host = await FakeHost.start();
    final platform = FakePlatform();
    final mic = FakeMic();
    final engine = _engine(host, platform: platform, mic: mic);
    await engine.turnOn();

    mic.feed(_silence(300));
    await _settle(const Duration(milliseconds: 40));
    expect(host.frames, isEmpty, reason: 'silence costs nothing on the link');

    mic.feed(_silence(200));
    mic.feed(_speech(300));
    mic.feed(_silence(400));

    await _until(() => host.frames.whereType<SpeechEnd>().isNotEmpty);
    final kinds = [for (final frame in host.frames) frame.runtimeType];
    expect(kinds.first, SpeechStart);
    expect(kinds.last, SpeechEnd);
    expect(kinds.where((kind) => kind == SpeechStart).length, 1);

    final audio = host.frames.whereType<PhoneAudio>().toList();
    expect(audio, isNotEmpty);
    expect(audio.every((frame) => frame.pcm.length == 640), isTrue, reason: 'one 20 ms frame each');
    expect(audio.length, greaterThan(15), reason: 'the speech and its pre-roll');
    expect(pcmLevel(audio.first.pcm), lessThan(0.1), reason: 'the pre-roll is the silence before it');
    expect(audio.any((frame) => pcmLevel(frame.pcm) > 0.3), isTrue, reason: 'the speech is in there');

    await _until(() => engine.phase == VoicePhase.on);
    expect(engine.stopped, isNull);

    engine.dispose();
    await platform.dispose();
    await host.close();
  });

  test('talking over the answer barges in and drops the playback', () async {
    final host = await FakeHost.start();
    final platform = FakePlatform();
    final mic = FakeMic();
    final engine = _engine(host, platform: platform, mic: mic);
    await engine.turnOn();

    host.send(_about('w1:p2'));
    host.send(_sayStart(1));
    host.send(_audio(Uint8List(960)));
    await _until(() => engine.phase == VoicePhase.speaking);
    expect(engine.about, 'w1:p2');

    mic.feed(_speech(300));

    await _until(() => host.frames.whereType<BargeIn>().isNotEmpty);
    await _until(() => host.frames.whereType<SpeechStart>().isNotEmpty);
    final kinds = [for (final frame in host.frames) frame.runtimeType];
    expect(kinds.indexOf(BargeIn), lessThan(kinds.indexOf(SpeechStart)));
    expect(platform.calls, contains('flush'));
    expect(engine.about, isNull);
    expect(engine.phase, VoicePhase.listening);

    engine.dispose();
    await platform.dispose();
    await host.close();
  });

  test('speaking lasts until the playback drains, then about clears', () async {
    final host = await FakeHost.start();
    final platform = FakePlatform();
    final engine = _engine(host, platform: platform);
    await engine.turnOn();

    host.send(_about('w1:p2'));
    host.send(_thinking());
    host.send(_sayStart(2));
    host.send(_audio(Uint8List(960)));
    await _until(() => platform.played.length == 1);
    host.send(_sayEnd(2));

    await _until(() => engine.phase == VoicePhase.speaking);
    await _settle(const Duration(milliseconds: 60));
    expect(engine.phase, VoicePhase.speaking, reason: 'the buffer is still playing');
    expect(engine.about, 'w1:p2');

    platform.pendingMs = 0;
    await _until(() => engine.phase == VoicePhase.on);
    expect(engine.about, isNull);

    engine.dispose();
    await platform.dispose();
    await host.close();
  });

  test('the notification Stop turns voice off as notification', () async {
    final host = await FakeHost.start();
    final platform = FakePlatform();
    final engine = _engine(host, platform: platform);
    await engine.turnOn();

    platform.tapStop();

    await _until(() => engine.phase == VoicePhase.off);
    expect(engine.stopped, VoiceStop.notification);
    await _until(() => host.frames.whereType<Bye>().isNotEmpty, reason: 'bye says the session ended');
    expect(platform.calls.last, 'stop');

    engine.dispose();
    await platform.dispose();
    await host.close();
  });

  test('a glyph tap turns voice off without a stop reason', () async {
    final host = await FakeHost.start();
    final platform = FakePlatform();
    final mic = FakeMic();
    final engine = _engine(host, platform: platform, mic: mic);
    await engine.turnOn();

    await engine.turnOff();

    expect(engine.phase, VoicePhase.off);
    expect(engine.stopped, isNull);
    expect(mic.listening, isFalse);
    expect(platform.calls.last, 'stop');
    await _until(() => host.frames.whereType<Bye>().isNotEmpty);

    engine.dispose();
    await platform.dispose();
    await host.close();
  });

  test('a second tap while on opens nothing', () async {
    final host = await FakeHost.start();
    final platform = FakePlatform();
    final engine = _engine(host, platform: platform);
    await Future.wait([engine.turnOn(), engine.turnOn()]);
    await engine.turnOn();

    expect(engine.phase, VoicePhase.on);
    expect(host.accepted, 1);
    expect(platform.calls.where((call) => call == 'start').length, 1);

    engine.dispose();
    await platform.dispose();
    await host.close();
  });

  test('a dropped link reconnects with voice still on', () async {
    final host = await FakeHost.start();
    final platform = FakePlatform();
    final engine = _engine(host, platform: platform);
    await engine.turnOn();
    final phases = <VoicePhase>[];
    engine.addListener(() => phases.add(engine.phase));
    host.send(_about('w1:p2'));

    await host.drop();

    await _until(() => host.accepted == 2, reason: 'the engine reconnects');
    await _until(() => host.hellos.length == 2);
    await _until(() => engine.phase == VoicePhase.on);
    expect(phases, isNot(contains(VoicePhase.off)));
    expect(engine.about, isNull);

    engine.dispose();
    await platform.dispose();
    await host.close();
  });

  test('a link that never comes back turns voice off as unreachable', () async {
    final host = await FakeHost.start();
    final platform = FakePlatform();
    final engine = _engine(host, platform: platform, linkBudget: const Duration(milliseconds: 150));
    await engine.turnOn();

    await host.close();

    await _until(() => engine.phase == VoicePhase.off);
    expect(engine.stopped, VoiceStop.unreachable);
    expect(platform.calls.last, 'stop');

    engine.dispose();
    await platform.dispose();
  });

  test('a frame the phone cannot read reopens the link', () async {
    final host = await FakeHost.start();
    final platform = FakePlatform();
    final engine = _engine(host, platform: platform);
    await engine.turnOn();

    host.send(const SpeechEnd().encode());

    await _until(() => host.accepted == 2, reason: 'the stream broke, so the link is retried');
    await _until(() => engine.phase == VoicePhase.on);
    expect(engine.stopped, isNull);

    engine.dispose();
    await platform.dispose();
    await host.close();
  });

  test('a tap off while the boot waits for the mic stops the boot', () async {
    final host = await FakeHost.start();
    final platform = FakePlatform();
    final mic = FakeMic()..hold = Completer<void>();
    final engine = _engine(host, platform: platform, mic: mic);
    final opening = engine.turnOn();
    await _settle(const Duration(milliseconds: 20));
    expect(engine.phase, VoicePhase.starting);

    await engine.turnOff();
    mic.hold!.complete();
    await opening;
    await _settle(const Duration(milliseconds: 40));

    expect(engine.phase, VoicePhase.off);
    expect(engine.stopped, isNull);
    expect(host.accepted, 0);
    expect(platform.calls.where((call) => call == 'start'), isEmpty);

    engine.dispose();
    await platform.dispose();
    await host.close();
  });

  test('the level follows the mic while listening and the playback while speaking', () async {
    final host = await FakeHost.start();
    final platform = FakePlatform();
    final mic = FakeMic();
    final engine = _engine(host, platform: platform, mic: mic);
    await engine.turnOn();

    mic.feed(_speech(200));
    await _until(() => engine.level.value > 0.3);
    expect(engine.phase, VoicePhase.listening);

    mic.feed(_silence(400));
    await _until(() => engine.phase == VoicePhase.on);
    await _until(() => engine.level.value == 0);

    final spoken = _speech(20);
    host.send(_sayStart(3));
    host.send(_audio(spoken));
    await _until(() => engine.phase == VoicePhase.speaking);
    await _until(() => engine.level.value > 0.2);
    expect(engine.level.value, closeTo(pcmLevel(spoken), 0.1));

    engine.dispose();
    await platform.dispose();
    await host.close();
  });

  test('the host thinking puts the band to working until the answer starts', () async {
    final host = await FakeHost.start();
    final platform = FakePlatform();
    final engine = _engine(host, platform: platform);
    await engine.turnOn();
    final phases = <VoicePhase>[];
    engine.addListener(() => phases.add(engine.phase));

    host.send(_thinking());

    await _until(() => engine.phase == VoicePhase.working);
    expect(phases, contains(VoicePhase.working), reason: 'Home has to redraw the band');
    expect(engine.level.value, 0, reason: 'working draws a crest, not the mic');
    expect(engine.about, isNull);

    host.send(_sayStart(1));
    await _until(() => engine.phase == VoicePhase.speaking);

    engine.dispose();
    await platform.dispose();
    await host.close();
  });

  test('talking while the host thinks reads listening and returns to working', () async {
    final host = await FakeHost.start();
    final platform = FakePlatform();
    final mic = FakeMic();
    final engine = _engine(host, platform: platform, mic: mic);
    await engine.turnOn();

    host.send(_thinking());
    await _until(() => engine.phase == VoicePhase.working);

    mic.feed(_speech(300));
    await _until(() => engine.phase == VoicePhase.listening);
    mic.feed(_silence(600));
    await _until(() => engine.phase == VoicePhase.working, reason: 'the host may still answer');
    expect(engine.level.value, 0);

    engine.dispose();
    await platform.dispose();
    await host.close();
  });

  test('a level left from the answer falls to zero when working takes over', () async {
    final host = await FakeHost.start();
    final platform = FakePlatform();
    final engine = _engine(host, platform: platform);
    await engine.turnOn();

    host.send(_sayStart(2));
    host.send(_audio(_speech(20)));
    await _until(() => engine.phase == VoicePhase.speaking);
    await _until(() => engine.level.value > 0.2);

    host.send(_thinking());
    host.send(_sayEnd(2));
    platform.pendingMs = 0;

    await _until(() => engine.phase == VoicePhase.working);
    await _until(() => engine.level.value == 0, reason: 'the crest is drawn, not the playhead');

    engine.dispose();
    await platform.dispose();
    await host.close();
  });
}
