/// A recorded voice session: an opt-in diagnostic for finding where speech is
/// lost between the mic and the host. Off unless Settings turned it on; while
/// it is on, every voice session goes to the recording host instead of the
/// live fleet.
///
/// While the session runs nothing extra crosses the link, so the recording
/// does not change the timing it measures: the phone spools to its own cache
/// and uploads once voice is off, then deletes its copy. What it keeps:
/// - `mic.pcm`: every chunk the mic delivered, speech or not, 16 kHz PCM16.
/// - `raw.pcm`: the same moment through an unprocessed audio source, when the
///   phone opens both ([AudioProbe]).
/// - `phone.jsonl`: one event per line, `t` in ms since the recording began
///   and `mic` the samples written to `mic.pcm` so far, which puts the speech
///   detector's decisions, the segments sent and the playback on the audio's
///   own clock.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import 'voice_frames.dart';

/// The files of one recording, in the order they are uploaded: the events
/// first, since they are small and say what the rest is.
const captureFiles = ['phone.jsonl', 'mic.pcm', 'raw.pcm'];

/// The commit the APK was built from (`--dart-define=AT_BUILD=<sha>`), so a
/// recording says which build made it.
const appBuild = String.fromEnvironment('AT_BUILD', defaultValue: 'unknown');

/// What the engine writes into while a session is recorded.
abstract interface class VoiceRecording {
  /// Whether the unprocessed twin was asked for.
  bool get raw;

  /// Where the platform writes the unprocessed twin.
  String get rawPath;

  /// The host records this session under [session].
  void accepted(String session);

  /// One chunk from the mic, as it came.
  void mic(Uint8List pcm);

  void event(String kind, [Map<String, Object?> fields = const {}]);

  /// The session is over: the recording is ready to upload.
  Future<void> close();

  /// The host records nothing: the phone keeps nothing either.
  Future<void> discard();
}

/// Whether sessions are recorded.
abstract interface class CaptureArm {
  /// A recording while Settings has recording on.
  Future<VoiceRecording?> take();
}

/// The platform's side of a recording: the unprocessed twin of the mic and a
/// report of what the phone's audio is routed through. Each call answers a
/// JSON object as text, kept as it is in `phone.jsonl`.
abstract interface class AudioProbe {
  /// Opens the unprocessed twin into [rawPath] and says what Android gave.
  Future<String> start(String rawPath);

  /// Closes the twin and says how much it wrote.
  Future<String> stop();

  /// The mode, the devices, the active recordings and the speaker's route.
  Future<String> info();
}

/// What Settings shows about recordings.
@immutable
final class CaptureStatus {
  const CaptureStatus({this.waiting = 0, this.uploading = false, this.failed});

  /// Recordings on the phone, not on the host yet.
  final int waiting;
  final bool uploading;

  /// Why the last upload stopped; null when it did not fail.
  final String? failed;

  String get line {
    if (uploading) return 'uploading…';
    if (waiting == 0) return failed == null ? 'nothing waiting' : 'upload failed: $failed';
    final noun = waiting == 1 ? 'recording' : 'recordings';
    return failed == null ? '$waiting $noun waiting to upload' : '$waiting $noun waiting · $failed';
  }
}

/// Recordings on the phone: one folder each under [root], from the session
/// that writes it until the host confirms every file.
final class CaptureSpool implements CaptureArm {
  CaptureSpool({required this.root, required this.armed, this.onRecorded});

  /// The folder that holds the recordings; created on first use.
  final Future<Directory> Function() root;

  /// Whether Settings armed a recording, and with the unprocessed twin.
  final ({bool on, bool raw}) Function() armed;

  /// Called when a session's recording is closed and ready to upload.
  final void Function()? onRecorded;

  final ValueNotifier<CaptureStatus> status = ValueNotifier(const CaptureStatus());

  /// The folder a live session writes into; never uploaded while it is live.
  String? _live;
  bool _uploading = false;

  @override
  Future<VoiceRecording?> take() async {
    final arm = armed();
    if (!arm.on) return null;
    try {
      final base = await root();
      final dir = Directory('${base.path}/rec-${DateTime.now().millisecondsSinceEpoch}');
      await dir.create(recursive: true);
      _live = dir.path;
      return _Recording(dir, raw: arm.raw, onDone: _done);
    } on Object {
      return null;
    }
  }

  void _done(String path) {
    if (_live == path) _live = null;
    final recorded = onRecorded;
    if (recorded == null) {
      unawaited(refresh());
    } else {
      recorded();
    }
  }

  /// Counts what is waiting; a folder the host never accepted is removed.
  Future<List<Directory>> _waiting() async {
    final base = await root();
    if (!await base.exists()) return const [];
    final found = <Directory>[];
    await for (final entry in base.list()) {
      if (entry is! Directory || entry.path == _live) continue;
      if (await File('${entry.path}/session').exists()) {
        found.add(entry);
      } else {
        await entry.delete(recursive: true);
      }
    }
    found.sort((a, b) => a.path.compareTo(b.path));
    return found;
  }

  Future<void> refresh() async {
    try {
      final waiting = await _waiting();
      status.value = CaptureStatus(waiting: waiting.length, uploading: _uploading, failed: status.value.failed);
    } on Object {
      // The cache is unreadable; the next refresh says so again.
    }
  }

  /// Sends every waiting recording through [connect], one connection per
  /// file, and deletes each file the host says it holds whole.
  Future<void> upload(Future<Socket> Function() connect) async {
    if (_uploading) return;
    _uploading = true;
    String? failed;
    try {
      final waiting = await _waiting();
      status.value = CaptureStatus(waiting: waiting.length, uploading: waiting.isNotEmpty);
      for (final dir in waiting) {
        final session = (await File('${dir.path}/session').readAsString()).trim();
        for (final name in captureFiles) {
          final file = File('${dir.path}/$name');
          if (!await file.exists()) continue;
          await _send(connect, session, name, file);
          await file.delete();
        }
        await dir.delete(recursive: true);
      }
    } on Object catch (error) {
      failed = error is _UploadFailed ? error.why : 'the host was not reached';
    } finally {
      _uploading = false;
      try {
        status.value = CaptureStatus(waiting: (await _waiting()).length, failed: failed);
      } on Object {
        status.value = CaptureStatus(failed: failed);
      }
    }
  }

  static const _chunk = 32 * 1024;
  static const _patience = Duration(seconds: 60);

  Future<void> _send(Future<Socket> Function() connect, String session, String name, File file) async {
    final bytes = await file.length();
    final socket = await connect();
    final reader = HostFrameReader();
    final answer = Completer<HostFrame>();
    final reads = socket.listen(
      (data) {
        try {
          for (final frame in reader.add(data)) {
            if (!answer.isCompleted) answer.complete(frame);
          }
        } on FrameError catch (error) {
          if (!answer.isCompleted) answer.completeError(_UploadFailed(error.message));
        }
      },
      onError: (Object _) {
        if (!answer.isCompleted) answer.completeError(const _UploadFailed('the link dropped'));
      },
      onDone: () {
        if (!answer.isCompleted) answer.completeError(const _UploadFailed('the host closed the upload'));
      },
      cancelOnError: true,
    );
    try {
      socket.add(UploadHead(session: session, name: name, bytes: bytes).encode());
      await for (final part in file.openRead()) {
        final data = part is Uint8List ? part : Uint8List.fromList(part);
        for (var at = 0; at < data.length; at += _chunk) {
          final end = at + _chunk < data.length ? at + _chunk : data.length;
          socket.add(UploadData(Uint8List.sublistView(data, at, end)).encode());
        }
        // The socket's buffer is the phone's memory; wait for it to drain.
        await socket.flush();
        if (answer.isCompleted) break;
      }
      socket.add(const UploadEnd().encode());
      await socket.flush();
      final frame = await answer.future.timeout(_patience, onTimeout: () => throw const _UploadFailed('the host did not answer'));
      switch (frame) {
        case HostStored(bytes: final stored) when stored == bytes:
          return;
        case HostStored():
          throw const _UploadFailed('the host holds a different size');
        case HostError(:final reason):
          throw _UploadFailed(reason);
        default:
          throw const _UploadFailed('the host answered something else');
      }
    } finally {
      await reads.cancel();
      socket.destroy();
    }
  }
}

final class _UploadFailed implements Exception {
  const _UploadFailed(this.why);
  final String why;
}

final class _Recording implements VoiceRecording {
  _Recording(this._dir, {required this.raw, required this.onDone}) {
    _mic = File('${_dir.path}/mic.pcm').openWrite();
    _events = File('${_dir.path}/phone.jsonl').openWrite();
    _clock.start();
    event('begin', {'unix_ms': DateTime.now().millisecondsSinceEpoch, 'raw_asked': raw, 'mic_rate': micRate, 'build': appBuild});
  }

  final Directory _dir;
  final void Function(String path) onDone;
  final Stopwatch _clock = Stopwatch();
  late final IOSink _mic;
  late final IOSink _events;
  int _samples = 0;
  bool _accepted = false;
  bool _over = false;

  @override
  final bool raw;

  @override
  String get rawPath => '${_dir.path}/raw.pcm';

  @override
  void accepted(String session) {
    if (_over) return;
    event('host', {'session': session});
    // The first session names the folder on the host; a relink opens another
    // there, and the event above says which.
    if (_accepted) return;
    _accepted = true;
    File('${_dir.path}/session').writeAsStringSync(session, flush: true);
  }

  @override
  void mic(Uint8List pcm) {
    if (_over) return;
    _mic.add(pcm);
    _samples += pcm.length ~/ 2;
  }

  @override
  void event(String kind, [Map<String, Object?> fields = const {}]) {
    if (_over) return;
    _events.writeln(jsonEncode({'t': _clock.elapsedMilliseconds, 'mic': _samples, 'k': kind, ...fields}));
  }

  @override
  Future<void> close() async {
    if (_over) return;
    event('end');
    _over = true;
    try {
      await _mic.close();
      await _events.close();
    } on Object {
      // What reached the disk is what there is.
    }
    onDone(_dir.path);
  }

  @override
  Future<void> discard() async {
    if (_over) return;
    _over = true;
    try {
      await _mic.close();
      await _events.close();
      await _dir.delete(recursive: true);
    } on Object {
      // The spool removes a folder with no session name on its next pass.
    }
    onDone(_dir.path);
  }
}

/// A JSON object from the platform, kept whole; text that is not one is kept
/// as the text it was.
Object? probeJson(String text) {
  try {
    return jsonDecode(text);
  } on FormatException {
    return text;
  }
}
