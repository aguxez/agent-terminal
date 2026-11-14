/// Dictation in the zen message box (decision AF): the mic is recorded on the
/// phone and transcribed there by the downloaded model. The words go back to
/// the box; nothing here sends them.
library;

import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:record/record.dart';
import 'package:sherpa_onnx/sherpa_onnx.dart' as sherpa;

import 'model_shelf.dart';
import 'voice_model.dart';

/// Why listening did not start.
enum VoiceRefusal { noModel, micBlocked }

abstract interface class VoiceInput {
  /// Starts listening, or says why it can't.
  Future<VoiceRefusal?> start();

  /// How loud the mic is now, 0 (quiet) to 1, for the wave.
  double get level;

  /// Stops listening and returns what was said ('' for nothing).
  Future<String> finish();

  /// Stops listening and drops the audio.
  Future<void> cancel();
}

/// The mic through `record`, the words through sherpa-onnx.
final class OnDeviceVoice implements VoiceInput {
  OnDeviceVoice({required this.shelf, required this.model, required this.transcriber});

  final ModelShelf shelf;
  final VoiceModel model;
  final Transcriber transcriber;

  static const sampleRate = 16000;

  /// The level of a quiet room, read as silence.
  static const _floor = 0.07;

  AudioRecorder? _recorder;
  StreamSubscription<Uint8List>? _audio;
  BytesBuilder _pcm = BytesBuilder(copy: false);
  Directory? _folder;
  double _level = 0;

  @override
  double get level => _level;

  @override
  Future<VoiceRefusal?> start() async {
    final folder = shelf.folderOf(model);
    if (folder == null) return VoiceRefusal.noModel;
    await _close();
    final recorder = AudioRecorder();
    _recorder = recorder;
    _folder = folder;
    _pcm = BytesBuilder(copy: false);
    _level = 0;
    try {
      if (!await recorder.hasPermission()) {
        await _close();
        return VoiceRefusal.micBlocked;
      }
      final stream = await recorder.startStream(const RecordConfig(
        encoder: AudioEncoder.pcm16bits,
        sampleRate: sampleRate,
        numChannels: 1,
      ));
      _audio = stream.listen(
        (chunk) {
          _pcm.add(chunk);
          _level = _loudness(chunk);
        },
        // The mic went away mid-sentence: keep what was heard, stop listening.
        onError: (Object _) => unawaited(_close()),
      );
    } on Object {
      // Another app holds the mic, or the plugin failed: never leave it open.
      await _close();
      return VoiceRefusal.micBlocked;
    }
    // Loading takes seconds; it overlaps with the talking.
    transcriber.warm(folder);
    return null;
  }

  @override
  Future<String> finish() async {
    final folder = _folder;
    await _close();
    if (folder == null) return '';
    final bytes = _pcm.takeBytes();
    if (bytes.length < 2) return '';
    final pcm = Int16List.view(bytes.buffer, bytes.offsetInBytes, bytes.length ~/ 2);
    final samples = Float32List(pcm.length);
    for (var i = 0; i < pcm.length; i++) {
      samples[i] = pcm[i] / 32768;
    }
    return transcriber.transcribe(folder, samples);
  }

  @override
  Future<void> cancel() async {
    await _close();
    _pcm = BytesBuilder(copy: false);
  }

  Future<void> _close() async {
    final recorder = _recorder;
    _recorder = null;
    if (recorder != null) {
      try {
        await recorder.stop();
      } on Object {
        // It never started; disposing is all that is left.
      }
      await recorder.dispose();
    }
    await _audio?.cancel();
    _audio = null;
    _level = 0;
  }

  static double _loudness(Uint8List chunk) {
    final n = chunk.length ~/ 2;
    if (n == 0) return 0;
    final data = ByteData.sublistView(chunk);
    var sum = 0.0;
    for (var i = 0; i < n; i++) {
      final v = data.getInt16(i * 2, Endian.little) / 32768;
      sum += v * v;
    }
    final heard = math.min(1.0, _floor + math.sqrt(sum / n) * 5);
    return math.max(0.0, (heard - _floor) / (1 - _floor));
  }
}

/// Holds the loaded model between dictations and lets it go when unused: the
/// encoder alone is 650 MB of memory.
final class Transcriber {
  Transcriber({this.keepFor = const Duration(minutes: 2)});

  final Duration keepFor;

  String? _path;
  Future<sherpa.OfflineRecognizer>? _loading;
  Timer? _idle;
  bool _bound = false;

  /// Decodes running now; the model is never freed under one.
  int _busy = 0;

  /// Starts loading the model in [folder] if it isn't already.
  void warm(Directory folder) {
    _idle?.cancel();
    if (_path == folder.path && _loading != null) return;
    if (_busy > 0) return;
    unawaited(_free());
    _path = folder.path;
    // Awaited by transcribe; a failure there drops it so the next dictation retries.
    _loading = _load(folder.path)..ignore();
  }

  Future<String> transcribe(Directory folder, Float32List samples) async {
    warm(folder);
    final loading = _loading;
    if (loading == null) throw StateError('no model is loading');
    final sherpa.OfflineRecognizer recognizer;
    try {
      recognizer = await loading;
    } on Object {
      _loading = null;
      _path = null;
      rethrow;
    }
    _busy++;
    try {
      final text = await Isolate.run(_decode(recognizer.ptr.address, recognizer.config, samples));
      return text.trim();
    } finally {
      _busy--;
      _idle?.cancel();
      _idle = Timer(keepFor, () {
        if (_busy == 0) unawaited(_free());
      });
    }
  }

  /// Runs on its own isolate, so the closure takes only sendable values.
  static String Function() _decode(int address, sherpa.OfflineRecognizerConfig config, Float32List samples) => () {
        sherpa.initBindings();
        final r = sherpa.OfflineRecognizer.fromPtr(ptr: Pointer.fromAddress(address), config: config);
        final stream = r.createStream();
        try {
          stream.acceptWaveform(samples: samples, sampleRate: OnDeviceVoice.sampleRate);
          r.decode(stream);
          return r.getResult(stream).text;
        } finally {
          stream.free();
        }
      };

  Future<sherpa.OfflineRecognizer> _load(String path) async {
    if (!_bound) {
      sherpa.initBindings();
      _bound = true;
    }
    final threads = math.max(1, math.min(4, Platform.numberOfProcessors ~/ 2));
    return sherpa.OfflineRecognizer.createAsync(sherpa.OfflineRecognizerConfig(
      model: sherpa.OfflineModelConfig(
        transducer: sherpa.OfflineTransducerModelConfig(
          encoder: '$path/encoder.int8.onnx',
          decoder: '$path/decoder.int8.onnx',
          joiner: '$path/joiner.int8.onnx',
        ),
        tokens: '$path/tokens.txt',
        modelType: 'nemo_transducer',
        numThreads: threads,
        debug: false,
      ),
    ));
  }

  Future<void> _free() async {
    final loading = _loading;
    _loading = null;
    _path = null;
    if (loading == null) return;
    try {
      (await loading).free();
    } on Object {
      // It never loaded, so there is nothing to free.
    }
  }

  Future<void> dispose() async {
    _idle?.cancel();
    await _free();
  }
}
