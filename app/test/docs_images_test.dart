import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

final _image = RegExp(r'\.(png|jpe?g|gif|webp)$', caseSensitive: false);

void main() {
  test('docs/ holds no images: screenshots go to build/screens', () {
    final found = [
      for (final entry in Directory('../docs').listSync(recursive: true, followLinks: false))
        if (entry is File && _image.hasMatch(entry.path)) entry.path,
    ];
    expect(found, isEmpty);
  });
}
