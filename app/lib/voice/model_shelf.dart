/// The transcription models on this phone: which are there, and fetching or
/// removing one (decision AF). Downloads resume from what is already on disk,
/// and a file counts only once its digest matches.
library;

import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import 'voice_model.dart';

sealed class ModelState {
  const ModelState();
}

final class ModelAbsent extends ModelState {
  const ModelAbsent();
}

/// Bytes are arriving, or all have and the files are being checked.
final class ModelDownloading extends ModelState {
  const ModelDownloading(this.received, this.total);

  final int received;
  final int total;

  double get progress => total == 0 ? 0 : received / total;
}

/// Stopped partway (no network, a bad file); Retry carries on from [received].
final class ModelStopped extends ModelState {
  const ModelStopped(this.received, this.total);

  final int received;
  final int total;

  double get progress => total == 0 ? 0 : received / total;
}

final class ModelReady extends ModelState {
  const ModelReady();
}

class ModelShelf extends ChangeNotifier {
  ModelShelf({
    required this.root,
    http.Client Function()? client,
    this.models = const [],
  }) : _client = client ?? http.Client.new;

  /// The folder each model gets a folder in.
  final Future<Directory> Function() root;
  final http.Client Function() _client;
  final List<VoiceModel> models;

  final Map<String, ModelState> _states = {};
  final Set<String> _cancelled = {};

  /// Downloads under way, claimed before the first await so two taps fetch once.
  final Set<String> _active = {};
  final Map<String, http.Client> _clients = {};
  bool _disposed = false;
  Directory? _dir;

  static const _readyMark = 'ready';
  static const _notifyEvery = Duration(milliseconds: 100);

  /// A connection that sends nothing for this long counts as dropped.
  static const _stall = Duration(seconds: 30);

  ModelState stateOf(VoiceModel model) => _states[model.id] ?? const ModelAbsent();

  bool isReady(VoiceModel model) => stateOf(model) is ModelReady;

  /// Where [model]'s files live once ready, else null.
  Directory? folderOf(VoiceModel model) {
    final dir = _dir;
    if (dir == null || !isReady(model)) return null;
    return Directory('${dir.path}/${model.id}');
  }

  /// Reads what is already on the phone; a half-finished download reads as stopped.
  Future<void> load() async {
    final dir = await _base();
    for (final model in models) {
      final folder = Directory('${dir.path}/${model.id}');
      if (File('${folder.path}/$_readyMark').existsSync()) {
        _states[model.id] = const ModelReady();
        continue;
      }
      final have = _onDisk(folder, model);
      _states[model.id] = have > 0 ? ModelStopped(have, model.bytes) : const ModelAbsent();
    }
    notifyListeners();
  }

  Future<void> download(VoiceModel model) async {
    if (_active.contains(model.id) || isReady(model)) return;
    _active.add(model.id);
    _cancelled.remove(model.id);
    _set(model, ModelDownloading(_received(model), model.bytes));
    final folder = Directory('${(await _base()).path}/${model.id}');
    await folder.create(recursive: true);
    var received = _onDisk(folder, model);
    _set(model, ModelDownloading(received, model.bytes));
    final client = _client();
    _clients[model.id] = client;
    // The first bytes show at once; after that at most every [_notifyEvery].
    var last = DateTime.fromMillisecondsSinceEpoch(0);
    try {
      for (final file in model.files) {
        final done = File('${folder.path}/${file.name}');
        if (done.existsSync() && done.lengthSync() == file.bytes) continue;
        final part = File('${done.path}.part');
        var have = part.existsSync() ? part.lengthSync() : 0;
        if (have > file.bytes) {
          part.deleteSync();
          received -= have;
          have = 0;
        }
        if (have < file.bytes) {
          final request = http.Request('GET', model.urlOf(file));
          if (have > 0) request.headers['range'] = 'bytes=$have-';
          final response = await client.send(request).timeout(_stall);
          if (response.statusCode == 200 && have > 0) {
            // The server ignored the range: start this file over.
            received -= have;
            have = 0;
          } else if (response.statusCode != 200 && response.statusCode != 206) {
            throw HttpException('${response.statusCode} for ${file.name}');
          }
          final sink = part.openWrite(mode: have > 0 ? FileMode.append : FileMode.write);
          try {
            await for (final chunk in response.stream.timeout(_stall)) {
              if (_cancelled.contains(model.id) || _disposed) break;
              sink.add(chunk);
              received += chunk.length;
              final now = DateTime.now();
              if (now.difference(last) >= _notifyEvery) {
                last = now;
                _set(model, ModelDownloading(received, model.bytes));
              }
            }
          } finally {
            await sink.close();
          }
          if (_cancelled.contains(model.id)) return await _dropCancelled(model, folder);
        }
        _set(model, ModelDownloading(received, model.bytes));
        if (await _digest(part.path) != file.sha256) {
          received -= part.lengthSync();
          part.deleteSync();
          throw StateError('${file.name} did not match its digest');
        }
        part.renameSync(done.path);
      }
      if (_cancelled.contains(model.id)) return await _dropCancelled(model, folder);
      File('${folder.path}/$_readyMark').writeAsStringSync('');
      _set(model, const ModelReady());
    } on Object {
      if (_cancelled.contains(model.id)) return await _dropCancelled(model, folder);
      _set(model, ModelStopped(received, model.bytes));
    } finally {
      client.close();
      _clients.remove(model.id);
      _active.remove(model.id);
    }
  }

  /// What a download that has not looked at the disk yet shows: the last state's bytes.
  int _received(VoiceModel model) => switch (stateOf(model)) {
        ModelStopped(:final received) || ModelDownloading(:final received) => received,
        _ => 0,
      };

  /// Stops a download and forgets what it fetched. The row reads as absent
  /// at once; the files go when the download notices.
  void cancel(VoiceModel model) {
    if (!_active.contains(model.id)) return;
    _cancelled.add(model.id);
    _set(model, const ModelAbsent());
    // A stalled connection would hold the loop; closing it there ends the wait.
    _clients[model.id]?.close();
  }

  Future<void> remove(VoiceModel model) async {
    final folder = Directory('${(await _base()).path}/${model.id}');
    if (folder.existsSync()) await folder.delete(recursive: true);
    _set(model, const ModelAbsent());
  }

  Future<void> _dropCancelled(VoiceModel model, Directory folder) async {
    _cancelled.remove(model.id);
    if (folder.existsSync()) await folder.delete(recursive: true);
    _set(model, const ModelAbsent());
  }

  Future<Directory> _base() async => _dir ??= await root();

  void _set(VoiceModel model, ModelState state) {
    if (_disposed) return;
    // A cancelled download reads as absent until it has cleaned up.
    if (_cancelled.contains(model.id) && state is! ModelAbsent) return;
    _states[model.id] = state;
    notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    for (final client in _clients.values) {
      client.close();
    }
    super.dispose();
  }

  static int _onDisk(Directory folder, VoiceModel model) {
    var have = 0;
    for (final file in model.files) {
      final done = File('${folder.path}/${file.name}');
      final part = File('${done.path}.part');
      if (done.existsSync()) {
        have += done.lengthSync();
      } else if (part.existsSync()) {
        have += part.lengthSync();
      }
    }
    return have;
  }

  /// Hashing the 650 MB encoder takes seconds, so it runs off the UI isolate.
  static Future<String> _digest(String path) => Isolate.run(
        () async => (await sha256.bind(File(path).openRead()).first).toString(),
      );
}
