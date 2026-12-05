import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

/// Screenshots are written, not diffed: font rasterisation differs between
/// hosts, so they are a review artefact in the gitignored `build/screens/`
/// rather than a gate.
Future<void> testExecutable(FutureOr<void> Function() testMain) async {
  goldenFileComparator = _WritingComparator(Uri.directory('${Directory.current.path}/build/screens'));
  await _loadFonts();
  await testMain();
}

Future<void> _loadFonts() async {
  const families = {
    'Geist': [
      'assets/fonts/Geist-Light.ttf',
      'assets/fonts/Geist-Regular.ttf',
      'assets/fonts/Geist-Medium.ttf',
    ],
    'GeistMono': [
      'assets/fonts/GeistMono-Regular.ttf',
      'assets/fonts/GeistMono-Medium.ttf',
    ],
  };
  for (final entry in families.entries) {
    final loader = FontLoader(entry.key);
    for (final path in entry.value) {
      final bytes = File(path).readAsBytesSync();
      loader.addFont(Future.value(ByteData.sublistView(bytes)));
    }
    await loader.load();
  }
}

final class _WritingComparator extends GoldenFileComparator {
  _WritingComparator(this.folder);

  final Uri folder;

  @override
  Future<bool> compare(Uint8List imageBytes, Uri golden) async {
    await update(golden, imageBytes);
    return true;
  }

  @override
  Future<void> update(Uri golden, Uint8List imageBytes) async {
    // A `file:` golden names its own destination (`WORST_SHOTS`); any other
    // lands in [folder] under its basename, so no test can write into the tree.
    final file = File.fromUri(golden.isScheme('file') ? golden : folder.resolve(golden.pathSegments.last));
    await file.parent.create(recursive: true);
    await file.writeAsBytes(imageBytes);
  }

  @override
  Uri getTestUri(Uri key, int? version) => key;
}
