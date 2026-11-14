import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:agent_terminal/voice/model_shelf.dart';
import 'package:agent_terminal/voice/voice_model.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

/// Serves [files] with byte ranges, like the model host. [cutAfter] drops the
/// connection after that many bytes of one response, once.
final class _Host {
  _Host(this.files);

  final Map<String, Uint8List> files;
  final ranges = <String>[];
  int? cutAfter;
  Completer<void>? hold;
  late final HttpServer _server;

  Future<Uri> start() async {
    _server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server.listen(_serve);
    return Uri.parse('http://127.0.0.1:${_server.port}/m/');
  }

  Future<void> _serve(HttpRequest request) async {
    // A port prober on devbox also knocks on new listeners: it gets a 404.
    final segments = request.uri.pathSegments;
    final body = segments.isEmpty ? null : files[segments.last];
    if (body == null) {
      request.response.statusCode = 404;
      await request.response.close();
      return;
    }
    final range = request.headers.value('range');
    ranges.add(range ?? '');
    var from = 0;
    if (range != null) {
      from = int.parse(RegExp(r'bytes=(\d+)-').firstMatch(range)!.group(1)!);
      request.response.statusCode = 206;
    }
    final rest = body.sublist(from);
    request.response.contentLength = rest.length;
    final cut = cutAfter;
    if (cut != null && cut < rest.length) {
      cutAfter = null;
      final socket = await request.response.detachSocket();
      socket.add(rest.sublist(0, cut));
      await socket.flush();
      socket.destroy();
      return;
    }
    final wait = hold;
    if (wait != null) {
      request.response.add(rest.sublist(0, rest.length ~/ 2));
      await request.response.flush();
      await wait.future;
      request.response.add(rest.sublist(rest.length ~/ 2));
    } else {
      request.response.add(rest);
    }
    await request.response.close();
  }

  Future<void> close() => _server.close(force: true);
}

Uint8List _bytes(int n, int seed) => Uint8List.fromList([for (var i = 0; i < n; i++) (i * 31 + seed) % 251]);

VoiceModel _model(Uri base, Map<String, Uint8List> files, {String? badDigest}) => VoiceModel(
      id: 'tiny',
      name: 'Tiny',
      detail: 'test model',
      base: base,
      files: [
        for (final MapEntry(:key, :value) in files.entries)
          ModelFile(key, bytes: value.length, sha256: key == badDigest ? '0' * 64 : sha256.convert(value).toString()),
      ],
    );

Future<void> _until(ModelShelf shelf, bool Function(ModelState) done) async {
  for (var i = 0; i < 500 && !done(shelf.stateOf(shelf.models.single)); i++) {
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

void main() {
  late Directory root;
  late _Host host;
  final files = {'encoder.bin': _bytes(300000, 1), 'tokens.txt': _bytes(1000, 2)};

  setUp(() async {
    root = await Directory.systemTemp.createTemp('shelf');
    host = _Host(files);
  });
  tearDown(() async {
    await host.close();
    await root.delete(recursive: true);
  });

  test('a download lands every file, checked, and the model reads as ready from then on', () async {
    final model = _model(await host.start(), files);
    final shelf = ModelShelf(root: () async => root, models: [model]);
    await shelf.load();
    expect(shelf.stateOf(model), isA<ModelAbsent>());
    await shelf.download(model);
    expect(shelf.stateOf(model), isA<ModelReady>());
    expect(File('${shelf.folderOf(model)!.path}/encoder.bin').readAsBytesSync(), files['encoder.bin']);

    final again = ModelShelf(root: () async => root, models: [model]);
    await again.load();
    expect(again.stateOf(model), isA<ModelReady>());
  });

  test('a dropped connection stops partway, and Retry carries on from the bytes on disk', () async {
    final model = _model(await host.start(), files);
    host.cutAfter = 120000;
    final shelf = ModelShelf(root: () async => root, models: [model]);
    await shelf.download(model);
    final stopped = shelf.stateOf(model);
    expect(stopped, isA<ModelStopped>());
    expect((stopped as ModelStopped).received, greaterThan(0));
    expect(stopped.progress, lessThan(1));

    // An app restart finds the same place.
    final later = ModelShelf(root: () async => root, models: [model]);
    await later.load();
    expect((later.stateOf(model) as ModelStopped).received, stopped.received);

    await later.download(model);
    expect(later.stateOf(model), isA<ModelReady>());
    expect(host.ranges, contains('bytes=${stopped.received}-'), reason: 'the retry asked for the rest only');
    expect(File('${later.folderOf(model)!.path}/encoder.bin').readAsBytesSync(), files['encoder.bin']);
  });

  test('a file that does not match its digest is thrown away, never marked ready', () async {
    final model = _model(await host.start(), files, badDigest: 'tokens.txt');
    final shelf = ModelShelf(root: () async => root, models: [model]);
    await shelf.download(model);
    expect(shelf.stateOf(model), isA<ModelStopped>());
    expect(shelf.folderOf(model), isNull);
    expect(File('${root.path}/tiny/tokens.txt.part').existsSync(), isFalse);
    expect(File('${root.path}/tiny/tokens.txt').existsSync(), isFalse);
  });

  test('Cancel stops the download and forgets what it fetched', () async {
    final model = _model(await host.start(), files);
    host.hold = Completer<void>();
    final shelf = ModelShelf(root: () async => root, models: [model]);
    final download = shelf.download(model);
    await _until(shelf, (s) => s is ModelDownloading && s.received > 0);
    shelf.cancel(model);
    host.hold?.complete();
    await download;
    expect(shelf.stateOf(model), isA<ModelAbsent>());
    expect(Directory('${root.path}/tiny').existsSync(), isFalse);
  });

  test('two taps on Download fetch once', () async {
    final model = _model(await host.start(), files);
    final shelf = ModelShelf(root: () async => root, models: [model]);
    await Future.wait([shelf.download(model), shelf.download(model)]);
    expect(shelf.stateOf(model), isA<ModelReady>());
    expect(host.ranges.length, files.length);
  });

  test('Cancel on a stalled connection reads as absent at once and cleans up', () async {
    final model = _model(await host.start(), files);
    host.hold = Completer<void>();
    final shelf = ModelShelf(root: () async => root, models: [model]);
    final download = shelf.download(model);
    await _until(shelf, (s) => s is ModelDownloading && s.received > 0);
    shelf.cancel(model);
    expect(shelf.stateOf(model), isA<ModelAbsent>());
    await download.timeout(const Duration(seconds: 5));
    host.hold?.complete();
    expect(shelf.stateOf(model), isA<ModelAbsent>());
    expect(Directory('${root.path}/tiny').existsSync(), isFalse);
  });

  test('Remove deletes the model from the phone', () async {
    final model = _model(await host.start(), files);
    final shelf = ModelShelf(root: () async => root, models: [model]);
    await shelf.download(model);
    await shelf.remove(model);
    expect(shelf.stateOf(model), isA<ModelAbsent>());
    expect(Directory('${root.path}/tiny').existsSync(), isFalse);
  });
}
