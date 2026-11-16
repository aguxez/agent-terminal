import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:agent_terminal/voice/voice_engine.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sherpa_onnx/sherpa_onnx.dart' as sherpa;

/// The native library ships in the sherpa package but is not on the loader's
/// path for flutter_tester, so point sherpa at the pub cache copy.
String? _nativeFolder() {
  if (!Platform.isLinux) return null;
  final home = Platform.environment['HOME'];
  if (home == null) return null;
  final cache = Directory('$home/.pub-cache/hosted/pub.dev');
  if (!cache.existsSync()) return null;
  final arch = Abi.current() == Abi.linuxArm64 ? 'aarch64' : 'x64';
  for (final entry in cache.listSync()) {
    if (!entry.path.contains('sherpa_onnx_linux-')) continue;
    final folder = '${entry.path}/linux/$arch';
    if (File('$folder/libsherpa-onnx-c-api.so').existsSync()) return folder;
  }
  return null;
}

/// sherpa-onnx is a dynamic library; a host without one skips instead of
/// failing.
Future<void> main() async {
  TestWidgetsFlutterBinding.ensureInitialized();

  SileroDetector? detector;
  String? skip;
  try {
    final folder = _nativeFolder();
    if (folder == null) throw StateError('no sherpa-onnx library for this host');
    sherpa.initBindings(folder);
    detector = await SileroDetector.load(File('assets/models/silero_vad.onnx').absolute.path);
  } on Object catch (error) {
    skip = 'sherpa-onnx does not load here: $error';
  }

  test('the Silero model is a bundled asset', () async {
    final bundled = await rootBundle.load(SileroModel.asset);
    final onDisk = await File('assets/models/silero_vad.onnx').length();
    expect(bundled.lengthInBytes, onDisk);
  });

  test('the bundled Silero model reads silence as no speech', () {
    final vad = detector!;
    addTearDown(vad.close);
    final silence = Float32List(vad.windowSize);
    for (var window = 0; window < 30; window++) {
      vad.accept(silence);
      expect(vad.speech, isFalse, reason: 'window $window of silence was called speech');
    }
  }, skip: skip);

  /// The fixture, 10.6 s of Piper reading one long sentence (16 kHz s16le),
  /// with a pause of [pause] after every [every], and a second of silence
  /// after it; returns how many segments the detector cut it into.
  Future<int> segmentsOf({required Duration pause, required Duration every}) async {
    final vad = await SileroDetector.load(File('assets/models/silero_vad.onnx').absolute.path);
    addTearDown(vad.close);
    final pcm = File('test/fixtures/long-sentence-16k.pcm').readAsBytesSync();
    final samples = Int16List.view(pcm.buffer, pcm.offsetInBytes, pcm.lengthInBytes ~/ 2);
    final gap = pause.inMilliseconds * 16;
    final stride = every.inMilliseconds * 16;
    final clip = <double>[];
    for (var at = 0; at < samples.length; at++) {
      if (at > 0 && at % stride == 0) clip.addAll(List.filled(gap, 0));
      clip.add(samples[at] / 32768);
    }
    clip.addAll(List.filled(16000, 0));
    final audio = Float32List.fromList(clip);
    var segments = 0;
    var speech = false;
    for (var at = 0; at + vad.windowSize <= audio.length; at += vad.windowSize) {
      vad.accept(Float32List.sublistView(audio, at, at + vad.windowSize));
      if (vad.speech && !speech) segments++;
      speech = vad.speech;
    }
    expect(speech, isFalse, reason: 'the second of silence after it ends the last segment');
    return segments;
  }

  test('a sentence that runs past five seconds stays one segment', () async {
    expect(await segmentsOf(pause: const Duration(milliseconds: 300), every: const Duration(seconds: 2)), 1);
  }, skip: skip);

  test('a half-second pause to think does not end the sentence', () async {
    expect(await segmentsOf(pause: const Duration(milliseconds: 450), every: const Duration(milliseconds: 3500)), 1);
  }, skip: skip);
}
