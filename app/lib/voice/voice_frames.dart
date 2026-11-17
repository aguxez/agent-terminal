/// The voice conductor's audio stream (decision AS), the Dart mirror of
/// `crates/voice/src/audio/frame.rs`: one TCP connection through the link's
/// forward to the host's port 7463, length-prefixed frames both ways.
///
/// A frame is one byte of kind, a big-endian u32 payload length and the
/// payload: JSON for control frames that carry fields, raw audio otherwise.
library;

import 'dart:convert';
import 'dart:typed_data';

/// The host's audio port, reached through `OsewaLink.forward('localhost', …)`.
const voicePort = 7463;

/// The audio port of the host Miguel starts to record a session
/// (`redil-voice serve --capture-dir`), never the deployed one: a recorded
/// session talks to a scratch fleet, so its test sentences close nothing real.
const voiceCapturePort = 27463;

const voiceProto = 1;

/// Microphone audio: 16 kHz mono, 20 ms frames.
const micRate = 16000;

/// The conductor's voice: 24 kHz mono, 20 ms frames.
const speakerRate = 24000;

/// No frame is near this; past it the stream is broken, not big.
const maxPayload = 64 * 1024;

/// The phone sends signed 16-bit little-endian PCM: 640 bytes per 20 ms frame
/// from the mic, 960 per frame from the host. Opus is the host's other codec;
/// the app does not use it (minSdk 26 has no Opus encoder).
const voiceCodec = 'pcm16';

/// phone → host.
sealed class PhoneFrame {
  const PhoneFrame();

  Uint8List encode() => switch (this) {
        PhoneHello(:final device, :final capture) => _frame(
            0x01,
            utf8.encode(jsonEncode({'proto': voiceProto, 'device': device, 'codec': voiceCodec, if (capture) 'capture': true})),
          ),
        SpeechStart() => _frame(0x02, const []),
        PhoneAudio(:final pcm) => _frame(0x03, pcm),
        SpeechEnd() => _frame(0x04, const []),
        BargeIn() => _frame(0x05, const []),
        Bye() => _frame(0x06, const []),
        UploadHead(:final session, :final name, :final bytes) => _frame(
            0x07,
            utf8.encode(jsonEncode({'proto': voiceProto, 'session': session, 'name': name, 'bytes': bytes})),
          ),
        UploadData(:final bytes) => _frame(0x08, bytes),
        UploadEnd() => _frame(0x09, const []),
      };
}

final class PhoneHello extends PhoneFrame {
  const PhoneHello(this.device, {this.capture = false});

  /// The paired device's label, for the host's log only.
  final String device;

  /// This session was armed for recording; a host that records answers
  /// [HostCapturing] before [HostReady].
  final bool capture;
}

/// The phone's VAD heard speech start; audio follows.
final class SpeechStart extends PhoneFrame {
  const SpeechStart();
}

/// One 20 ms frame of 16 kHz PCM16.
final class PhoneAudio extends PhoneFrame {
  const PhoneAudio(this.pcm);
  final Uint8List pcm;
}

/// The segment is over: the host transcribes it.
final class SpeechEnd extends PhoneFrame {
  const SpeechEnd();
}

/// Miguel started talking over the answer: the host stops speaking now, and
/// the phone drops what it has buffered.
final class BargeIn extends PhoneFrame {
  const BargeIn();
}

/// Voice is off.
final class Bye extends PhoneFrame {
  const Bye();
}

/// First frame of a connection that carries one recorded file, not a voice
/// session: [UploadData] frames and one [UploadEnd] follow.
final class UploadHead extends PhoneFrame {
  const UploadHead({required this.session, required this.name, required this.bytes});
  final String session;
  final String name;
  final int bytes;
}

final class UploadData extends PhoneFrame {
  const UploadData(this.bytes);
  final Uint8List bytes;
}

final class UploadEnd extends PhoneFrame {
  const UploadEnd();
}

/// host → phone.
sealed class HostFrame {
  const HostFrame();
}

/// Models loaded and the fleet connected: voice is on.
final class HostReady extends HostFrame {
  const HostReady();
}

/// A turn started; an answer is coming.
final class HostThinking extends HostFrame {
  const HostThinking();
}

/// A run of speech starts. [turn] counts runs within the connection.
final class SayStart extends HostFrame {
  const SayStart(this.turn);
  final int turn;
}

/// One 20 ms frame of 24 kHz PCM16. Sent as soon as it is made, not paced:
/// the phone buffers and plays.
final class HostAudio extends HostFrame {
  const HostAudio(this.pcm);
  final Uint8List pcm;
}

/// No more audio for this run. Playback may still be going on.
final class SayEnd extends HostFrame {
  const SayEnd(this.turn);
  final int turn;
}

final class HostError extends HostFrame {
  const HostError(this.reason);
  final String reason;
}

/// What is said now is about this pane: its row takes the light (AE).
final class About extends HostFrame {
  const About(this.pane);
  final String pane;
}

/// The host records this session, under [session].
final class HostCapturing extends HostFrame {
  const HostCapturing(this.session);
  final String session;
}

/// An uploaded file is on the host's disk, [bytes] long.
final class HostStored extends HostFrame {
  const HostStored(this.name, this.bytes);
  final String name;
  final int bytes;
}

final class FrameError implements Exception {
  const FrameError(this.message);
  final String message;
  @override
  String toString() => 'FrameError: $message';
}

Uint8List _frame(int kind, List<int> payload) {
  final out = Uint8List(5 + payload.length);
  out[0] = kind;
  ByteData.sublistView(out).setUint32(1, payload.length);
  out.setRange(5, out.length, payload);
  return out;
}

/// Cuts a byte stream from the host into frames, however the reads split it.
final class HostFrameReader {
  final _buf = BytesBuilder(copy: false);
  Uint8List _pending = Uint8List(0);

  /// Adds bytes read from the socket and returns the frames they complete.
  /// Throws [FrameError] on a frame the phone can't read; the connection is
  /// then broken and should be closed.
  List<HostFrame> add(List<int> bytes) {
    _buf.add(_pending);
    _buf.add(bytes);
    var data = _buf.takeBytes();
    final frames = <HostFrame>[];
    while (data.length >= 5) {
      final len = ByteData.sublistView(data).getUint32(1);
      if (len > maxPayload) throw FrameError('a $len-byte frame is over the limit');
      if (data.length < 5 + len) break;
      frames.add(_decode(data[0], Uint8List.sublistView(data, 5, 5 + len)));
      data = Uint8List.sublistView(data, 5 + len);
    }
    _pending = Uint8List.fromList(data);
    return frames;
  }

  static HostFrame _decode(int kind, Uint8List payload) => switch (kind) {
        0x81 => const HostReady(),
        0x82 => const HostThinking(),
        0x83 => SayStart(_int(payload, 'turn')),
        0x84 => HostAudio(Uint8List.fromList(payload)),
        0x85 => SayEnd(_int(payload, 'turn')),
        0x86 => HostError(_string(payload, 'reason')),
        0x87 => About(_string(payload, 'pane')),
        0x88 => HostCapturing(_string(payload, 'session')),
        0x89 => HostStored(_string(payload, 'name'), _int(payload, 'bytes')),
        _ => throw FrameError('frame kind 0x${kind.toRadixString(16)} is not one the phone reads'),
      };

  static Map<String, Object?> _json(Uint8List payload) {
    final value = jsonDecode(utf8.decode(payload));
    if (value is! Map<String, Object?>) throw const FrameError('a control frame is not a JSON object');
    return value;
  }

  static int _int(Uint8List payload, String key) {
    final value = _json(payload)[key];
    if (value is! int) throw FrameError('`$key` is not an integer');
    return value;
  }

  static String _string(Uint8List payload, String key) {
    final value = _json(payload)[key];
    if (value is! String) throw FrameError('`$key` is not a string');
    return value;
  }
}
