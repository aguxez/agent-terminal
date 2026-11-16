import 'dart:convert';
import 'dart:typed_data';

import 'package:agent_terminal/voice/voice_frames.dart';
import 'package:flutter_test/flutter_test.dart';

Uint8List _host(int kind, List<int> payload) {
  final out = Uint8List(5 + payload.length)..[0] = kind;
  ByteData.sublistView(out).setUint32(1, payload.length);
  out.setRange(5, out.length, payload);
  return out;
}

void main() {
  test('phone frames have the bytes the host reads', () {
    expect(const SpeechEnd().encode(), [0x04, 0, 0, 0, 0]);
    final hello = const PhoneHello('pixel').encode();
    expect(hello[0], 0x01);
    expect(jsonDecode(utf8.decode(hello.sublist(5))), {'proto': 1, 'device': 'pixel', 'codec': 'pcm16'});
    expect(PhoneAudio(Uint8List.fromList([1, 2])).encode(), [0x03, 0, 0, 0, 2, 1, 2]);
  });

  test('host frames read back however the socket splits them', () {
    final bytes = [
      ..._host(0x81, []),
      ..._host(0x87, utf8.encode('{"pane":"w1:p2"}')),
      ..._host(0x83, utf8.encode('{"turn":3}')),
      ..._host(0x84, List.filled(960, 7)),
      ..._host(0x85, utf8.encode('{"turn":3}')),
    ];
    for (final step in [1, 3, 7, 1000, bytes.length]) {
      final reader = HostFrameReader();
      final frames = <HostFrame>[];
      for (var at = 0; at < bytes.length; at += step) {
        frames.addAll(reader.add(bytes.sublist(at, (at + step).clamp(0, bytes.length))));
      }
      expect(frames.map((f) => f.runtimeType), [HostReady, About, SayStart, HostAudio, SayEnd], reason: 'step $step');
      expect((frames[1] as About).pane, 'w1:p2');
      expect((frames[2] as SayStart).turn, 3);
      expect((frames[3] as HostAudio).pcm.length, 960);
    }
  });

  test('a phone frame, a huge frame or a bad field breaks the stream', () {
    expect(() => HostFrameReader().add(const SpeechEnd().encode()), throwsA(isA<FrameError>()));
    expect(() => HostFrameReader().add([0x84, 0xff, 0xff, 0xff, 0xff]), throwsA(isA<FrameError>()));
    expect(() => HostFrameReader().add(_host(0x83, utf8.encode('{"turn":"x"}'))), throwsA(isA<FrameError>()));
  });
}
