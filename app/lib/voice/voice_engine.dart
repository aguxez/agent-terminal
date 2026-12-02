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

import 'voice_capture.dart';
import 'voice_engine_core.dart';
import 'voice_frames.dart';
import 'voice_platform.dart';
import 'voice_session.dart';

/// Opens the audio stream to the host.
///
/// [failed] is called whenever an attempt to open ends without a session (the
/// socket threw, or the host never answered the hello), so the caller can drop
/// the forwarded port it cached: a forward that produced no session is dead.
final class VoiceConnect {
  const VoiceConnect(this.open, {this.failed, this.openCapture});

  final Future<Socket> Function() open;
  final void Function()? failed;

  /// Opens the stream to the host that records, for a session armed for it.
  /// A recorded session never falls back to [open]: that is the live fleet.
  final Future<Socket> Function()? openCapture;
}

/// One 20 ms block at the mic rate, in bytes.
const _blockBytes = micRate ~/ 50 * 2;

/// The audio kept before a detected speech start, so the first word is not
/// cut. It has to outlast the detector's own delay: 0.2 s of speech before it
/// declares a start, plus its windows, up to 260 ms on the phone. A segment
/// that starts mid-word comes back from Parakeet with no words at all.
const _prerollBytes = _blockBytes * 25;

/// The level of a quiet room, read as silence.
const _floor = 0.07;

/// How many playback levels are kept: 10 s of speech, past any sentence.
const _levelWindow = 500;

/// The phone's microphone: 16 kHz mono PCM16 little-endian, as it comes.
abstract interface class VoiceMic {
  Future<bool> hasPermission();

  /// Opens the mic and calls [onChunk] until [close]. [onLost] says the input
  /// stopped on its own, without [close]: an interruption the platform did not
  /// resume, a stream that errored, or a recorder that went quiet.
  Future<void> open(void Function(Uint8List pcm) onChunk, {void Function()? onLost});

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
    this.arm,
    this.probe,
    this.readyTimeout = const Duration(seconds: 10),
    this.startTimeout = const Duration(seconds: 3),
    this.micPatience = const Duration(seconds: 2),
    this.linkBudget = const Duration(seconds: 30),
    this.levelTick = const Duration(milliseconds: 50),
    this.retryDelays = const [
      Duration(milliseconds: 500),
      Duration(seconds: 1),
      Duration(seconds: 2),
      Duration(seconds: 4),
    ],
  }) : _openDetector = detector {
    _platforms = platform.events.listen(_onPlatform);
  }

  /// The paired device's label, for the host's log.
  final String device;

  /// How long the host has to answer the hello before the start counts as
  /// unreachable.
  final Duration readyTimeout;

  /// How long the foreground service has to report that it runs before voice
  /// counts as unreachable.
  final Duration startTimeout;

  /// How long the mic may deliver nothing while voice is live before the
  /// recorder is reopened. Zero turns the watchdog off.
  final Duration micPatience;

  /// How long the link may stay down before voice goes off.
  final Duration linkBudget;

  /// How often the playback level and the end of a run are sampled.
  final Duration levelTick;

  /// Opens the audio stream; the caller forwards the host's audio port.
  final VoiceConnect connect;

  final VoicePlatform platform;
  final VoiceMic mic;

  /// Says whether the session about to start is recorded; null never records.
  final CaptureArm? arm;

  /// The unprocessed twin and the route report, for a recorded session.
  final AudioProbe? probe;

  /// How long to wait between attempts to reopen a dropped link.
  final List<Duration> retryDelays;

  final Future<SpeechDetector> Function() _openDetector;

  final VoiceCore _core = VoiceCore();
  final ValueNotifier<double> _level = ValueNotifier<double>(0);

  Socket? _socket;
  StreamSubscription<Uint8List>? _reads;
  HostFrameReader _reader = HostFrameReader();
  Completer<VoiceStop?>? _ready;
  StreamSubscription<VoicePlatformEvent>? _platforms;

  /// Completed by the service's `started` event; null while none is awaited.
  Completer<VoiceStop?>? _started;

  /// Whether the audio the host sends now may be played. False from a barge-in
  /// until the next `say_start`: the host sends a sentence unpaced, so frames
  /// already on their way after a flush must not be heard over Miguel.
  bool _accept = false;

  /// Reopens of the recorder already spent on this session.
  int _micLosses = 0;

  /// When the mic last delivered samples, for the watchdog.
  DateTime? _lastPcm;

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

  /// The recording of this session, when Settings armed one.
  VoiceRecording? _rec;

  /// The host on this link said it records too; without that the session
  /// does not run. [_recEver] remembers that one did, so the spool is kept.
  bool _recAccepted = false;
  bool _recEver = false;

  /// The unprocessed twin was asked to open in this session.
  bool _twin = false;

  /// The mic stream as the detector sees it, since the last reset: whether
  /// any chunk was fed, and how many 20 ms blocks and detector windows.
  bool _feeding = false;
  int _blocks = 0;
  int _windows = 0;

  /// Host audio frames taken and dropped since the last note, and the last
  /// route report, so the recording only repeats what changed.
  int _framesIn = 0;
  int _framesDropped = 0;
  int _ticks = 0;
  String? _lastInfo;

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

    if (connect.openCapture != null) {
      try {
        _rec = await arm?.take();
      } on Object {
        _rec = null;
      }
      _recAccepted = false;
      if (epoch != _epoch) {
        await _endRecording();
        return null;
      }
    }

    final started = _started = Completer<VoiceStop?>();
    try {
      await platform.start();
    } on PlatformException {
      _started = null;
      return VoiceStop.refused;
    } on Object {
      _started = null;
      return VoiceStop.unreachable;
    }
    if (epoch != _epoch) {
      _started = null;
      await _teardown();
      return null;
    }
    // The service says whether it runs, whether Android refused it and whether
    // there is a speaker; opening the link before that spends a session on a
    // phone that cannot hear the answer anyway.
    VoiceStop? refused;
    try {
      refused = await started.future.timeout(startTimeout);
    } on TimeoutException {
      refused = VoiceStop.unreachable;
    }
    if (identical(_started, started)) _started = null;
    if (epoch != _epoch) {
      await _teardown();
      return null;
    }
    if (refused != null) return refused;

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
    _resetMicBuffers();
    _micLosses = 0;
    await mic.open(_onMic, onLost: _onMicLost);
    _lastPcm = DateTime.now();
    await _startProbe();
  }

  /// The unprocessed twin opens after the mic, so the mic is never the one
  /// that Android refuses.
  Future<void> _startProbe() async {
    final rec = _rec;
    final probe = this.probe;
    if (rec == null || probe == null) return;
    if (rec.raw) {
      _twin = true;
      try {
        rec.event('raw', {'info': probeJson(await probe.start(rec.rawPath))});
      } on Object catch (error) {
        rec.event('raw', {'error': '$error'});
      }
    }
    await _noteRoute();
  }

  Future<void> _noteRoute() async {
    final rec = _rec;
    final probe = this.probe;
    if (rec == null || probe == null) return;
    try {
      final info = await probe.info();
      if (info == _lastInfo) return;
      _lastInfo = info;
      rec.event('audio', {'info': probeJson(info)});
    } on Object {
      // A report that could not be read is not an event.
    }
  }

  /// Closes the recording once, however the session ends.
  Future<void> _endRecording([VoiceStop? why]) async {
    final rec = _rec;
    if (rec == null) return;
    _rec = null;
    _lastInfo = null;
    final probe = this.probe;
    if (probe != null && _twin) {
      _twin = false;
      try {
        rec.event('raw_stop', {'info': probeJson(await probe.stop())});
      } on Object catch (error) {
        rec.event('raw_stop', {'error': '$error'});
      }
    }
    rec.event('stop', {'why': why?.name});
    if (_recEver) {
      await rec.close();
    } else {
      await rec.discard();
    }
    _recAccepted = false;
    _recEver = false;
  }

  void _resetMicBuffers() {
    if (_feeding) _rec?.event('reset', {'blocks': _blocks, 'windows': _windows});
    _feeding = false;
    _blocks = 0;
    _windows = 0;
    _speech = false;
    _carry = Uint8List(0);
    _vadCarry = Uint8List(0);
    _outCarry = Uint8List(0);
    _clearPreroll();
    _detector?.reset();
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
    final capture = _rec != null ? connect.openCapture : null;
    // Every link has to say it records: a host that came back without its
    // recording folder would leave the phone spooling for nobody.
    _recAccepted = false;
    try {
      socket = await (capture ?? connect.open)();
    } on Object {
      connect.failed?.call();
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
    _send(PhoneHello(device, capture: _rec != null));

    VoiceStop? why;
    try {
      why = await ready.future.timeout(readyTimeout);
    } on TimeoutException {
      why = VoiceStop.unreachable;
    }
    if (why != null) {
      if (identical(_ready, ready)) _ready = null;
      await _dropLink(bye: false);
      // A host that never answered answered through a forward that is dead.
      if (why == VoiceStop.unreachable) connect.failed?.call();
      throw _LinkRefused(why);
    }
    if (!identical(_ready, ready) || !_core.state.running) {
      await _dropLink(bye: false);
      throw const _LinkRefused(VoiceStop.unreachable);
    }
    _ready = null;
    if (_rec != null && !_recAccepted) {
      await _dropLink(bye: false);
      throw const _LinkRefused(VoiceStop.refused);
    }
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

      case HostCapturing(:final session):
        _rec?.accepted(session);
        _recAccepted = _rec != null;
        _recEver = _recEver || _recAccepted;

      case HostStored():
        break;

      case HostThinking():
        _rec?.event('thinking');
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
        _rec?.event('say_start', {'run': turn, 'dropped_before': _framesDropped});
        _framesDropped = 0;
        _framesIn = 0;
        _emit(RunBegan(turn));

      case HostAudio(:final pcm):
        if (!_accept) {
          _framesDropped++;
          break;
        }
        if (_framesIn++ == 0) _rec?.event('play_first');
        _playLevels.add(pcmLevel(pcm));
        if (_playLevels.length > _levelWindow) _playLevels.removeAt(0);
        unawaited(_play(pcm));

      case SayEnd(:final turn):
        _rec?.event('say_end', {'run': turn, 'frames': _framesIn});
        _emit(RunEnded(turn));
        unawaited(_tick());

      case About(:final pane):
        _emit(AboutPane(pane));
    }
  }

  /// Everything the service decides on its own.
  void _onPlatform(VoicePlatformEvent event) {
    switch (event) {
      case VoiceStarted():
        final started = _started;
        if (started != null && !started.isCompleted) started.complete(null);

      case VoiceRefused(:final reason):
        final why = reason == 'call' ? VoiceStop.call : VoiceStop.refused;
        final started = _started;
        if (started != null && !started.isCompleted) {
          started.complete(why);
        } else {
          unawaited(_stop(why));
        }

      case VoiceNoSpeaker():
      case VoicePlaybackLost():
        final started = _started;
        if (started != null && !started.isCompleted) {
          started.complete(VoiceStop.noSpeaker);
        } else {
          unawaited(_stop(VoiceStop.noSpeaker));
        }

      case VoiceStopped():
        unawaited(_stop(VoiceStop.notification));
    }
  }

  void _onMic(Uint8List chunk) {
    _lastPcm = DateTime.now();
    final rec = _rec;
    if (_socket == null || !_core.state.live) {
      rec?.mic(chunk);
      return;
    }
    // Noted before the chunk is written, so `mic` is the sample the
    // detector's stream starts at.
    if (!_feeding) {
      _feeding = true;
      rec?.event('feed', {'window': _detector?.windowSize});
    }
    rec?.mic(chunk);
    _carry = _joined(_carry, chunk);
    var at = 0;
    while (_carry.length - at >= _blockBytes) {
      _block(Uint8List.sublistView(_carry, at, at + _blockBytes));
      at += _blockBytes;
    }
    if (at > 0) _carry = Uint8List.fromList(_carry.sublist(at));
  }

  void _block(Uint8List pcm) {
    _blocks++;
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
      _windows++;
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
    final state = _core.state;
    _rec?.event('segment_start', {
      'window': _windows,
      'block': _blocks - _preroll.length,
      'preroll': _preroll.length,
      'barge': state.runOpen || state.tail,
      'phase': state.phase.name,
    });
    _emit(const SpeechBegan());
    for (final block in _preroll) {
      _segment(block);
    }
    _clearPreroll();
  }

  void _endSpeech() {
    _speech = false;
    _rec?.event('segment_end', {'window': _windows, 'block': _blocks, 'padded': _outCarry.length});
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

  /// The recorder says it stopped: an interruption it could not resume, a
  /// route change it could not follow, or a stream that errored. Silence on a
  /// live mic is never the app's friend, so it is reopened once.
  void _onMicLost() => unawaited(_recoverMic());

  Future<void> _recoverMic() async {
    if (!_core.state.live || _disposed) return;
    _rec?.event('mic_lost', {'losses': _micLosses});
    if (_micLosses >= 1) {
      await _stop(VoiceStop.micBlocked);
      return;
    }
    _micLosses++;
    // A sentence cut in half has no end coming, so the host is told.
    if (_speech) _emit(const SpeechEnded());
    _resetMicBuffers();
    _lastPcm = DateTime.now();
    final epoch = _epoch;
    try {
      await mic.close();
      if (epoch != _epoch) return;
      await mic.open(_onMic, onLost: _onMicLost);
    } on Object {
      await _stop(VoiceStop.micBlocked);
    }
  }

  /// No samples for [micPatience] while voice is live means the recorder is
  /// gone without saying so, which some phones do on an interruption.
  void _watchMic() {
    if (micPatience <= Duration.zero || !_core.state.live) return;
    final last = _lastPcm;
    if (last == null) return;
    if (DateTime.now().difference(last) < micPatience) return;
    _lastPcm = DateTime.now();
    unawaited(_recoverMic());
  }

  Future<void> _tick() async {
    if (!_core.state.running) return;
    _watchMic();
    // Every two seconds at the default tick: a route change is caught without
    // a channel call per tick.
    if (_rec != null && ++_ticks % 40 == 0) unawaited(_noteRoute());
    final state = _core.state;
    if (state.phase == VoicePhase.starting) {
      _setLevel(0);
      return;
    }
    // The mic sets the level while it listens; only a run of speech is
    // sampled here, so a silent pocket costs no channel calls.
    if (state.phase != VoicePhase.speaking) return;
    final pending = await _pending();
    if (!_core.state.running) return;
    final after = _core.state;
    if (after.phase != VoicePhase.speaking) return;
    _rec?.event('play', {'pending': pending, 'tail': after.tail});
    _setLevel(_playhead(pending));
    if (after.tail && pending == 0) {
      _rec?.event('drained');
      _playLevels.clear();
      _setLevel(0);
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
    _resetMicBuffers();

    final ready = _ready;
    if (ready != null && !ready.isCompleted) {
      _ready = null;
      ready.complete(VoiceStop.unreachable);
    }
    if (!_core.state.live) return;
    _rec?.event('link_lost');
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
    await _teardown(why);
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

  Future<void> _teardown([VoiceStop? why]) async {
    _ticker?.cancel();
    _ticker = null;
    _accept = false;
    _lastPcm = null;
    _micLosses = 0;
    _resetMicBuffers();
    _playLevels.clear();
    _setLevel(0);
    final started = _started;
    _started = null;
    if (started != null && !started.isCompleted) started.complete(null);
    try {
      await mic.close();
    } on Object {
      // It never opened.
    }
    await _endRecording(why);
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
          _rec?.event('flush');
          _playLevels.clear();
          unawaited(_flush());
      }
    }
    final after = _core.state;
    // Audio is only honest while a run is open: after a barge-in, a `say_end`
    // or a dropped link, frames in flight are from speech already cut.
    _accept = after.runOpen;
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
    // A disposed session that still reads as live is what leaves Home drawing
    // a glyph for a mic nobody holds; it ends stopped.
    _emit(const Closed(null));
    _disposed = true;
    _epoch++;
    final started = _started;
    _started = null;
    if (started != null && !started.isCompleted) started.complete(null);
    unawaited(_platforms?.cancel());
    _platforms = null;
    _ticker?.cancel();
    _ticker = null;
    unawaited(_dropLink(bye: false));
    unawaited(mic.close());
    unawaited(_endRecording());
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
  void Function()? _lost;

  /// What the recorder is told to do when Android moves the audio under it:
  /// the defaults pause on an interruption and never resume, which is how a
  /// voice session went deaf after a notification or a headset change.
  ///
  /// The voice service picks the call device (a headset's mic when one is
  /// in); left on, `manageBluetooth` set and cleared that same device on its
  /// own, and the two undid each other.
  static const _config = RecordConfig(
    encoder: AudioEncoder.pcm16bits,
    sampleRate: micRate,
    numChannels: 1,
    echoCancel: true,
    noiseSuppress: true,
    audioInterruption: AudioInterruptionMode.pauseResume,
    audioRouteChange: AudioRouteChangeMode.follow,
    androidConfig: AndroidRecordConfig(
      audioSource: AndroidAudioSource.voiceCommunication,
      manageBluetooth: false,
    ),
  );

  @override
  Future<bool> hasPermission() async {
    try {
      return await _recorder.hasPermission();
    } on Object {
      return false;
    }
  }

  @override
  Future<void> open(void Function(Uint8List pcm) onChunk, {void Function()? onLost}) async {
    _lost = onLost;
    final stream = await _recorder.startStream(_config);
    _reads = stream.listen(
      onChunk,
      onError: (Object _) => _gone(),
      onDone: _gone,
      cancelOnError: true,
    );
  }

  void _gone() {
    final lost = _lost;
    _lost = null;
    lost?.call();
  }

  @override
  Future<void> close() async {
    _lost = null;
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
