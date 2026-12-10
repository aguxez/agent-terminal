/// Where the diagnostic lines go: held in memory and appended to the file off
/// the frame path, over two files so it never grows without end.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'frame_watch.dart';

abstract interface class DiagSink {
  void add(String line);
  Future<void> close();
}

final class DiagFile implements DiagSink {
  DiagFile(this.file, {int cap = 1024 * 1024})
      : _budget = LogBudget(cap: cap, written: file.existsSync() ? file.lengthSync() : 0) {
    file.parent.createSync(recursive: true);
  }

  final File file;
  final LogBudget _budget;
  final _held = StringBuffer();
  Timer? _flush;
  Future<void> _writing = Future.value();

  @override
  void add(String line) {
    _held.writeln(line);
    _flush ??= Timer(const Duration(milliseconds: 250), _write);
  }

  void _write() {
    _flush?.cancel();
    _flush = null;
    if (_held.isEmpty) return;
    final chunk = _held.toString();
    _held.clear();
    _writing = _writing.then((_) => _append(chunk));
  }

  Future<void> _append(String chunk) async {
    try {
      if (_budget.take(utf8.encode(chunk).length)) await file.rename('${file.path}.1');
      await file.writeAsString(chunk, mode: FileMode.append, flush: true);
    } on FileSystemException {
      // A log that cannot be written must not take the app with it.
    }
  }

  @override
  Future<void> close() {
    _write();
    return _writing;
  }
}
