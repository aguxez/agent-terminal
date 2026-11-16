/// Voice mode's I/O half: the mic, the VAD, the audio stream and the speaker,
/// wired to [VoiceCore]'s decisions. Home only ever sees a [VoiceSession].
///
/// The connection is one TCP socket to the host's audio port, opened by the
/// caller (the real one forwards `voicePort` over the osewa link), so nothing
/// here depends on the native layer.
library;

import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:record/record.dart';
import 'package:sherpa_onnx/sherpa_onnx.dart' as sherpa;

import 'voice_engine_core.dart';
import 'voice_frames.dart';
import 'voice_platform.dart';
import 'voice_session.dart';

/// Opens the audio stream to the host.
typedef VoiceConnect = Future<Socket> Function();

/// One 20 ms block at the mic rate, in bytes.
const _blockBytes = micRate ~/ 50 * 2;

/// The audio kept before a detected speech start, so the first syllable is
/// not cut. The VAD needs a few windows to decide.
const _prerollBytes = _blockBytes * 10;

/// The level of a quiet room, read as silence.
const _floor = 0.07;

/// The phone's microphone: 16 kHz mono PCM16 little-endian, as it comes.
abstract interface class VoiceMic {
  Future<bool> hasPermission();

  /// Opens the mic and calls [onChunk] until [close].
  Future<void> open(void Function(Uint8List pcm) onChunk);

  /// Closes the mic. Idempotent.
  Future<void> close();
}

/// Catches the start and end of speech in the mic stream.
abstract interface class SpeechDetector {
  /// How many samples the detector wants per [accept], at 16 kHz.
  int get windowSize;

  /// Feeds one window of 16 kHz mono samples in [-1, 1].
  void accept(Float32List samples);

  /// Whether speech is going on now.
  bool get speech;

  /// Forgets everything heard so far.
  void reset();

  void close();
}

/// Voice mode on the phone.
///
/// The mic stays open while voice is on: silence costs nothing on the link
/// because nothing is sent for it.
final class VoiceEngine extends ChangeNotifier implements VoiceSession {
  VoiceEngine({
    required this.connect,
    required this.platform,
    required this.mic,
    required Future<SpeechDetector> Function() detector,
    required this.device,
    this.readyTimeout = const Duration(seconds: 10),
    this.linkBudget = const Duration(seconds: 30),
    this.levelTick = const Duration(milliseconds: 50),
    this.retryDelays = const [
      Duration(milliseconds: 500),
      Duration(seconds: 1),
      Duration(seconds: 2),
      Duration(seconds: 4),
    ],
  }) : _openDetector = detector {
    _stops = platform.stopTaps.listen((_) => unawaited(_stop(VoiceStop.notification)));
  }

  /// The paired device's label, for the host's log.
  final String device;

  /// How long the host has to answer the hello before the start counts as
  /// unreachable.
  final Duration readyTimeout;

  /// How long the link may stay down before voice goes off.
  final Duration linkBudget;

  /// How often the playback level and the end of a run are sampled.
  final Duration levelTick;

  /// Opens the audio stream; the caller forwards the host's audio port.
  final VoiceConnect connect;

  final VoicePlatform platform;
  final VoiceMic mic;

  /// How long to wait between attempts to reopen a dropped link.
  final List<Duration> retryDelays;

  final Future<SpeechDetector> Function() _openDetector;

  final VoiceCore _core = VoiceCore();
  final ValueNotifier<double> _level = ValueNotifier<double>(0);

  Socket? _socket;
  StreamSubscription<Uint8List>? _reads;
  HostFrameReader _reader = HostFrameReader();
  Completer<VoiceStop?>? _ready;
  StreamSubscription<void>? _stops;

  /// Null until the first start loads it; kept for the next one.
  SpeechDetector? _detector;
  bool _speech = false;

  /// Mic bytes that are not a whole 20 ms block yet.
  Uint8List _carry = Uint8List(0);

  /// Mic bytes that are not a whole VAD window yet.
  Uint8List _vadCarry = Uint8List(0);

  /// Whole blocks heard before speech was detected.
  final List<Uint8List> _preroll = <Uint8List>[];
  int _prerollLength = 0;

  /// Segment bytes that are not a whole frame yet.
  Uint8List _outCarry = Uint8List(0);

  /// One level per queued 20 ms playback frame, oldest first.
  final List<double> _playLevels = <double>[];

  Timer? _ticker;

  /// Bumped by every turn on or off, so a boot that lost the race stops.
  int _epoch = 0;
  bool _relinking = false;
  bool _disposed = false;

  @override
  VoicePhase get phase => _core.state.phase;

  @override
  ValueListenable<double> get level => _level;

  @override
  String? get about => _core.state.about;

  @override
  VoiceStop? get stopped => _core.state.stopped;

  @override
  Future<void> turnOn() async {
    if (_core.state.running) return;
    final epoch = ++_epoch;
    _emit(const Opened());
    final failure = await _boot(epoch);
    if (epoch != _epoch) return;
    if (failure != null) {
      await _stop(failure);
      return;
    }
    _ticker ??= Timer.periodic(levelTick, (_) => unawaited(_tick()));
  }

  @override
  Future<void> turnOff() => _stop(null);

  Future<VoiceStop?> _boot(int epoch) async {
    bool allowed;
    try {
      allowed = await mic.hasPermission();
    } on Object {
      allowed = false;
    }
    if (epoch != _epoch) return null;
    if (!allowed) return VoiceStop.micBlocked;

    try {
      await platform.start();
    } on Object {
      return VoiceStop.unreachable;
    }
    if (epoch != _epoch) {
      await _teardown();
      return null;
    }

    try {
      await _open();
    } on _LinkRefused catch (refused) {
      return refused.why;
    }
    if (epoch != _epoch) {
      await _teardown();
      return null;
    }

    try {
      await _startMic();
    } on _DetectorFailed {
      return VoiceStop.unreachable;
    } on Object {
      return VoiceStop.micBlocked;
    }
    if (epoch != _epoch) {
      await _teardown();
      return null;
    }
    _emit(const Ready());
    return null;
  }

  Future<void> _startMic() async {
    _detector ??= await _loadDetector();
    final detector = _detector!;
    detector.reset();
    _speech = false;
    _carry = Uint8List(0);
    _vadCarry = Uint8List(0);
    _outCarry = Uint8List(0);
    _clearPreroll();
    await mic.open(_onMic);
  }

  Future<SpeechDetector> _loadDetector() async {
    try {
      return await _openDetector();
    } on Object {
      throw const _DetectorFailed();
    }
  }

  /// Connects and says hello; returns once the host is ready.
  Future<void> _open() async {
    final ready = _ready = Completer<VoiceStop?>();
    Socket socket;
    try {
      socket = await connect();
    } on Object {
      _ready = null;
      throw const _LinkRefused(VoiceStop.unreachable);
    }
    if (!_core.state.running) {
      // A tap off landed while the socket was opening.
      socket.destroy();
      _ready = null;
      throw const _LinkRefused(VoiceStop.unreachable);
    }
    _reader = HostFrameReader();
    _socket = socket;
    _reads = socket.listen(
      _onBytes,
      onError: (Object _) => _linkFailed(socket),
      onDone: () => _linkFailed(socket),
      cancelOnError: true,
    );
    _send(PhoneHello(device));

    VoiceStop? why;
    try {
      why = await ready.future.timeout(readyTimeout);
    } on TimeoutException {
      why = VoiceStop.unreachable;
    }
    if (why != null) {
      if (identical(_ready, ready)) _ready = null;
      await _dropLink(bye: false);
      throw _LinkRefused(why);
    }
    if (!identical(_ready, ready) || !_core.state.running) {
      await _dropLink(bye: false);
      throw const _LinkRefused(VoiceStop.unreachable);
    }
    _ready = null;
  }

  void _onBytes(Uint8List bytes) {
    List<HostFrame> frames;
    try {
      frames = _reader.add(bytes);
    } on FrameError {
      final socket = _socket;
      if (socket != null) _linkFailed(socket);
      return;
    }
    for (final frame in frames) {
      _onFrame(frame);
    }
  }

  void _onFrame(HostFrame frame) {
    switch (frame) {
      case HostReady():
        final ready = _ready;
        if (ready != null && !ready.isCompleted) ready.complete(null);

      case HostThinking():
        _emit(const Thinking());

      case HostError():
        final ready = _ready;
        if (ready != null && !ready.isCompleted) {
          _ready = null;
          ready.complete(VoiceStop.refused);
        } else if (_core.state.live) {
          unawaited(_stop(VoiceStop.refused));
        }

      case SayStart(:final turn):
        _emit(RunBegan(turn));

      case HostAudio(:final pcm):
        _playLevels.add(pcmLevel(pcm));
        unawaited(_play(pcm));

      case SayEnd(:final turn):
        _emit(RunEnded(turn));
        unawaited(_tick());

      case About(:final pane):
        _emit(AboutPane(pane));
    }
  }

  void _onMic(Uint8List chunk) {
    if (_socket == null || !_core.state.live) return;
    _carry = _joined(_carry, chunk);
    var at = 0;
    while (_carry.length - at >= _blockBytes) {
      _block(Uint8List.sublistView(_carry, at, at + _blockBytes));
      at += _blockBytes;
    }
    if (at > 0) _carry = Uint8List.fromList(_carry.sublist(at));
  }

  void _block(Uint8List pcm) {
    final level = pcmLevel(pcm);
    if (_speech) {
      _segment(pcm);
    } else {
      _preroll.add(pcm);
      _prerollLength += pcm.length;
      while (_prerollLength > _prerollBytes) {
        _prerollLength -= _preroll.removeAt(0).length;
      }
    }
    final phase = _core.state.phase;
    if (phase == VoicePhase.listening || phase == VoicePhase.on) _setLevel(level);
    _detect(pcm);
  }

  void _detect(Uint8List pcm) {
    final detector = _detector;
    if (detector == null) return;
    _vadCarry = _joined(_vadCarry, pcm);
    final window = detector.windowSize * 2;
    var at = 0;
    while (_vadCarry.length - at >= window) {
      detector.accept(samplesOf(Uint8List.sublistView(_vadCarry, at, at + window)));
      at += window;
      final speech = detector.speech;
      if (speech && !_speech) {
        _beginSpeech();
      } else if (!speech && _speech) {
        _endSpeech();
      }
    }
    if (at > 0) _vadCarry = Uint8List.fromList(_vadCarry.sublist(at));
  }

  void _beginSpeech() {
    _speech = true;
    _emit(const SpeechBegan());
    for (final block in _preroll) {
      _segment(block);
    }
    _clearPreroll();
  }

  void _endSpeech() {
    _speech = false;
    if (_outCarry.isNotEmpty) {
      final padded = Uint8List(_blockBytes)..setRange(0, _outCarry.length, _outCarry);
      _send(PhoneAudio(padded));
      _outCarry = Uint8List(0);
    }
    _emit(const SpeechEnded());
  }

  void _segment(Uint8List pcm) {
    _outCarry = _joined(_outCarry, pcm);
    var at = 0;
    while (_outCarry.length - at >= _blockBytes) {
      _send(PhoneAudio(Uint8List.sublistView(_outCarry, at, at + _blockBytes)));
      at += _blockBytes;
    }
    if (at > 0) _outCarry = Uint8List.fromList(_outCarry.sublist(at));
  }

  Future<void> _tick() async {
    if (!_core.state.running) return;
    final pending = await _pending();
    if (!_core.state.running) return;
    final state = _core.state;
    if (state.phase == VoicePhase.speaking) {
      _setLevel(_playhead(pending));
    } else if (state.phase != VoicePhase.listening && state.phase != VoicePhase.on) {
      _setLevel(0);
    }
    if (state.tail && pending == 0) {
      _playLevels.clear();
      _emit(const PlaybackDrained());
    }
  }

  Future<int> _pending() async {
    try {
      return await platform.pending();
    } on Object {
      return 0;
    }
  }

  /// The level of the frame under the playhead: [pending] milliseconds are
  /// queued but not heard yet.
  double _playhead(int pending) {
    if (_playLevels.isEmpty) return 0;
    final played = _playLevels.length * 20 - pending;
    if (played <= 0) return _playLevels.first;
    final index = (played ~/ 20).clamp(0, _playLevels.length - 1);
    return _playLevels[index];
  }

  Future<void> _play(Uint8List pcm) async {
    try {
      await platform.play(pcm);
    } on Object {
      // The speaker is gone; the run ends when the link or the platform does.
    }
  }

  void _linkFailed(Socket socket) {
    if (!identical(_socket, socket)) return;
    _socket = null;
    final reads = _reads;
    _reads = null;
    unawaited(reads?.cancel());
    socket.destroy();
    _speech = false;
    _carry = Uint8List(0);
    _vadCarry = Uint8List(0);
    _outCarry = Uint8List(0);
    _clearPreroll();
    _detector?.reset();

    final ready = _ready;
    if (ready != null && !ready.isCompleted) {
      _ready = null;
      ready.complete(VoiceStop.unreachable);
    }
    if (!_core.state.live) return;
    _emit(const LinkLost());
    unawaited(_relink());
  }

  Future<void> _relink() async {
    if (_relinking) return;
    _relinking = true;
    final epoch = _epoch;
    final started = DateTime.now();
    try {
      var attempt = 0;
      while (epoch == _epoch && _core.state.running) {
        final wait = retryDelays[math.min(attempt, retryDelays.length - 1)];
        attempt++;
        await Future<void>.delayed(wait);
        if (epoch != _epoch || !_core.state.running) return;
        try {
          await _open();
          return;
        } on _LinkRefused catch (refused) {
          if (refused.why == VoiceStop.refused) {
            await _stop(VoiceStop.refused);
            return;
          }
        } on Object {
          // Another failure to open; the next attempt or the budget decides.
        }
        if (DateTime.now().difference(started) >= linkBudget) {
          await _stop(VoiceStop.unreachable);
          return;
        }
      }
    } finally {
      _relinking = false;
    }
  }

  Future<void> _stop(VoiceStop? why) async {
    if (!_core.state.running) return;
    _epoch++;
    final connected = _socket != null;
    _emit(Closed(why));
    await _dropLink(bye: connected);
    await _teardown();
  }

  Future<void> _dropLink({required bool bye}) async {
    final ready = _ready;
    _ready = null;
    if (ready != null && !ready.isCompleted) ready.complete(VoiceStop.unreachable);
    final socket = _socket;
    _socket = null;
    final reads = _reads;
    _reads = null;
    if (socket != null) {
      try {
        if (bye) {
          socket.add(const Bye().encode());
          await socket.flush();
        }
      } on Object {
        // The link is already gone; closing is all that is left.
      }
      await socket.close();
    }
    await reads?.cancel();
  }

  Future<void> _teardown() async {
    _ticker?.cancel();
    _ticker = null;
    _speech = false;
    _carry = Uint8List(0);
    _vadCarry = Uint8List(0);
    _outCarry = Uint8List(0);
    _clearPreroll();
    _playLevels.clear();
    _setLevel(0);
    try {
      await mic.close();
    } on Object {
      // It never opened.
    }
    try {
      await platform.stop();
    } on Object {
      // The service was never started.
    }
  }

  void _emit(VoiceEvent event) {
    if (_disposed) return;
    final before = _core.state;
    final effects = _core.handle(event);
    for (final effect in effects) {
      switch (effect) {
        case SendFrame(:final frame):
          _send(frame);
        case DropPlayback():
          _playLevels.clear();
          _outCarry = Uint8List(0);
          unawaited(_flush());
      }
    }
    final after = _core.state;
    if (before.phase != after.phase || before.about != after.about || before.stopped != after.stopped) {
      notifyListeners();
    }
  }

  void _send(PhoneFrame frame) {
    final socket = _socket;
    if (socket == null) return;
    try {
      socket.add(frame.encode());
    } on Object {
      // The link is going down; the socket's done handler takes over.
    }
  }

  Future<void> _flush() async {
    try {
      await platform.flush();
    } on Object {
      // Nothing was queued.
    }
  }

  void _setLevel(double value) {
    if (_disposed) return;
    final next = value.clamp(0.0, 1.0);
    if ((_level.value - next).abs() < 0.005) return;
    _level.value = next;
  }

  void _clearPreroll() {
    _preroll.clear();
    _prerollLength = 0;
  }

  @override
  void dispose() {
    _disposed = true;
    _epoch++;
    unawaited(_stops?.cancel());
    _stops = null;
    _ticker?.cancel();
    _ticker = null;
    unawaited(_dropLink(bye: false));
    unawaited(mic.close());
    unawaited(platform.stop());
    _detector?.close();
    _detector = null;
    _level.dispose();
    super.dispose();
  }
}

/// Joins two byte buffers without asking for their lengths up front.
Uint8List _joined(Uint8List head, Uint8List tail) {
  if (head.isEmpty) return tail;
  final out = Uint8List(head.length + tail.length)
    ..setRange(0, head.length, head)
    ..setRange(head.length, head.length + tail.length, tail);
  return out;
}

/// 16 kHz mono PCM16 little-endian as the detector's samples.
Float32List samplesOf(Uint8List pcm) {
  final count = pcm.length ~/ 2;
  final samples = Float32List(count);
  final data = ByteData.sublistView(pcm);
  for (var i = 0; i < count; i++) {
    samples[i] = data.getInt16(i * 2, Endian.little) / 32768;
  }
  return samples;
}

/// RMS of PCM16 as 0 (quiet) to 1, mapped like the dictation wave does.
double pcmLevel(Uint8List pcm) {
  final count = pcm.length ~/ 2;
  if (count == 0) return 0;
  final data = ByteData.sublistView(pcm);
  var sum = 0.0;
  for (var i = 0; i < count; i++) {
    final value = data.getInt16(i * 2, Endian.little) / 32768;
    sum += value * value;
  }
  final heard = math.min(1.0, _floor + math.sqrt(sum / count) * 5);
  return math.max(0.0, (heard - _floor) / (1 - _floor));
}

/// The phone's mic through `record`, with the phone's echo canceller in the
/// loop so the conductor's voice is not heard as speech.
final class RecordMic implements VoiceMic {
  final AudioRecorder _recorder = AudioRecorder();
  StreamSubscription<Uint8List>? _reads;

  @override
  Future<bool> hasPermission() async {
    try {
      return await _recorder.hasPermission();
    } on Object {
      return false;
    }
  }

  @override
  Future<void> open(void Function(Uint8List pcm) onChunk) async {
    final stream = await _recorder.startStream(const RecordConfig(
      encoder: AudioEncoder.pcm16bits,
      sampleRate: micRate,
      numChannels: 1,
      echoCancel: true,
      noiseSuppress: true,
      androidConfig: AndroidRecordConfig(audioSource: AndroidAudioSource.voiceCommunication),
    ));
    _reads = stream.listen(onChunk, onError: (Object _) {});
  }

  @override
  Future<void> close() async {
    final reads = _reads;
    _reads = null;
    try {
      await _recorder.stop();
    } on Object {
      // It never started.
    }
    await reads?.cancel();
  }
}

/// Silero VAD through sherpa-onnx, the runtime the dictation model already
/// uses.
final class SileroDetector implements SpeechDetector {
  SileroDetector._(this._vad);

  final sherpa.VoiceActivityDetector _vad;

  static Future<SileroDetector> load(String path) async {
    sherpa.initBindings();
    final vad = sherpa.VoiceActivityDetector(
      config: sherpa.VadModelConfig(
        sileroVad: sherpa.SileroVadModelConfig(
          model: path,
          threshold: 0.5,
          // Long enough for a breath mid-sentence; the host holds a sentence
          // left open a little longer still.
          minSilenceDuration: 0.6,
          minSpeechDuration: 0.2,
          // The default, 5 s, cuts a sentence that runs on wherever the voice
          // dips next; this is only a backstop.
          maxSpeechDuration: 30,
          windowSize: 512,
        ),
        sampleRate: micRate,
        numThreads: 1,
        provider: 'cpu',
        debug: false,
      ),
      bufferSizeInSeconds: 60,
    );
    return SileroDetector._(vad);
  }

  @override
  int get windowSize => _vad.config.sileroVad.windowSize;

  @override
  void accept(Float32List samples) {
    _vad.acceptWaveform(samples);
    // The engine sends its own audio; the segments are only there to be
    // dropped, or the native buffer grows for the whole session.
    while (!_vad.isEmpty()) {
      _vad.pop();
    }
  }

  @override
  bool get speech => _vad.isDetected();

  @override
  void reset() => _vad.reset();

  @override
  void close() => _vad.free();
}

/// The bundled Silero model, on disk where sherpa can read it.
final class SileroModel {
  const SileroModel._();

  static const asset = 'assets/models/silero_vad.onnx';

  /// Copies the model into the app's support folder on first use, or when the
  /// bundled one changes, and returns its path.
  static Future<String> install() async {
    final folder = await getApplicationSupportDirectory();
    final file = File('${folder.path}/silero_vad.onnx');
    final bundled = await rootBundle.load(asset);
    final bytes = bundled.buffer.asUint8List(bundled.offsetInBytes, bundled.lengthInBytes);
    if (await file.exists() && await file.length() == bytes.length) return file.path;
    await file.writeAsBytes(bytes, flush: true);
    return file.path;
  }
}

/// A detector factory that installs the model and loads it once per process.
Future<SpeechDetector> Function() sileroDetector() {
  SileroDetector? loaded;
  return () async => loaded ??= await SileroDetector.load(await SileroModel.install());
}

final class _LinkRefused implements Exception {
  const _LinkRefused(this.why);
  final VoiceStop why;
}

final class _DetectorFailed implements Exception {
  const _DetectorFailed();
}
