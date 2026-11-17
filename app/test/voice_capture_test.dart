import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:agent_terminal/state/settings.dart';
import 'package:agent_terminal/voice/voice_capture.dart';
import 'package:agent_terminal/voice/voice_engine.dart';
import 'package:agent_terminal/voice/voice_platform.dart';
import 'package:agent_terminal/voice/voice_session.dart';
import 'package:flutter_test/flutter_test.dart';

Uint8List _silence(int ms) => Uint8List(ms * 32);

Uint8List _speech(int ms) {
  final count = ms * 16;
  final out = Uint8List(count * 2);
  final data = ByteData.sublistView(out);
  for (var i = 0; i < count; i++) {
    data.setInt16(i * 2, (math.sin(i * 0.4) * 0.5 * 32767).round(), Endian.little);
  }
  return out;
}

Uint8List _frame(int kind, List<int> payload) {
  final out = Uint8List(5 + payload.length)..[0] = kind;
  ByteData.sublistView(out).setUint32(1, payload.length);
  out.setRange(5, out.length, payload);
  return out;
}

/// A host on a loopback port that records, or does not: it answers a hello
/// that asks for a recording with `capturing` and `ready`, and stores uploads.
final class RecordingHost {
  RecordingHost._(this._server) {
    _server.listen(_accept, onError: (Object _) {});
  }

  static Future<RecordingHost> start({bool records = true}) async =>
      RecordingHost._(await ServerSocket.bind(InternetAddress.loopbackIPv4, 0))..records = records;

  final ServerSocket _server;
  bool records = true;
  final hellos = <Map<String, Object?>>[];
  final stored = <String, Uint8List>{};
  int audioFrames = 0;

  int get port => _server.port;

  void _accept(Socket socket) {
    var pending = Uint8List(0);
    String? name;
    final file = BytesBuilder();
    socket.listen(
      (bytes) {
        var data = Uint8List.fromList([...pending, ...bytes]);
        while (data.length >= 5) {
          final length = ByteData.sublistView(data).getUint32(1);
          if (data.length < 5 + length) break;
          final payload = Uint8List.sublistView(data, 5, 5 + length);
          switch (data[0]) {
            case 0x01:
              final hello = jsonDecode(utf8.decode(payload)) as Map<String, Object?>;
              hellos.add(hello);
              if (records && hello['capture'] == true) socket.add(_frame(0x88, utf8.encode('{"session":"cap-7"}')));
              socket.add(_frame(0x81, const []));
            case 0x03:
              audioFrames++;
            case 0x07:
              final head = jsonDecode(utf8.decode(payload)) as Map<String, Object?>;
              name = '${head['session']}/${head['name']}';
            case 0x08:
              file.add(payload);
            case 0x09:
              final bytes = file.takeBytes();
              final key = name;
              if (key != null) stored[key] = bytes;
              socket.add(_frame(0x89, utf8.encode(jsonEncode({'name': key?.split('/').last, 'bytes': bytes.length}))));
          }
          data = Uint8List.sublistView(data, 5 + length);
        }
        pending = Uint8List.fromList(data);
      },
      onError: (Object _) {},
    );
  }

  Future<void> close() => _server.close();
}

final class _Platform implements VoicePlatform {
  final _events = StreamController<VoicePlatformEvent>.broadcast();

  @override
  Future<void> start() async => Future<void>.microtask(() => _events.add(const VoiceStarted()));

  @override
  Future<void> stop() async {}

  @override
  Future<void> play(Uint8List pcm) async {}

  @override
  Future<void> flush() async {}

  @override
  Future<int> pending() async => 0;

  @override
  Stream<VoicePlatformEvent> get events => _events.stream;
}

final class _Mic implements VoiceMic {
  void Function(Uint8List pcm)? _onChunk;

  @override
  Future<bool> hasPermission() async => true;

  @override
  Future<void> open(void Function(Uint8List pcm) onChunk, {void Function()? onLost}) async => _onChunk = onChunk;

  @override
  Future<void> close() async => _onChunk = null;

  void feed(Uint8List pcm) => _onChunk?.call(pcm);
}

final class _Loudness implements SpeechDetector {
  bool _speech = false;

  @override
  int get windowSize => 512;

  @override
  bool get speech => _speech;

  @override
  void accept(Float32List samples) {
    var sum = 0.0;
    for (final sample in samples) {
      sum += sample * sample;
    }
    _speech = math.sqrt(sum / samples.length) > 0.1;
  }

  @override
  void reset() => _speech = false;

  @override
  void close() {}
}

/// Writes a marker where the twin stream would go, and counts the calls.
final class _Probe implements AudioProbe {
  final calls = <String>[];

  @override
  Future<String> start(String rawPath) async {
    calls.add('start');
    await File(rawPath).writeAsBytes([1, 2, 3, 4]);
    return '{"opened":true,"source":"unprocessed"}';
  }

  @override
  Future<String> stop() async {
    calls.add('stop');
    return '{"frames":2}';
  }

  @override
  Future<String> info() async => '{"mode":3}';
}

Future<void> _until(bool Function() condition) async {
  final deadline = DateTime.now().add(const Duration(seconds: 5));
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) fail('timed out');
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

List<Map<String, Object?>> _events(String text) =>
    [for (final line in const LineSplitter().convert(text)) jsonDecode(line) as Map<String, Object?>];

void main() {
  late Directory root;
  late bool armed;
  late CaptureSpool spool;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('voice-capture-test');
    armed = true;
    spool = CaptureSpool(
      root: () async => root,
      armed: () => (on: armed, raw: true),
    );
  });

  tearDown(() async {
    if (await root.exists()) await root.delete(recursive: true);
  });

  VoiceEngine engine(RecordingHost live, RecordingHost recorder, _Mic mic, _Probe probe) => VoiceEngine(
        connect: VoiceConnect(
          () => Socket.connect(InternetAddress.loopbackIPv4, live.port),
          openCapture: () => Socket.connect(InternetAddress.loopbackIPv4, recorder.port),
        ),
        platform: _Platform(),
        mic: mic,
        detector: () async => _Loudness(),
        device: 'pixel-7',
        arm: spool,
        probe: probe,
        micPatience: Duration.zero,
        levelTick: const Duration(milliseconds: 10),
      );

  test('an armed session is recorded whole, on the recording host only, and uploaded after', () async {
    final live = await RecordingHost.start(records: false);
    final recorder = await RecordingHost.start();
    final mic = _Mic();
    final probe = _Probe();
    final voice = engine(live, recorder, mic, probe);

    await voice.turnOn();
    expect(voice.phase, VoicePhase.on);
    expect(live.hellos, isEmpty, reason: 'a recorded session never reaches the live fleet');
    expect(recorder.hellos.single['capture'], true);
    expect(armed, isTrue, reason: 'recording stays on until it is turned off');

    final fed = [_silence(300), _speech(400), _silence(300)];
    fed.forEach(mic.feed);
    await _until(() => recorder.audioFrames > 0);
    await voice.turnOff();
    await _until(() => spool.status.value.waiting == 1);

    final dir = (await root.list().toList()).single as Directory;
    expect(await File('${dir.path}/session').readAsString(), 'cap-7');
    expect(await File('${dir.path}/mic.pcm').length(), fed.fold<int>(0, (sum, chunk) => sum + chunk.length),
        reason: 'the mic is kept whole, silence included');
    final events = _events(await File('${dir.path}/phone.jsonl').readAsString());
    final kinds = [for (final event in events) event['k']];
    expect(kinds.first, 'begin');
    expect(kinds, containsAllInOrder(['host', 'raw', 'audio', 'feed', 'segment_start', 'segment_end', 'raw_stop', 'stop', 'end']));
    final feed = events.firstWhere((event) => event['k'] == 'feed');
    expect(feed['mic'], 0, reason: 'the detector saw the stream from its first sample');
    final start = events.firstWhere((event) => event['k'] == 'segment_start');
    final end = events.firstWhere((event) => event['k'] == 'segment_end');
    // 300 ms of silence is blocks 0 to 14. The first window with speech in it
    // (samples 4608 to 5120) is whole once block 15 arrives, and everything
    // heard so far goes with it: the preroll holds 25 blocks, here 16.
    expect(start['preroll'], 16);
    expect(start['block'], 0);
    expect(start['barge'], false);
    expect((end['block']! as int) - (start['block']! as int), recorder.audioFrames, reason: 'the blocks noted are the frames sent');
    expect(probe.calls, ['start', 'stop']);

    await spool.upload(() => Socket.connect(InternetAddress.loopbackIPv4, recorder.port));
    expect(spool.status.value.waiting, 0);
    expect(spool.status.value.failed, isNull);
    expect(recorder.stored.keys, unorderedEquals(['cap-7/phone.jsonl', 'cap-7/mic.pcm', 'cap-7/raw.pcm']));
    expect(recorder.stored['cap-7/raw.pcm'], [1, 2, 3, 4]);
    expect(recorder.stored['cap-7/mic.pcm']!.length, fed.fold<int>(0, (sum, chunk) => sum + chunk.length));
    expect(await root.list().toList(), isEmpty, reason: 'the phone keeps nothing the host holds');

    voice.dispose();
    await live.close();
    await recorder.close();
  });

  test('an armed session does not start on a host that records nothing', () async {
    final live = await RecordingHost.start(records: false);
    final deaf = await RecordingHost.start(records: false);
    final probe = _Probe();
    final voice = engine(live, deaf, _Mic(), probe);

    await voice.turnOn();

    expect(voice.phase, VoicePhase.off);
    expect(voice.stopped, VoiceStop.refused);
    expect(probe.calls, isEmpty);
    await spool.refresh();
    expect(spool.status.value.waiting, 0);
    expect(await root.list().toList(), isEmpty, reason: 'nothing recorded stays on the phone');

    voice.dispose();
    await live.close();
    await deaf.close();
  });

  test('a session that was not armed records nothing and goes to the live host', () async {
    armed = false;
    final live = await RecordingHost.start(records: false);
    final recorder = await RecordingHost.start();
    final mic = _Mic();
    final probe = _Probe();
    final voice = engine(live, recorder, mic, probe);

    await voice.turnOn();
    mic.feed(_speech(200));
    await voice.turnOff();

    expect(live.hellos.single.containsKey('capture'), isFalse, reason: 'the hello older hosts know');
    expect(recorder.hellos, isEmpty);
    expect(probe.calls, isEmpty);
    expect(await root.exists() ? await root.list().toList() : const <FileSystemEntity>[], isEmpty);

    voice.dispose();
    await live.close();
    await recorder.close();
  });

  test('an upload the host cannot take leaves the recording on the phone', () async {
    final dir = Directory('${root.path}/rec-1');
    await dir.create();
    await File('${dir.path}/session').writeAsString('cap-7');
    await File('${dir.path}/phone.jsonl').writeAsString('{}\n');

    await spool.upload(() => Socket.connect(InternetAddress.loopbackIPv4, 1));

    expect(spool.status.value.waiting, 1);
    expect(spool.status.value.failed, 'the host was not reached');
    expect(spool.status.value.line, '1 recording waiting · the host was not reached');
    expect(await File('${dir.path}/phone.jsonl').exists(), isTrue);
  });

  test('the arm and the twin survive a restart as settings', () {
    const settings = Settings(captureArmed: true, captureRaw: false);
    final read = Settings.fromJson(jsonDecode(jsonEncode(settings.toJson())) as Map<String, Object?>);
    expect(read.captureArmed, isTrue);
    expect(read.captureRaw, isFalse);
    expect(Settings.fromJson(const {}).captureArmed, isFalse, reason: 'never armed by default');
    expect(Settings.fromJson(const {}).captureRaw, isTrue);
  });
}
